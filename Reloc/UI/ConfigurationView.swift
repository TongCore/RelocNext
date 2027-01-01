import SwiftUI
import UIKit

struct ConfigurationView: View {
    @ObservedObject var viewModel: RelocViewModel
    @StateObject private var engine = EngineModeCoordinator.shared
    @Environment(\.openURL) private var openURL
    @State private var copiedPrefsURL = false
    @State private var showProxyRulesSheet = false
    @State private var sharedFileItem: SharedFileItem?
    @State private var pendingCertificateData: Data?
    @State private var showRemoveMFiConfirmation = false
    @State private var isCheckingForUpdates = false
    @State private var updateCheckMessage: String?
    @State private var latestReleaseURL: URL?
    @State private var showUsageGuide = false
    @State private var showRunningLoopSheet = false
    @AppStorage("reloc.startupNoticeConfirmedV1") private var startupNoticeConfirmed = false
    @AppStorage("reloc.showEngineStatusBadges") private var showEngineStatusBadges = true
    @State private var copiedCoordinate = false
    @State private var showPairingPicker = false
    @State private var pairingMessage: String?
    @State private var tunnelAddress = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Stepper(value: $viewModel.intervalSeconds, in: 1.0...10.0, step: 0.5) {
                        Label {
                            Text(L10n.format("settings.nmea_interval", viewModel.intervalSeconds))
                                .monospacedDigit()
                        } icon: {
                            SettingsIconBadge(systemName: "timer", color: RelocTheme.accent)
                        }
                    }

                    Picker(selection: $viewModel.durationSeconds) {
                        Text(L10n.tr("settings.duration.continuous")).tag(0.0)
                        Text(L10n.format("settings.duration.seconds", 60)).tag(60.0)
                        Text(L10n.format("settings.duration.seconds", 180)).tag(180.0)
                        Text(L10n.format("settings.duration.seconds", 600)).tag(600.0)
                        Text(L10n.format("settings.duration.seconds", 1800)).tag(1800.0)
                        Text(L10n.format("settings.duration.hours", 1)).tag(3600.0)
                        Text(L10n.format("settings.duration.hours", 2)).tag(7200.0)
                        Text(L10n.format("settings.duration.hours", 4)).tag(14400.0)
                        Text(L10n.format("settings.duration.hours", 8)).tag(28800.0)
                    } label: {
                        Label {
                            Text(L10n.tr("settings.duration"))
                        } icon: {
                            SettingsIconBadge(systemName: "hourglass", color: .purple)
                        }
                    }

                    Toggle(isOn: $viewModel.gcj02CorrectionEnabled) {
                        Label {
                            Text(L10n.tr("settings.gcj02"))
                        } icon: {
                            SettingsIconBadge(systemName: "globe.asia.australia.fill", color: RelocTheme.emerald)
                        }
                    }

                    Toggle(isOn: $viewModel.microJitterEnabled) {
                        Label {
                            Text(L10n.tr("settings.micro_jitter"))
                        } icon: {
                            SettingsIconBadge(systemName: "dot.radiowaves.left.and.right", color: RelocTheme.amber)
                        }
                    }

                    Toggle(isOn: $viewModel.backgroundLocationIndicatorEnabled) {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(L10n.tr("settings.dynamic_island.title"))
                                Text(
                                    viewModel.backgroundLocationIndicatorEnabled
                                        ? L10n.tr("settings.dynamic_island.on_hint")
                                        : (viewModel.isAlwaysLocationAuthorized
                                            ? L10n.tr("settings.dynamic_island.off_ready")
                                            : L10n.tr("settings.dynamic_island.off_need_always"))
                                )
                                .font(.caption)
                                .foregroundStyle(
                                    !viewModel.backgroundLocationIndicatorEnabled && !viewModel.isAlwaysLocationAuthorized
                                        ? RelocTheme.amber
                                        : .secondary
                                )
                            }
                        } icon: {
                            SettingsIconBadge(systemName: "platter.filled.top.iphone", color: .cyan)
                        }
                    }

                    Picker(selection: $viewModel.refreshCountdownPreset) {
                        ForEach(RefreshCountdownPreset.allCases) { preset in
                            Text(preset.title).tag(preset)
                        }
                    } label: {
                        Label {
                            Text(L10n.tr("settings.refresh_countdown.title"))
                        } icon: {
                            SettingsIconBadge(systemName: "clock.arrow.circlepath", color: .orange)
                        }
                    }

                    Picker(selection: $viewModel.wifiMode) {
                        ForEach(WiFiMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    } label: {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(L10n.tr("settings.wifi_mode.title"))
                                Text(viewModel.wifiMode.guidance(isDistant: viewModel.isInspectedLocationDistant))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        } icon: {
                            SettingsIconBadge(systemName: "wifi", color: .blue)
                        }
                    }

                    
                    Toggle(isOn: $showEngineStatusBadges) {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("显示引擎状态牌")
                                Text("外设 / 虚拟 / MITM / 隧道 true·false，可关闭以简化首页卡片")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        } icon: {
                            SettingsIconBadge(systemName: "rectangle.3.group", color: RelocTheme.accent)
                        }
                    }

                    Toggle(isOn: $viewModel.protocolLoggingEnabled) {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(L10n.tr("settings.protocol_log.title"))
                                Text(L10n.tr("settings.protocol_log.subtitle"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        } icon: {
                            SettingsIconBadge(systemName: "list.bullet.rectangle", color: .gray)
                        }
                    }

                    Button {
                        RelocTheme.hapticLight()
                        showProxyRulesSheet = true
                    } label: {
                        HStack {
                            Label {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(L10n.tr("settings.proxy_rules.title"))
                                        .foregroundStyle(.primary)
                                    Text(L10n.tr("settings.proxy_rules.subtitle"))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            } icon: {
                                SettingsIconBadge(systemName: "shield.lefthalf.filled", color: RelocTheme.emerald)
                            }
                            Spacer()
                            Image(systemName: "chevron.forward")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .tint(.primary)

                    HStack(spacing: 10) {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(L10n.tr("settings.background_mode.title"))
                                Text(
                                    viewModel.isAlwaysLocationAuthorized
                                        ? L10n.tr("settings.background_mode.always")
                                        : L10n.tr("settings.background_mode.upgrade_hint")
                                )
                                .font(.caption)
                                .foregroundStyle(viewModel.isAlwaysLocationAuthorized ? .secondary : RelocTheme.amber)
                            }
                        } icon: {
                            SettingsIconBadge(
                                systemName: "bolt.shield.fill",
                                color: viewModel.isAlwaysLocationAuthorized ? RelocTheme.emerald : RelocTheme.amber
                            )
                        }
                        Spacer()
                        if !viewModel.isAlwaysLocationAuthorized {
                            Button(L10n.tr("settings.background_mode.action")) {
                                viewModel.openAppSettings()
                            }
                            .font(.caption.weight(.semibold))
                            .buttonStyle(.borderless)
                            .foregroundStyle(RelocTheme.accent)
                        }
                    }
                } header: {
                    Text(L10n.tr("settings.section.location"))
                } footer: {
                    Text(L10n.tr("settings.background_mode.footer"))
                }

                Section {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L10n.tr("intent.start_favorite.title"))
                                .font(.subheadline.weight(.semibold))
                            Text(L10n.tr("settings.shortcuts.start_summary"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } icon: {
                        SettingsIconBadge(systemName: "location.north.circle.fill", color: RelocTheme.accent)
                    }

                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L10n.tr("intent.start_route.title"))
                                .font(.subheadline.weight(.semibold))
                            Text(L10n.tr("settings.shortcuts.route_summary"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } icon: {
                        SettingsIconBadge(systemName: "point.filled.topleft.down.curvedto.point.bottomright.up", color: RelocTheme.emerald)
                    }

                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L10n.tr("intent.start_coord.title"))
                                .font(.subheadline.weight(.semibold))
                            Text(L10n.tr("settings.shortcuts.coord_summary"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } icon: {
                        SettingsIconBadge(systemName: "number.circle.fill", color: .teal)
                    }

                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L10n.tr("intent.stop.title"))
                                .font(.subheadline.weight(.semibold))
                            Text(L10n.tr("settings.shortcuts.stop_summary"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } icon: {
                        SettingsIconBadge(systemName: "stop.circle.fill", color: RelocTheme.crimson)
                    }

                    Button {
                        if let url = URL(string: "shortcuts://") {
                            openURL(url)
                        }
                    } label: {
                        HStack {
                            Label {
                                Text(L10n.tr("settings.shortcuts.open_app"))
                                    .foregroundStyle(.primary)
                            } icon: {
                                SettingsIconBadge(systemName: "square.stack.3d.up.fill", color: .indigo)
                            }
                            Spacer()
                            Image(systemName: "arrow.up.forward")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }

                    Button {
                        UIPasteboard.general.string = "prefs:root=Privacy&path=LOCATION"
                        RelocTheme.hapticLight()
                        copiedPrefsURL = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
                            copiedPrefsURL = false
                        }
                    } label: {
                        HStack {
                            Label {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(L10n.tr("settings.shortcuts.copy_prefs_title"))
                                        .foregroundStyle(.primary)
                                    Text("prefs:root=Privacy&path=LOCATION")
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                        .environment(\.layoutDirection, .leftToRight)
                                }
                            } icon: {
                                SettingsIconBadge(systemName: "link", color: .gray)
                            }
                            Spacer()
                            if copiedPrefsURL {
                                Text(L10n.tr("settings.shortcuts.copied"))
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(RelocTheme.emerald)
                            } else {
                                Image(systemName: "doc.on.doc")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                            }
                        }
                    }
                } header: {
                    Text(L10n.tr("settings.section.shortcuts"))
                } footer: {
                    Text(L10n.tr("settings.shortcuts.footer"))
                }

                Section {
                    Picker(selection: $viewModel.appLanguage) {
                        ForEach(AppLanguage.allCases) { lang in
                            Text(lang.title).tag(lang)
                        }
                    } label: {
                        Label {
                            Text(L10n.tr("settings.language"))
                        } icon: {
                            SettingsIconBadge(systemName: "character.bubble.fill", color: .indigo)
                        }
                    }

                    Picker(selection: $viewModel.appearanceMode) {
                        ForEach(AppAppearanceMode.allCases) { m in
                            Text(m.title).tag(m)
                        }
                    } label: {
                        Label {
                            Text(L10n.tr("settings.appearance"))
                        } icon: {
                            SettingsIconBadge(systemName: "circle.lefthalf.filled", color: .gray)
                        }
                    }

                    Picker(selection: $viewModel.mapSource) {
                        ForEach(MapSource.allCases) { src in
                            Text(src.title).tag(src)
                        }
                    } label: {
                        Label {
                            Text(L10n.tr("settings.map_source"))
                        } icon: {
                            SettingsIconBadge(systemName: "globe.americas.fill", color: RelocTheme.accent)
                        }
                    }

                    if viewModel.mapSource == .appleNative {
                        Picker(selection: $viewModel.mapStyle) {
                            ForEach(MapDisplayStyle.allCases) { s in
                                Text(s.title).tag(s)
                            }
                        } label: {
                            Label {
                                Text(L10n.tr("settings.apple_map_style"))
                            } icon: {
                                SettingsIconBadge(systemName: "map.fill", color: RelocTheme.accent)
                            }
                        }
                    }
                } header: {
                    Text(L10n.tr("settings.section.appearance"))
                } footer: {
                    Text(L10n.tr("settings.appearance.footer"))
                }
                Section {
                    Button {
                        RelocTheme.hapticLight()
                        if let url = viewModel.exportBackupArchive() {
                            sharedFileItem = SharedFileItem(url: url)
                        }
                    } label: {
                        HStack {
                            Label {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(L10n.tr("backup.action.export"))
                                        .foregroundStyle(.primary)
                                    Text(L10n.format("backup.export.summary", viewModel.favorites.count, viewModel.savedRoutes.count))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            } icon: {
                                SettingsIconBadge(systemName: "square.and.arrow.up", color: RelocTheme.accent)
                            }
                            Spacer()
                            Image(systemName: "chevron.forward")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .tint(.primary)

                    Button {
                        RelocTheme.hapticLight()
                        RelocDocumentPicker.present(kind: .backupOrGPX) { url in
                            if viewModel.importDataFile(from: url) {
                                RelocTheme.hapticSuccess()
                            }
                        }
                    } label: {
                        HStack {
                            Label {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(L10n.tr("backup.action.import_any"))
                                        .foregroundStyle(.primary)
                                    Text(L10n.tr("backup.import.subtitle"))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            } icon: {
                                SettingsIconBadge(systemName: "square.and.arrow.down", color: RelocTheme.emerald)
                            }
                            Spacer()
                            Image(systemName: "chevron.forward")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .tint(.primary)
                } header: {
                    Text(L10n.tr("settings.section.backup"))
                } footer: {
                    Text(L10n.tr("settings.backup.footer"))
                }

                Section {
                    HStack(spacing: 10) {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(L10n.tr("settings.mfi.status.title"))
                                Text(mfiStatusText)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        } icon: {
                            SettingsIconBadge(
                                systemName: "key.fill",
                                color: (viewModel.hasImportedMFiCredentials || viewModel.hasBundledMFiCredentials)
                                    ? RelocTheme.emerald : RelocTheme.amber
                            )
                        }
                        Spacer()
                    }

                    Button {
                        RelocTheme.hapticLight()
                        importMFiCredentials()
                    } label: {
                        HStack {
                            Label {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(L10n.tr("settings.mfi.import.title"))
                                        .foregroundStyle(.primary)
                                    Text(L10n.tr("settings.mfi.import.subtitle"))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            } icon: {
                                SettingsIconBadge(systemName: "square.and.arrow.down.on.square", color: RelocTheme.accent)
                            }
                            Spacer()
                            Image(systemName: "chevron.forward")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .tint(.primary)

                    if viewModel.hasImportedMFiCredentials {
                        Button(role: .destructive) {
                            showRemoveMFiConfirmation = true
                        } label: {
                            Label {
                                Text(L10n.tr("settings.mfi.remove.title"))
                            } icon: {
                                SettingsIconBadge(systemName: "trash", color: RelocTheme.crimson)
                            }
                        }
                    }
                } header: {
                    Text(L10n.tr("settings.section.mfi"))
                } footer: {
                    Text(L10n.tr("settings.mfi.footer"))
                }

                Section {
                    EngineModePicker(coordinator: engine)
                    HStack(spacing: 10) {
                        Label { Text("隧道状态") } icon: {
                            SettingsIconBadge(systemName: "network", color: RelocTheme.accent)
                        }
                        Spacer()
                        Text(engine.mitm.tunnel.title)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.trailing)
                    }
                    HStack(spacing: 10) {
                        Label { Text("兼容性") } icon: {
                            SettingsIconBadge(systemName: "checkmark.shield", color: RelocTheme.emerald)
                        }
                        Spacer()
                        Text(MitmCompatibility.isVulnerable ? "系统版本可尝试" : "系统已修复")
                            .foregroundStyle(.secondary)
                    }
                    Button {
                        Task { await engine.mitm.tunnel.prepare() }
                    } label: {
                        Label { Text("刷新 MITM 隧道状态") } icon: {
                            SettingsIconBadge(systemName: "arrow.clockwise", color: .orange)
                        }
                    }
                } header: {
                    Text("定位模式 / MITM 本机代理")
                } footer: {
                    Text("MITM 通过内置隧道代理 gs-loc，需要支持 Network Extension 的签名，并会占用当前 VPN。不要同时开启防回弹的 gs-loc 拒绝规则。")
                }

                Section {
                    Picker("隧道来源", selection: Binding(get: { engine.tunnel.kind }, set: engine.tunnel.setKind)) {
                        ForEach(TunnelKind.allCases) { kind in Text(kind.title).tag(kind) }
                    }
                    HStack(spacing: 10) {
                        Label { Text("隧道状态") } icon: { SettingsIconBadge(systemName: "network", color: RelocTheme.accent) }
                        Spacer()
                        Text(engine.tunnel.title).foregroundStyle(.secondary)
                    }
                    TextField("回环 IPv4 地址", text: $tunnelAddress)
                        .keyboardType(.decimalPad).autocorrectionDisabled()
                        .disabled(!engine.tunnel.canEditAddress)
                    if tunnelAddress != engine.tunnel.address {
                        Button("保存回环地址") {
                            if engine.tunnel.saveAddress(tunnelAddress) { tunnelAddress = engine.tunnel.address }
                            pairingMessage = engine.tunnel.message
                        }
                    }
                    if engine.tunnel.kind == .builtIn {
                        Button {
                            Task { await engine.tunnel.toggle() }
                        } label: {
                            Label([.invalid, .disconnected].contains(engine.tunnel.internalStatus) ? "连接内置隧道" : "断开内置隧道",
                                  systemImage: "lock.shield")
                        }
                        .disabled(engine.tunnel.isBusy)
                    }
                    HStack(spacing: 10) {
                        Label { Text("配对文件") } icon: { SettingsIconBadge(systemName: "key.fill", color: .orange) }
                        Spacer()
                        Text(engine.pairing.hasPairingFile ? "已保存" : "尚未导入").foregroundStyle(.secondary)
                    }
                    Button { showPairingPicker = true } label: {
                        Label("导入配对文件", systemImage: "square.and.arrow.down")
                    }
                    Button {
                        importPairing { try engine.pairing.readPairingFromClipboard() }
                    } label: {
                        Label("从剪贴板导入", systemImage: "document.on.clipboard")
                    }
                    if engine.pairing.hasPairingFile {
                        Button("移除配对文件", role: .destructive) {
                            do { try engine.pairing.removePairing(); pairingMessage = "配对文件已移除。" }
                            catch { pairingMessage = error.localizedDescription }
                        }
                    }
                    if let pairingMessage {
                        Text(pairingMessage).font(.caption).foregroundStyle(.secondary)
                    }
                } header: {
                    Text("虚拟定位")
                } footer: {
                    Text("虚拟模式经本机隧道注入系统定位。iOS 18–26 需先用电脑导出配对文件再导入；无配对文件时无法启动。内置隧道与 MITM 共用同一隧道扩展，不能同时运行。")
                }

                Section {
                    Button {
                        showRunningLoopSheet = true
                    } label: {
                        HStack(spacing: 10) {
                            Label {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("跑步环线")
                                        .foregroundStyle(.primary)
                                    Text("以当前选点为中心生成闭合环线，保存为路线")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            } icon: {
                                SettingsIconBadge(systemName: "figure.run.circle.fill", color: RelocTheme.emerald)
                            }
                            Spacer()
                            Image(systemName: "chevron.forward")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .tint(.primary)
                } header: {
                    Text("wloc 功能")
                } footer: {
                    Text("固定点、路线、环线、摇杆都走虚拟外设注入，不配对、不开隧道。")
                }

                Section {
                    HStack(spacing: 10) {
                        Label {
                            Text(L10n.tr("settings.about.version"))
                        } icon: {
                            SettingsIconBadge(systemName: "info.circle.fill", color: .gray)
                        }
                        Spacer()
                        Text("\(UpdateChecker.currentVersion) (\(UpdateChecker.currentBuild))")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }

                    HStack(spacing: 10) {
                        Label { Text("作者") } icon: {
                            SettingsIconBadge(systemName: "person.crop.circle.fill", color: RelocTheme.accent)
                        }
                        Spacer()
                        Text("Tong · 微信 CintaLt").foregroundStyle(.secondary)
                    }
                    Button {
                        RelocTheme.hapticLight()
                        if let url = URL(string: "https://xn--1lqq7iexp1vp.com/reloc/") {
                            openURL(url)
                        }
                    } label: {
                        HStack(spacing: 10) {
                            Label { Text("官网") } icon: {
                                SettingsIconBadge(systemName: "globe", color: RelocTheme.emerald)
                            }
                            Spacer()
                            Image(systemName: "chevron.forward")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }.tint(.primary)

                    Button {
                        RelocTheme.hapticLight()
                        if let url = URL(string: "https://xn--1lqq7iexp1vp.com/donate/") {
                            openURL(url)
                        }
                    } label: {
                        HStack(spacing: 10) {
                            Label { Text("作者赞赏页") } icon: {
                                SettingsIconBadge(systemName: "heart.fill", color: .pink)
                            }
                            Spacer()
                            Image(systemName: "chevron.forward")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }.tint(.primary)
                    NavigationLink {
                        UpdateCheckView()
                    } label: {
                        HStack(spacing: 10) {
                            Label { Text("检查更新") } icon: {
                                SettingsIconBadge(systemName: "arrow.down.circle.fill", color: .red)
                            }
                            Spacer()
                        }
                    }
                    NavigationLink {
                        TicketFeedbackView(viewModel: viewModel)
                    } label: {
                        HStack(spacing: 10) {
                            Label { Text("工单反馈") } icon: {
                                SettingsIconBadge(systemName: "envelope.fill", color: .red)
                            }
                            Spacer()
                        }
                    }
                    Button {
                        let t = viewModel.targetLocation
                        UIPasteboard.general.string = String(format: "%.6f, %.6f", t.latitude, t.longitude)
                        copiedCoordinate = true
                        RelocTheme.hapticLight()
                    } label: {
                        Label { Text(copiedCoordinate ? "已复制当前目标坐标" : "复制当前目标坐标") } icon: {
                            SettingsIconBadge(systemName: "doc.on.doc.fill", color: .teal)
                        }
                    }.tint(.primary)
                    Button {
                        let t = viewModel.targetLocation
                        if let url = URL(string: "https://maps.apple.com/?ll=\(t.latitude),\(t.longitude)&q=Reloc") {
                            openURL(url)
                        }
                    } label: {
                        Label { Text("在地图打开当前目标") } icon: {
                            SettingsIconBadge(systemName: "map.fill", color: RelocTheme.emerald)
                        }
                    }.tint(.primary)
                    Button {
                        startupNoticeConfirmed = false
                    } label: {
                        Label { Text("重看首次须知") } icon: {
                            SettingsIconBadge(systemName: "hand.raised.fill", color: RelocTheme.amber)
                        }
                    }.tint(.primary)

                    Button {
                        RelocTheme.hapticLight()
                        checkForUpdates()
                    } label: {
                        HStack {
                            Label {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(L10n.tr("settings.update.check.title"))
                                        .foregroundStyle(.primary)
                                    if let updateCheckMessage {
                                        Text(updateCheckMessage)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            } icon: {
                                SettingsIconBadge(systemName: "arrow.triangle.2.circlepath", color: RelocTheme.accent)
                            }
                            Spacer()
                            if isCheckingForUpdates {
                                ProgressView()
                            } else {
                                Image(systemName: "chevron.forward")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                        }
                    }
                    .tint(.primary)
                    .disabled(isCheckingForUpdates)

                    if let latestReleaseURL {
                        Button {
                            openURL(latestReleaseURL)
                        } label: {
                            HStack {
                                Label {
                                    Text(L10n.tr("settings.update.open_release"))
                                        .foregroundStyle(.primary)
                                } icon: {
                                    SettingsIconBadge(systemName: "arrow.up.forward.app", color: RelocTheme.emerald)
                                }
                                Spacer()
                                Image(systemName: "arrow.up.forward")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .tint(.primary)
                    }

                    Button {
                        RelocTheme.hapticLight()
                        showUsageGuide = true
                    } label: {
                        HStack {
                            Label {
                                Text(L10n.tr("settings.about.guide.title"))
                                    .foregroundStyle(.primary)
                            } icon: {
                                SettingsIconBadge(systemName: "book.fill", color: .indigo)
                            }
                            Spacer()
                            Image(systemName: "chevron.forward")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .tint(.primary)

                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L10n.tr("settings.about.pip_hint.title"))
                            Text(L10n.tr("settings.about.pip_hint.subtitle"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } icon: {
                        SettingsIconBadge(systemName: "pip.fill", color: .teal)
                    }
                } header: {
                    Text(L10n.tr("settings.section.about"))
                } footer: {
                    Text(L10n.tr("settings.about.footer"))
                }
            }
            .navigationTitle(L10n.tr("settings.title"))
            .navigationBarTitleDisplayMode(.inline)
            .sheet(item: $sharedFileItem) { item in
                ActivityShareSheet(url: item.url)
            }
            .sheet(isPresented: $showProxyRulesSheet) {
                AntiSnapbackRulesSheet()
            }
            .sheet(isPresented: $showUsageGuide) {
                UsageGuideView()
            }
            .sheet(isPresented: $showRunningLoopSheet) {
                WlocRunningLoopSheet(viewModel: viewModel)
            }
            .sheet(isPresented: $showPairingPicker) {
                PairingDocumentPicker(
                    onPick: { url in
                        showPairingPicker = false
                        importPairing { try engine.pairing.readPairingFile(url) }
                    },
                    onCancel: { showPairingPicker = false }
                )
                .ignoresSafeArea()
            }
            .onAppear {
                tunnelAddress = engine.tunnel.address
                engine.pairing.refresh()
                Task { await engine.tunnel.loadStatus() }
            }
            .confirmationDialog(
                L10n.tr("settings.mfi.remove.confirm.title"),
                isPresented: $showRemoveMFiConfirmation,
                titleVisibility: .visible
            ) {
                Button(L10n.tr("settings.mfi.remove.title"), role: .destructive) {
                    viewModel.removeImportedMFiCredentials()
                }
                Button(L10n.tr("common.cancel"), role: .cancel) {}
            } message: {
                Text(L10n.tr("settings.mfi.remove.confirm.message"))
            }
        }
    }

    private var mfiStatusText: String {
        if viewModel.hasImportedMFiCredentials {
            return L10n.tr("settings.mfi.status.imported")
        }
        if viewModel.hasBundledMFiCredentials {
            return L10n.tr("settings.mfi.status.bundled")
        }
        return L10n.tr("settings.mfi.status.none")
    }

    /// Two-step import: certificate.p7b first, then identity.pk8.
    private func importMFiCredentials() {
        pendingCertificateData = nil
        RelocDocumentPicker.present(kind: .mfiCredential) { certURL in
            guard let certData = try? Data(contentsOf: certURL) else {
                viewModel.alertMessage = L10n.tr("settings.mfi.error.unreadable")
                return
            }
            pendingCertificateData = certData
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                RelocDocumentPicker.present(kind: .mfiCredential) { keyURL in
                    guard let certData = pendingCertificateData,
                          let keyData = try? Data(contentsOf: keyURL) else {
                        viewModel.alertMessage = L10n.tr("settings.mfi.error.unreadable")
                        pendingCertificateData = nil
                        return
                    }
                    pendingCertificateData = nil
                    if viewModel.importMFiCredentials(certificateData: certData, privateKeyData: keyData) {
                        RelocTheme.hapticSuccess()
                    }
                }
            }
        }
    }

    private func importPairing(_ load: () throws -> Data) {
        do {
            let data = try load()
            guard !data.isEmpty else { throw VirtualPairingImportError.emptyClipboard }
            try engine.pairing.installRemotePairing(data)
            pairingMessage = "配对文件已导入。"
            RelocTheme.hapticSuccess()
        } catch {
            pairingMessage = "导入失败：\(error.localizedDescription)"
        }
    }

    private func checkForUpdates() {
        guard !isCheckingForUpdates else { return }
        isCheckingForUpdates = true
        updateCheckMessage = L10n.tr("settings.update.checking")
        latestReleaseURL = nil
        Task { @MainActor in
            let result = await UpdateChecker.checkForUpdates()
            isCheckingForUpdates = false
            switch result {
            case .upToDate(let current, let latest):
                updateCheckMessage = L10n.format("settings.update.up_to_date", current, latest.version)
            case .updateAvailable(let current, let latest):
                updateCheckMessage = L10n.format("settings.update.available", latest.version, current)
                latestReleaseURL = latest.htmlURL
                RelocTheme.hapticSuccess()
            case .noRelease(let current):
                updateCheckMessage = L10n.format("settings.update.no_release", current)
            case .failed(let detail):
                updateCheckMessage = L10n.format("settings.update.failed", detail)
            }
        }
    }
}

/// In-app usage guide (NepetaDev/Relocate / CatLoc idea: guide entry in About).
struct UsageGuideView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    guideRow(icon: "mappin.and.ellipse", titleKey: "guide.step1.title", bodyKey: "guide.step1.body")
                    guideRow(icon: "play.circle.fill", titleKey: "guide.step2.title", bodyKey: "guide.step2.body")
                    guideRow(icon: "pip.fill", titleKey: "guide.step3.title", bodyKey: "guide.step3.body")
                    guideRow(icon: "wifi.slash", titleKey: "guide.step4.title", bodyKey: "guide.step4.body")
                    guideRow(icon: "stop.circle.fill", titleKey: "guide.step5.title", bodyKey: "guide.step5.body")
                } header: {
                    Text(L10n.tr("settings.about.guide.title"))
                } footer: {
                    Text(L10n.tr("guide.footer"))
                }
            }
            .navigationTitle(L10n.tr("settings.about.guide.title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.tr("common.close")) { dismiss() }
                }
            }
        }
    }

    private func guideRow(icon: String, titleKey: String, bodyKey: String) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 3) {
                Text(L10n.tr(titleKey))
                    .font(.subheadline.weight(.semibold))
                Text(L10n.tr(bodyKey))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } icon: {
            SettingsIconBadge(systemName: icon, color: RelocTheme.accent)
        }
        .padding(.vertical, 2)
    }
}

// build retry
