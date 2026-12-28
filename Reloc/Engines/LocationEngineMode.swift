import Combine
import CoreLocation
import Foundation
import SwiftUI

/// 三合一模式：外设 / MITM / 虚拟。
/// 页面仍是 Reloc 的 MapPickerView，选点共用 RelocViewModel。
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
    /// 自定义配速（秒/公里），0 = 使用速度档预设。
    @AppStorage("relocnext.customPaceSecondsPerKm") var customPaceSecondsPerKm: Double = 0
    let mitm = MitmSessionCoordinator.shared
    let virtual = SpoofSession.shared
    let pairing = PairingStore()
    let tunnel = TunnelController()
    private var cancellables: Set<AnyCancellable> = []

    private init() {
        // RelocViewModel is deliberately NOT forwarded: MapPickerView and
        // ConfigurationView already observe it directly, so forwarding it here
        // invalidated the whole map page a second time on every VM publish
        // (snapshot/progress/events at 2-4 Hz while running).
        // Forward only the publishers the UI actually reads. Forwarding each
        // engine's objectWillChange meant virtual route/joystick steps
        // (simulated/pin writes several times a second) and MITM event
        // appends re-rendered the whole map page + settings tab.
        let uiPublishers: [AnyPublisher<Void, Never>] = [
            mitm.$phase.map { _ in () }.eraseToAnyPublisher(),
            mitm.$isActive.map { _ in () }.eraseToAnyPublisher(),
            mitm.$locationConfirmed.map { _ in () }.eraseToAnyPublisher(),
            mitm.$needsLocationRefresh.map { _ in () }.eraseToAnyPublisher(),
            mitm.$restoringRealLocation.map { _ in () }.eraseToAnyPublisher(),
            mitm.$needsRestoreRefresh.map { _ in () }.eraseToAnyPublisher(),
            mitm.$message.map { _ in () }.eraseToAnyPublisher(),
            mitm.$successAlertTitle.map { _ in () }.eraseToAnyPublisher(),
            mitm.$events.map { _ in () }.eraseToAnyPublisher(),
            mitm.tunnel.$status.map { _ in () }.eraseToAnyPublisher(),
            mitm.tunnel.$isBusy.map { _ in () }.eraseToAnyPublisher(),
            mitm.tunnel.$message.map { _ in () }.eraseToAnyPublisher(),
            virtual.$status.map { _ in () }.eraseToAnyPublisher(),
            virtual.$isBusy.map { _ in () }.eraseToAnyPublisher(),
            virtual.$joystickActive.map { _ in () }.eraseToAnyPublisher(),
            virtual.$lastError.map { _ in () }.eraseToAnyPublisher(),
            virtual.$travelMode.map { _ in () }.eraseToAnyPublisher(),
            virtual.$customSpeedMps.map { _ in () }.eraseToAnyPublisher(),
            virtual.$events.map { _ in () }.eraseToAnyPublisher(),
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
        // 恢复上次保存的自定义配速到虚拟引擎（外设速度已由 RelocViewModel 持久化）。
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
        case .mitm:
            mitm.start(target: vm.inspectedLocation, name: vm.selectedPlaceName)
            LiveActivityManager.shared.start(placeName: vm.selectedPlaceName)
        case .virtual:
            virtual.teleport(to: CLLocationCoordinate2D(latitude: vm.inspectedLocation.latitude, longitude: vm.inspectedLocation.longitude), pairing: pairing, tunnel: tunnel)
            if virtual.isSpoofing { LiveActivityManager.shared.start(placeName: vm.selectedPlaceName) }
        }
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
        // Stop whatever is actually running, not only the selected mode:
        // route/joystick sessions drive the accessory engine directly, so
        // when the persisted mode was MITM/virtual the stop button stopped
        // an idle engine and the waiting route session kept running.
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
            // Nothing flagged active (e.g. MITM restore-confirmation limbo):
            // keep the old force-reset behaviour for the selected mode.
            switch mode {
            case .accessory:
                vm.stopAndRestore()
            case .mitm:
                mitm.stop()
            case .virtual:
                virtual.stop()
            }
        }
        LiveActivityManager.shared.end()
        // The coordinator does not forward RelocViewModel, so nudge
        // coordinator observers (mode picker enable state) explicitly.
        objectWillChange.send()
    }
}

/// 模式切换条：放底部卡片内，运行中禁用。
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
                            coordinator.mode == mode
                                ? RelocTheme.accent.opacity(0.18)
                                : Color.clear,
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

// MARK: - 底部卡：四状态牌 / 速度档 / 事件列表

extension EngineModeCoordinator {
    /// 外设：系统回读 isProducedByAccessory，无回读为未知。
    var accessoryBadge: Bool? { RelocViewModel.shared.coreLocation.latest?.isProducedByAccessory }
    /// 虚拟：引擎运行中 true，未运行 false，连接/重连中未知。
    var virtualBadge: Bool? {
        switch virtual.status {
        case .active: return true
        case .idle, .dropped: return false
        case .connecting, .reconnecting: return nil
        }
    }
    /// MITM：系统已采用 true，未启动 false，已启动待确认未知。
    var mitmBadge: Bool? {
        if mitm.locationConfirmed { return true }
        return mitm.hasActiveWork ? nil : false
    }
    /// 隧道：虚拟隧道或 MITM 隧道任一已连接 true，切换中未知。
    var tunnelBadge: Bool? {
        if tunnel.isConnected || mitm.tunnel.isConnected { return true }
        return (tunnel.isBusy || mitm.tunnel.isBusy) ? nil : false
    }

    var speedPreset: RouteTransportPreset { RelocViewModel.shared.routePreset }

    /// 速度档一处选、三处生效：外设路线 preset+摇杆速度、虚拟 travelMode（摇杆/路线实时读）。
    /// 选预设即清除自定义配速。
    func setSpeedPreset(_ preset: RouteTransportPreset) {
        customPaceSecondsPerKm = 0
        virtual.customSpeedMps = nil
        let vm = RelocViewModel.shared
        vm.routePreset = preset
        // 同档重选时 routePreset 的 didSet 不重置速度，这里显式写回预设速度。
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

    /// 当前生效配速（秒/公里）：自定义优先，否则按外设路线实际速度换算。
    var effectivePaceSecondsPerKm: Int {
        if customPaceSecondsPerKm > 0 { return Int(customPaceSecondsPerKm.rounded()) }
        let mps = RelocViewModel.shared.routeSpeedMps
        guard mps >= 0.25 else { return Int((1000.0 / speedPreset.defaultSpeedMps).rounded()) }
        return Int((1000.0 / mps).rounded())
    }

    /// 配速文案，如「11:54 分/公里」。
    var paceLabel: String {
        let total = effectivePaceSecondsPerKm
        return String(format: "%d:%02d 分/公里", total / 60, total % 60)
    }

    /// 保存自定义配速并立即生效：外设路线+摇杆、虚拟摇杆/路线（实时读）。
    func applyCustomPace(secondsPerKm: Int) {
        // 30 秒/公里（33.3 m/s）到 55:33/公里（0.3 m/s），与速度持久化下限对齐。
        let clamped = min(max(secondsPerKm, 30), 3333)
        customPaceSecondsPerKm = Double(clamped)
        let speedMps = 1000.0 / Double(clamped)
        let vm = RelocViewModel.shared
        vm.routeSpeedMps = speedMps
        vm.joystickSpeedMps = speedMps
        virtual.customSpeedMps = speedMps
        objectWillChange.send()
    }

    /// 回到当前速度档的预设配速。
    func usePresetPace() {
        setSpeedPreset(speedPreset)
    }

    /// 解析「分:秒」（兼容全角冒号与 11'54" 写法），非法返回 nil。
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

    /// 三引擎事件合并，最新在前。只展示 8 条且各列表按时间追加，
    /// 取每份末尾 8 条再合并排序，避免每次渲染全量排序 300+ 条。
    var mergedEvents: [ProtocolEvent] {
        (Array(RelocViewModel.shared.events.suffix(8))
            + Array(mitm.events.suffix(8))
            + Array(virtual.events.suffix(8)))
            .sorted { $0.timestamp > $1.timestamp }
    }
}

struct EngineStatusBadges: View {
    @ObservedObject var coordinator: EngineModeCoordinator
    // Observe telemetry here only: the accessory badge reads
    // coreLocation.latest, which the coordinator does not forward, so it
    // went stale; forwarding it there would re-render the whole page at
    // 1 Hz instead of just these four capsules.
    @ObservedObject private var coreLocation = RelocViewModel.shared.coreLocation

    var body: some View {
        HStack(spacing: 6) {
            badge("外设", coreLocation.latest?.isProducedByAccessory)
            badge("虚拟", coordinator.virtualBadge)
            badge("MITM", coordinator.mitmBadge)
            badge("隧道", coordinator.tunnelBadge)
        }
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

            // 配速行：点开自定义配速弹窗（分:秒）。
            Button {
                RelocTheme.hapticLight()
                let total = coordinator.effectivePaceSecondsPerKm
                paceText = String(format: "%d:%02d", total / 60, total % 60)
                showPaceAlert = true
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "gauge.with.dots.needle.33percent")
                    Text(coordinator.paceLabel)
                        .monospacedDigit()
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(RelocTheme.accent)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("自定义配速，当前\(coordinator.paceLabel)")
        }
        .alert("自定义配速", isPresented: $showPaceAlert) {
            TextField("分:秒", text: $paceText)
                .keyboardType(.numbersAndPunctuation)
                .autocorrectionDisabled()
            Button("使用预设") {
                coordinator.usePresetPace()
            }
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
        // Collapsed (the common case): skip the merge entirely.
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
                                .font(.caption)
                                .foregroundStyle(event.isError ? RelocTheme.crimson : .primary)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            Text(event.timestamp, style: .time)
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }
}
