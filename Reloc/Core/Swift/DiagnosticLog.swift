import Foundation
import UIKit

/// App 内诊断日志：专门用来定位「开某个模式就卡 / 停止不返回」这类问题。
///
/// 记录范围（刻意不记精确坐标、不记任何凭证）：
/// - App 启动 / 前后台切换、版本与系统信息
/// - 模式切换、开始 / 更新 / 停止（外设 / MITM / 虚拟）
/// - MITM 阶段与隧道状态、虚拟引擎事件
/// - 外设会话快照状态变化与 ACK 里程碑
/// - 主线程卡顿检测：0.25 秒定时器测主 RunLoop 迟滞，卡顿超过约
///   250ms 记一条（5 秒内合并，避免日志本身刷屏加重卡顿）
///
/// 日志环形保留最近 600 条并持久化到 UserDefaults，杀进程重开后
/// 上一轮的记录还在，方便复现后回来复制。发布做了 1 秒批处理，
/// 且只有日志页观察它，不会拖慢地图页。
@MainActor
public final class DiagnosticLog: ObservableObject {
    public static let shared = DiagnosticLog()

    public struct Entry: Identifiable, Codable, Sendable {
        public let id: UUID
        public let timestamp: Date
        public let category: String
        public let message: String

        public init(id: UUID = UUID(), timestamp: Date = Date(), category: String, message: String) {
            self.id = id
            self.timestamp = timestamp
            self.category = category
            self.message = message
        }
    }

    @Published public private(set) var entries: [Entry] = []
    @Published public private(set) var hangCount: Int = 0
    @Published public private(set) var maxHangMilliseconds: Int = 0

    private var pendingEntries: [Entry] = []
    private var flushTask: Task<Void, Never>?
    private var hangTimer: Timer?
    private var lastTickUptime: TimeInterval = 0
    private var lastHangLogUptime: TimeInterval = 0
    private var suppressedHangCount: Int = 0
    private var suppressedHangMaxMilliseconds: Int = 0
    /// 卡顿计数先攒着、随日志批处理一起发布，避免卡顿时还频繁触发界面刷新。
    private var unreportedHangCount: Int = 0
    private var unreportedHangMaxMilliseconds: Int = 0
    private var observers: [NSObjectProtocol] = []

    private static let storageKey = "relocnext.diagnosticLog.v1"
    private static let maxEntries = 600
    private static let tickInterval: TimeInterval = 0.25
    /// 定时器迟到超过这个值才算一次可感知的卡顿。
    private static let hangThresholdMilliseconds = 250
    private static let hangLogCooldown: TimeInterval = 5

    private init() {
        entries = Self.loadPersisted()
        log("App", "启动 \(Self.versionSummary())")
        startHangWatchdog()
        observeAppLifecycle()
    }

    // MARK: - Recording

    public func log(_ category: String, _ message: String) {
        pendingEntries.append(Entry(category: category, message: message))
        scheduleFlush()
    }

    public func clear() {
        flushTask?.cancel()
        flushTask = nil
        pendingEntries.removeAll()
        entries.removeAll()
        hangCount = 0
        maxHangMilliseconds = 0
        suppressedHangCount = 0
        suppressedHangMaxMilliseconds = 0
        unreportedHangCount = 0
        unreportedHangMaxMilliseconds = 0
        UserDefaults.standard.removeObject(forKey: Self.storageKey)
        log("诊断", "日志已清空")
        flushPending()
    }

    private func scheduleFlush() {
        guard flushTask == nil else { return }
        flushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled, let self else { return }
            self.flushTask = nil
            self.flushPending()
        }
    }

    private func flushPending() {
        if unreportedHangCount > 0 {
            hangCount += unreportedHangCount
            maxHangMilliseconds = max(maxHangMilliseconds, unreportedHangMaxMilliseconds)
            unreportedHangCount = 0
            unreportedHangMaxMilliseconds = 0
        }
        guard !pendingEntries.isEmpty else { return }
        entries.append(contentsOf: pendingEntries)
        pendingEntries.removeAll(keepingCapacity: true)
        if entries.count > Self.maxEntries {
            entries.removeFirst(entries.count - Self.maxEntries)
        }
        persist()
    }

    /// 全部条目（含尚未批处理发布的），导出时用。
    public var allEntries: [Entry] {
        entries + pendingEntries
    }

    // MARK: - Export

    public func exportedText() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        var lines: [String] = [
            "RelocNext 诊断日志",
            Self.versionSummary(),
            "内存占用约 \(Self.memoryFootprintMB()) MB · 热状态 \(Self.thermalStateLabel())",
            "主线程卡顿 \(hangCount + unreportedHangCount) 次 · 最长 \(max(maxHangMilliseconds, unreportedHangMaxMilliseconds)) ms",
            "导出时间 \(formatter.string(from: Date()))",
            "----",
        ]
        lines += allEntries.map {
            "[\(formatter.string(from: $0.timestamp))] [\($0.category)] \($0.message)"
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Hang watchdog

    private func startHangWatchdog() {
        lastTickUptime = ProcessInfo.processInfo.systemUptime
        let timer = Timer(timeInterval: Self.tickInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.watchdogTick()
            }
        }
        // .common 模式：拖动地图（tracking）时也继续测，正是要测的场景。
        RunLoop.main.add(timer, forMode: .common)
        hangTimer = timer
    }

    private func watchdogTick() {
        let now = ProcessInfo.processInfo.systemUptime
        let gap = now - lastTickUptime
        lastTickUptime = now
        // 后台挂起后回前台的间隔不是卡顿。
        guard UIApplication.shared.applicationState == .active else { return }
        let stallMilliseconds = Int(((gap - Self.tickInterval) * 1000).rounded())
        guard stallMilliseconds >= Self.hangThresholdMilliseconds else { return }

        unreportedHangCount += 1
        unreportedHangMaxMilliseconds = max(unreportedHangMaxMilliseconds, stallMilliseconds)
        scheduleFlush()
        if now - lastHangLogUptime >= Self.hangLogCooldown {
            var message = "主线程卡顿约 \(stallMilliseconds) ms"
            if suppressedHangCount > 0 {
                message += "（此前 5 秒内另有 \(suppressedHangCount) 次，最长 \(suppressedHangMaxMilliseconds) ms）"
                suppressedHangCount = 0
                suppressedHangMaxMilliseconds = 0
            }
            message += " · 内存约 \(Self.memoryFootprintMB()) MB · 热状态 \(Self.thermalStateLabel())"
            lastHangLogUptime = now
            log("卡顿", message)
        } else {
            suppressedHangCount += 1
            suppressedHangMaxMilliseconds = max(suppressedHangMaxMilliseconds, stallMilliseconds)
        }
    }

    // MARK: - Lifecycle

    private func observeAppLifecycle() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.log("App", "进入后台") }
        })
        observers.append(center.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                // 回前台后重置计时基准，避免把后台时长算成卡顿。
                self.lastTickUptime = ProcessInfo.processInfo.systemUptime
                self.log("App", "回到前台")
            }
        })
        observers.append(center.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.log("系统", "热状态变为 \(Self.thermalStateLabel())")
            }
        })
        observers.append(center.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.log("系统", "收到内存警告 · 内存约 \(Self.memoryFootprintMB()) MB")
            }
        })
    }

    // MARK: - Persistence

    private func persist() {
        guard let data = try? JSONEncoder().encode(entries) else { return }
        UserDefaults.standard.set(data, forKey: Self.storageKey)
    }

    private static func loadPersisted() -> [Entry] {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode([Entry].self, from: data) else {
            return []
        }
        return Array(decoded.suffix(maxEntries))
    }

    // MARK: - Environment summary

    public static func versionSummary() -> String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        let system = UIDevice.current.systemVersion
        var machine = utsname()
        uname(&machine)
        let model = withUnsafeBytes(of: &machine.machine) { buffer in
            String(cString: buffer.baseAddress!.assumingMemoryBound(to: CChar.self))
        }
        return "版本 \(version) (\(build)) · iOS \(system) · \(model)"
    }

    public static func memoryFootprintMB() -> Int {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), rebound, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return Int(info.resident_size / 1_048_576)
    }

    public static func thermalStateLabel() -> String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return "正常"
        case .fair: return "略热"
        case .serious: return "过热"
        case .critical: return "严重过热"
        @unknown default: return "未知"
        }
    }
}
