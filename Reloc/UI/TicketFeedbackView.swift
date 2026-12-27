import SwiftUI
import PhotosUI
import Network
import UIKit

struct Ticket: Codable, Identifiable {
    var id = UUID()
    var category: String
    var title: String
    var detail: String
    var contact: String
    var createdAt = Date()
}

enum TicketDeviceInfo {
    static var modelIdentifier: String {
        var info = utsname()
        uname(&info)
        let mirror = Mirror(reflecting: info.machine)
        var chars: [UInt8] = []
        for child in mirror.children {
            if let v = child.value as? Int8, v != 0 {
                chars.append(UInt8(bitPattern: v))
            }
        }
        let id = String(decoding: chars, as: UTF8.self)
        return id.isEmpty ? UIDevice.current.model : id
    }

    private static var cachedNetwork = "未知"
    private static let monitor: NWPathMonitor = {
        let m = NWPathMonitor()
        m.pathUpdateHandler = { path in
            if path.status != .satisfied {
                cachedNetwork = "无网络"
            } else if path.usesInterfaceType(.wifi) {
                cachedNetwork = "WiFi"
            } else if path.usesInterfaceType(.cellular) {
                cachedNetwork = "蜂窝"
            } else {
                cachedNetwork = "其他"
            }
        }
        m.start(queue: DispatchQueue(label: "ticket.network"))
        return m
    }()

    static var payload: [String: String] {
        _ = monitor
        UIDevice.current.isBatteryMonitoringEnabled = true
        let level = UIDevice.current.batteryLevel
        let battery = level >= 0 ? "\(Int(level * 100))%" : "未知"
        let screen = UIScreen.main
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
        return [
            "app": "\(version) (\(build))",
            "ios": UIDevice.current.systemVersion,
            "system": UIDevice.current.systemName,
            "model": modelIdentifier,
            "locale": Locale.current.identifier,
            "battery": battery,
            "lowPower": ProcessInfo.processInfo.isLowPowerModeEnabled ? "是" : "否",
            "network": cachedNetwork,
            "screen": "\(Int(screen.bounds.width))x\(Int(screen.bounds.height)) @\(Int(screen.scale))x",
            "timezone": TimeZone.current.identifier,
        ]
    }

    static var summary: String {
        let p = payload
        return "App \(p["app"] ?? "") · \(p["system"] ?? "iOS") \(p["ios"] ?? "") · \(p["model"] ?? "") · 电量 \(p["battery"] ?? "") · \(p["network"] ?? "") · \(p["screen"] ?? "") · \(p["timezone"] ?? "")"
    }
}

struct TicketFeedbackView: View {
    var viewModel: RelocViewModel? = nil
    @AppStorage("tickets") private var ticketsData = Data()
    @AppStorage("ticketSeenAuthorCount") private var seenData = Data()
    @State private var showingForm = false
    @State private var unreadIds: Set<String> = []

    private var tickets: [Ticket] {
        (try? JSONDecoder().decode([Ticket].self, from: ticketsData)) ?? []
    }

    private var seenCounts: [String: Int] {
        (try? JSONDecoder().decode([String: Int].self, from: seenData)) ?? [:]
    }

    var body: some View {
        VStack {
            if tickets.isEmpty {
                VStack(spacing: 16) {
                    Image(systemName: "envelope.open")
                        .font(.system(size: 56))
                        .foregroundStyle(.secondary)
                    Text("还没有提交过工单").font(.title3.bold())
                    Text("点右上角「+」提交你的第一条反馈；我们会在看到之后尽快回复。")
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                    Button {
                        showingForm = true
                    } label: {
                        Label("提交反馈", systemImage: "plus")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                }
                .padding(24)
            } else {
                List(tickets) { ticket in
                    NavigationLink {
                        TicketDetailView(ticket: ticket, viewModel: viewModel) { authorCount in
                            var seen = seenCounts
                            seen[ticket.id.uuidString] = authorCount
                            seenData = (try? JSONEncoder().encode(seen)) ?? Data()
                            unreadIds.remove(ticket.id.uuidString)
                        }
                    } label: {
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(ticket.title).font(.headline)
                                Text("\(ticket.category) · \(ticket.createdAt.formatted(date: .abbreviated, time: .shortened))")
                                    .font(.caption).foregroundStyle(.secondary)
                                Text(ticket.detail).font(.subheadline).lineLimit(3)
                            }
                            Spacer()
                            if unreadIds.contains(ticket.id.uuidString) {
                                Circle().fill(Color.red).frame(width: 10, height: 10)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("工单反馈")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showingForm = true
                } label: {
                    Image(systemName: "plus")
                }
            }
        }
        .task { await refreshUnread() }
        .sheet(isPresented: $showingForm) {
            TicketFormView { ticket in
                var all = tickets
                all.insert(ticket, at: 0)
                ticketsData = (try? JSONEncoder().encode(all)) ?? Data()
                Task {
                    var req = URLRequest(url: URL(string: "https://xn--1lqq7iexp1vp.com/dy/ticket")!)
                    req.httpMethod = "POST"
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    req.httpBody = try? JSONSerialization.data(withJSONObject: [
                        "id": ticket.id.uuidString,
                        "category": ticket.category,
                        "title": ticket.title,
                        "detail": ticket.detail,
                        "contact": ticket.contact,
                        "device": TicketDeviceInfo.payload,
                    ])
                    _ = try? await URLSession.shared.data(for: req)
                }
            }
        }
    }

    private func refreshUnread() async {
        struct Resp: Codable {
            struct DataBox: Codable { var replies: [TicketReply] }
            var data: DataBox
        }
        var unread: Set<String> = []
        let seen = seenCounts
        for ticket in tickets {
            var comps = URLComponents(string: "https://xn--1lqq7iexp1vp.com/dy/ticket/replies")!
            comps.queryItems = [URLQueryItem(name: "id", value: ticket.id.uuidString)]
            guard let url = comps.url,
                  let (data, _) = try? await URLSession.shared.data(from: url),
                  let resp = try? JSONDecoder().decode(Resp.self, from: data) else { continue }
            let authorCount = resp.data.replies.filter { ($0.who ?? "") != "user" }.count
            if authorCount > (seen[ticket.id.uuidString] ?? 0) {
                unread.insert(ticket.id.uuidString)
            }
        }
        unreadIds = unread
    }
}

struct TicketFormView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var category = "问题反馈"
    @State private var title = ""
    @State private var detail = ""
    @State private var contact = ""
    let onSubmit: (Ticket) -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section("分类") {
                    Picker("分类", selection: $category) {
                        Text("问题反馈").tag("问题反馈")
                        Text("功能建议").tag("功能建议")
                        Text("其他").tag("其他")
                    }
                    .pickerStyle(.segmented)
                }
                Section("主题") {
                    TextField("简要说明遇到的问题或建议", text: $title)
                }
                Section("详细描述") {
                    TextEditor(text: $detail)
                        .frame(minHeight: 140)
                }
                Section("联系方式（可选）") {
                    TextField("QQ / Telegram / 邮箱 等，方便跟进", text: $contact)
                }
                Text("提交会自动附带设备信息：\(TicketDeviceInfo.summary)")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .navigationTitle("提交反馈")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("提交") {
                        onSubmit(Ticket(category: category, title: title, detail: detail, contact: contact))
                        dismiss()
                    }
                    .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }
}

struct TicketReply: Codable, Identifiable {
    var id: String { time + reply + (who ?? "") + (image ?? "") }
    var reply: String
    var time: String
    var who: String?
    var image: String?
}

struct PendingMessage: Identifiable {
    let id = UUID()
    var text: String
    var imageData: Data? = nil
    var failed = false
}

struct TicketDetailView: View {
    let ticket: Ticket
    var viewModel: RelocViewModel? = nil
    var onSeen: ((Int) -> Void)? = nil
    @State private var replies: [TicketReply] = []
    @State private var loaded = false
    @State private var draft = ""
    @State private var lastReadAt = ""
    @State private var closed = false
    @State private var pending: [PendingMessage] = []
    @State private var photoItem: PhotosPickerItem? = nil
    @State private var showingPhotoPicker = false
    @FocusState private var inputFocused: Bool

    private func isUserSide(_ reply: TicketReply) -> Bool {
        let who = (reply.who ?? "").lowercased()
        if who.isEmpty { return false }
        if who.contains("author") || who.contains("admin") || who.contains("staff")
            || who.contains("作者") || who.contains("官方") || who.contains("客服") {
            return false
        }
        if who.contains("user") || who.contains("用户") || who.contains("me") || who.contains("我") {
            return true
        }
        return false
    }

    private var lastUserReplyId: String? {
        replies.last(where: { isUserSide($0) })?.id
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ticketHeader
                            .padding(.horizontal, 16)
                            .padding(.top, 8)

                        Divider().padding(.horizontal, 16)

                        Text("对话")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 16)

                        if replies.isEmpty && pending.isEmpty {
                            Text(loaded ? "还没有消息，在下方回复作者。" : "加载中…")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 24)
                        } else {
                            ForEach(replies) { r in
                                chatBubble(r)
                                    .id(r.id)
                                    .padding(.horizontal, 12)
                            }
                            ForEach(pending) { p in
                                pendingBubble(p)
                                    .padding(.horizontal, 12)
                            }
                        }

                        if closed {
                            Text("工单已关闭")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                        }

                        Color.clear.frame(height: 8).id("chat-bottom")
                    }
                    .padding(.bottom, 8)
                }
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: replies.count + pending.count) { _ in
                    withAnimation(.easeOut(duration: 0.2)) {
                        proxy.scrollTo("chat-bottom", anchor: .bottom)
                    }
                }
            }

            inputBar
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("工单详情")
        .navigationBarTitleDisplayMode(.inline)
        .task { await loadReplies() }
        .refreshable { await loadReplies() }
        .photosPicker(isPresented: $showingPhotoPicker, selection: $photoItem, matching: .images)
        .onChange(of: photoItem) { item in
            guard let item else { return }
            Task {
                if let data = try? await item.loadTransferable(type: Data.self),
                   let image = UIImage(data: data),
                   let jpeg = Self.compressedJPEG(image) {
                    await enqueue(text: draft.trimmingCharacters(in: .whitespacesAndNewlines), imageData: jpeg)
                    draft = ""
                }
                photoItem = nil
            }
        }
    }

    private static func compressedJPEG(_ image: UIImage) -> Data? {
        let maxSide: CGFloat = 1600
        let size = image.size
        let scale = min(1, maxSide / max(size.width, size.height))
        let target = CGSize(width: size.width * scale, height: size.height * scale)
        let renderer = UIGraphicsImageRenderer(size: target)
        let resized = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
        return resized.jpegData(compressionQuality: 0.7)
    }

    private var ticketHeader: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(ticket.title)
                .font(.title3.bold())
            Text("\(ticket.category) · \(ticket.createdAt.formatted(date: .abbreviated, time: .shortened))")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(ticket.detail)
                .font(.subheadline)
                .foregroundStyle(.primary)
            if !ticket.contact.isEmpty {
                Text("联系方式：\(ticket.contact)")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Text(TicketDeviceInfo.summary)
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    @ViewBuilder
    private func chatBubble(_ r: TicketReply) -> some View {
        let mine = isUserSide(r)
        HStack(alignment: .bottom, spacing: 8) {
            if mine { Spacer(minLength: 48) }

            VStack(alignment: mine ? .trailing : .leading, spacing: 4) {
                Text(mine ? "我" : (r.who?.isEmpty == false && r.who != "user" ? r.who! : "作者"))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)

                VStack(alignment: .leading, spacing: 6) {
                    if let image = r.image, !image.isEmpty,
                       let url = URL(string: "https://xn--1lqq7iexp1vp.com" + image) {
                        AsyncImage(url: url) { phase in
                            if let img = phase.image {
                                img.resizable().scaledToFit()
                                    .frame(maxWidth: 220)
                                    .clipShape(RoundedRectangle(cornerRadius: 10))
                            } else {
                                ProgressView().frame(width: 120, height: 80)
                            }
                        }
                    }
                    if !r.reply.isEmpty {
                        Text(r.reply)
                            .font(r.reply.hasPrefix("```") ? .system(.caption, design: .monospaced) : .body)
                    }
                }
                .foregroundStyle(mine ? Color.white : Color.primary)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(
                    mine
                        ? Color.accentColor
                        : Color(.secondarySystemGroupedBackground)
                )
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))

                HStack(spacing: 6) {
                    Text(r.time)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    if mine && r.id == lastUserReplyId && !lastReadAt.isEmpty && r.time <= lastReadAt {
                        Text("已读")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if !mine { Spacer(minLength: 48) }
        }
        .frame(maxWidth: .infinity, alignment: mine ? .trailing : .leading)
    }

    @ViewBuilder
    private func pendingBubble(_ p: PendingMessage) -> some View {
        HStack(alignment: .bottom, spacing: 8) {
            Spacer(minLength: 48)
            VStack(alignment: .trailing, spacing: 4) {
                Text("我")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 6) {
                    if let data = p.imageData, let ui = UIImage(data: data) {
                        Image(uiImage: ui)
                            .resizable().scaledToFit()
                            .frame(maxWidth: 220)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                    if !p.text.isEmpty {
                        Text(p.text).font(.body)
                    }
                }
                .foregroundStyle(Color.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(Color.accentColor.opacity(p.failed ? 0.55 : 0.8))
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                if p.failed {
                    Button("发送失败，点此重试") {
                        Task { await retry(p) }
                    }
                    .font(.caption2)
                    .foregroundStyle(.red)
                } else {
                    Text("发送中…")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    private var inputBar: some View {
        HStack(alignment: .bottom, spacing: 10) {
            Menu {
                Button {
                    Task { await enqueue(text: diagnosticsText(), imageData: nil) }
                } label: {
                    Label("附带诊断", systemImage: "stethoscope")
                }
                Button {
                    Task { await enqueue(text: recentErrorsText(), imageData: nil) }
                } label: {
                    Label("附带最近错误", systemImage: "exclamationmark.triangle")
                }
                Button {
                    showingPhotoPicker = true
                } label: {
                    Label("选图", systemImage: "photo")
                }
            } label: {
                Image(systemName: "plus.circle.fill")
                    .font(.system(size: 30))
                    .foregroundStyle(closed ? Color.secondary : Color.accentColor)
            }
            .disabled(closed)

            TextField(closed ? "工单已关闭" : "回复作者…", text: $draft, axis: .vertical)
                .lineLimit(1...5)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .focused($inputFocused)
                .disabled(closed)

            Button {
                let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                draft = ""
                inputFocused = false
                Task { await enqueue(text: text, imageData: nil) }
            } label: {
                Image(systemName: "paperplane.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(closed ? Color.secondary : Color.accentColor, in: Circle())
            }
            .disabled(closed || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(.bar)
    }

    // MARK: - Diagnostics

    private func sanitized(_ s: String) -> String {
        // 脱敏坐标类数字: 31.915604 / 118.421899 -> **.******
        return s.replacingOccurrences(
            of: #"-?\d{1,3}\.\d{4,}"#,
            with: "**.******",
            options: .regularExpression
        )
    }

    private func recentErrorLines(limit: Int) -> [String] {
        guard let vm = viewModel else { return [] }
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss"
        return vm.events.suffix(200)
            .filter { $0.isError }
            .suffix(limit)
            .map { "\(fmt.string(from: $0.timestamp)) \($0.name) \(sanitized($0.detail))" }
    }

    private func recentErrorsText() -> String {
        let lines = recentErrorLines(limit: 15)
        if lines.isEmpty { return "最近错误：无" }
        return "最近错误：\n```\n" + lines.joined(separator: "\n") + "\n```"
    }

    private func diagnosticsText() -> String {
        var lines: [String] = ["诊断信息", TicketDeviceInfo.summary]
        if let vm = viewModel {
            lines.append("定位运行：\(vm.snapshot.isRunning ? "是" : "否") · 已确认：\(vm.isAccessoryLocationConfirmed ? "是" : "否") · 已认证：\(vm.snapshot.authenticated ? "是" : "否")")
            lines.append("MFi 凭证：导入 \(vm.hasImportedMFiCredentials ? "有" : "无") · 包内 \(vm.hasBundledMFiCredentials ? "有" : "无")")
            if let err = vm.snapshot.lastError, !err.isEmpty {
                lines.append("最后错误：\(sanitized(err))")
            }
        }
        let errors = recentErrorLines(limit: 10)
        if !errors.isEmpty {
            lines.append("最近错误：\n```\n" + errors.joined(separator: "\n") + "\n```")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Sending

    private func enqueue(text: String, imageData: Data?) async {
        guard !closed, !text.isEmpty || imageData != nil else { return }
        let msg = PendingMessage(text: text, imageData: imageData)
        pending.append(msg)
        await attempt(msg)
    }

    private func retry(_ msg: PendingMessage) async {
        if let idx = pending.firstIndex(where: { $0.id == msg.id }) {
            pending[idx].failed = false
        }
        await attempt(msg)
    }

    private func attempt(_ msg: PendingMessage) async {
        do {
            var payload: [String: Any] = [
                "id": ticket.id.uuidString,
                "reply": msg.text,
            ]
            if let data = msg.imageData {
                payload["image_base64"] = data.base64EncodedString()
            }
            var req = URLRequest(url: URL(string: "https://xn--1lqq7iexp1vp.com/dy/ticket/user-reply")!)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: payload)
            let (_, response) = try await URLSession.shared.data(for: req)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(code) else {
                throw NSError(domain: "ticket", code: code)
            }
            pending.removeAll { $0.id == msg.id }
            await loadReplies()
        } catch {
            if let idx = pending.firstIndex(where: { $0.id == msg.id }) {
                pending[idx].failed = true
            }
        }
    }

    private func loadReplies() async {
        struct Resp: Codable {
            struct DataBox: Codable {
                var replies: [TicketReply]
                var last_read_at: String?
                var closed: Bool?
            }
            var data: DataBox
        }
        var comps = URLComponents(string: "https://xn--1lqq7iexp1vp.com/dy/ticket/replies")!
        comps.queryItems = [URLQueryItem(name: "id", value: ticket.id.uuidString)]
        if let url = comps.url,
           let (data, _) = try? await URLSession.shared.data(from: url),
           let resp = try? JSONDecoder().decode(Resp.self, from: data) {
            replies = resp.data.replies
            lastReadAt = resp.data.last_read_at ?? ""
            closed = resp.data.closed ?? false
            onSeen?(replies.filter { ($0.who ?? "") != "user" }.count)
        }
        loaded = true
    }
}

// retry 2232
