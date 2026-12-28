import Combine
import CoreLocation
import Foundation
import UIKit

enum MitmSessionPhase: Equatable {
    case idle
    case openingTunnel
    case active
    case stopping
    case failed(String)
}

@MainActor
final class MitmSessionCoordinator: ObservableObject {
    static let shared = MitmSessionCoordinator()

    @Published private(set) var phase: MitmSessionPhase = .idle {
        didSet {
            guard phase != oldValue else { return }
            DiagnosticLog.shared.log("MITM", "阶段 \(Self.phaseLabel(oldValue)) → \(Self.phaseLabel(phase))")
        }
    }
    @Published private(set) var isActive = false
    @Published private(set) var locationConfirmed = false {
        didSet {
            guard locationConfirmed != oldValue else { return }
            DiagnosticLog.shared.log("MITM", locationConfirmed ? "系统已采用模拟位置" : "模拟位置确认已清除")
        }
    }
    @Published private(set) var needsLocationRefresh = false
    @Published private(set) var restoringRealLocation = false
    @Published private(set) var needsRestoreRefresh = false
    @Published private(set) var lastTarget: MitmTarget?
    @Published private(set) var selectedName = "目标位置"
    @Published var message: String?
    @Published var successAlertTitle: String?
    @Published private(set) var events: [ProtocolEvent] = []

    let monitor = LiveCoreLocationMonitor()
    let tunnel = MitmTunnelController.shared

    private var currentTarget: MitmTarget?
    private var watchdogTask: Task<Void, Never>?
    private var restoreWatchdogTask: Task<Void, Never>?
    private var monitorPulseTask: Task<Void, Never>?
    private var restoreNoticeTask: Task<Void, Never>?
    private var refreshAuthObserver: AnyCancellable?
    private var refreshCountdownTask: Task<Void, Never>?
    private var tunnelStatusObserver: AnyCancellable?

    init() {
        // External VPN switch disconnects our tunnel: reset the session
        // instead of staying .active forever (start() would stay blocked
        // by hasActiveWork until app restart).
        tunnelStatusObserver = tunnel.$status
            .removeDuplicates()
            .sink { [weak self] status in
                Task { @MainActor in
                    guard let self, self.phase == .active else { return }
                    switch status {
                    case .disconnected, .notConfigured, .failed:
                        self.isActive = false
                        self.locationConfirmed = false
                        self.needsLocationRefresh = false
                        self.stopMonitoring()
                        self.refreshCountdownTask?.cancel()
                        self.refreshAuthObserver?.cancel()
                        self.refreshAuthObserver = nil
                        LocationRefreshPresenter.shared.teardown()
                        self.phase = .failed("隧道已断开（可能切换了其他 VPN），可直接重新开始。")
                        self.appendEvent("MITM 隧道已断开", detail: "状态已重置，可重新开始", isError: true)
                    default:
                        break
                    }
                }
            }
    }

    /// Blocking work only: tunnel opening/running/stopping.
    /// Restore confirmation after stop is passive background checking and
    /// must NOT block mode switching or starting again — it used to, and
    /// when the system fix never moved >500m from the target (or no fresh
    /// sample arrived) restoringRealLocation stayed true forever, locking
    /// the mode picker until the app was killed.
    var hasActiveWork: Bool {
        isActive || phase == .openingTunnel || phase == .stopping
    }

    var statusLabel: String {
        switch phase {
        case .idle:
            if restoringRealLocation { return "正在确认真实定位" }
            return needsRestoreRefresh ? "真实定位待确认，可点刷新定位" : "待开始"
        case .openingTunnel: return "正在启动 MITM 隧道"
        case .active:
            if locationConfirmed { return "系统已采用模拟位置" }
            return needsLocationRefresh ? "等待刷新系统定位" : "等待系统采用位置"
        case .stopping: return "正在停止"
        case .failed(let reason): return reason
        }
    }

    func start(target: TargetLocation, name: String = "目标位置") {
        guard !hasActiveWork else { return }
        #if targetEnvironment(simulator)
        phase = .failed("启动 MITM 模拟需要真机 iPhone。")
        #else
        guard MitmCompatibility.isVulnerable else {
            phase = .failed(MitmCompatibility.unsupportedMessage)
            return
        }
        guard MitmTunnelController.isBundled else {
            phase = .failed("当前安装包不包含隧道扩展，无法启动 MITM 代理。")
            return
        }
        cancelRestoreMonitoring()
        // Kill any PiP guide left over from a previous restore/lock cycle.
        LocationRefreshPresenter.shared.teardown()
        let proxyTarget = makeTarget(for: target)
        currentTarget = proxyTarget
        lastTarget = proxyTarget
        selectedName = name
        locationConfirmed = false
        needsLocationRefresh = false
        phase = .openingTunnel
        appendEvent("启动 MITM 隧道", detail: "\(proxyTarget.latitude), \(proxyTarget.longitude)", isError: false)

        Task { @MainActor [weak self] in
            guard let self else { return }
            let ok = await self.tunnel.startMitm(target: proxyTarget)
            if ok {
                self.isActive = true
                self.phase = .active
                self.successAlertTitle = "尽量在室内操作。请前往「设置」→「隐私与安全性」→「定位服务」，关闭定位服务，等待 10 秒后重新开启。然后打开地图验证定位是否生效。如果没有效果，可以重启手机后再试。"
                self.beginMonitoring()
                self.appendEvent("MITM 已连接", detail: "目标坐标已下发", isError: false)
            } else {
                self.isActive = false
                self.phase = .failed(self.tunnel.message ?? "无法启动 MITM 本机隧道。")
                self.appendEvent("MITM 启动失败", detail: self.tunnel.message ?? "未知错误", isError: true)
            }
        }
        #endif
    }

    func update(target: TargetLocation, name: String = "目标位置") {
        guard isActive else { return }
        let proxyTarget = makeTarget(for: target)
        currentTarget = proxyTarget
        lastTarget = proxyTarget
        selectedName = name
        tunnel.updateTarget(proxyTarget) { [weak self] in
            guard let self, self.isActive, self.currentTarget == proxyTarget else { return }
            self.successAlertTitle = "尽量在室内操作。请前往「设置」→「隐私与安全性」→「定位服务」，关闭定位服务，等待 10 秒后重新开启。然后打开地图验证定位是否生效。如果没有效果，可以重启手机后再试。"
        }
        locationConfirmed = false
        needsLocationRefresh = false
        phase = .active
        appendEvent("更新目标坐标", detail: "\(proxyTarget.latitude), \(proxyTarget.longitude)", isError: false)
        scheduleWatchdog()
        monitor.pulseForAccessoryLock(requestSingleFix: true)
    }

    func stop() {
        refreshCountdownTask?.cancel()
        refreshCountdownTask = nil
        monitorPulseTask?.cancel()
        monitorPulseTask = nil
        refreshAuthObserver?.cancel()
        refreshAuthObserver = nil
        // Kill residual PiP guide (lock/restore) so it can't linger on
        // screen after stop; a restore guide is only started on demand.
        LocationRefreshPresenter.shared.teardown()
        if isActive || phase == .openingTunnel {
            phase = .stopping
            stopMonitoring()
            isActive = false
            locationConfirmed = false
            needsLocationRefresh = false
            tunnel.stopIfStartedForSession()
            phase = .idle
            appendEvent("停止 MITM 模拟", detail: "隧道已请求断开", isError: false)
            if let lastTarget {
                currentTarget = lastTarget
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                    guard let self, !self.isActive, self.phase == .idle, self.lastTarget != nil else { return }
                    self.beginRestoreMonitoring()
                }
            }
            return
        }
        // Already stopped / failed / stuck confirming real location:
        // force-reset everything instead of doing nothing (this was the
        // dead end that required killing the app).
        let wasRestoring = restoringRealLocation || needsRestoreRefresh
        cancelRestoreMonitoring()
        stopMonitoring()
        tunnel.stopIfStartedForSession()
        isActive = false
        locationConfirmed = false
        needsLocationRefresh = false
        phase = .idle
        if wasRestoring {
            appendEvent("已重置真实定位确认", detail: "可切换模式或重新开始", isError: false)
        }
    }

    func reset() {
        stop()
        cancelRestoreMonitoring()
    }

    func requestLocationRefresh() {
        if restoringRealLocation || needsRestoreRefresh {
            startAutoRefresh(mode: .restore)
        } else if isActive {
            startAutoRefresh(mode: .lock)
        }
    }

    private enum RefreshMode { case lock, restore }

    private func startAutoRefresh(mode: RefreshMode) {
        // MITM needs no pairing/Bonjour: reuse Reloc's own PiP refresh guide
        // (RelocNext branding, same 7s countdown as peripheral mode).
        refreshCountdownTask?.cancel()
        refreshAuthObserver?.cancel()
        LocationRefreshPresenter.shared.startLocationRefreshGuide(countdownSeconds: 7, isDistant: false)
        refreshAuthObserver = monitor.$authorizationStatus.removeDuplicates().dropFirst().sink { [weak self] status in
            Task { @MainActor in
                guard let self, self.refreshAuthObserver != nil else { return }
                switch status {
                case .denied, .restricted:
                    self.refreshCountdownTask?.cancel()
                    self.refreshCountdownTask = nil
                    // Presenter-owned deadline countdown (Task.sleep froze in Settings).
                    LocationRefreshPresenter.shared.beginCountdown(
                        seconds: 7,
                        headline: L10n.tr("pip.step2.headline"),
                        subtitle: L10n.tr("pip.step2.subtitle")
                    ) { [weak self] in
                        guard self != nil else { return }
                        LocationRefreshPresenter.shared.updateLocationRefresh(
                            step: 3,
                            headline: L10n.tr("pip.step3.enable.headline"),
                            subtitle: mode == .lock ? "打开后返回 RelocNext 查看 MITM 定位" : L10n.tr("pip.step3.restore.subtitle")
                        )
                    }
                case .authorizedAlways, .authorizedWhenInUse:
                    self.refreshCountdownTask?.cancel()
                    self.refreshAuthObserver?.cancel()
                    self.refreshAuthObserver = nil
                    LocationRefreshPresenter.shared.finishLocationRefresh(
                        succeeded: true,
                        message: mode == .lock ? "MITM 定位刷新完成，可返回地图验证" : L10n.tr("pip.finish.restored.message"),
                        headline: mode == .lock ? "定位服务已刷新" : L10n.tr("pip.finish.restored.headline")
                    )
                    if mode == .restore {
                        // Refresh cycle completed: clear restore state even
                        // if the watchdog already timed out, so the banner
                        // and flags don't stick around.
                        self.finishRestoreMonitoring()
                    }
                default:
                    break
                }
            }
        }
        monitorPulseTask?.cancel()
        monitorPulseTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let deadline = Date().addingTimeInterval(mode == .lock ? 25 : 15)
            while Date() < deadline && !Task.isCancelled {
                self.monitor.pulseForAccessoryLock(requestSingleFix: true)
                try? await Task.sleep(for: .seconds(3))
                if mode == .lock, self.locationConfirmed { break }
                if mode == .restore, self.realLocationRestored { break }
            }
        }
    }

    private func beginMonitoring() {
        monitor.setBackgroundUpdates(true)
        monitor.requestAndStart()
        scheduleWatchdog()
    }

    private func stopMonitoring() {
        watchdogTask?.cancel()
        watchdogTask = nil
        monitor.stop()
    }

    private func scheduleWatchdog() {
        watchdogTask?.cancel()
        watchdogTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(6))
            guard let self, self.isActive, let target = self.currentTarget else { return }
            self.evaluateConfirmation(target)
            if !self.locationConfirmed {
                self.needsLocationRefresh = true
                self.appendEvent("等待系统采用位置", detail: "未在预期范围内确认目标坐标", isError: true)
            }
        }
    }

    private func evaluateConfirmation(_ target: MitmTarget) {
        guard let sample = monitor.freshSample() else { return }
        let expected = CLLocation(latitude: target.latitude, longitude: target.longitude)
        let actual = CLLocation(latitude: sample.latitude, longitude: sample.longitude)
        locationConfirmed = expected.distance(from: actual) <= 500
        if locationConfirmed {
            needsLocationRefresh = false
        }
    }

    private var realLocationRestored: Bool {
        guard let last = lastTarget, let sample = monitor.freshSample() else { return false }
        let expected = CLLocation(latitude: last.latitude, longitude: last.longitude)
        let actual = CLLocation(latitude: sample.latitude, longitude: sample.longitude)
        return expected.distance(from: actual) > 500
    }

    /// Passive post-stop check with a hard timeout. Polls once a second
    /// (the old single check at 5s missed late fixes and then never
    /// cleared), surfaces the refresh button at 5s, and always resets
    /// phase/flags by 20s so nothing stays stuck confirming.
    private func beginRestoreMonitoring() {
        restoringRealLocation = true
        needsRestoreRefresh = false
        monitor.setBackgroundUpdates(true)
        monitor.requestAndStart()
        restoreWatchdogTask?.cancel()
        restoreWatchdogTask = Task { @MainActor [weak self] in
            let deadline = Date().addingTimeInterval(20)
            let refreshHintAt = Date().addingTimeInterval(5)
            var hintShown = false
            while Date() < deadline && !Task.isCancelled {
                guard let self, self.restoringRealLocation, !self.isActive else { return }
                if self.realLocationRestored {
                    self.finishRestoreMonitoring()
                    self.appendEvent("真实定位已恢复", detail: "系统定位已离开模拟位置", isError: false)
                    return
                }
                if !hintShown && Date() >= refreshHintAt {
                    hintShown = true
                    self.needsRestoreRefresh = true
                    self.appendEvent("真实定位尚未恢复", detail: "可点击刷新定位", isError: true)
                }
                try? await Task.sleep(for: .seconds(1))
            }
            guard let self, self.restoringRealLocation, !Task.isCancelled else { return }
            // Timeout: reset to a clean idle state. Keep the refresh
            // affordance (needsRestoreRefresh) but unblock everything
            // and kill any residual PiP guide.
            self.restoringRealLocation = false
            self.needsRestoreRefresh = true
            if self.phase == .stopping { self.phase = .idle }
            self.restoreWatchdogTask = nil
            self.monitor.stop()
            LocationRefreshPresenter.shared.teardown()
            self.appendEvent("真实定位确认超时", detail: "状态已重置，可切换模式或点刷新定位", isError: true)
        }
    }

    private func finishRestoreMonitoring() {
        restoringRealLocation = false
        needsRestoreRefresh = false
        restoreWatchdogTask?.cancel()
        restoreWatchdogTask = nil
        restoreNoticeTask?.cancel()
        restoreNoticeTask = nil
        if phase == .stopping { phase = .idle }
        monitor.stop()
    }

    private func cancelRestoreMonitoring() {
        restoreWatchdogTask?.cancel()
        restoreWatchdogTask = nil
        restoreNoticeTask?.cancel()
        restoreNoticeTask = nil
        restoringRealLocation = false
        needsRestoreRefresh = false
        if phase == .stopping { phase = .idle }
    }

    private func makeTarget(for target: TargetLocation) -> MitmTarget {
        return MitmTarget(
            latitude: target.latitude,
            longitude: target.longitude,
            horizontalAccuracy: 5,
            verticalAccuracy: 5,
            altitude: target.altitude
        )
    }

    private func appendEvent(_ name: String, detail: String, isError: Bool) {
        events.append(ProtocolEvent(name: name, detail: detail, isError: isError))
        if events.count > 200 { events.removeFirst(events.count - 200) }
        // 诊断日志只记事件名：detail 里含目标坐标，不进诊断日志。
        DiagnosticLog.shared.log("MITM", isError ? "⚠️ \(name)" : name)
    }

    private static func phaseLabel(_ phase: MitmSessionPhase) -> String {
        switch phase {
        case .idle: return "待开始"
        case .openingTunnel: return "启动隧道中"
        case .active: return "运行中"
        case .stopping: return "停止中"
        case .failed(let reason): return "失败（\(reason)）"
        }
    }
}
