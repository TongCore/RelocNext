//
//  PacketTunnelProvider.swift
//  TunnelProv
//
//  Created by Stossy11 on 28/03/2025.
//

import NetworkExtension
#if DEBUG
import os.log
#endif

@inline(__always)
private func tunnelLog(_ message: @autoclosure () -> String) {
#if DEBUG
    os_log("[TunnelProv] %{public}@", type: .error, message())
#endif
}

class PacketTunnelProvider: NEPacketTunnelProvider {
    var tunnelIfaceIP: String = TunnelConstants.defaultIfaceIP
    var tunnelPeerIP: String = TunnelConstants.defaultPeerIP

    private var packetsStopped = false
    private var mitmTarget: MitmTarget?
    private var mitmProxyRunning = false
    private var mitmLogPath: String {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("wloc_mitm.log").path
    }

    override func startTunnel(options: [String : NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        if let options = options {
            for (key, val) in options {
                tunnelLog("startTunnel option \(key) = \(String(describing: val))")
            }
        } else {
            tunnelLog("startTunnel: options is nil")
        }

        let providerConfiguration =
            (protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration

        if let ifaceIp = options?[TunnelConstants.ifaceIPConfigurationKey] as? String
            ?? providerConfiguration?[TunnelConstants.ifaceIPConfigurationKey] as? String {
            tunnelLog("TunnelIfaceIP configured as: \(ifaceIp)")
            tunnelIfaceIP = ifaceIp
        }
        if let peerIp = options?[TunnelConstants.peerIPConfigurationKey] as? String
            ?? providerConfiguration?[TunnelConstants.peerIPConfigurationKey] as? String
            ?? providerConfiguration?["peerIP"] as? String {
            tunnelLog("TunnelPeerIP configured as: \(peerIp)")
            tunnelPeerIP = peerIp
        }

        let ifaceEndpoint = CIDREndpoint(tunnelIfaceIP, defaultPrefix: 24)
        let peerEndpoint = CIDREndpoint(tunnelPeerIP, defaultPrefix: 32)

        tunnelLog("Configuring P2P settings: peer=\(peerEndpoint.ip)/\(peerEndpoint.prefix) (\(peerEndpoint.subnetMask)), iface=\(ifaceEndpoint.ip)/\(ifaceEndpoint.prefix) (\(ifaceEndpoint.subnetMask))")

        // tunnel iface configuration
        let ifaceIPv4 = NEIPv4Settings(addresses: [ifaceEndpoint.ip], subnetMasks: [ifaceEndpoint.subnetMask])
        let tunnelDestinationIPv4Routes = [
            NEIPv4Route(destinationAddress: peerEndpoint.ip, subnetMask: peerEndpoint.subnetMask)
        ]
        ifaceIPv4.includedRoutes = tunnelDestinationIPv4Routes
        ifaceIPv4.excludedRoutes = [.default()]

        let settings = NEPacketTunnelNetworkSettings(
            tunnelRemoteAddress: peerEndpoint.ip
        )
        settings.ipv4Settings = ifaceIPv4

        let enabled = (options?[TunnelConstants.mitmEnabledKey] as? String)
            ?? (providerConfiguration?[TunnelConstants.mitmEnabledKey] as? String)
            ?? "0"
        let targetText = (options?[TunnelConstants.mitmTargetKey] as? String)
            ?? (providerConfiguration?[TunnelConstants.mitmTargetKey] as? String)
        mitmTarget = enabled == "1" ? Self.decodeTarget(targetText) : nil

        if mitmTarget != nil {
            let dns = NEDNSSettings(servers: ["1.1.1.1", "8.8.8.8"])
            dns.matchDomains = TunnelConstants.mitmHosts
            settings.dnsSettings = dns

            let proxy = NEProxySettings()
            proxy.httpsEnabled = true
            proxy.httpsServer = NEProxyServer(
                address: "127.0.0.1",
                port: Int(TunnelConstants.mitmProxyPort)
            )
            proxy.matchDomains = TunnelConstants.mitmHosts
            settings.proxySettings = proxy
        }

        tunnelLog("Calling setTunnelNetworkSettings...")
        setTunnelNetworkSettings(settings) { [weak self] error in
            guard let self else { return }
            if let error = error {
                tunnelLog("Failed to set settings: \(error.localizedDescription)")
                return completionHandler(error)
            }
            tunnelLog("Tunnel network settings set successfully. Starting packet loops.")
            self.setPackets()
            if let target = self.mitmTarget {
                let result = self.mitmLogPath.withCString { path in
                    wloc_mitm_start(Int32(TunnelConstants.mitmProxyPort), path)
                }
                guard result == 0 else {
                    return completionHandler(NSError(
                        domain: "CatLocMitm",
                        code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "无法启动 MITM 代理"]
                    ))
                }
                self.mitmProxyRunning = true
                wloc_mitm_set_target(
                    1,
                    target.latitude,
                    target.longitude,
                    target.horizontalAccuracy,
                    target.verticalAccuracy,
                    target.altitude
                )
            }
            completionHandler(nil)
        }
    }

    override func stopTunnel(
        with reason: NEProviderStopReason,
        completionHandler: @escaping () -> Void
    ) {
        packetsStopped = true
        tunnelLog("隧道停止，原因 \(reason.rawValue)")
        if mitmProxyRunning {
            wloc_mitm_stop()
            mitmProxyRunning = false
        }
        completionHandler()
    }

    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        if let command = String(data: messageData, encoding: .utf8) {
            if command == "__wloc_log__" {
                completionHandler?(wlocLogTail())
                return
            }
            if command == "__wloc_log_clear__" {
                try? FileManager.default.removeItem(atPath: mitmLogPath)
                completionHandler?(Data("ok".utf8))
                return
            }
        }
        guard let target = Self.decodeTarget(messageData) else {
            completionHandler?(nil)
            return
        }
        wloc_mitm_set_target(
            1,
            target.latitude,
            target.longitude,
            target.horizontalAccuracy,
            target.verticalAccuracy,
            target.altitude
        )
        completionHandler?(Data("ok".utf8))
    }

    private static func decodeTarget(_ text: String?) -> MitmTarget? {
        guard let text, let data = text.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(MitmTarget.self, from: data)
    }

    private static func decodeTarget(_ data: Data) -> MitmTarget? {
        try? JSONDecoder().decode(MitmTarget.self, from: data)
    }

    private func wlocLogTail() -> Data {
        guard let data = FileManager.default.contents(atPath: mitmLogPath) else {
            return Data("暂无 MITM 日志。".utf8)
        }
        let limit = 64 * 1024
        let tail = data.count > limit ? data.suffix(limit) : data
        return Data(tail)
    }

    func setPackets() {
        guard !packetsStopped else { return }
        packetFlow.readPackets { [weak self] packets, protocols in
            guard let self, !self.packetsStopped else { return }
            // Loopback echo is only for traffic addressed to the peer.
            // Echoing everything (DNS/proxy traffic that lands in the
            // tunnel when the shared configuration carries MITM settings)
            // feeds packets back into the tunnel and spins the extension.
            let peer = Self.ipv4Word(CIDREndpoint(self.tunnelPeerIP, defaultPrefix: 32).ip)
            var modified: [Data] = []
            var modifiedProtocols: [NSNumber] = []
            for i in packets.indices where protocols[i].int32Value == AF_INET && packets[i].count >= 20 {
                var packet = packets[i]
                let echoed = packet.withUnsafeMutableBytes { bytes -> Bool in
                    guard let ptr = bytes.baseAddress?.assumingMemoryBound(to: UInt32.self) else { return false }
                    guard peer == nil || ptr[4] == peer else { return false }
                    let src = ptr[3]
                    let dst = ptr[4]
                    ptr[3] = dst
                    ptr[4] = src
                    return true
                }
                if echoed {
                    modified.append(packet)
                    modifiedProtocols.append(protocols[i])
                }
            }

            if !modified.isEmpty {
                self.packetFlow.writePackets(modified, withProtocols: modifiedProtocols)
            }
            self.setPackets()
        }
    }

    /// IPv4 address as the raw UInt32 word it occupies in a packet header.
    private static func ipv4Word(_ ip: String) -> UInt32? {
        let parts = ip.split(separator: ".")
        guard parts.count == 4 else { return nil }
        var bytes: [UInt8] = []
        for part in parts {
            guard let value = UInt8(part) else { return nil }
            bytes.append(value)
        }
        return bytes.withUnsafeBufferPointer { buffer in
            buffer.baseAddress!.withMemoryRebound(to: UInt32.self, capacity: 1) { $0.pointee }
        }
    }
}
