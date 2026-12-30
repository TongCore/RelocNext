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
                .onChange(of: replies.count + pending.count) { _, _ in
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
        .onChange(of: photoItem) { _, item in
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
                            .resizable()
                            .scaledToFit()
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
                .background(Color.accentColor.opacity(p.failed ? 0.55 : 1))
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                HStack(spacing: 8) {
                    if p.failed {
                        Button("重试") {
                            Task { await retry(p) }
                        }
                        .font(.caption2)
                    } else {
                        ProgressView().controlSize(.mini)
                        Text("发送中…").font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private var inputBar: some View {
        VStack(spacing: 0) {
            Divider()
            if closed {
                Text("工单已关闭，无法继续回复")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(12)
                    .background(Color(.secondarySystemGroupedBackground))
            } else {
                HStack(alignment: .bottom, spacing: 10) {
                    Menu {
                        Button {
                            draft = (draft.isEmpty ? "" : draft + "\n\n") + "【诊断】\n" + (viewModel?.diagnosticSummaryText() ?? "（无）")
                        } label: { Label("附带诊断", systemImage: "stethoscope") }
                        Button {
                            showingPhotoPicker = true
                        } label: { Label("选图", systemImage: "photo") }
                        Button {
                            draft = (draft.isEmpty ? "" : draft + "\n\n") + "【最近错误】\n" + (viewModel?.recentErrorBlock() ?? "（无）")
                        } label: { Label("附带最近错误", systemImage: "exclamationmark.triangle") }
                    } label: {
                        Image(systemName: "plus.circle.fill")
                            .font(.title2)
                            .foregroundStyle(.secondary)
                    }
                    TextField("回复…", text: $draft, axis: .vertical)
                        .lineLimit(1...5)
                        .focused($inputFocused)
                        .padding(10)
                        .background(Color(.secondarySystemGroupedBackground))
                        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    Button {
                        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !text.isEmpty else { return }
                        draft = ""
                        Task { await enqueue(text: text, imageData: nil) }
                    } label: {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.title)
                    }
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color(.systemBackground))
            }
        }
    }

    private func enqueue(text: String, imageData: Data?) async {
        let pendingMsg = PendingMessage(text: text, imageData: imageData)
        pending.append(pendingMsg)
        await sendPending(pendingMsg)
    }

    private func retry(_ p: PendingMessage) async {
        if let idx = pending.firstIndex(where: { $0.id == p.id }) {
            pending[idx].failed = false
        }
        await sendPending(p)
    }

    private func sendPending(_ p: PendingMessage) async {
        struct Resp: Codable {
            struct DataBox: Codable { var ok: Bool? }
            var data: DataBox?
            var ok: Bool?
        }
        var req = URLRequest(url: URL(string: "https://xn--1lqq7iexp1vp.com/dy/ticket/user-reply")!)
        req.httpMethod = "POST"
        let boundary = "Boundary-\(UUID().uuidString)"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        var body = Data()
        func append(_ s: String) { body.append(Data(s.utf8)) }
        append("--\(boundary)\r\n")
        append("Content-Disposition: form-data; name=\"id\"\r\n\r\n")
        append("\(ticket.id.uuidString)\r\n")
        append("--\(boundary)\r\n")
        append("Content-Disposition: form-data; name=\"reply\"\r\n\r\n")
        append("\(p.text)\r\n")
        if let imageData = p.imageData {
            append("--\(boundary)\r\n")
            append("Content-Disposition: form-data; name=\"image\"; filename=\"photo.jpg\"\r\n")
            append("Content-Type: image/jpeg\r\n\r\n")
            body.append(imageData)
            append("\r\n")
        }
        append("--\(boundary)--\r\n")
        req.httpBody = body
        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            if (200..<300).contains(code) {
                pending.removeAll { $0.id == p.id }
                await loadReplies()
            } else {
                if let idx = pending.firstIndex(where: { $0.id == p.id }) {
                    pending[idx].failed = true
                }
            }
            _ = data
        } catch {
            if let idx = pending.firstIndex(where: { $0.id == p.id }) {
                pending[idx].failed = true
            }
        }
    }

    private func loadReplies() async {
        struct Resp: Codable {
            struct DataBox: Codable {
                var replies: [TicketReply]
                var lastReadAt: String?
                var closed: Bool?
            }
            var data: DataBox
        }
        var comps = URLComponents(string: "https://xn--1lqq7iexp1vp.com/dy/ticket/replies")!
        comps.queryItems = [URLQueryItem(name: "id", value: ticket.id.uuidString)]
        guard let url = comps.url else { return }
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            if let resp = try? JSONDecoder().decode(Resp.self, from: data) {
                replies = resp.data.replies
                lastReadAt = resp.data.lastReadAt ?? ""
                closed = resp.data.closed ?? false
                let authorCount = replies.filter { !isUserSide($0) }.count
                onSeen?(authorCount)
            }
        } catch {}
        loaded = true
    }
}
