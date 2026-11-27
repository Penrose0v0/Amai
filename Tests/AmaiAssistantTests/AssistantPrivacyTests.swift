import AmaiCore
import Foundation
import Testing
@testable import AmaiAssistant

/// 每轮发给助手模型（可能是云端模型）的屏幕上下文中的凭据。
///
/// 回归：选中文字与窗口标题经辅助功能读取，不经过 OCR 路径的脱敏，曾原样发给模型；
/// 打开聊天时还会在读不到选区时经菜单"拷贝"一次（`focusForChatOpening`），用户不一定意识到选区会被带上。
/// 现在 `ContextBuilder.contextBlock` 对所有来自屏幕的文字脱敏。
@Suite("Assistant context privacy")
struct AssistantPrivacyTests {
    private let key = "sk-ant-api03-abcdefghijklmnopqrstuv"

    private func context(selection: String? = nil, title: String? = nil, recentTitle: String? = nil) -> ContextBuilder.LiveContext {
        var context = ContextBuilder.LiveContext(time: Date(timeIntervalSince1970: 1_792_378_800))
        context.focus = FocusSnapshot(appName: "Terminal", bundleId: "com.apple.Terminal", pid: 1, accessibilityGranted: true, capturedAt: context.time)
        context.focus?.selectedText = selection
        context.focus?.windowTitle = title
        if let recentTitle {
            context.recent = [RecentTextState(
                firstSeen: context.time, lastSeen: context.time, appName: "Safari", windowTitle: recentTitle,
                text: "page text", source: .ocr
            )]
        }
        return context
    }

    @Test("ordinary selections and titles are passed through unchanged")
    func ordinaryContext() {
        let block = ContextBuilder(language: "Chinese", timeZone: TimeZone(identifier: "UTC")!)
            .contextBlock(context(selection: "func captureFrame()", title: "ScreenFrameSource.swift — Amai"))
        #expect(block.contains("func captureFrame()") && block.contains("ScreenFrameSource.swift — Amai"))
    }

    @Test("credentials in the selected text are redacted before reaching the model")
    func selectionRedacted() {
        let block = ContextBuilder(language: "Chinese", timeZone: TimeZone(identifier: "UTC")!)
            .contextBlock(context(selection: "export ANTHROPIC_API_KEY=\(key)"))
        #expect(!block.contains(key), "\(block)")
    }

    @Test("credentials in window titles are redacted before reaching the model")
    func titlesRedacted() {
        let title = "dashboard?token=\(key) — Safari"
        let block = ContextBuilder(language: "Chinese", timeZone: TimeZone(identifier: "UTC")!)
            .contextBlock(context(title: title, recentTitle: title))
        #expect(!block.contains(key), "\(block)")
    }
}

/// 外发闸门在助手上的接法（ADR-0015，2026-11-27 确认）：屏幕上下文与检索到的记忆强制做 L4 检测；
/// 用户亲手输入的问题默认也做，用户可以在设置里关掉。
@Suite("Assistant egress gate")
struct AssistantEgressTests {
    private let utc = TimeZone(identifier: "UTC")!
    private let key = "sk-ant-api03-abcdefghijklmnopqrstuv"

    private func context(app: String = "Notes", bundle: String = "com.apple.Notes", screen: String) -> ContextBuilder.LiveContext {
        var context = ContextBuilder.LiveContext(time: Date(timeIntervalSince1970: 1_792_378_800))
        context.focus = FocusSnapshot(appName: app, bundleId: bundle, pid: 1, accessibilityGranted: true, capturedAt: context.time)
        context.screenText = screen
        return context
    }

    @Test("screen lines the local check marks as L4 never reach the model; the rest does")
    func screenLines() {
        let block = ContextBuilder(language: "Chinese", timeZone: utc)
            .contextBlock(context(screen: "周五的会议改到三点\n密码：hunter2\n记得带电脑"))
        #expect(block.contains("周五的会议改到三点") && block.contains("记得带电脑"))
        #expect(!block.contains("hunter2") && block.contains(EgressGate.withheldLine))
    }

    @Test("nothing from a password manager window reaches the model")
    func passwordManager() {
        var live = context(app: "1Password", bundle: "com.1password.1password", screen: "GitHub\nalice@example.com")
        live.focus?.windowTitle = "Personal vault"
        let block = ContextBuilder(language: "Chinese", timeZone: utc).contextBlock(live)
        for leaked in ["GitHub", "alice@example.com", "Personal vault"] { #expect(!block.contains(leaked), "\(leaked)") }
        // "此刻在用密码管理器"这一事实本身不是 L4。
        #expect(block.contains("1Password"))
    }

    @Test("retrieved memory always goes through the check, whatever the user setting")
    func memoryAlwaysScreened() {
        for screensUserInput in [true, false] {
            let builder = ContextBuilder(language: "Chinese", timeZone: utc, screensUserInput: screensUserInput)
            let message = builder.userMessage(
                contextBlock: "<context></context>", memory: "- 正在准备学会发表\n- 银行卡验证码 482913", screenNote: nil, question: "我最近在忙什么？"
            )
            #expect(message.contains("正在准备学会发表") && !message.contains("482913"))
        }
    }

    @Test("the user's own question is checked by default and sent as typed when the user turns it off")
    func userInputSetting() {
        let question = "帮我看看这个配置\napi_key = abc123\n为什么连不上"
        let checked = ContextBuilder(language: "Chinese", timeZone: utc)
            .userMessage(contextBlock: "<context></context>", memory: nil, screenNote: nil, question: question + " \(key)")
        #expect(!checked.contains("abc123") && !checked.contains(key))
        #expect(checked.contains("帮我看看这个配置") && checked.contains("为什么连不上"))

        let raw = ContextBuilder(language: "Chinese", timeZone: utc, screensUserInput: false)
            .userMessage(contextBlock: "<context></context>", memory: nil, screenNote: nil, question: question + " \(key)")
        #expect(raw.contains("api_key = abc123") && raw.contains(key))
    }

    @Test("asking about passwords in ordinary words is not blocked")
    func ordinaryQuestion() {
        let message = ContextBuilder(language: "Chinese", timeZone: utc)
            .userMessage(contextBlock: "<context></context>", memory: nil, screenNote: nil, question: "How should I store passwords safely?")
        // 关键词规则按词边界匹配：复数 passwords 不算"密码"这个凭据字样，问题原样发出。
        #expect(message.contains("How should I store passwords safely?") && !message.contains(EgressGate.withheldLine))
        // 单数的 password 会被拦下：这是关键词规则的已知误伤，用户可以在设置里关掉对输入的检查。
        let singular = ContextBuilder(language: "Chinese", timeZone: utc)
            .userMessage(contextBlock: "<context></context>", memory: nil, screenNote: nil, question: "What makes a password strong?")
        #expect(singular.contains(EgressGate.withheldLine))
    }
}
