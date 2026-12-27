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
    let mitm = MitmSessionCoordinator.shared
    let virtual = SpoofSession.shared
    let pairing = PairingStore()
    let tunnel = TunnelController()
    private var cancellables: Set<AnyCancellable> = []

    private init() {
        for publisher in [mitm.objectWillChange, mitm.tunnel.objectWillChange, virtual.objectWillChange, pairing.objectWillChange, tunnel.objectWillChange] {
            publisher.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        }
    }

    var isAnyRunning: Bool {
        RelocViewModel.shared.snapshot.isRunning || mitm.hasActiveWork || virtual.hasActiveWork
    }

    func requestMode(_ target: LocationEngineMode) {
        guard target != mode, !isAnyRunning else { return }
        mode = target
    }

    func startSelected() {
        let vm = RelocViewModel.shared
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
        if mode == .mitm {
            mitm.update(target: vm.inspectedLocation, name: vm.selectedPlaceName)
        } else if mode == .virtual {
            virtual.teleport(to: CLLocationCoordinate2D(latitude: vm.inspectedLocation.latitude, longitude: vm.inspectedLocation.longitude), pairing: pairing, tunnel: tunnel)
        }
    }

    func stopCurrent() {
        switch mode {
        case .accessory:
            RelocViewModel.shared.stopAndRestore()
        case .mitm:
            mitm.stop()
        case .virtual:
            virtual.stop()
        }
        LiveActivityManager.shared.end()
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
    func setSpeedPreset(_ preset: RouteTransportPreset) {
        let vm = RelocViewModel.shared
        vm.routePreset = preset
        vm.joystickSpeedMps = preset.defaultSpeedMps
        switch preset {
        case .walking: virtual.travelMode = .walk
        case .running: virtual.travelMode = .run
        case .cycling: virtual.travelMode = .cycle
        case .driving: virtual.travelMode = .drive
        }
    }

    /// 三引擎事件合并，最新在前。
    var mergedEvents: [ProtocolEvent] {
        (RelocViewModel.shared.events + mitm.events + virtual.events)
            .sorted { $0.timestamp > $1.timestamp }
    }
}

struct EngineStatusBadges: View {
    @ObservedObject var coordinator: EngineModeCoordinator

    var body: some View {
        HStack(spacing: 6) {
            badge("外设", coordinator.accessoryBadge)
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

    var body: some View {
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
    }
}

struct EngineEventList: View {
    @ObservedObject var coordinator: EngineModeCoordinator
    @State private var expanded = false

    var body: some View {
        let events = coordinator.mergedEvents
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
