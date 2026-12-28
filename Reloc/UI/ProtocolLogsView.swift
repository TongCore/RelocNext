import SwiftUI
import UIKit

struct ProtocolLogsView: View {
    @ObservedObject var viewModel: RelocViewModel
    @ObservedObject private var monitor: LiveCoreLocationMonitor
    @ObservedObject private var diagnostic = DiagnosticLog.shared
    @State private var filterText = ""
    @State private var categoryFilter: LogCategory = .all
    @State private var copiedBanner = false
    @State private var scrollTask: Task<Void, Never>?

    enum LogCategory: String, CaseIterable, Identifiable {
        case all
        case nmea
        case errors
        case diagnostic
        var id: String { rawValue }
        var title: String {
            switch self {
            case .all: return L10n.tr("logs.category.all")
            case .nmea: return L10n.tr("logs.category.nmea")
            case .errors: return L10n.tr("logs.category.errors")
            case .diagnostic: return "诊断"
            }
        }
    }

    init(viewModel: RelocViewModel) {
        self.viewModel = viewModel
        self._monitor = ObservedObject(wrappedValue: viewModel.coreLocation)
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    private var filteredEvents: [ProtocolEvent] {
        let base: [ProtocolEvent]
        switch categoryFilter {
        case .all:
            base = viewModel.events
        case .nmea:
            base = viewModel.events.filter {
                $0.name.localizedCaseInsensitiveContains("location")
                    || $0.name.localizedCaseInsensitiveContains("nmea")
                    || $0.detail.localizedCaseInsensitiveContains("GP")
                    || $0.detail.localizedCaseInsensitiveContains("FFFA")
                    || $0.detail.localizedCaseInsensitiveContains("FFFB")
            }
        case .errors:
            base = viewModel.events.filter(\.isError)
        case .diagnostic:
            base = []
        }

        let q = filterText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return base }
        return base.filter {
            $0.name.lowercased().contains(q) || $0.detail.lowercased().contains(q)
        }
    }

    private var filteredDiagnosticEntries: [DiagnosticLog.Entry] {
        let q = filterText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return diagnostic.entries }
        return diagnostic.entries.filter {
            $0.category.lowercased().contains(q) || $0.message.lowercased().contains(q)
        }
    }

    private static let bottomAnchorID = "reloc-logs-bottom-anchor"

    var body: some View {
        let events = filteredEvents
        let latestEventID = events.last?.id

        NavigationStack {
            VStack(spacing: 0) {
                telemetryDashboard
                    .padding(.horizontal, 14)
                    .padding(.top, 10)
                    .padding(.bottom, 10)

                HStack(spacing: 8) {
                    ForEach(LogCategory.allCases) { cat in
                        let selected = categoryFilter == cat
                        Button {
                            RelocTheme.hapticLight()
                            categoryFilter = cat
                        } label: {
                            Text(cat.title)
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(selected ? RelocTheme.accent : Color.secondary.opacity(0.12), in: Capsule())
                                .foregroundStyle(selected ? .white : .primary)
                        }
                    }
                    Spacer()
                    Text(L10n.format(
                        "logs.events_count",
                        categoryFilter == .diagnostic ? filteredDiagnosticEntries.count : events.count
                    ))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 8)

                Divider()

                if categoryFilter == .diagnostic {
                    diagnosticList
                } else if events.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "waveform.path.ecg.rectangle")
                            .font(.system(size: 40))
                            .foregroundStyle(RelocTheme.accent.opacity(0.6))
                        Text(L10n.tr("logs.empty.title"))
                            .font(.headline)
                        Text(L10n.tr("logs.empty.subtitle"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 32)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    // Use ScrollView + LazyVStack with a static bottom sentinel and debounced scrolling
                    // instead of List + synchronous withAnimation(scrollTo), avoiding an iOS 16.0 SwiftUI
                    // UICollectionView ListCoreCoordinator Collection.endIndex SIGTRAP crash under bursts.
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 10) {
                                ForEach(events) { event in
                                    VStack(alignment: .leading, spacing: 5) {
                                        HStack(spacing: 8) {
                                            Circle()
                                                .fill(event.isError ? RelocTheme.crimson : RelocTheme.accent)
                                                .frame(width: 6, height: 6)
                                            Text(event.name)
                                                .font(.caption.monospaced().weight(.semibold))
                                                .foregroundStyle(event.isError ? RelocTheme.crimson : RelocTheme.accent)
                                            Spacer()
                                            Text(Self.timeFormatter.string(from: event.timestamp))
                                                .font(.caption2.monospacedDigit())
                                                .foregroundStyle(.secondary)
                                        }
                                        Text(event.detail)
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(event.isError ? RelocTheme.crimson : .primary)
                                            .textSelection(.enabled)
                                            .padding(8)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .environment(\.layoutDirection, .leftToRight)
                                            .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                    }
                                    .padding(.horizontal, 14)
                                }

                                Color.clear
                                    .frame(height: 1)
                                    .id(Self.bottomAnchorID)
                            }
                            .padding(.vertical, 10)
                        }
                        .background(Color(.systemBackground))
                        .relocOnChange(of: latestEventID) { newID in
                            guard newID != nil else { return }
                            scrollTask?.cancel()
                            scrollTask = Task { @MainActor in
                                try? await Task.sleep(nanoseconds: 80_000_000)
                                guard !Task.isCancelled else { return }
                                proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
                            }
                        }
                        .onDisappear {
                            scrollTask?.cancel()
                            scrollTask = nil
                        }
                    }
                }
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle(L10n.tr("logs.title"))
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $filterText, prompt: L10n.tr("logs.search.prompt"))
            .toolbar {
                ToolbarItemGroup(placement: .navigationBarTrailing) {
                    Button {
                        UIPasteboard.general.string = categoryFilter == .diagnostic
                            ? diagnostic.exportedText()
                            : viewModel.exportedLogsText()
                        RelocTheme.hapticLight()
                        copiedBanner = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            copiedBanner = false
                        }
                    } label: {
                        Image(systemName: copiedBanner ? "checkmark" : "doc.on.doc")
                    }
                    .disabled(categoryFilter == .diagnostic
                        ? diagnostic.allEntries.isEmpty
                        : viewModel.events.isEmpty)

                    Button(role: .destructive) {
                        if categoryFilter == .diagnostic {
                            diagnostic.clear()
                        } else {
                            viewModel.clearLogs()
                        }
                    } label: {
                        Image(systemName: "trash")
                    }
                    .disabled(categoryFilter == .diagnostic
                        ? diagnostic.allEntries.isEmpty
                        : viewModel.events.isEmpty)
                }
            }
        }
    }

    private var diagnosticList: some View {
        let entries = filteredDiagnosticEntries
        return VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: "stethoscope")
                        .foregroundStyle(RelocTheme.accent)
                    Text("诊断日志")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Text("卡顿 \(diagnostic.hangCount) 次 · 最长 \(diagnostic.maxHangMilliseconds) ms")
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(diagnostic.hangCount > 0 ? RelocTheme.crimson : .secondary)
                }
                Text("记录模式切换、开始/停止、隧道状态和主线程卡顿，不记坐标。复现问题后点右上角复制，把日志发回来就能看出卡在哪一步。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("\(DiagnosticLog.versionSummary()) · 内存约 \(DiagnosticLog.memoryFootprintMB()) MB · 热状态 \(DiagnosticLog.thermalStateLabel())")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            if entries.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "stethoscope")
                        .font(.system(size: 40))
                        .foregroundStyle(RelocTheme.accent.opacity(0.6))
                    Text("暂无诊断记录")
                        .font(.headline)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            ForEach(entries) { entry in
                                HStack(alignment: .firstTextBaseline, spacing: 8) {
                                    Text(entry.category)
                                        .font(.caption2.weight(.semibold))
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2)
                                        .background(
                                            (entry.category == "卡顿" ? RelocTheme.crimson : RelocTheme.accent)
                                                .opacity(0.14),
                                            in: Capsule()
                                        )
                                        .foregroundStyle(entry.category == "卡顿" ? RelocTheme.crimson : RelocTheme.accent)
                                    Text(entry.message)
                                        .font(.system(size: 12, design: .monospaced))
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    Text(Self.timeFormatter.string(from: entry.timestamp))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 14)
                            }
                            Color.clear
                                .frame(height: 1)
                                .id(Self.bottomAnchorID)
                        }
                        .padding(.vertical, 10)
                    }
                    .background(Color(.systemBackground))
                    .onAppear {
                        proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
                    }
                    .relocOnChange(of: entries.last?.id) { newID in
                        guard newID != nil else { return }
                        proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
                    }
                }
            }
        }
    }

    private var telemetryDashboard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                SettingsIconBadge(systemName: "sensor.tag.radiowaves.forward.fill", color: monitor.isMonitoring ? RelocTheme.emerald : RelocTheme.accent)
                VStack(alignment: .leading, spacing: 1) {
                    Text(L10n.tr("logs.telemetry.title"))
                        .font(.subheadline.weight(.semibold))
                    Text(monitor.isMonitoring ? L10n.tr("logs.telemetry.monitoring") : L10n.tr("logs.telemetry.idle"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if viewModel.snapshot.isRunning {
                    Text(L10n.tr("places.active_badge"))
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 11)
                        .padding(.vertical, 5.5)
                        .background(RelocTheme.emerald.opacity(0.16), in: Capsule())
                        .foregroundStyle(RelocTheme.emerald)
                } else {
                    Button {
                        RelocTheme.hapticLight()
                        if monitor.isMonitoring {
                            monitor.stop()
                        } else {
                            monitor.requestAndStart()
                        }
                    } label: {
                        Text(monitor.isMonitoring ? L10n.tr("common.stop") : L10n.tr("logs.telemetry.start"))
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(
                                (monitor.isMonitoring ? RelocTheme.crimson : RelocTheme.accent).opacity(0.16),
                                in: Capsule()
                            )
                            .foregroundStyle(monitor.isMonitoring ? RelocTheme.crimson : RelocTheme.accent)
                    }
                }
            }

            if let t = monitor.latest {
                HStack(spacing: 8) {
                    telemetryMetric(label: L10n.tr("logs.telemetry.coords"), value: String(format: "%.5f, %.5f", t.latitude, t.longitude))
                    telemetryMetric(label: L10n.tr("logs.telemetry.acc_alt"), value: String(format: "±%.1fm · %.0fm", t.horizontalAccuracy, t.altitude))
                }

                HStack(spacing: 8) {
                    flagBadge(
                        title: L10n.tr("logs.telemetry.simulated"),
                        key: "isSimulatedBySoftware",
                        value: t.isSimulatedBySoftware,
                        goodWhen: false
                    )
                    flagBadge(
                        title: L10n.tr("logs.telemetry.accessory"),
                        key: "isProducedByAccessory",
                        value: t.isProducedByAccessory,
                        goodWhen: true
                    )
                }
            } else {
                Text(L10n.tr("logs.telemetry.hint"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.8)
        )
    }

    private func telemetryMetric(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.caption.monospacedDigit().weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .environment(\.layoutDirection, .leftToRight)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(9)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func flagBadge(title: String, key: String, value: Bool?, goodWhen: Bool) -> some View {
        let text = value.map { $0 ? "true" : "false" } ?? "nil"
        let tint: Color = {
            guard let v = value else { return .secondary }
            return (v == goodWhen) ? RelocTheme.emerald : RelocTheme.crimson
        }()
        return HStack(spacing: 5) {
            Image(systemName: value == goodWhen ? "checkmark.circle.fill" : (value == nil ? "questionmark.circle" : "exclamationmark.triangle.fill"))
                .font(.caption2)
            VStack(alignment: .leading, spacing: 0) {
                Text("\(title): \(text)")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                Text(key)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(tint.opacity(0.13), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .foregroundStyle(tint)
    }
}
