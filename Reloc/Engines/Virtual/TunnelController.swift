import Darwin
import Foundation
import NetworkExtension
import UIKit

enum TunnelKind: String, CaseIterable, Identifiable {
    case external, builtIn

    var id: Self { self }
    var title: String { self == .builtIn ? "内置隧道" : "外置隧道" }
}

@MainActor
final class TunnelController: ObservableObject {
    @Published private(set) var kind = TunnelController.savedKind
    @Published private(set) var address = TunnelConfig.targetIP
    @Published private(set) var internalStatus: NEVPNStatus = .invalid
    @Published private(set) var externalRoute = false
    @Published private(set) var isBusy = false
    @Published var message: String?

    private var manager: NETunnelProviderManager?
    private var statusObserver: NSObjectProtocol?
    private var foregroundObserver: NSObjectProtocol?
    /// Fired when the built-in tunnel drops externally (other VPN switched
    /// on, disconnected in Settings) so sessions can reset without restart.
    var onExternalDisconnect: (() -> Void)?
    private static var savedKind: TunnelKind {
        let defaults = UserDefaults.standard
        if let value = defaults.string(forKey: "relocnext.tunnelKind"), let kind = TunnelKind(rawValue: value) {
            return kind
        }
        return .builtIn
    }

    /// The tunnel extension is shared with MITM. Read its real bundle id
    /// from the embedded appex (same as MitmTunnelController): deriving it
    /// from Bundle.main breaks when a signer rewrites the main app id but
    /// not the extension, owns() then never matches the existing manager
    /// and toggle() creates a second VPN configuration for the same
    /// provider, which the MITM side later stops/removes as a duplicate.
    private var providerIdentifier: String {
        if let plugins = Bundle.main.builtInPlugInsURL,
           let contents = try? FileManager.default.contentsOfDirectory(
               at: plugins, includingPropertiesForKeys: nil
           ),
           let identifier = contents
               .first(where: {
                   $0.lastPathComponent.hasPrefix("RelocTunnel")
                       || $0.lastPathComponent.hasPrefix("CatLocTunnel")
               })
               .flatMap(Bundle.init(url:))?
               .bundleIdentifier {
            return identifier
        }
        return (Bundle.main.bundleIdentifier ?? "dev.relocnext.ios") + ".CatLocTunnel"
    }

    init() {
        // Previously status was only refreshed on load/toggle: switching to
        // another VPN left internalStatus=.connected forever, so reconnect
        // was stuck until the app was killed. Observe system changes.
        statusObserver = NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange, object: nil, queue: .main
        ) { [weak self] note in
            Task { @MainActor in
                guard let self else { return }
                if let connection = note.object as? NEVPNConnection,
                   let manager = self.manager, connection !== manager.connection {
                    // Another VPN changed: ours may have been displaced.
                    await self.loadStatus()
                    self.resetIfDisconnected()
                    return
                }
                self.refreshStatus()
                self.resetIfDisconnected()
            }
        }
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                await self.loadStatus()
                self.resetIfDisconnected()
            }
        }
        Task { @MainActor [weak self] in await self?.loadStatus() }
    }

    deinit {
        if let statusObserver { NotificationCenter.default.removeObserver(statusObserver) }
        if let foregroundObserver { NotificationCenter.default.removeObserver(foregroundObserver) }
    }

    private var lastKnownStatus: NEVPNStatus = .invalid

    private func resetIfDisconnected() {
        guard kind == .builtIn else { return }
        let previous = lastKnownStatus
        lastKnownStatus = internalStatus
        switch internalStatus {
        case .invalid, .disconnected:
            // Only a real drop counts. Firing on every disconnected
            // notification cleared isBusy mid-toggle (re-enabling the
            // connect button while save/start was still in flight) and
            // reset the virtual session over and over.
            let wasActive: Bool = [.connected, .connecting, .reasserting].contains(previous)
            if wasActive && !isBusy {
                message = nil
                onExternalDisconnect?()
            }
        case .connected:
            if isBusy { isBusy = false }
            message = nil
        default:
            break
        }
    }

    var isConnected: Bool {
        kind == .builtIn ? internalStatus == .connected : externalRoute
    }

    var title: String {
        #if targetEnvironment(simulator)
        return "模拟器不支持隧道"
        #else
        if isBusy { return "正在配置隧道" }
        switch kind {
        case .builtIn:
            switch internalStatus {
            case .connecting: return "内置隧道连接中"
            case .reasserting: return "内置隧道重连中"
            case .disconnecting: return "内置隧道断开中"
            default: return isConnected ? "内置隧道已连接" : "内置隧道未连接"
            }
        case .external:
            return externalRoute ? "外置隧道路由可用" : "未检测到外置隧道"
        }
        #endif
    }

    var canEditAddress: Bool {
        !isBusy && [.invalid, .disconnected].contains(internalStatus)
    }

    func setKind(_ selected: TunnelKind) {
        guard !isBusy, selected != kind else { return }
        if selected == .external {
            manager?.connection.stopVPNTunnel()
        }
        kind = selected
        UserDefaults.standard.set(selected.rawValue, forKey: "relocnext.tunnelKind")
        refreshStatus()
    }

    @discardableResult
    func saveAddress(_ input: String) -> Bool {
        guard canEditAddress else {
            message = "请先断开内置隧道，再修改回环地址。"
            return false
        }
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let host = value.hasSuffix("/32") ? String(value.dropLast(3)) : value
        var parsed = in_addr()
        guard host.withCString({ inet_pton(AF_INET, $0, &parsed) }) == 1 else {
            message = "请输入有效的 IPv4 地址，例如 10.7.0.1。"
            return false
        }
        TunnelConfig.setTargetIP(host)
        address = host
        refreshStatus()
        return true
    }

    private var loadInFlight = false

    func loadStatus() async {
        // Status notifications can arrive faster than the XPC round trip;
        // coalesce instead of stacking unbounded load tasks.
        guard !isBusy, !loadInFlight else { return }
        loadInFlight = true
        defer { loadInFlight = false }
        #if !targetEnvironment(simulator)
        if let managers = try? await NETunnelProviderManager.loadAllFromPreferences(), !isBusy {
            let matching = managers.filter(owns)
            manager = matching.first {
                [.connected, .connecting, .reasserting].contains($0.connection.status)
            } ?? matching.first
        }
        #endif
        refreshStatus()
    }

    func refreshStatus() {
        let status = manager?.connection.status ?? .invalid
        if internalStatus != status { internalStatus = status }
        #if !targetEnvironment(simulator)
        let internalTunnelActive = ![NEVPNStatus.invalid, .disconnected].contains(internalStatus)
        let route = !internalTunnelActive && ExternalTunnelRoute.isConnected
        if externalRoute != route { externalRoute = route }
        #endif
    }

    func toggle() async {
        guard !isBusy else { return }
        guard kind == .builtIn else { return }
        #if targetEnvironment(simulator)
        message = "内置隧道需要带有网络扩展签名权限的真实 iPhone。"
        #else
        if let connection = manager?.connection, ![NEVPNStatus.invalid, .disconnected].contains(connection.status) {
            if connection.status == .disconnecting {
                // Observer clears state when it lands; don't stack stops.
                message = "隧道正在断开，完成后可直接重新连接。"
                refreshStatus()
                return
            }
            connection.stopVPNTunnel()
            refreshStatus()
            return
        }

        isBusy = true
        defer {
            isBusy = false
            refreshStatus()
        }
        DiagnosticLog.shared.log("隧道", "虚拟隧道开始连接")
        do {
            let managers = try await NETunnelProviderManager.loadAllFromPreferences()
            let matching = managers.filter(owns)
            // One provider, one configuration: adopt the active manager if
            // MITM (or an earlier tap) already started the shared tunnel,
            // and drop inactive duplicates instead of stacking a second
            // VPN config that fights the first.
            if let active = matching.first(where: {
                [NEVPNStatus.connected, .connecting, .reasserting].contains($0.connection.status)
            }) {
                manager = active
                DiagnosticLog.shared.log("隧道", "虚拟隧道复用已连接的共享隧道")
                return
            }
            // The shared extension can only run one configuration: stop an
            // active MITM tunnel first and let it settle, instead of
            // letting the system yank it mid-start.
            for other in managers where !owns(other) {
                let proto = other.protocolConfiguration as? NETunnelProviderProtocol
                guard proto?.providerBundleIdentifier == providerIdentifier,
                      [.connected, .connecting, .reasserting].contains(other.connection.status)
                else { continue }
                other.connection.stopVPNTunnel()
                for _ in 0..<15 where other.connection.status != .disconnected {
                    try? await Task.sleep(for: .milliseconds(200))
                }
            }
            let saved = matching.first ?? NETunnelProviderManager()
            for duplicate in matching where duplicate !== saved {
                try? await duplicate.removeFromPreferences()
            }
            let configuration = NETunnelProviderProtocol()
            configuration.providerBundleIdentifier = providerIdentifier
            configuration.serverAddress = address
            configuration.providerConfiguration = [
                "TunnelIfaceIP": "10.7.1.1/32",
                "TunnelPeerIP": address + "/32",
                // Virtual and MITM share one tunnel extension; the mode
                // key keeps each controller on its own VPN configuration
                // instead of overwriting the other's on every start.
                "RelocTunnelMode": "virtual"
            ]
            saved.protocolConfiguration = configuration
            saved.localizedDescription = "RelocNext 本机隧道"
            saved.isEnabled = true
            try await saved.saveToPreferences()
            try await saved.loadFromPreferences()
            manager = saved
            try saved.connection.startVPNTunnel()
            DiagnosticLog.shared.log("隧道", "虚拟隧道已请求启动")
        } catch {
            message = "内置隧道启动失败：\(error.localizedDescription)"
            DiagnosticLog.shared.log("隧道", "虚拟隧道启动失败：\(error.localizedDescription)")
        }
        #endif
    }

    private func owns(_ candidate: NETunnelProviderManager) -> Bool {
        guard let proto = candidate.protocolConfiguration as? NETunnelProviderProtocol,
              proto.providerBundleIdentifier == providerIdentifier else { return false }
        // Legacy configurations have no mode key; treat them as virtual
        // so MITM creates its own instead of fighting over this one.
        let mode = proto.providerConfiguration?["RelocTunnelMode"] as? String
        return mode == nil || mode == "virtual"
    }
}
