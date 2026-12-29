import CoreLocation
import Foundation
import MapKit
import NetworkExtension
import UIKit
import UserNotifications

/// 虚拟模式（step3）：CatLoc SpoofSession 核心，收藏/路线/备份用 Reloc 自有实现，不重复搬。
enum TravelMode: String, CaseIterable, Codable, Identifiable {
    case walk, run, cycle, drive
    var id: String { rawValue }
    var title: String {
        switch self {
        case .walk: return "步行"
        case .run: return "跑步"
        case .cycle: return "骑行"
        case .drive: return "驾车"
        }
    }
    var icon: String {
        switch self {
        case .walk: return "figure.walk"
        case .run: return "figure.run"
        case .cycle: return "bicycle"
        case .drive: return "car.fill"
        }
    }
    var baseSpeed: CLLocationSpeed {
        switch self {
        case .walk: return 1.4
        case .run: return 3.3
        case .cycle: return 6.5
        case .drive: return 13.4
        }
    }
}

enum SpoofStatus: Equatable {
    case idle, connecting, active, reconnecting, dropped(String)
    var label: String {
        switch self {
        case .idle: return "待开始"
        case .connecting: return "正在连接"
        case .active: return "虚拟定位运行中"
        case .reconnecting: return "正在重连"
        case .dropped: return "连接中断"
        }
    }
    var isDropped: Bool { if case .dropped = self { return true }; return false }
}

@MainActor
final class SpoofSession: ObservableObject {
    static let shared = SpoofSession()
    @Published var status: SpoofStatus = .idle
    @Published var pin: CLLocationCoordinate2D?
    @Published var simulated: CLLocationCoordinate2D?
    @Published var travelMode: TravelMode = .walk
    /// 自定义配速换算的速度（m/s），nil = 用 travelMode 预设速度。
    @Published var customSpeedMps: Double?
    @Published var lastError: String?
    @Published var isBusy = false
    @Published var joystickActive = false
    @Published private(set) var events: [ProtocolEvent] = []

    private var resendTimer: DispatchSourceTimer?
    private var healthTimer: DispatchSourceTimer?
    private var joystickTimer: DispatchSourceTimer?
    private var routeTask: Task<Void, Never>?
    private var backgroundTask = UIBackgroundTaskIdentifier.invalid
    private var joystickVector: CGVector = .zero
    private var applyInFlight = false
    private var pendingApply: (CLLocationCoordinate2D, PairingStore)?

    /// 当前生效速度：自定义配速优先，摇杆/路线每步实时读，改配速立即变速。
    var currentSpeedMps: Double { customSpeedMps ?? travelMode.baseSpeed }
    var isSpoofing: Bool { status == .active || status == .reconnecting }
    var hasActiveWork: Bool { isBusy || isSpoofing || simulated != nil || joystickActive || routeTask != nil }
    var statusLabel: String { lastError ?? status.label }

    func teleport(to coordinate: CLLocationCoordinate2D?, pairing: PairingStore, tunnel: TunnelController) {
        guard requireSetup(pairing: pairing, tunnel: tunnel) else { appendEvent("虚拟定位启动失败", detail: lastError ?? "", isError: true); return }
        guard let coordinate else { lastError = "请先在地图选点或输入坐标。"; return }
        pin = coordinate
        apply(coordinate, pairing: pairing)
    }

    @discardableResult
    func stop() -> Bool {
        routeTask?.cancel(); routeTask = nil
        stopJoystick(); stopResend(); stopHealth()
        pendingApply = nil
        simulated = nil
        endBackground()
        status = .idle
        appendEvent("停止虚拟定位", detail: "")
        // Clear on the engine queue; a hung handshake must not freeze UI.
        Task {
            if await LocationEngine.isSessionActiveAsync() {
                if case .failure(let error) = await LocationEngine.clearAsync() {
                    self.lastError = error.localizedDescription
                    self.appendEvent("恢复系统定位失败", detail: error.localizedDescription, isError: true)
                }
            }
        }
        return true
    }

    func startJoystick(pairing: PairingStore, tunnel: TunnelController) {
        guard requireSetup(pairing: pairing, tunnel: tunnel) else { return }
        guard let start = simulated ?? pin else {
            lastError = "请先在地图选点或开始定位，再启用摇杆。"
            return
        }
        if simulated == nil {
            Task {
                await self.applyAsync(start, pairing: pairing)
                guard self.simulated != nil else { return }
                self.beginJoystick(pairing: pairing)
            }
            return
        }
        beginJoystick(pairing: pairing)
    }

    private func beginJoystick(pairing: PairingStore) {
        joystickActive = true
        appendEvent("虚拟摇杆启动", detail: travelMode.title)
        joystickTimer?.cancel()
        joystickTimer = Self.makeTimer(interval: 0.25) { [weak self] in
            self?.tickJoystick(pairing: pairing)
        }
    }

    func updateJoystick(vector: CGVector) { joystickVector = vector }

    func stopJoystick() {
        joystickActive = false
        joystickVector = .zero
        joystickTimer?.cancel(); joystickTimer = nil
    }

    func followRoute(_ coordinates: [CLLocationCoordinate2D], pairing: PairingStore, tunnel: TunnelController) {
        guard requireSetup(pairing: pairing, tunnel: tunnel), coordinates.count >= 2 else { return }
        appendEvent("虚拟路线启动", detail: travelMode.title)
        routeTask?.cancel()
        stopJoystick()
        routeTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            defer { if !Task.isCancelled { self.routeTask = nil } }
            var previous = coordinates[0]
            await self.applyAsync(previous, pairing: pairing)
            guard self.simulated != nil else { return }
            for next in coordinates.dropFirst() {
                if Task.isCancelled { break }
                let distance = CLLocation(latitude: previous.latitude, longitude: previous.longitude)
                    .distance(from: CLLocation(latitude: next.latitude, longitude: next.longitude))
                let speed = max(0.3, self.currentSpeedMps * Double.random(in: 0.88...1.12))
                let stepMeters: CLLocationDistance = min(12, max(4, speed * 0.5))
                let steps = max(1, Int(ceil(distance / stepMeters)))
                for i in 1...steps {
                    if Task.isCancelled { break }
                    let t = Double(i) / Double(steps)
                    let coord = CLLocationCoordinate2D(
                        latitude: previous.latitude + (next.latitude - previous.latitude) * t,
                        longitude: previous.longitude + (next.longitude - previous.longitude) * t)
                    try? await Task.sleep(nanoseconds: UInt64(stepMeters / speed * 1_000_000_000))
                    guard !Task.isCancelled else { return }
                    await self.applyAsync(coord, pairing: pairing)
                }
                previous = next
            }
        }
    }

    private func appendEvent(_ name: String, detail: String, isError: Bool = false) {
        events.append(ProtocolEvent(name: name, detail: detail, isError: isError))
        if events.count > 100 { events.removeFirst(events.count - 100) }
        let suffix = detail.isEmpty ? "" : "（\(detail)）"
        DiagnosticLog.shared.log("虚拟", (isError ? "⚠️ " : "") + name + suffix)
    }

    private func requireSetup(pairing: PairingStore, tunnel: TunnelController) -> Bool {
        tunnel.refreshStatus()
        guard tunnel.isConnected else {
            if tunnel.kind == .external {
                lastError = "请在外置隧道工具中连接本机回环，并确认设置中的回环地址与外置隧道一致。"
            } else if tunnel.isBusy || ![NEVPNStatus.invalid, .disconnected].contains(tunnel.internalStatus) {
                lastError = "内置隧道正在切换连接状态，请稍后再试。"
            } else {
                lastError = "请在设置中点击「连接内置隧道」。"
            }
            return false
        }
        guard pairing.hasPairingFile else {
            lastError = "请在设置中导入配对文件。iOS 18–26 的配对文件需通过电脑端获取。"
            return false
        }
        return true
    }

    private func apply(_ coordinate: CLLocationCoordinate2D, pairing: PairingStore) {
        if applyInFlight {
            // Coalesce joystick/route steps while a handshake is running;
            // only the latest coordinate matters.
            pendingApply = (coordinate, pairing)
            return
        }
        Task { await self.applyAsync(coordinate, pairing: pairing) }
    }

    @discardableResult
    private func applyAsync(_ coordinate: CLLocationCoordinate2D, pairing: PairingStore) async -> Bool {
        if applyInFlight {
            pendingApply = (coordinate, pairing)
            return simulated != nil
        }
        applyInFlight = true
        defer {
            applyInFlight = false
            if let pending = pendingApply {
                pendingApply = nil
                Task { await self.applyAsync(pending.0, pairing: pending.1) }
            }
        }
        if status == .idle || status.isDropped { status = .connecting }
        isBusy = true
        let result = await LocationEngine.setAsync(
            latitude: coordinate.latitude, longitude: coordinate.longitude,
            pairingPath: pairing.pairingPath, deviceIP: TunnelConfig.targetIP)
        isBusy = false
        switch result {
        case .success:
            let wasActive = status == .active
            simulated = coordinate
            pin = coordinate
            status = .active
            if !wasActive { appendEvent("虚拟定位已生效", detail: "") }
            lastError = nil
            beginBackground()
            startResend(pairing: pairing)
            startHealth(pairing: pairing)
            return true
        case .failure(let error):
            lastError = error.localizedDescription
            if simulated != nil {
                status = .dropped(error.localizedDescription)
                postDropNotification(error.localizedDescription)
            } else {
                status = .idle
            }
            return false
        }
    }

    private func tickJoystick(pairing: PairingStore) {
        guard joystickActive, let current = simulated else { return }
        let magnitude = hypot(joystickVector.dx, joystickVector.dy)
        guard magnitude > 0.08 else { return }
        let speed = currentSpeedMps * min(1.0, magnitude) * Double.random(in: 0.9...1.1)
        let meters = speed * 0.25
        let next = offset(coordinate: current,
                          eastMeters: joystickVector.dx / magnitude * meters,
                          northMeters: -joystickVector.dy / magnitude * meters)
        apply(next, pairing: pairing)
    }

    private func startResend(pairing: PairingStore) {
        resendTimer?.cancel()
        resendTimer = Self.makeTimer(interval: 8) { [weak self] in
            guard let self, let sim = self.simulated, !self.applyInFlight else { return }
            Task {
                _ = await LocationEngine.setAsync(latitude: sim.latitude, longitude: sim.longitude,
                                                  pairingPath: pairing.pairingPath, deviceIP: TunnelConfig.targetIP)
            }
        }
    }
    private func stopResend() { resendTimer?.cancel(); resendTimer = nil }

    private func startHealth(pairing: PairingStore) {
        healthTimer?.cancel()
        healthTimer = Self.makeTimer(interval: 12) { [weak self] in
            guard let self, let sim = self.simulated else { return }
            if self.status.isDropped {
                self.status = .reconnecting
                self.apply(sim, pairing: pairing)
            } else if self.isSpoofing {
                Task {
                    if await !LocationEngine.isSessionActiveAsync(), self.isSpoofing, !self.applyInFlight {
                        self.status = .reconnecting
                        self.apply(sim, pairing: pairing)
                    }
                }
            }
        }
    }
    private func stopHealth() { healthTimer?.cancel(); healthTimer = nil }

    /// DispatchSourceTimer on main queue: RunLoop-default Timers stall in
    /// tracking/background modes; dispatch timers keep firing while alive.
    private static func makeTimer(interval: TimeInterval,
                                  handler: @escaping @MainActor () -> Void) -> DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + interval, repeating: interval,
                       leeway: .milliseconds(Int(interval * 100)))
        timer.setEventHandler { MainActor.assumeIsolated { handler() } }
        timer.resume()
        return timer
    }

    /// Tunnel dropped externally (other VPN / Settings): reset to a clean
    /// dropped state so reconnect works without killing the app.
    func handleTunnelDisconnected() {
        guard isSpoofing || joystickActive || routeTask != nil else { return }
        routeTask?.cancel(); routeTask = nil
        stopJoystick(); stopResend(); stopHealth()
        isBusy = false
        simulated = nil
        endBackground()
        lastError = "隧道已断开（可能切换了其他 VPN），重新连接隧道后可直接开始。"
        status = .dropped(lastError ?? "隧道已断开")
        appendEvent("虚拟隧道已断开", detail: "状态已重置，可重新开始", isError: true)
    }

    private func beginBackground() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask { [weak self] in self?.endBackground() }
    }
    private func endBackground() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    private func postDropNotification(_ message: String) {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        let content = UNMutableNotificationContent()
        content.title = "RelocNext 虚拟定位中断"
        content.body = message
        content.sound = .default
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    private func offset(coordinate: CLLocationCoordinate2D, eastMeters: Double, northMeters: Double) -> CLLocationCoordinate2D {
        let earth = 6378137.0
        return CLLocationCoordinate2D(
            latitude: coordinate.latitude + northMeters / earth * (180 / .pi),
            longitude: coordinate.longitude + eastMeters / (earth * cos(coordinate.latitude * .pi / 180)) * (180 / .pi))
    }
}
