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

    /// 近距离确认半径；远距离模拟用更大阈值，只要落在目标附近即视为成功。
    private static let nearConfirmMeters: CLLocationDistance = 1500
    private static let farConfirmMeters: CLLocationDistance = 80_000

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
    private var baselineDistanceToTarget: CLLocationDistance?
    private var watchdogTask: Task<Void, Never>?
    private var restoreWatchdogTask: Task<Void, Never>?
    private var monitorPulseTask: Task<Void, Never>?
    private var autoNudgeTask: Task<Void, Never>?
    private var restoreNoticeTask: Task<Void, Never>?
    private var monitorStartTask: Task<Void, Never>?
    private var refreshAuthObserver: AnyCancellable?
    private var refreshCountdownTask: Task<Void, Never>?
    private var tunnelStatusObserver: AnyCancellable?
    private var foregroundObserver: NSObjectProtocol?

    init() {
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
                        self.autoNudgeTask?.cancel()
                        self.autoNudgeTask = nil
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

        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.reconfirmIfActive(reason: "回到前台")
            }
        }
    }

    deinit {
        if let foregroundObserver {
            NotificationCenter.default.removeObserver(foregroundObserver)
        }
    }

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
            return needsLocationRefresh ? "等待刷新系统定位" : "正在自动刷新定位"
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
        LocationRefreshPresenter.shared.teardown()
        let proxyTarget = makeTarget(for: target)
        currentTarget = proxyTarget
        lastTarget = proxyTarget
        selectedName = name
        locationConfirmed = false
        needsLocationRefresh = false
        baselineDistanceToTarget = nil
        phase = .openingTunnel
        appendEvent("启动 MITM 隧道", detail: "\(proxyTarget.latitude), \(proxyTarget.longitude)", isError: false)

        Task { @MainActor [weak self] in
            guard let self else { return }
            let ok = await self.tunnel.startMitm(target: proxyTarget)
            if ok {
                self.isActive = true
                self.phase = .active
                LiveActivityManager.shared.start(placeName: self.selectedName)
                // 不再一上来就弹「去设置关开定位」；先自动连打系统定位。
                self.successAlertTitle = nil
                self.beginMonitoringDelayed()
                self.beginAutoLocationNudge()
                self.appendEvent("MITM 已连接", detail: "目标坐标已下发，正在自动刷新定位", isError: false)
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
        tunnel.updateTarget(proxyTarget) { _ in }
        locationConfirmed = false
        needsLocationRefresh = false
        baselineDistanceToTarget = nil
        phase = .active
        successAlertTitle = nil
        appendEvent("更新目标坐标", detail: "\(proxyTarget.latitude), \(proxyTarget.longitude)", isError: false)
        scheduleWatchdog()
        beginAutoLocationNudge()
        reconfirmIfActive(reason: "更新目标")
    }

    func stop() {
        refreshCountdownTask?.cancel()
        refreshCountdownTask = nil
        monitorPulseTask?.cancel()
        monitorPulseTask = nil
        autoNudgeTask?.cancel()
        autoNudgeTask = nil
        monitorStartTask?.cancel()
        monitorStartTask = nil
        refreshAuthObserver?.cancel()
        refreshAuthObserver = nil
        LocationRefreshPresenter.shared.teardown()
        if isActive || phase == .openingTunnel {
            phase = .stopping
            stopMonitoring()
            isActive = false
            locationConfirmed = false
            needsLocationRefresh = false
            baselineDistanceToTarget = nil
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
        let wasRestoring = restoringRealLocation || needsRestoreRefresh
        cancelRestoreMonitoring()
        stopMonitoring()
        tunnel.stopIfStartedForSession()
        isActive = false
        locationConfirmed = false
        needsLocationRefresh = false
        baselineDistanceToTarget = nil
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
            // 点刷新：先自动连打一轮，仍失败再引导手动关开。
            beginAutoLocationNudge(forceManualGuideAfter: 12)
            reconfirmIfActive(reason: "刷新定位")
        }
    }

    /// 回前台 / 刷新 / 更新目标后强制再算一次是否已采用。
    func reconfirmIfActive(reason: String) {
        guard isActive, let target = currentTarget else { return }
        monitor.pulseForAccessoryLock(requestSingleFix: true)
        monitor.requestOneShot()
        evaluateConfirmation(target)
        if locationConfirmed {
            DiagnosticLog.shared.log("MITM", "再确认成功（\(reason)）")
        }
    }

    private enum RefreshMode { case lock, restore }

    /// 连上后自动反复触发系统定位拉取，尽量不用用户去关开「定位服务」。
    /// iOS 不允许 App 代关总开关；这里用 stop/start + requestLocation + 精度切换尽量冲刷缓存。
    private func beginAutoLocationNudge(forceManualGuideAfter seconds: TimeInterval = 28) {
        autoNudgeTask?.cancel()
        autoNudgeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            self.appendEvent("自动刷新定位", detail: "无需先关开定位服务", isError: false)
            let deadline = Date().addingTimeInterval(seconds)
            var tick = 0
            while Date() < deadline && !Task.isCancelled {
                guard self.isActive, !self.locationConfirmed else { break }
                tick += 1
                self.monitor.setBackgroundUpdates(true)
                if tick == 1 {
                    self.monitor.requestAndStart()
                }
                self.monitor.pulseForAccessoryLock(requestSingleFix: true)
                self.monitor.requestOneShot()
                self.monitor.nudgeForAccessoryLock()
                if let target = self.currentTarget {
                    self.evaluateConfirmation(target)
                }
                if self.locationConfirmed {
                    self.appendEvent("自动刷新成功", detail: "系统已采用模拟位置", isError: false)
                    return
                }
                try? await Task.sleep(for: .seconds(2.2))
            }
            guard self.isActive, !self.locationConfirmed, !Task.isCancelled else { return }
            self.needsLocationRefresh = true
            self.appendEvent("自动刷新未完成", detail: "可点刷新定位，或关开一次定位服务", isError: true)
            // 仍失败时才给出手动引导（文案更短）
            self.successAlertTitle = "自动刷新未完成。可点「刷新定位」，或到「设置 → 隐私与安全性 → 定位服务」关开一次后再试。"
        }
    }

    private func startAutoRefresh(mode: RefreshMode) {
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
                    if mode == .lock {
                        self.reconfirmIfActive(reason: "定位服务已开")
                    }
                    if mode == .restore {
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
                self.monitor.requestOneShot()
                if mode == .lock, let target = self.currentTarget {
                    self.evaluateConfirmation(target)
                }
                try? await Task.sleep(for: .seconds(2))
                if mode == .lock, self.locationConfirmed { break }
                if mode == .restore, self.realLocationRestored { break }
            }
        }
    }

    /// 隧道起来后再延迟开 CL，避免启动瞬间和地图抢主线程。
    private func beginMonitoringDelayed() {
        monitorStartTask?.cancel()
        monitorStartTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(800))
            guard let self, self.isActive, !Task.isCancelled else { return }
            self.beginMonitoring()
        }
    }

    private func beginMonitoring() {
        monitor.setBackgroundUpdates(true)
        monitor.requestAndStart()
        scheduleWatchdog()
    }

    private func stopMonitoring() {
        monitorStartTask?.cancel()
        monitorStartTask = nil
        watchdogTask?.cancel()
        watchdogTask = nil
        autoNudgeTask?.cancel()
        autoNudgeTask = nil
        monitor.stop()
    }

    private func scheduleWatchdog() {
        watchdogTask?.cancel()
        watchdogTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard let self, self.isActive, let target = self.currentTarget else { return }
            self.evaluateConfirmation(target)
            // 不在这里立刻要求手动关开；交给 autoNudge 超时后再提示
            if !self.locationConfirmed {
                self.appendEvent("等待系统采用位置", detail: "自动刷新仍在进行", isError: false)
            }
        }
    }

    private func evaluateConfirmation(_ target: MitmTarget) {
        guard let sample = monitor.freshSample() else { return }
        let expected = CLLocation(latitude: target.latitude, longitude: target.longitude)
        let actual = CLLocation(latitude: sample.latitude, longitude: sample.longitude)
        let distance = expected.distance(from: actual)

        if baselineDistanceToTarget == nil {
            baselineDistanceToTarget = distance
        }

        var matched = distance <= Self.nearConfirmMeters || distance <= Self.farConfirmMeters
        if let baseline = baselineDistanceToTarget, baseline > Self.nearConfirmMeters {
            if distance < baseline * 0.5 && distance <= Self.farConfirmMeters {
                matched = true
            }
        }

        locationConfirmed = matched
        if locationConfirmed {
            needsLocationRefresh = false
            autoNudgeTask?.cancel()
            autoNudgeTask = nil
        }
    }

    private var realLocationRestored: Bool {
        guard let last = lastTarget, let sample = monitor.freshSample() else { return false }
        let expected = CLLocation(latitude: last.latitude, longitude: last.longitude)
        let actual = CLLocation(latitude: sample.latitude, longitude: sample.longitude)
        return expected.distance(from: actual) > Self.nearConfirmMeters
    }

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
        MitmTarget(
            latitude: target.latitude,
            longitude: target.longitude,
            horizontalAccuracy: 5,
            verticalAccuracy: 5,
            altitude: target.altitude
        )
    }

    private func appendEvent(_ name: String, detail: String, isError: Bool) {
        events.append(ProtocolEvent(name: name, detail: detail, isError: isError))
        if events.count > 80 { events.removeFirst(events.count - 80) }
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
