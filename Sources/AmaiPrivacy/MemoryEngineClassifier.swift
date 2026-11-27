import AmaiCloud
import AmaiCore
import Foundation

/// 按需分类用哪个分类器（ADR-0015 第三次调整）：Memory 层配置的模型（`ConsolidationModelConfiguration`，记忆整理 / 记忆生成共用）。
///
/// | Memory 层的模型 | 分类器 | 访问主体（须与记忆生成引擎一致） |
/// |---|---|---|
/// | Claude 订阅（Claude Code） | `claude -p`，按顺序输出（p4.1） | `cloudEngine("claude-code:<模型>")` |
/// | API Key | 该云端 `ChatModel`，按顺序输出 | `cloudEngine(<模型标识>)` |
/// | ChatGPT 订阅 | 同上；**只在 App 进程里可用**（令牌刷新是轮换的，旁路进程刷新会让 App 的令牌失效） | `cloudEngine("chatgpt-plan:<模型>")` |
/// | 本机模型 | 只有接入了**合格的**本地分类器时才可用（E11：目前没有合格的） | `onDevice`，不需要授权 |
///
/// 是否已授权由 `PrivacyClassificationService` 在每次分类前向存储层核对，这里只负责构造。
public enum MemoryEngineClassifierFactory {
    public struct Context: Sendable {
        public var keychain: KeychainStore
        /// ChatGPT 订阅的会话；旁路进程（对外 MCP）传 nil。
        public var chatGPT: ChatGPTSession?
        /// 合格的本地分类器（将来）。nil 表示本机模式下没有可用的分类器。
        public var localClassifier: (@Sendable () -> (any PrivacyClassifying)?)?

        public init(keychain: KeychainStore, chatGPT: ChatGPTSession? = nil, localClassifier: (@Sendable () -> (any PrivacyClassifying)?)? = nil) {
            self.keychain = keychain
            self.chatGPT = chatGPT
            self.localClassifier = localClassifier
        }
    }

    public static func make(_ config: ConsolidationModelConfiguration, context: Context) -> PrivacyClassificationService.Availability {
        let cloud: any ChatModel
        switch config.mode {
        case .local:
            guard let classifier = context.localClassifier?() else { return .unavailable("no qualified local classifier") }
            return .available(.init(classifier: classifier, principalName: nil))
        case .claudeCode:
            guard let executable = ClaudeCodeLocator.locate(configured: config.claudeCodePath.isEmpty ? nil : config.claudeCodePath) else {
                return .unavailable("claude not found")
            }
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("amai-privacy-classifier", isDirectory: true)
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let client = ClaudeCodeClient(
                executable: executable, model: config.claudeCodeModel.trimmingCharacters(in: .whitespaces),
                workingDirectory: directory, timeout: 120
            )
            // 按顺序输出不用 --json-schema：E11 里 Opus 不约束输出时格式错误 2/62，约束与否差别不大。
            cloud = ClaudeCodeSchemaChatModel(client: client, schemaName: "privacy_levels", schemaJSON: nil)
        case .apiKey:
            guard let key = context.keychain.apiKey(for: config.provider),
                  let model = config.apiKeyClient(apiKey: key) as? any ChatModel else { return .unavailable("no api key") }
            cloud = model
        case .chatgptPlan:
            guard let session = context.chatGPT, !config.chatgptModel.isEmpty else { return .unavailable("chatgpt not available here") }
            cloud = ChatGPTPlanClient(session: session, model: config.chatgptModel, reasoningEffort: config.chatgptReasoningEffort)
        }
        // 外发闸门：存进数据库的内容已经脱敏，这里再做一次凭据替换（ADR-0015）。
        let gated = GatedChatModel(cloud)
        return .available(.init(classifier: OrderedPrivacyClassifier(model: gated, mode: .direct), principalName: gated.identifier))
    }
}
