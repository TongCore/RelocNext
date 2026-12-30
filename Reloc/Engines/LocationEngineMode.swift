import Combine
import CoreLocation
import Foundation
import SwiftUI

/// 三合一模式：外设 / MITM / 虚拟。
enum LocationEngineMode: String, CaseIterable, Identifiable {
    case accessory
    case mitm
    case virtual

    static let storageKey = "relocnext.engineMode"
    var id: Self { self }

    var title: String {
        switch self {
        case .accessory: return "外设"
        case .mitm: return "MITM"
        case .virtual: return "虚拟"
        }
    }

    var icon: String {
        switch self {
        case .accessory: return "antenna.radiowaves.left.and.right"
        case .mitm: return "shield.lefthalf.filled"
        case .virtual: return "location.fill"
        }
    }
}

@MainActor
final class EngineModeCoordinator: ObservableObject {
    static let shared = EngineModeCoordinator()

    @AppStorage(LocationEngineMode.storageKey) var mode: LocationEngineMode = .accessory
    @AppStorage("relocnext.customPaceSecondsPerKm") var customPaceSecondsPerKm: Double = 0
    let mitm = MitmSessionCoordinator.shared
    let virtual = SpoofSession.shared
    let pairing = PairingStore()
    let tunnel = TunnelController()
    private var cancellables: Set<AnyCancellable> = []
    private var mitmStartTask: Task<Void, Never>?

    private init() {
        // Do NOT forward mitm.$events / virtual.$events — every append re-rendered the map (MITM jank/memory).
        let uiPublishers: [AnyPublisher<Void, Never>] = [
            mitm.$phase.map { _ in () }.eraseToAnyPublisher(),
            mitm.$isActive.map { _ in () }.eraseToAnyPublisher(),
            mitm.$locationConfirmed.map { _ in () }.eraseToAnyPublisher(),
            mitm.$needsLocationRefresh.map { _ in () }.eraseToAnyPublisher(),
            mitm.$restoringRealLocation.map { _ in () }.eraseToAnyPublisher(),
            mitm.$needsRestoreRefresh.map { _ in () }.eraseToAnyPublisher(),
            mitm.$message.map { _ in () }.eraseToAnyPublisher(),
            mitm.$successAlertTitle.map { _ in () }.eraseToAnyPublisher(),
            mitm.tunnel.$status.map { _ in () }.eraseToAnyPublisher(),
            mitm.tunnel.$isBusy.map { _ in () }.eraseToAnyPublisher(),
            mitm.tunnel.$message.map { _ in () }.eraseToAnyPublisher(),
            virtual.$status.map { _ in () }.eraseToAnyPublisher(),
            virtual.$isBusy.map { _ in () }.eraseToAnyPublisher(),
            virtual.$joystickActive.map { _ in () }.eraseToAnyPublisher(),
            virtual.$lastError.map { _ in () }.eraseToAnyPublisher(),
            virtual.$travelMode.map { _ in () }.eraseToAnyPublisher(),
            virtual.$customSpeedMps.map { _ in () }.eraseToAnyPublisher(),
            pairing.$hasPairingFile.map { _ in () }.eraseToAnyPublisher(),
            tunnel.$kind.map { _ in () }.eraseToAnyPublisher(),
            tunnel.$address.map { _ in () }.eraseToAnyPublisher(),
            tunnel.$internalStatus.map { _ in () }.eraseToAnyPublisher(),
            tunnel.$externalRoute.map { _ in () }.eraseToAnyPublisher(),
            tunnel.$isBusy.map { _ in () }.eraseToAnyPublisher(),
            tunnel.$message.map { _ in () }.eraseToAnyPublisher(),
        ]
        for publisher in uiPublishers {
            publisher.dropFirst().sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        }
        if customPaceSecondsPerKm > 0 {
            virtual.customSpeedMps = 1000.0 / customPaceSecondsPerKm
        }
        tunnel.onExternalDisconnect = { [weak self] in
            self?.virtual.handleTunnelDisconnected()
        }
    }

    var isAnyRunning: Bool {
        let vm = RelocViewModel.shared
        return vm.snapshot.isRunning || vm.isRouteSessionActive || vm.isJoystickSessionActive
            || mitm.hasActiveWork || virtual.hasActiveWork
            || mitmStartTask != nil
    }

    func requestMode(_ target: LocationEngineMode) {
        guard target != mode else { return }
        guard !isAnyRunning else {
            DiagnosticLog.shared.log("模式", "运行中拒绝切换到 \(target.title)")
            return
        }
        DiagnosticLog.shared.log("模式", "切换 \(mode.title) → \(target.title)")
        mode = target
    }

    func startSelected() {
        let vm = RelocViewModel.shared
        DiagnosticLog.shared.log("模式", "开始 \(mode.title)（控制方式 \(vm.controlMode.rawValue)）")
        switch mode {
        case .accessory:
            vm.start(mode: .send)
            LiveActivityManager.shared.start(placeName: vm.selectedPlaceName)
        case .mitm:
            startMitmAfterClearingVirtualTunnel(placeName: vm.selectedPlaceName, target: vm.inspectedLocation)
        case .virtual:
            virtual.teleport(to: CLLocationCoordinate2D(latitude: vm.inspectedLocation.latitude, longitude: vm.inspectedLocation.longitude), pairing: pairing, tunnel: tunnel)
            if virtual.isSpoofing {
                LiveActivityManager.shared.start(placeName: vm.selectedPlaceName)
            }
        }
    }

    private func startMitmAfterClearingVirtualTunnel(placeName: String, target: TargetLocation) {
        mitmStartTask?.cancel()
        mitmStartTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.mitmStartTask = nil
                self.objectWillChange.send()
            }
            if self.tunnel.isConnected || self.tunnel.isBusy {
                DiagnosticLog.shared.log("模式", "MITM 启动前断开内置隧道")
                await self.tunnel.toggle()
                for _ in 0..<20 {
                    if Task.isCancelled { return }
                    await self.tunnel.loadStatus()
                    if !self.tunnel.isConnected && !self.tunnel.isBusy { break }
                    try? await Task.sleep(for: .milliseconds(150))
                }
            }
            if Task.isCancelled { return }
            self.mitm.start(target: target, name: placeName)
        }
        objectWillChange.send()
    }

    func updateSelected() {
        let vm = RelocViewModel.shared
        DiagnosticLog.shared.log("模式", "更新目标 \(mode.title)")
        if mode == .mitm {
            mitm.update(target: vm.inspectedLocation, name: vm.selectedPlaceName)
        } else if mode == .virtual {
            virtual.teleport(to: CLLocationCoordinate2D(latitude: vm.inspectedLocation.latitude, longitude: vm.inspectedLocation.longitude), pairing: pairing, tunnel: tunnel)
        }
    }

    func stopCurrent() {
        mitmStartTask?.cancel()
        mitmStartTask = nil
        let vm = RelocViewModel.shared
        DiagnosticLog.shared.log(
            "模式",
            "停止并恢复（当前 \(mode.title) · 外设运行 \(vm.hasLiveSession) · MITM \(mitm.hasActiveWork) · 虚拟 \(virtual.hasActiveWork) · ACK \(vm.snapshot.packetsAcknowledged)）"
        )
        var stoppedAny = false
        if vm.hasLiveSession {
            vm.stopAndRestore()
            stoppedAny = true
        }
        if mitm.hasActiveWork {
            mitm.stop()
            stoppedAny = true
        }
        if virtual.hasActiveWork {
            virtual.stop()
            stoppedAny = true
        }
        if !stoppedAny {
            switch mode {
            case .accessory: vm.stopAndRestore()
            case .mitm: mitm.stop()
            case .virtual: virtual.stop()
            }
        }
        LiveActivityManager.shared.end()
        objectWillChange.send()
    }
}

struct EngineModePicker: View {
    @ObservedObject var coordinator: EngineModeCoordinator

    var body: some View {
        HStack(spacing: 4) {
            ForEach(LocationEngineMode.allCases) { mode in
                Button {
                    RelocTheme.hapticLight()
                    coordinator.requestMode(mode)
                } label: {
                    Label(mode.title, systemImage: mode.icon)
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 30)
                        .background(
                            coordinator.mode == mode ? RelocTheme.accent.opacity(0.18) : Color.clear,
                            in: Capsule()
                        )
                        .foregroundStyle(coordinator.mode == mode ? RelocTheme.accent : .secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(Color.secondary.opacity(0.10), in: Capsule())
        .disabled(coordinator.isAnyRunning)
        .opacity(coordinator.isAnyRunning ? 0.5 : 1)
    }
}

extension EngineModeCoordinator {
    var accessoryBadge: Bool? { RelocViewModel.shared.coreLocation.latest?.isProducedByAccessory }
    var virtualBadge: Bool? {
        switch virtual.status {
        case .active: return true
        case .idle, .dropped: return false
        case .connecting, .reconnecting: return nil
        }
    }
    /// true=已采用，nil=运行中（隧道已连待确认），false=未运行
    var mitmBadge: Bool? {
        if mitm.locationConfirmed { return true }
        if mitm.isActive || mitm.hasActiveWork { return nil }
        return false
    }
    var tunnelBadge: Bool? {
        if tunnel.isConnected || mitm.tunnel.isConnected { return true }
        return (tunnel.isBusy || mitm.tunnel.isBusy) ? nil : false
    }

    var speedPreset: RouteTransportPreset { RelocViewModel.shared.routePreset }

    func setSpeedPreset(_ preset: RouteTransportPreset) {
        customPaceSecondsPerKm = 0
        virtual.customSpeedMps = nil
        let vm = RelocViewModel.shared
        vm.routePreset = preset
        vm.routeSpeedMps = preset.defaultSpeedMps
        vm.joystickSpeedMps = preset.defaultSpeedMps
        switch preset {
        case .walking: virtual.travelMode = .walk
        case .running: virtual.travelMode = .run
        case .cycling: virtual.travelMode = .cycle
        case .driving: virtual.travelMode = .drive
        }
        objectWillChange.send()
    }

    var effectivePaceSecondsPerKm: Int {
        if customPaceSecondsPerKm > 0 { return Int(customPaceSecondsPerKm.rounded()) }
        let mps = RelocViewModel.shared.routeSpeedMps
        guard mps >= 0.25 else { return Int((1000.0 / speedPreset.defaultSpeedMps).rounded()) }
        return Int((1000.0 / mps).rounded())
    }

    var paceLabel: String {
        let total = effectivePaceSecondsPerKm
        return String(format: "%d:%02d 分/公里", total / 60, total % 60)
    }

    func applyCustomPace(secondsPerKm: Int) {
        let clamped = min(max(secondsPerKm, 30), 3333)
        customPaceSecondsPerKm = Double(clamped)
        let speedMps = 1000.0 / Double(clamped)
        let vm = RelocViewModel.shared
        vm.routeSpeedMps = speedMps
        vm.joystickSpeedMps = speedMps
        virtual.customSpeedMps = speedMps
        objectWillChange.send()
    }

    func usePresetPace() { setSpeedPreset(speedPreset) }

    static func parsePace(_ text: String) -> Int? {
        let normalized = text
            .replacingOccurrences(of: "：", with: ":")
            .replacingOccurrences(of: "'", with: ":")
            .replacingOccurrences(of: "\"", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = normalized.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2,
              let minutes = Int(parts[0].trimmingCharacters(in: .whitespaces)),
              let seconds = Int(parts[1].trimmingCharacters(in: .whitespaces)),
              minutes >= 0, seconds >= 0 else { return nil }
        let total = minutes * 60 + seconds
        return total > 0 ? total : nil
    }

    var mergedEvents: [ProtocolEvent] {
        (Array(RelocViewModel.shared.events.suffix(8))
            + Array(mitm.events.suffix(8))
            + Array(virtual.events.suffix(8)))
            .sorted { $0.timestamp > $1.timestamp }
    }
}

struct EngineStatusBadges: View {
    @ObservedObject var coordinator: EngineModeCoordinator
    @ObservedObject private var coreLocation = RelocViewModel.shared.coreLocation

    var body: some View {
        HStack(spacing: 6) {
            badge("外设", coreLocation.latest?.isProducedByAccessory)
            badge("虚拟", coordinator.virtualBadge)
            mitmBadgeView
            badge("隧道", coordinator.tunnelBadge)
        }
    }

    private var mitmBadgeView: some View {
        let confirmed = coordinator.mitm.locationConfirmed
        let running = coordinator.mitm.isActive || coordinator.mitm.hasActiveWork
        let label: String
        let color: Color
        if confirmed {
            label = "MITM true"
            color = RelocTheme.emerald
        } else if running {
            label = "MITM 运行中"
            color = RelocTheme.accent
        } else {
            label = "MITM false"
            color = RelocTheme.crimson
        }
        return Text(label)
            .font(.caption2.weight(.semibold).monospacedDigit())
            .lineLimit(1)
            .minimumScaleFactor(0.75)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 5)
            .background(color.opacity(0.14), in: Capsule())
            .foregroundStyle(color)
    }

    private func badge(_ title: String, _ value: Bool?) -> some View {
        let color: Color = value == true ? RelocTheme.emerald : (value == false ? RelocTheme.crimson : .secondary)
        return Text("\(title) \(value.map { $0 ? "true" : "false" } ?? "未知")")
            .font(.caption2.weight(.semibold).monospacedDigit())
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 5)
            .background(color.opacity(0.14), in: Capsule())
            .foregroundStyle(color)
    }
}

struct SpeedModePicker: View {
    @ObservedObject var coordinator: EngineModeCoordinator
    @State private var showPaceAlert = false
    @State private var paceText = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                ForEach(RouteTransportPreset.allCases) { preset in
                    let selected = coordinator.speedPreset == preset
                    Button {
                        RelocTheme.hapticLight()
                        coordinator.setSpeedPreset(preset)
                    } label: {
                        Image(systemName: preset.systemImage)
                            .font(.system(size: 15, weight: .semibold))
                            .frame(maxWidth: .infinity, minHeight: 34)
                            .background(selected ? RelocTheme.accent : Color.secondary.opacity(0.12), in: Capsule())
                            .foregroundStyle(selected ? .white : .primary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(preset.title)
                }
            }

            Button {
                RelocTheme.hapticLight()
                let total = coordinator.effectivePaceSecondsPerKm
                paceText = String(format: "%d:%02d", total / 60, total % 60)
                showPaceAlert = true
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "gauge.with.dots.needle.33percent")
                    Text(coordinator.paceLabel).monospacedDigit()
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(RelocTheme.accent)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .alert("自定义配速", isPresented: $showPaceAlert) {
            TextField("分:秒", text: $paceText)
                .keyboardType(.numbersAndPunctuation)
                .autocorrectionDisabled()
            Button("使用预设") { coordinator.usePresetPace() }
            Button("保存") {
                if let seconds = EngineModeCoordinator.parsePace(paceText) {
                    coordinator.applyCustomPace(secondsPerKm: seconds)
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("输入每公里用时，格式为分:秒。")
        }
    }
}

struct EngineEventList: View {
    @ObservedObject var coordinator: EngineModeCoordinator
    @State private var expanded = false

    var body: some View {
        let events = expanded ? coordinator.mergedEvents : []
        VStack(alignment: .leading, spacing: 6) {
            Button {
                RelocTheme.hapticLight()
                withAnimation(.easeInOut(duration: 0.2)) { expanded.toggle() }
            } label: {
                HStack(spacing: 4) {
                    Spacer()
                    Image(systemName: expanded ? "chevron.down" : "chevron.up")
                        .font(.caption2.weight(.semibold))
                    Text(expanded ? "下滑收起事件" : "上滑查看事件")
                        .font(.caption.weight(.semibold))
                    Spacer()
                }
                .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)

            if expanded {
                if events.isEmpty {
                    Text("暂无事件")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                } else {
                    ForEach(Array(events.prefix(8))) { event in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(event.detail.isEmpty ? event.name : "\(event.name) \(event.detail)")
                                .font(.caption2)
                                .foregroundStyle(event.isError ? RelocTheme.crimson : .secondary)
                                .lineLimit(2)
                            Spacer(minLength: 0)
                        }
                    }
                }
            }
        }
    }
}
