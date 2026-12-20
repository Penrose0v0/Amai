import Foundation

/// 外发闸门（ADR-0015、方案 §5.2）：内容交给模型之前经过的最后一个检查点。
///
/// 两类检查，对应两种内容：
/// - **任何文字**（提示词、用户亲手输入的问题、对话历史）：凭据替换（`TextRedacting`）。只认形态固定的密钥，
///   不会误伤正常的指令与提问。
/// - **数据段**（屏幕文字、选中的文字、检索到的记忆、证据清单）：在凭据替换之外，逐行做本地的 L4 检测
///   （`CloudProhibitionDetecting`），命中的行不交出去，原位留下一行占位说明。
///
/// 主数据库里的内容在入库时已经做过同样的两步，读取接口也按访问主体过滤；闸门管的是**不经过主数据库**的内容
///（助手实时读到的屏幕、旧管线的整理输入），以及任何路径上的最后一道核对。
///
/// 任何一步失败都抛错（fail closed）：调用方不得把未经检查的原文发出去。
public struct EgressGate: Sendable {
    /// 被拦下的行原位留下的说明。模型据此知道这里有内容但没有给它，不会去猜。
    public static let withheldLine = "[withheld by Amai's privacy rules]"

    public struct Screened: Sendable, Equatable {
        public var text: String
        /// 被替换掉的凭据数。
        public var redactions: Int
        /// 被拦下的行数。
        public var withheldLines: Int

        public init(text: String, redactions: Int = 0, withheldLines: Int = 0) {
            self.text = text
            self.redactions = redactions
            self.withheldLines = withheldLines
        }
    }

    public enum Failure: Error, Equatable {
        /// 凭据替换没有完成。
        case redactionFailed
    }

    public let redactor: any TextRedacting
    public let detector: any CloudProhibitionDetecting

    public init(
        redactor: any TextRedacting = RuleTextRedactor(), detector: any CloudProhibitionDetecting = RuleCloudProhibitionDetector()
    ) {
        self.redactor = redactor
        self.detector = detector
    }

    public static let standard = EgressGate()

    /// 任何文字：只做凭据替换。
    public func screen(_ text: String) throws -> Screened {
        guard !text.isEmpty else { return Screened(text: text) }
        do {
            let redacted = try redactor.redact(text)
            return Screened(text: redacted.text, redactions: redacted.count)
        } catch {
            throw Failure.redactionFailed
        }
    }

    /// 数据段的不抛错版本：检查本身失败时整段换成一行占位说明（fail closed），不交出原文。
    public func screenedData(_ text: String, in context: PrivacyContext = PrivacyContext()) -> String {
        (try? screenData(text, in: context).text) ?? Self.withheldLine
    }

    /// 数据段：凭据替换之后逐行做 L4 检测。连续被拦下的行合并成一行占位说明。
    /// - Parameter context: 这段内容来自哪个应用（已知时）。来自密码管理器的内容整段拦下。
    public func screenData(_ text: String, in context: PrivacyContext = PrivacyContext()) throws -> Screened {
        var screened = try screen(text)
        guard !screened.text.isEmpty else { return screened }
        var kept: [Substring] = []
        var lastWasWithheld = false
        // 与入库时一致：检测在凭据替换之后的文字上做。
        for line in screened.text.split(separator: "\n", omittingEmptySubsequences: false) {
            if detector.isCloudProhibited(text: String(line), in: context) {
                screened.withheldLines += 1
                if !lastWasWithheld { kept.append(Substring(Self.withheldLine)) }
                lastWasWithheld = true
            } else {
                kept.append(line)
                lastWasWithheld = false
            }
        }
        if screened.withheldLines > 0 { screened.text = kept.joined(separator: "\n") }
        return screened
    }
}

/// 把闸门装在 `ChatModel` 的出口上：包住一个模型，发给它的每个请求先经过闸门。
///
/// - 内容会离开本机的模型：system 与全部消息的文字做凭据替换；图像必须经过 `imageFilter`（遮挡后放行或拦下），
///   没有配置过滤器时图像一律不发——图像外发需要单独的处理，缺省关闭。
/// - 本机模型：文字原样通过（内容不离开设备；数据段的 L4 检测由拼装数据的一方用 `EgressGate.screenData` 完成，
///   到了这一层已经分不清哪些是数据、哪些是用户自己的话）。配置了图像过滤器时图像同样经过它：
///   L4 本机模型也不能读（2026-11-27 确认），截图上的 L4 内容要遮住。
///
/// 替换是确定性的：同一段历史每一轮得到相同的结果，前缀缓存照常命中。
public struct GatedChatModel: ChatModel {
    /// 返回可以发出的图像；返回 nil 表示这张图不能发。
    public typealias ImageFilter = @Sendable (ChatImage) async -> ChatImage?

    /// 图像被拦下时附在那条消息末尾的说明。
    public static let withheldImageNote = "[A screenshot was withheld by Amai's privacy rules and is not attached.]"

    public let base: any ChatModel
    public let gate: EgressGate
    private let imageFilter: ImageFilter?
    /// 消息的文字是否在这里再过一遍凭据替换。调用方已经逐段处理过（数据段做了 L4 检测，用户的话按用户的设置处理）时传 false：
    /// 到了这一层已经分不清哪段是用户自己的话，再替换一遍会让"不检查我输入的内容"的设置失效。system 与图像照常处理。
    public let screensMessageText: Bool

    public init(_ base: any ChatModel, gate: EgressGate = .standard, screensMessageText: Bool = true, imageFilter: ImageFilter? = nil) {
        self.base = base
        self.gate = gate
        self.screensMessageText = screensMessageText
        self.imageFilter = imageFilter
    }

    public var identifier: String { base.identifier }
    public var sendsDataOffDevice: Bool { base.sendsDataOffDevice }
    public var supportsImages: Bool { base.supportsImages }
    public var supportsTools: Bool { base.supportsTools }

    /// 经过闸门的请求。只对会离开本机的模型调用。
    func gated(_ request: ChatRequest) async throws -> ChatRequest {
        let offDevice = base.sendsDataOffDevice
        var safe = request
        if offDevice { safe.system = try gate.screen(request.system).text }
        for index in safe.messages.indices {
            var message = safe.messages[index]
            if offDevice, screensMessageText { message.text = try gate.screen(message.text).text }
            if !message.images.isEmpty {
                var passed: [ChatImage] = []
                for image in message.images {
                    if let imageFilter, let filtered = await imageFilter(image) { passed.append(filtered) }
                }
                if passed.count < message.images.count {
                    message.text += (message.text.isEmpty ? "" : "\n\n") + Self.withheldImageNote
                }
                message.images = passed
            }
            safe.messages[index] = message
        }
        return safe
    }

    /// 本机模型、没有图像过滤器、或请求里没有图像时，本机请求不需要经过闸门。
    private func passesThrough(_ request: ChatRequest) -> Bool {
        !base.sendsDataOffDevice && (imageFilter == nil || request.messages.allSatisfy { $0.images.isEmpty })
    }

    public func stream(_ request: ChatRequest) -> AsyncThrowingStream<ChatEvent, Error> {
        guard !passesThrough(request) else { return base.stream(request) }
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let safe = try await gated(request)
                    for try await event in base.stream(safe) { continuation.yield(event) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func resetConversation() async {
        await base.resetConversation()
    }

    public func prepare(_ request: ChatRequest) async {
        guard !passesThrough(request) else { return await base.prepare(request) }
        // 预热用的前缀必须与之后真正发出的一致，所以同样先过闸门；过不了就不预热。
        guard let safe = try? await gated(request) else { return }
        await base.prepare(safe)
    }
}
