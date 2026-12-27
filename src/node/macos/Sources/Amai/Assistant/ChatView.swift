import AmaiModels
import AppKit
import SwiftUI

/// 聊天面板（移植自 Eira 的 ChatView）：顶部标题与上下文提示、消息列表或空状态、等待批准的操作、输入行。
/// 整个面板是一块玻璃（见 ChatWindowController），顶部和底部用渐变保证文字可读。
/// 与 Eira 的差别：没有浏览器页面读取与 P2P 状态；顶部提示显示感知层实际读到的焦点与由谁回答。
struct ChatView: View {
    @Bindable var viewModel: ChatViewModel
    var onOpenSource: (MemorySource) -> Void = { _ in }
    var onOpenSettings: () -> Void = {}
    var onClose: () -> Void = {}

    @State private var showHistory = false

    private static let topScrimFraction: CGFloat = 1.5
    private static let bottomScrimFraction: CGFloat = 0.4
    private static let suggestionChipOpacity: Double = 0.2
    private static let scrollFadeHeight: CGFloat = 24

    var body: some View {
        VStack(spacing: 0) {
            header
            connectionBanner
            if let error = viewModel.errorBanner {
                banner("exclamationmark.triangle.fill", error) {
                    Button { viewModel.errorBanner = nil } label: {
                        Image(systemName: "xmark").font(.system(size: 9, weight: .medium)).foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            content
            ActiveLeases(leases: viewModel.leases) { viewModel.stop($0) }
            ApprovalCards(approvals: viewModel.approvals) { viewModel.decide($0, $1) }
            if viewModel.isArchive {
                archiveFooter
            } else {
                InputCardView(viewModel: viewModel)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(alignment: .top) {
            GeometryReader { geo in
                LinearGradient(colors: [.black.opacity(0.9), .clear], startPoint: .top, endPoint: .bottom)
                    .frame(height: geo.size.height * Self.topScrimFraction)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
            .allowsHitTesting(false)
        }
        .background(alignment: .bottom) {
            GeometryReader { geo in
                LinearGradient(colors: [.clear, .black.opacity(0.72)], startPoint: .top, endPoint: .bottom)
                    .frame(height: geo.size.height * Self.bottomScrimFraction)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            }
            .allowsHitTesting(false)
        }
        .chatCardSurface()
        .background(
            // ⌘N：新建对话。
            Button("") { viewModel.newSession() }
                .keyboardShortcut("n", modifiers: .command)
                .opacity(0)
                .frame(width: 0, height: 0)
        )
        .background(
            // ESC：关闭面板。
            Button("") { onClose() }
                .keyboardShortcut(.escape, modifiers: [])
                .opacity(0)
                .frame(width: 0, height: 0)
        )
    }

    // MARK: - Header

    private var header: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                headerButton("clock.arrow.circlepath", help: String(localized: "查看历史对话")) { showHistory.toggle() }
                    .popover(isPresented: $showHistory, arrowEdge: .top) {
                        HistoryPopover(viewModel: viewModel)
                    }
                headerButton("square.and.pencil", help: String(localized: "新建对话 (⌘N)")) { viewModel.newSession() }
                Text(verbatim: "Amai")
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
                Button {
                    viewModel.isPinned.toggle()
                } label: {
                    Image(systemName: viewModel.isPinned ? "pin.fill" : "pin")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(viewModel.isPinned ? Color.accentColor : Color.secondary)
                        .rotationEffect(.degrees(viewModel.isPinned ? 0 : 30))
                        .frame(width: 22, height: 22)
                        .background(.quaternary.opacity(0.6), in: Circle())
                }
                .buttonStyle(.plain)
                .help(viewModel.isPinned
                      ? String(localized: "已固定：窗口保持打开。点击取消固定，失去焦点时自动关闭。")
                      : String(localized: "失去焦点时自动关闭。点击固定（保持打开直到按 ESC 或关闭）。"))
                headerButton("xmark", help: String(localized: "关闭 (esc)")) { onClose() }
            }
            contextLine
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 8)
    }

    private func headerButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 22, height: 22)
                .background(.quaternary.opacity(0.6), in: Circle())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    /// 一行提示：正在看哪个应用 / 窗口、是否有选区，以及由谁回答。
    @ViewBuilder
    private var contextLine: some View {
        HStack(spacing: 6) {
            if let focus = viewModel.focus, let app = focus.appName {
                Image(systemName: "eye")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 12)
                Text(verbatim: Self.watching(app: app, title: focus.windowTitle, hasSelection: !(focus.selectedText ?? "").isEmpty))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            } else if viewModel.isScreenBlocked {
                Image(systemName: "eye.slash")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.orange)
                Text("当前应用在隐私排除范围内，未读取屏幕")
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if viewModel.setup == nil {
                HStack(spacing: 3) {
                    if viewModel.agent.status == .connecting {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "cloud").font(.system(size: 9))
                    }
                    Text(verbatim: viewModel.agentLabel)
                        .font(.system(size: 10))
                        .lineLimit(1)
                }
                .foregroundStyle(.secondary)
                .help(String(localized: "由 Amai Agent 回答。问题、屏幕上下文和它读到的记忆会发送给它使用的模型服务。"))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    static func watching(app: String, title: String?, hasSelection: Bool) -> String {
        var text = if let title, !title.isEmpty {
            String(localized: "正在看 \(app) · \(title)")
        } else {
            String(localized: "正在看 \(app)")
        }
        if hasSelection { text += String(localized: " · 已选中文字") }
        return text
    }

    /// 连不上 Agent 时一直显示；恢复之后自己消失。
    @ViewBuilder
    private var connectionBanner: some View {
        switch viewModel.agent.status {
        case .offline(let reason):
            banner("wifi.slash", reason) { Button("重试") { viewModel.agent.state.retryNow() }.controlSize(.small) }
        case .needsPairing(let reason):
            banner("lock.trianglebadge.exclamationmark", reason) { Button("打开设置…") { onOpenSettings() }.controlSize(.small) }
        case .notSetUp, .disabled, .connecting, .connected: EmptyView()
        }
    }

    private func banner(_ symbol: String, _ message: String, @ViewBuilder action: () -> some View) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.system(size: 10))
                .foregroundStyle(.orange)
            Text(verbatim: message)
                .font(.system(size: 11))
                .lineLimit(4)
            Spacer()
            action()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background(Color.orange.opacity(0.08))
    }

    /// 旧的内置助手留下的对话不能接着问：Agent 没有它的上下文。
    private var archiveFooter: some View {
        HStack(spacing: 8) {
            Text("这是以前的内置助手留下的对话，只能查看。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Spacer()
            Button("新建对话") { viewModel.newSession() }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 16)
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        let messages = viewModel.messages
        if !messages.isEmpty {
            messageList(messages)
        } else if let setup = viewModel.setup {
            setupState(setup)
        } else if viewModel.isLoading || viewModel.isArchive {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            emptyState
        }
    }

    /// 还没有启用 Amai Agent（或它的执行层还不能用）时的说明。
    private func setupState(_ setup: ChatViewModel.Setup) -> some View {
        VStack(spacing: 12) {
            Spacer(minLength: 24)
            Image(systemName: "sparkles")
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(.tint.opacity(0.85))
            let (title, text) = Self.describe(setup)
            Text(verbatim: title)
                .font(.system(size: 16, weight: .medium))
            Text(verbatim: text)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            HStack(spacing: 10) {
                if setup == .disabled {
                    Button("启用") { Task { await viewModel.agent.setEnabled(true) } }
                        .buttonStyle(.borderedProminent)
                        .disabled(viewModel.agent.isWorking)
                }
                Button("打开设置…") { onOpenSettings() }
            }
            .controlSize(.large)
            Spacer(minLength: 20)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private static func describe(_ setup: ChatViewModel.Setup) -> (title: String, text: String) {
        switch setup {
        case .notSetUp:
            (String(localized: "先设置 Amai Agent"),
             String(localized: "助手由 Amai Agent 驱动：它能看到你正在看的内容、使用你的记忆，并替你完成任务。可以装在这台 Mac 上，也可以连接另一台机器上的。"))
        case .disabled:
            (String(localized: "Amai Agent 已停用"), String(localized: "记录与记忆照常工作。启用之后就能接着用助手。"))
        case .backend(let name):
            (String(localized: "还不能使用 \(AgentModel.name(ofBackend: name))"),
             String(localized: "Amai Agent 用它来思考和执行任务，需要先安装并登录。在设置的「助手」里完成。"))
        }
    }

    private var emptyState: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 24)
            Image(systemName: "sparkles")
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(.tint.opacity(0.85))
                .padding(.bottom, 18)
            Text("有什么想问的？")
                .font(.system(size: 16, weight: .medium))
                .padding(.bottom, 6)
            Text("选一个开始，或直接打字提问。")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
                .padding(.bottom, 22)
            VStack(spacing: 8) {
                ForEach(suggestions(), id: \.prompt) { suggestion in
                    suggestionChip(suggestion)
                }
            }
            .padding(.horizontal, 24)
            Spacer(minLength: 20)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func suggestionChip(_ suggestion: Suggestion) -> some View {
        Button {
            viewModel.input = suggestion.prompt
            viewModel.send()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: suggestion.icon)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 16)
                Text(verbatim: suggestion.label)
                    .font(.system(size: 13))
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity)
            .background(Color.black.opacity(Self.suggestionChipOpacity), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.08), lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private func messageList(_ messages: [ChatItem]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(messages) { message in
                        MessageBubble(
                            message: message, onOpenSource: onOpenSource,
                            onRegenerate: message.id == messages.last?.id && viewModel.canRegenerate ? { viewModel.regenerate() } : nil
                        )
                        .id(message.id)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
            }
            .scrollContentBackground(.hidden)
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .mask(scrollFadeMask)
            // 出现时不滚动：带动画的滚动会取消上面的起始位置。
            .onChange(of: messages.last) { _, last in
                guard let last else { return }
                withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(last.id, anchor: .bottom) }
            }
        }
        // 换到另一段对话时从它的末尾看起。
        .id(viewModel.currentSessionId)
    }

    private var scrollFadeMask: some View {
        VStack(spacing: 0) {
            LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                .frame(height: Self.scrollFadeHeight)
            Color.black
            LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                .frame(height: Self.scrollFadeHeight)
        }
    }

    // MARK: - Suggestions

    private struct Suggestion {
        let icon: String
        let label: String
        let prompt: String
    }

    /// 有选区时建议针对选区，否则建议针对屏幕与记忆。
    private func suggestions() -> [Suggestion] {
        if !(viewModel.focus?.selectedText ?? "").isEmpty {
            return [
                Suggestion(icon: "character.bubble", label: String(localized: "翻译所选内容"), prompt: String(localized: "请把我选中的内容翻译成中文。")),
                Suggestion(icon: "wand.and.stars", label: String(localized: "润色所选内容"), prompt: String(localized: "请润色我选中的文字：修正语法、错别字和不通顺的地方，保持原来的语言、意思和语气，不添加新内容。只输出润色后的文字。")),
                Suggestion(icon: "questionmark.circle", label: String(localized: "解释所选内容"), prompt: String(localized: "请解释我选中的内容。")),
                Suggestion(icon: "text.alignleft", label: String(localized: "概括所选内容"), prompt: String(localized: "请帮我概括我选中的内容。")),
            ]
        }
        return [
            Suggestion(icon: "text.alignleft", label: String(localized: "概括屏幕上的内容"), prompt: String(localized: "请帮我概括屏幕上正在显示的内容。")),
            Suggestion(icon: "clock", label: String(localized: "我今天做了什么"), prompt: String(localized: "我今天都做了什么？")),
            Suggestion(icon: "list.bullet", label: String(localized: "我最近在忙哪些项目"), prompt: String(localized: "我最近在忙哪些项目？")),
        ]
    }
}
