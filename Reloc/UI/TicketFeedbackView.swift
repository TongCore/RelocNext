import SwiftUI

struct Ticket: Codable, Identifiable {
    var id = UUID()
    var category: String
    var title: String
    var detail: String
    var contact: String
    var createdAt = Date()
}

struct TicketFeedbackView: View {
    @AppStorage("tickets") private var ticketsData = Data()
    @State private var showingForm = false

    private var tickets: [Ticket] {
        (try? JSONDecoder().decode([Ticket].self, from: ticketsData)) ?? []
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
                        TicketDetailView(ticket: ticket)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(ticket.title).font(.headline)
                            Text("\(ticket.category) · \(ticket.createdAt.formatted(date: .abbreviated, time: .shortened))")
                                .font(.caption).foregroundStyle(.secondary)
                            Text(ticket.detail).font(.subheadline).lineLimit(3)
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
        .sheet(isPresented: $showingForm) {
            TicketFormView { ticket in
                var all = tickets
                all.insert(ticket, at: 0)
                ticketsData = (try? JSONEncoder().encode(all)) ?? Data()
                Task {
                    var req = URLRequest(url: URL(string: "https://xn--1lqq7iexp1vp.com/dy/ticket")!)
                    req.httpMethod = "POST"
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    req.httpBody = try? JSONEncoder().encode(ticket)
                    _ = try? await URLSession.shared.data(for: req)
                }
            }
        }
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
                Text("提交后会生成一个「工单号」，之后可以在「意见反馈」列表里继续跟进。")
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
    var id: String { time + reply + (who ?? "") }
    var reply: String
    var time: String
    var who: String?
}

struct TicketDetailView: View {
    let ticket: Ticket
    @State private var replies: [TicketReply] = []
    @State private var loaded = false
    @State private var draft = ""
    @State private var sending = false
    @State private var sendError: String?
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

                        if replies.isEmpty {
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
                        }

                        Color.clear.frame(height: 8).id("chat-bottom")
                    }
                    .padding(.bottom, 8)
                }
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: replies.count) { _ in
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
        .alert("发送失败", isPresented: Binding(
            get: { sendError != nil },
            set: { if !$0 { sendError = nil } }
        )) {
            Button("好", role: .cancel) { sendError = nil }
        } message: {
            Text(sendError ?? "")
        }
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
                Text(mine ? "我" : (r.who?.isEmpty == false ? r.who! : "作者"))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)

                Text(r.reply)
                    .font(.body)
                    .foregroundStyle(mine ? Color.white : Color.primary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(
                        mine
                            ? Color.accentColor
                            : Color(.secondarySystemGroupedBackground)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))

                Text(r.time)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }

            if !mine { Spacer(minLength: 48) }
        }
        .frame(maxWidth: .infinity, alignment: mine ? .trailing : .leading)
    }

    private var inputBar: some View {
        HStack(alignment: .bottom, spacing: 10) {
            TextField("回复作者…", text: $draft, axis: .vertical)
                .lineLimit(1...5)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .focused($inputFocused)

            Button {
                Task { await sendReply() }
            } label: {
                if sending {
                    ProgressView()
                        .frame(width: 36, height: 36)
                } else {
                    Image(systemName: "paperplane.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                        .background(Color.accentColor, in: Circle())
                }
            }
            .disabled(sending || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private func sendReply() async {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !sending else { return }
        sending = true
        defer { sending = false }
        do {
            var req = URLRequest(url: URL(string: "https://xn--1lqq7iexp1vp.com/dy/ticket/user-reply")!)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: [
                "id": ticket.id.uuidString,
                "reply": text,
            ])
            let (_, response) = try await URLSession.shared.data(for: req)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(code) else {
                sendError = "服务器返回 \(code)"
                return
            }
            draft = ""
            inputFocused = false
            await loadReplies()
        } catch {
            sendError = error.localizedDescription
        }
    }

    private func loadReplies() async {
        struct Resp: Codable {
            struct DataBox: Codable { var replies: [TicketReply] }
            var data: DataBox
        }
        var comps = URLComponents(string: "https://xn--1lqq7iexp1vp.com/dy/ticket/replies")!
        comps.queryItems = [URLQueryItem(name: "id", value: ticket.id.uuidString)]
        if let url = comps.url,
           let (data, _) = try? await URLSession.shared.data(from: url),
           let resp = try? JSONDecoder().decode(Resp.self, from: data) {
            replies = resp.data.replies
        }
        loaded = true
    }
}

// retry 2135
