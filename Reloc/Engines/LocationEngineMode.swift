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
        for publisher in [mitm.objectWillChange, virtual.objectWillChange, pairing.objectWillChange, tunnel.objectWillChange] {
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
