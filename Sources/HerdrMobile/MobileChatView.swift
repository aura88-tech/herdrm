import HerdrKit
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// An agent on the phone: Chat (the default) or its live Terminal. Real work
/// happens in agents, and a TUI on a narrow screen with a tiny input is hard
/// going, so the chat is how the phone drives the agent; the terminal is one tap away.
struct MobileAgentDetailView: View {
    enum Mode: Hashable {
        case chat
        case terminal
    }

    let transport: MobileTransport
    let agent: AgentInfo
    let title: String
    /// tailcat carries herdr's control plane only, so there is no terminal to attach.
    let terminalAvailable: Bool

    @State private var mode: Mode = .chat
    @StateObject private var chat: MobileAgentChatModel

    /// The device's connection, for the banner over the screen.
    let connection: MobileConnectionState
    let reconnect: () -> Void

    init(transport: MobileTransport, agent: AgentInfo, title: String, terminalAvailable: Bool,
         connection: MobileConnectionState = .idle, reconnect: @escaping () -> Void = {},
         cacheKey: String? = nil, chat: MobileAgentChatModel? = nil) {
        self.transport = transport
        self.connection = connection
        self.reconnect = reconnect
        self.agent = agent
        self.title = title
        self.terminalAvailable = terminalAvailable
        _chat = StateObject(wrappedValue: chat ?? MobileAgentChatModel(transport: transport, agent: agent, cacheKey: cacheKey))
    }

    var body: some View {
        Group {
            switch mode {
            case .chat:
                MobileChatView(model: chat, title: title, openTerminal: { mode = .terminal })
            case .terminal:
                if terminalAvailable {
                    // Attaches with --takeover, so it only runs while this tab is shown.
                    MobileTerminalScreen(transport: transport, target: .agent(paneID: agent.paneID),
                                         paneID: agent.paneID, title: title,
                                         isConnected: connection.isConnected)
                } else {
                    ContentUnavailableView(
                        String(localized: "No Terminal over Tailcat"),
                        systemImage: "terminal",
                        description: Text(String(localized: "This device's tunnel reaches herdr's control plane only. Use an SSH device to attach to a live terminal."))
                    )
                }
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            ConnectionBanner(state: connection, retry: reconnect)
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker(String(localized: "View"), selection: $mode) {
                    Text(String(localized: "Chat")).tag(Mode.chat)
                    Text(String(localized: "Terminal")).tag(Mode.terminal)
                }
                .pickerStyle(.segmented)
                .frame(width: 200)
                .accessibilityLabel(String(localized: "Agent view"))
            }
            // The picker takes the title's place, so the session's name sits with the
            // controls instead of costing a row.
            ToolbarItem(placement: .topBarTrailing) {
                // Tap: the chat's top, tap again: its end.
                Button {
                    if mode == .chat { chat.toggleScrollEdge() }
                } label: {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .frame(maxWidth: 110)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(title)
                .accessibilityHint(String(localized: "Scrolls the chat to the top, then to the end"))
            }
        }
        .onChange(of: agent.status) { _, status in chat.update(status: status) }
    }
}

struct MobileChatView: View {
    @ObservedObject var model: MobileAgentChatModel
    let title: String
    let openTerminal: () -> Void

    @State private var draft = ""
    @FocusState private var composerFocused: Bool
    @State private var pickingDocument = false
    @State private var pickingPhoto = false
    @State private var photoItems: [PhotosPickerItem] = []
    /// A message was sent in this view: the last turn gets a screenful of room, so the
    /// question can sit at the top with the reply below instead of chasing the bottom.
    @State private var pinnedTurn = false
    @State private var viewportHeight: CGFloat = 0
    @State private var scrollPosition = ScrollPosition(edge: .bottom)
    @State private var nearEnd = true
    @State private var followEnd = true

    var body: some View {
        VStack(spacing: 0) {
            statusBar
            content
        }
        .background(Color(.systemGroupedBackground))
        .safeAreaInset(edge: .bottom, spacing: 0) { bottomBar }
        .onAppear { model.start() }
        .onDisappear { model.stop() }
    }

    private var statusBar: some View {
        let model = self.model
        let interrupt: (() -> Void)? = model.status == .working ? { model.interrupt() } : nil
        return ChatStatusBar(status: model.status, agentName: model.kind?.displayName, onInterrupt: interrupt)
    }

    private var bottomBar: some View {
        VStack(spacing: 0) {
            if let notice = model.notice {
                NoticeBanner(text: notice) { model.notice = nil }
            }
            choiceCard
            composer
        }
        .animation(.snappy, value: model.choice?.fingerprint)
    }

    @ViewBuilder
    private var choiceCard: some View {
        if let choice = model.choice, model.kind != nil {
            let model = self.model
            ChoiceCard(
                choice: choice,
                pendingCall: model.pendingToolCall,
                answering: model.answering,
                onChoose: { option, text in model.choose(option, text: text) },
                onSubmit: { model.submit() },
                onCancel: { model.cancelChoice() },
                openTerminal: openTerminal
            )
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    @ViewBuilder
    private var content: some View {
        switch model.availability {
        case .ready:
            transcript
        case .loading:
            ProgressView(String(localized: "Loading conversation…"))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        default:
            fallback
        }
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            transcriptScroll
                .onChange(of: model.scrollRequest) { _, request in
                    guard let request else { return }
                    switch request.edge {
                    case .top: scrollPosition.scrollTo(edge: .top)
                    case .bottom: scrollPosition.scrollTo(edge: .bottom)
                    case .question:
                        pinnedTurn = true
                        // Once the room under the question exists, and again after layout settles.
                        Task { @MainActor in
                            await Task.yield()
                            proxy.scrollTo("turn", anchor: .top)
                            try? await Task.sleep(for: .milliseconds(250))
                            proxy.scrollTo("turn", anchor: .top)
                        }
                    }
                }
        }
        .overlay(alignment: .top) {
            if model.isCatchingUp {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(String(localized: "Updating…")).font(.caption)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(.regularMaterial, in: Capsule())
                .padding(.top, 8)
                .transition(.opacity)
            }
        }
        .animation(.default, value: model.isCatchingUp)
    }

    /// Where the last turn starts: its question, or (while one is being sent) the end.
    private var turnStart: Int {
        if !model.outgoing.isEmpty { return model.items.count }
        return model.items.lastIndex { item in
            if case .user = item.content { return true }
            return false
        } ?? model.items.count
    }

    private var transcriptScroll: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                if model.items.isEmpty && model.outgoing.isEmpty {
                    Text(String(localized: "No messages yet. Send the agent a prompt below."))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 40)
                }
                let split = turnStart
                ForEach(model.items[..<split]) { item in
                    ChatRow(item: item, agentName: model.kind?.displayName ?? "")
                        .id(item.id)
                }
                // The last question and what follows it: with room for a screenful once a
                // message was sent here, so scrolling to it puts the question at the top.
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(model.items[split...]) { item in
                        ChatRow(item: item, agentName: model.kind?.displayName ?? "")
                            .id(item.id)
                    }
                    ForEach(Array(model.outgoing.enumerated()), id: \.offset) { _, text in
                        UserBubble(text: text, attachments: 0, sending: true)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: pinnedTurn ? max(0, viewportHeight - 24) : 0,
                       alignment: .topLeading)
                .id("turn")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
        }
        .scrollPosition($scrollPosition)
        // Opens at the end, then the position only changes when the user or a send moves it:
        // the keyboard going away must not shift the line at the top of the screen.
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .defaultScrollAnchor(.top, for: .sizeChanges)
        .onScrollGeometryChange(for: Bool.self) { geometry in
            geometry.contentOffset.y + geometry.containerSize.height >= geometry.contentSize.height - 60
        } action: { _, near in nearEnd = near }
        .onScrollPhaseChange { _, phase in
            if phase == .idle { followEnd = nearEnd }
        }
        // New messages follow along only while the reader is at the end and no question is pinned.
        .onChange(of: model.items.count) { _, _ in
            if followEnd && !pinnedTurn { scrollPosition.scrollTo(edge: .bottom) }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { viewportHeight = $0 }
        .scrollDismissesKeyboard(.interactively)
        // Simultaneous, so taps still reach choice buttons and text selection.
        .simultaneousGesture(TapGesture().onEnded { composerFocused = false })
    }

    private var fallback: some View {
        let (heading, detail): (String, String) = {
            switch model.availability {
            case .unsupportedAgent:
                return (String(localized: "Chat isn't available for this agent"),
                        String(localized: "Herdrm can show Claude Code and Codex conversations. Use the terminal for this one."))
            case .noSession:
                return (String(localized: "No conversation to show yet"),
                        String(localized: "herdr hasn't reported this agent's session. Its official herdr integration reports it once the agent starts a conversation."))
            case .noShell:
                return (String(localized: "Conversation needs SSH"),
                        String(localized: "Reading the conversation needs a shell on the device. Choices and prompts still work here."))
            case .missing:
                return (String(localized: "Conversation not found"),
                        String(localized: "The agent's transcript isn't on this device yet."))
            case .failed(let reason):
                return (String(localized: "Couldn't read the conversation"), reason)
            case .ready, .loading:
                return ("", "")
            }
        }()
        return ContentUnavailableView {
            Label(heading, systemImage: "bubble.left.and.text.bubble.right")
        } description: {
            Text(detail)
        } actions: {
            Button(String(localized: "Open Terminal"), action: openTerminal)
                .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var canSend: Bool {
        if model.isUploading { return false }
        return !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || model.attachments.contains { $0.path != nil }
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !model.attachments.isEmpty {
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(model.attachments) { attachment in
                            AttachmentChip(attachment: attachment, remove: { model.removeAttachment(attachment.id) })
                        }
                    }
                }
                .frame(maxHeight: min(CGFloat(model.attachments.count) * 46, 140))
            }
            composerRow
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 8)
        .background(.bar)
        .fileImporter(isPresented: $pickingDocument, allowedContentTypes: [.pdf],
                      allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { urls.forEach { model.attach(fileAt: $0) } }
        }
        .photosPicker(isPresented: $pickingPhoto, selection: $photoItems,
                      maxSelectionCount: MobileAgentChatModel.maxAttachments, matching: .images)
        .onChange(of: photoItems) { _, items in
            guard !items.isEmpty else { return }
            items.forEach { model.attach(photo: $0) }
            photoItems = []
        }
    }

    private var composerRow: some View {
        HStack(alignment: .bottom, spacing: 8) {
            if model.canAttach {
                // Documents and photos; the camera joins this menu later.
                Menu {
                    Button(String(localized: "Document"), systemImage: "doc") { pickingDocument = true }
                    Button(String(localized: "Photo Library"), systemImage: "photo") { pickingPhoto = true }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 36, height: 36)
                        .background(Color(.secondarySystemGroupedBackground), in: Circle())
                        .overlay(Circle().stroke(Color(.separator).opacity(0.6), lineWidth: 0.5))
                }
                .accessibilityLabel(String(localized: "Attach"))
                .accessibilityHint(String(localized: "Choose a file to send to the agent."))
            }
            TextField(String(localized: "Message the agent…"), text: $draft, axis: .vertical)
                .lineLimit(1...6)
                .focused($composerFocused)
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20))
                .overlay(RoundedRectangle(cornerRadius: 20).stroke(Color(.separator).opacity(0.6), lineWidth: 0.5))
                .accessibilityLabel(String(localized: "Message"))
            Button {
                model.sendPrompt(draft)
                draft = ""
            } label: {
                Image(systemName: "arrow.up")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(canSend ? Color.accentColor : Color(.systemGray3), in: Circle())
            }
            .disabled(!canSend)
            .accessibilityLabel(String(localized: "Send message"))
        }
    }
}

/// The file waiting to go out with the next message.
private struct AttachmentChip: View {
    let attachment: ChatAttachment
    let remove: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            switch attachment.state {
            case .uploading: ProgressView().controlSize(.small)
            case .ready: Image(systemName: "paperclip").foregroundStyle(.secondary)
            case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(attachment.name).font(.footnote.weight(.medium)).lineLimit(1).truncationMode(.middle)
                if case .failed(let reason) = attachment.state {
                    Text(reason).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            Spacer(minLength: 4)
            Button(action: remove) {
                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
            }
            .accessibilityLabel(String(localized: "Remove attachment"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .contain)
    }
}

// MARK: - Status

private struct ChatStatusBar: View {
    let status: AgentStatus
    let agentName: String?
    let onInterrupt: (() -> Void)?

    var body: some View {
        HStack(spacing: 8) {
            indicator
            Text(label)
                .font(.footnote.weight(.medium))
                .foregroundStyle(tint)
            Spacer()
            if let onInterrupt {
                Button(String(localized: "Stop"), systemImage: "stop.fill", action: onInterrupt)
                    .labelStyle(.titleAndIcon)
                    .font(.footnote.weight(.semibold))
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .tint(.secondary)
                    .accessibilityLabel(String(localized: "Stop the agent"))
                    .accessibilityHint(String(localized: "Sends Escape to interrupt the current turn."))
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private var indicator: some View {
        switch status {
        case .working: ProgressView().controlSize(.mini)
        case .blocked: Image(systemName: "hand.raised.fill").foregroundStyle(.orange).font(.footnote)
        case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).font(.footnote)
        case .idle, .unknown: Circle().fill(Color(.systemGray3)).frame(width: 8, height: 8)
        }
    }

    private var label: String {
        let name = agentName ?? String(localized: "Agent")
        switch status {
        case .working: return String(localized: "\(name) is working…")
        case .blocked: return String(localized: "\(name) needs your input")
        case .done: return String(localized: "\(name) finished")
        case .idle: return String(localized: "\(name) is idle")
        case .unknown: return name
        }
    }

    private var tint: Color {
        switch status {
        case .blocked: return .orange
        default: return .secondary
        }
    }
}

private struct NoticeBanner: View {
    let text: String
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
            Text(text).font(.footnote)
            Spacer(minLength: 0)
            Button(action: dismiss) {
                Image(systemName: "xmark").font(.caption.weight(.bold)).foregroundStyle(.secondary)
            }
            .accessibilityLabel(String(localized: "Dismiss"))
        }
        .padding(10)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal, 12)
        .padding(.top, 6)
    }
}

// MARK: - Rows

private struct ChatRow: View {
    let item: AgentChatItem
    let agentName: String

    var body: some View {
        switch item.content {
        case .user(let text, let attachments):
            UserBubble(text: text, attachments: attachments, sending: false)
        case .assistant(let text):
            AssistantText(text: text)
                .accessibilityElement(children: .combine)
                .accessibilityLabel(String(localized: "\(agentName): \(text)"))
        case .tool(let call):
            switch call.special {
            case .questions(let questions): QuestionsCard(call: call, questions: questions)
            case .plan(let plan): PlanCard(call: call, plan: plan)
            case nil: ToolCallRow(call: call)
            }
        case .notice(let text):
            HStack {
                Spacer()
                Text(text)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Color(.tertiarySystemFill), in: Capsule())
                Spacer()
            }
            .padding(.vertical, 4)
        }
    }
}

private struct UserBubble: View {
    let text: String
    let attachments: Int
    let sending: Bool

    var body: some View {
        HStack {
            Spacer(minLength: 48)
            VStack(alignment: .trailing, spacing: 4) {
                if !text.isEmpty {
                    Text(text)
                        .font(.body)
                        .foregroundStyle(.white)
                        .textSelection(.enabled)
                }
                if attachments > 0 {
                    Label(String(localized: "\(attachments) attachment(s)"), systemImage: "paperclip")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.85))
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(Color.accentColor, in: BubbleShape())
            .opacity(sending ? 0.6 : 1)
        }
        .padding(.top, 6)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(sending
            ? String(localized: "You, sending: \(text)")
            : String(localized: "You: \(text)"))
    }
}

/// A rounded bubble with a tighter bottom-trailing corner.
private struct BubbleShape: Shape {
    func path(in rect: CGRect) -> Path {
        UnevenRoundedRectangle(cornerRadii: .init(topLeading: 18, bottomLeading: 18, bottomTrailing: 6, topTrailing: 18))
            .path(in: rect)
    }
}

/// An agent's message: paragraphs, headings, code, lists, quotes and tables
/// (see `MarkdownBlocksView`), with inline markdown inside them.
private struct AssistantText: View {
    let text: String

    var body: some View {
        MarkdownBlocksView(blocks: MarkdownBlock.parse(text))
    }
}

private struct ToolCallRow: View {
    let call: AgentChatToolCall
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.snappy) { expanded.toggle() }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: ToolGlyph.symbol(for: call.name))
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(ToolGlyph.title(for: call.name))
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.primary)
                        if let summary = call.summary {
                            Text(summary)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    Spacer(minLength: 4)
                    ToolStateMark(state: call.state)
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(accessibilityTitle)
            .accessibilityValue(expanded ? String(localized: "Expanded") : String(localized: "Collapsed"))
            .accessibilityHint(String(localized: "Shows the tool's input and result."))

            if expanded {
                VStack(alignment: .leading, spacing: 8) {
                    if let input = call.input {
                        CodePane(title: String(localized: "Input"), text: input)
                    }
                    if let result = call.result {
                        CodePane(title: String(localized: "Result"), text: result)
                    }
                    if call.input == nil && call.result == nil {
                        Text(String(localized: "No details")).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 10)
            }
        }
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
    }

    private var accessibilityTitle: String {
        let state: String = switch call.state {
        case .pending: String(localized: "running")
        case .succeeded: String(localized: "done")
        case .failed: String(localized: "failed")
        case .rejected: String(localized: "declined")
        }
        return "\(ToolGlyph.title(for: call.name)), \(call.summary ?? ""), \(state)"
    }
}

private struct CodePane: View {
    let title: String
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption2.weight(.semibold)).foregroundStyle(.secondary).textCase(.uppercase)
            ScrollView(.horizontal, showsIndicators: false) {
                Text(text)
                    .font(.system(size: 11.5, design: .monospaced))
                    .lineLimit(40)
                    .textSelection(.enabled)
                    .padding(8)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 8))
        }
    }
}

private struct ToolStateMark: View {
    let state: AgentChatToolCall.State

    var body: some View {
        switch state {
        case .pending: ProgressView().controlSize(.mini)
        case .succeeded: Image(systemName: "checkmark").font(.caption.weight(.bold)).foregroundStyle(.green)
        case .failed: Image(systemName: "xmark").font(.caption.weight(.bold)).foregroundStyle(.red)
        case .rejected: Image(systemName: "hand.raised.slash").font(.caption.weight(.semibold)).foregroundStyle(.orange)
        }
    }
}

enum ToolGlyph {
    static func symbol(for name: String) -> String {
        switch name.lowercased() {
        case "bash", "shell", "exec", "exec_command", "local_shell", "bashoutput", "killshell": return "terminal"
        case "read", "notebookread": return "doc.text"
        case "edit", "multiedit", "notebookedit", "apply_patch": return "pencil"
        case "write": return "square.and.pencil"
        case "grep", "glob", "toolsearch": return "magnifyingglass"
        case "webfetch", "websearch", "web_search": return "globe"
        case "agent", "task": return "person.2"
        case "todowrite", "taskcreate", "taskupdate", "update_plan": return "checklist"
        case "skill": return "wand.and.stars"
        default: return name.hasPrefix("mcp__") ? "puzzlepiece.extension" : "wrench.and.screwdriver"
        }
    }

    /// `mcp__server__tool` reads as "server · tool".
    static func title(for name: String) -> String {
        guard name.hasPrefix("mcp__") else { return name }
        let parts = name.dropFirst(5).components(separatedBy: "__")
        return parts.joined(separator: " · ")
    }
}

private struct QuestionsCard: View {
    let call: AgentChatToolCall
    let questions: [AgentChatQuestion]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(String(localized: "Question"), systemImage: "questionmark.bubble")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            ForEach(Array(questions.enumerated()), id: \.offset) { _, question in
                VStack(alignment: .leading, spacing: 6) {
                    Text(question.question).font(.subheadline.weight(.semibold))
                    if let answer = call.answers[question.question] {
                        Label(answer, systemImage: "checkmark.circle.fill")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(Color.accentColor)
                    } else {
                        Text(question.options.map(\.label).joined(separator: " · "))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityElement(children: .combine)
            }
            if call.state == .rejected {
                Text(String(localized: "Dismissed")).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
    }
}

private struct PlanCard: View {
    let call: AgentChatToolCall
    let plan: String
    @State private var expanded = true

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.snappy) { expanded.toggle() }
            } label: {
                HStack {
                    Label(String(localized: "Plan"), systemImage: "list.bullet.clipboard")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(stateLabel).font(.caption).foregroundStyle(.secondary)
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(localized: "Plan, \(stateLabel)"))
            .accessibilityValue(expanded ? String(localized: "Expanded") : String(localized: "Collapsed"))
            if expanded {
                AssistantText(text: plan)
            }
        }
        .padding(12)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.accentColor.opacity(0.35), lineWidth: 1))
    }

    private var stateLabel: String {
        switch call.state {
        case .pending: return String(localized: "Awaiting approval")
        case .succeeded: return String(localized: "Approved")
        case .rejected, .failed: return String(localized: "Not approved")
        }
    }
}

// MARK: - Choice card

/// The question the agent is blocked on, with one button per option. Tapping
/// sends the keys its TUI expects; options that take words open a text field.
private struct ChoiceCard: View {
    let choice: AgentPendingChoice
    let pendingCall: AgentChatToolCall?
    let answering: MobileAgentChatModel.Answering?
    let onChoose: (AgentPendingChoice.Option, String?) -> Void
    let onSubmit: () -> Void
    let onCancel: () -> Void
    let openTerminal: () -> Void

    @State private var textOption: Int?
    @State private var text = ""
    @State private var showContext = false
    @FocusState private var textFocused: Bool

    private var busy: Bool { answering != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // The status bar above already says the agent needs input.
            if case .waiting = answering {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text(String(localized: "Sent"))
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            }

            Text(choice.question.isEmpty ? String(localized: "The agent is waiting for your choice.") : choice.question)
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)

            if let detail = contextText {
                Button {
                    withAnimation(.snappy) { showContext.toggle() }
                } label: {
                    Text(detail)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(showContext ? 30 : 3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                        .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(String(localized: "Details: \(detail)"))
                .accessibilityValue(showContext ? String(localized: "Expanded") : String(localized: "Collapsed"))
            }

            // A ScrollView takes all the height it is offered, so only long
            // lists get one.
            if choice.options.count > 5 || choice.options.contains(where: { $0.detail != nil && choice.options.count > 3 }) {
                ScrollView {
                    optionList
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: 300)
            } else {
                optionList
            }

            HStack(spacing: 10) {
                if choice.isMultiSelect {
                    Button(choice.submitLabel ?? String(localized: "Submit"), action: onSubmit)
                        .buttonStyle(.borderedProminent)
                        .disabled(busy)
                        .accessibilityLabel(String(localized: "Submit the selected options"))
                }
                if choice.canCancel {
                    Button(String(localized: "Dismiss"), role: .cancel, action: onCancel)
                        .buttonStyle(.bordered)
                        .disabled(busy)
                        .accessibilityLabel(String(localized: "Dismiss the question"))
                        .accessibilityHint(String(localized: "Sends Escape to the agent."))
                }
                Spacer()
                Button(String(localized: "Terminal"), systemImage: "terminal", action: openTerminal)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.bordered)
                    .accessibilityLabel(String(localized: "Open the terminal"))
            }
            .controlSize(.small)
        }
        .padding(14)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color.orange.opacity(0.45), lineWidth: 1))
        .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
        .padding(.horizontal, 10)
        .padding(.top, 8)
        .onChange(of: choice.fingerprint) { _, _ in
            textOption = nil
            text = ""
        }
    }

    private var optionList: some View {
        VStack(spacing: 6) {
            ForEach(choice.options) { option in
                optionRow(option)
            }
        }
    }

    /// The transcript's view of what is asked (the full command) beats the
    /// few screen lines above the question.
    private var contextText: String? {
        if let call = pendingCall, call.special == nil, let input = call.input, !input.isEmpty {
            return input
        }
        let lines = choice.context.filter { !$0.isEmpty }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    @ViewBuilder
    private func optionRow(_ option: AgentPendingChoice.Option) -> some View {
        let sending = answering == .sending(option.number)
        VStack(spacing: 6) {
            Button {
                if option.acceptsText {
                    textOption = textOption == option.number ? nil : option.number
                    textFocused = textOption != nil
                } else {
                    onChoose(option, nil)
                }
            } label: {
                HStack(alignment: .top, spacing: 10) {
                    badge(option)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(option.label)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                            .multilineTextAlignment(.leading)
                        if let detail = option.detail {
                            Text(detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.leading)
                        }
                    }
                    Spacer(minLength: 0)
                    if sending {
                        ProgressView().controlSize(.small)
                    } else if option.acceptsText {
                        Image(systemName: "text.cursor").foregroundStyle(.secondary).font(.footnote)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12)
                    .stroke(option.isFocused ? Color.accentColor.opacity(0.5) : Color.clear, lineWidth: 1))
                .contentShape(RoundedRectangle(cornerRadius: 12))
            }
            .buttonStyle(.plain)
            .disabled(busy)
            .accessibilityLabel(optionAccessibilityLabel(option))
            .accessibilityValue(option.isChecked.map { $0 ? String(localized: "Selected") : String(localized: "Not selected") } ?? "")
            .accessibilityHint(option.acceptsText
                ? String(localized: "Opens a text field for your answer.")
                : option.isChecked != nil ? String(localized: "Toggles this option.") : String(localized: "Sends this answer to the agent."))

            if textOption == option.number {
                HStack(spacing: 8) {
                    TextField(String(localized: "Your answer…"), text: $text, axis: .vertical)
                        .lineLimit(1...4)
                        .focused($textFocused)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))
                        .accessibilityLabel(String(localized: "Answer for \(option.label)"))
                    Button {
                        onChoose(option, text)
                    } label: {
                        Image(systemName: "arrow.up.circle.fill").font(.system(size: 28))
                    }
                    .disabled(busy || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityLabel(String(localized: "Send answer"))
                }
            }
        }
    }

    @ViewBuilder
    private func badge(_ option: AgentPendingChoice.Option) -> some View {
        if let checked = option.isChecked {
            Image(systemName: checked ? "checkmark.square.fill" : "square")
                .font(.body)
                .foregroundStyle(checked ? Color.accentColor : .secondary)
                .frame(width: 24, height: 24)
        } else {
            Text("\(option.number)")
                .font(.caption.weight(.bold).monospacedDigit())
                .foregroundStyle(option.isFocused ? .white : .secondary)
                .frame(width: 24, height: 24)
                .background(option.isFocused ? Color.accentColor : Color(.tertiarySystemFill), in: Circle())
        }
    }

    private func optionAccessibilityLabel(_ option: AgentPendingChoice.Option) -> String {
        var label = String(localized: "Option \(option.number): \(option.label)")
        if let detail = option.detail { label += ". \(detail)" }
        return label
    }
}

/// A thin strip over a chat or terminal while the device's connection is
/// coming back or has failed, so the screen says what is going on instead of
/// going blank.
private struct ConnectionBanner: View {
    let state: MobileConnectionState
    let retry: () -> Void

    var body: some View {
        switch state {
        case .connecting:
            strip {
                ProgressView().controlSize(.small)
                Text(String(localized: "Reconnecting…"))
            }
        case .failed(let reason):
            strip {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text(reason).lineLimit(2)
                Spacer(minLength: 4)
                Button(String(localized: "Retry"), action: retry)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        case .idle, .connected:
            EmptyView()
        }
    }

    private func strip<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 8, content: content)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.bar)
            .accessibilityElement(children: .combine)
    }
}
