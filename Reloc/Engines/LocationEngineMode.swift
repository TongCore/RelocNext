import Combine
import Foundation
import SwiftUI

/// 三合一模式（step2 先接外设 / MITM，虚拟模式 step3 再加）。
/// 页面仍是 Reloc 的 MapPickerView，选点共用 RelocViewModel。
enum LocationEngineMode: String, CaseIterable, Identifiable {
    case accessory
    case mitm

    static let storageKey = "relocnext.engineMode"
    var id: Self { self }

    var title: String {
        switch self {
        case .accessory: return "外设"
        case .mitm: return "MITM"
        }
    }

    var icon: String {
        switch self {
        case .accessory: return "antenna.radiowaves.left.and.right"
        case .mitm: return "shield.lefthalf.filled"
        }
    }
}

@MainActor
final class EngineModeCoordinator: ObservableObject {
    static let shared = EngineModeCoordinator()

    @AppStorage(LocationEngineMode.storageKey) var mode: LocationEngineMode = .accessory
    let mitm = MitmSessionCoordinator.shared
    private var cancellables: Set<AnyCancellable> = []

    private init() {
        mitm.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
    }

    var isAnyRunning: Bool {
        RelocViewModel.shared.snapshot.isRunning || mitm.hasActiveWork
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
        }
    }

    func updateSelected() {
        let vm = RelocViewModel.shared
        if mode == .mitm {
            mitm.update(target: vm.inspectedLocation, name: vm.selectedPlaceName)
        }
    }

    func stopCurrent() {
        switch mode {
        case .accessory:
            RelocViewModel.shared.stopAndRestore()
        case .mitm:
            mitm.stop()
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
