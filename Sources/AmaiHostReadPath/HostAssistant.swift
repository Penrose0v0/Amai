import AmaiAssistant
// 不整体引入 AmaiCore：它的 `Observation` 类型会与 Observation 模块同名（与本模块其他文件的做法相同）。
import struct AmaiCore.EgressGate
import struct AmaiCore.FocusSnapshot
import enum AmaiCore.LiveContextError
import protocol AmaiCore.LiveContextReading
import struct AmaiCore.PrivacyContext
import struct AmaiCore.RecentTextState
import struct AmaiCore.RuleCloudProhibitionDetector
import enum AmaiCore.ScreenScope
import AmaiHostClient
import AmaiMemory
import AmaiProtocol
import Foundation
import SwiftProtobuf

/// 助手面板经 Host 的 `AssistantService`（docs/host-client-architecture.md §5.8、§8.3 阶段 4）：会话状态、提示词、记忆检索、
/// 模型调用与对话记录都在 Host；这台设备只读屏幕，并在屏幕上下文离开设备之前经过外发闸门（ADR-0020）：
/// 窗口标题、选中的文字、屏幕文字与最近状态逐段做凭据替换与本地 L4 检测（前台是密码管理器时整段换成说明），
/// 截图由 App 在设备上涂黑凭据与 L4 的行之后才交出（`screenshot`）。
///
/// 与进程内的 `AssistantSession` 一一对应：`prepare` ↔ `PrepareTurn`，`send` ↔ `Ask`（服务端流，取消即断开连接，
/// Host 随之取消这一轮并从历史中撤回），对话记录的列表、读取与删除 ↔ 对应的 RPC。屏幕文字有没有变化由 Host 按会话判断，
/// 这里每次都交出读到的那一份。
public actor HostAssistantSession {
    /// 截图（已在设备上经过检查）。`jpeg` 为 nil 表示没能取到或被拦下，`note` 是给模型的说明。
    public struct Screenshot: Sendable {
        public var jpeg: Data?
        public var note: String

        public init(jpeg: Data?, note: String = "") {
            self.jpeg = jpeg
            self.note = note
        }
    }

    public struct Device: Sendable {
        public var live: (any LiveContextReading)?
        public var gate: EgressGate
        public var timeZone: TimeZone
        /// 设备上外发闸门的规则版本。
        public var l4RulesVersion: String
        /// 用户打开"带上屏幕"时取一张截图并在设备上检查（涂黑凭据与 L4 行；不能发时 jpeg 为 nil）。
        public var screenshot: @Sendable (ScreenScope) async -> Screenshot

        public init(
            live: (any LiveContextReading)?, gate: EgressGate = .standard, timeZone: TimeZone = .current,
            l4RulesVersion: String = RuleCloudProhibitionDetector().version,
            screenshot: @escaping @Sendable (ScreenScope) async -> Screenshot = { _ in Screenshot(jpeg: nil) }
        ) {
            self.live = live
            self.gate = gate
            self.timeZone = timeZone
            self.l4RulesVersion = l4RulesVersion
            self.screenshot = screenshot
        }
    }

    /// 一轮的事件。与 `AssistantEvent` 相同，结束时另带 Host 上这条回答的标识。
    public enum Event: Sendable, Equatable {
        case context(TurnContextSummary)
        case text(String)
        case finished(text: String, sources: [MemorySource], messageId: UUID?)
    }

    public let client: HostClient
    private let device: Device

    public init(client: HostClient, device: Device) {
        self.client = client
        self.device = device
    }

    // MARK: 准备与发送

    /// 面板唤出、换了窗口、上一轮结束时调用：读屏幕交给 Host，Host 预热模型、更新检索索引。Host 正在回答时返回空摘要。
    public func prepare(session: UUID, focus: FocusSnapshot? = nil) async throws -> TurnContextSummary {
        var request = Amai_V1_PrepareTurnRequest()
        request.sessionID = session.uuidString
        request.context = await screenContext(focus: focus)
        do {
            let reply: Amai_V1_PrepareTurnResponse = try await client.unary("amai.v1.AssistantService/PrepareTurn", request)
            return Self.summary(reply.summary)
        } catch {
            throw Self.assistantError(error)
        }
    }

    /// 发送一条消息（或重新生成最后一条回答）。取消：终止对返回流的迭代（断开连接，Host 取消这一轮）。
    public nonisolated func send(
        session: UUID, text: String, options: AssistantSession.TurnOptions, regenerate: Bool = false
    ) -> AsyncThrowingStream<Event, Error> {
        let (stream, continuation) = AsyncThrowingStream<Event, Error>.makeStream()
        let task = Task {
            do {
                let request = await self.askRequest(session: session, text: text, options: options, regenerate: regenerate)
                let replies: AsyncThrowingStream<Amai_V1_AskResponse, Error> = self.client.serverStream("amai.v1.AssistantService/Ask", request)
                for try await reply in replies {
                    try Task.checkCancellation()
                    switch reply.event {
                    case .context(let summary): continuation.yield(.context(Self.summary(summary)))
                    case .textDelta(let delta): continuation.yield(.text(delta))
                    case .finished(let finished):
                        continuation.yield(.finished(
                            text: finished.text.trimmingCharacters(in: .whitespacesAndNewlines),
                            sources: finished.sources.compactMap(Self.source), messageId: UUID(uuidString: finished.messageID)
                        ))
                    case nil: continue
                    }
                }
                continuation.finish()
            } catch is CancellationError {
                continuation.finish(throwing: CancellationError())
            } catch {
                continuation.finish(throwing: Task.isCancelled ? CancellationError() : Self.assistantError(error))
            }
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }

    private func askRequest(session: UUID, text: String, options: AssistantSession.TurnOptions, regenerate: Bool) async -> Amai_V1_AskRequest {
        var request = Amai_V1_AskRequest()
        request.sessionID = session.uuidString
        request.question = text
        request.regenerate = regenerate
        request.includeLiveContext = options.includeLiveContext
        request.includeMemory = options.includeMemory
        if options.includeLiveContext {
            // 提交时再读一次（Host 与准备时的那份比较，相同时沿用准备好的）。
            request.context = await screenContext(focus: options.focus)
        } else if let focus = options.focus {
            // 不带实时上下文时只带焦点（翻译、润色：选中的文字）。
            var context = Amai_V1_ScreenContext()
            context.captureTime = Google_Protobuf_Timestamp(date: Date())
            context.timeZone = device.timeZone.identifier
            context.focus = gatedFocus(focus)
            context.l4RulesVersion = device.l4RulesVersion
            request.context = context
        }
        if let scope = options.attachScreen {
            let shot = await device.screenshot(scope)
            var attachment = Amai_V1_ScreenAttachment()
            attachment.jpeg = shot.jpeg ?? Data()
            attachment.note = shot.note
            attachment.scope = scope == .desktop ? "desktop" : "focused_window"
            request.attachment = attachment
        }
        return request
    }

    // MARK: 对话记录

    public func recentSessions(limit: Int = 50) async throws -> [SessionSummary] {
        var request = Amai_V1_ListAssistantSessionsRequest()
        request.limit = Int32(limit)
        let reply: Amai_V1_ListAssistantSessionsResponse = try await unary("ListAssistantSessions", request)
        return reply.sessions.compactMap { session in
            UUID(uuidString: session.id).map { SessionSummary(id: $0, title: session.title, updatedAt: session.updateTime.date) }
        }
    }

    public func messages(in session: UUID) async throws -> [DisplayMessage] {
        var request = Amai_V1_GetAssistantTranscriptRequest()
        request.sessionID = session.uuidString
        let reply: Amai_V1_GetAssistantTranscriptResponse = try await unary("GetAssistantTranscript", request)
        return reply.messages.compactMap { message in
            guard let id = UUID(uuidString: message.id), let role = DisplayMessage.Role(rawValue: message.role) else { return nil }
            return DisplayMessage(id: id, role: role, text: message.text, sources: message.sources.compactMap(Self.source), createdAt: message.createTime.date)
        }
    }

    /// 删除一个会话；nil 删除这台设备的全部会话。
    public func deleteSession(_ session: UUID?) async throws {
        var request = Amai_V1_DeleteAssistantSessionRequest()
        request.sessionID = session?.uuidString ?? ""
        let _: Amai_V1_DeleteAssistantSessionResponse = try await unary("DeleteAssistantSession", request)
    }

    public func deleteMessage(_ id: UUID) async throws {
        var request = Amai_V1_DeleteAssistantMessageRequest()
        request.messageID = id.uuidString
        let _: Amai_V1_DeleteAssistantMessageResponse = try await unary("DeleteAssistantMessage", request)
    }

    private func unary<Request: SwiftProtobuf.Message, Reply: SwiftProtobuf.Message>(_ method: String, _ request: Request) async throws -> Reply {
        do {
            return try await client.unary("amai.v1.AssistantService/" + method, request)
        } catch {
            throw Self.assistantError(error)
        }
    }

    // MARK: 屏幕上下文（设备上读取并经过外发闸门）

    /// 读一份实时上下文并交给闸门。任何一项读不到都只是缺这一项。与 `AssistantSession.collect` 读的东西相同。
    func screenContext(focus given: FocusSnapshot?) async -> Amai_V1_ScreenContext {
        var context = Amai_V1_ScreenContext()
        context.captureTime = Google_Protobuf_Timestamp(date: Date())
        context.timeZone = device.timeZone.identifier
        context.l4RulesVersion = device.l4RulesVersion
        guard let live = device.live else {
            if let given { context.focus = gatedFocus(given) }
            return context
        }
        async let reading: Result<String, LiveContextError> = {
            do {
                return .success(try await live.screenText(.focusedWindow, maxAge: 2))
            } catch let error as LiveContextError {
                return .failure(error)
            } catch {
                return .failure(.unavailable("capture failed"))
            }
        }()
        let focus: FocusSnapshot
        if let given { focus = given } else { focus = await live.focus() }
        context.focus = gatedFocus(focus)
        let focusContext = PrivacyContext(appName: focus.appName, bundleId: focus.bundleId, windowTitle: focus.windowTitle)
        switch await reading {
        case .success(let text) where !text.isEmpty:
            context.screenText = device.gate.screenedData(text, in: focusContext)
        case .failure(.blocked(let reason)):
            context.blockedReason = reason
        default:
            break
        }
        context.recentStates = await live.recentStates().map { state in
            // 最近状态来自别的应用：只按文字检测，不套用当前前台应用的依据（与 ContextBuilder 相同）。
            let stateContext = PrivacyContext(appName: state.appName, windowTitle: state.windowTitle)
            var out = Amai_V1_AssistantRecentState()
            out.firstSeen = Google_Protobuf_Timestamp(date: state.firstSeen)
            out.lastSeen = Google_Protobuf_Timestamp(date: state.lastSeen)
            if let app = state.appName { out.appName = app }
            if let title = state.windowTitle { out.windowTitle = device.gate.screenedData(title, in: stateContext) }
            out.text = device.gate.screenedData(state.text, in: stateContext)
            out.source = state.source.rawValue
            return out
        }
        return context
    }

    func gatedFocus(_ focus: FocusSnapshot) -> Amai_V1_AssistantFocus {
        let privacy = PrivacyContext(appName: focus.appName, bundleId: focus.bundleId, windowTitle: focus.windowTitle)
        var out = Amai_V1_AssistantFocus()
        if let app = focus.appName { out.appName = app }
        if let bundle = focus.bundleId { out.bundleID = bundle }
        if let title = focus.windowTitle { out.windowTitle = device.gate.screenedData(title, in: privacy) }
        if let selection = focus.selectedText { out.selectedText = device.gate.screenedData(selection, in: privacy) }
        out.selectionIsCopied = focus.selectionIsCopied
        out.accessibilityGranted = focus.accessibilityGranted
        out.captureTime = Google_Protobuf_Timestamp(date: focus.capturedAt)
        return out
    }

    // MARK: 转换

    static func summary(_ s: Amai_V1_TurnContextSummary) -> TurnContextSummary {
        var out = TurnContextSummary()
        out.appName = s.hasAppName ? s.appName : nil
        out.windowTitle = s.hasWindowTitle ? s.windowTitle : nil
        out.hasSelection = s.hasSelection_p
        out.includesScreenText = s.includesScreenText
        out.includesScreenshot = s.includesScreenshot
        out.recentStateCount = Int(s.recentStateCount)
        out.memorySourceCount = Int(s.memorySourceCount)
        out.usedPreparedContext = s.usedPreparedContext
        out.blockedReason = s.hasBlockedReason ? s.blockedReason : nil
        return out
    }

    static func source(_ s: Amai_V1_AssistantMemorySource) -> MemorySource? {
        guard let category = MemoryCategory(rawValue: s.category) else { return nil }
        return MemorySource(category: category, file: s.file, section: s.hasSection ? s.section : nil, date: s.hasDate ? s.date : nil)
    }

    /// Host 的结论 → 面板认得的错误：上一轮还没结束是 `AssistantError.busy`，问题为空是 `.emptyMessage`，其余原样。
    static func assistantError(_ error: any Error) -> any Error {
        guard let call = error as? HostCallError else { return error }
        switch call.code {
        case .failedPrecondition where call.message.contains("previous turn"): return AssistantError.busy
        case .invalidArgument where call.message.contains("empty"): return AssistantError.emptyMessage
        case .canceled: return CancellationError()
        default: return call
        }
    }
}
