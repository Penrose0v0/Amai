import AmaiAgent
import AmaiAgentMCP
import AmaiCloud
import AmaiCore
import AmaiInference
import AmaiMemoryAgent
import AmaiStore
import Foundation

/// 记忆生成任务用哪个引擎：沿用用户为「记忆整理」选的模型（ADR-0013 P5）。
///
/// | 记忆整理的来源 | 执行器 | 访问主体 |
/// |---|---|---|
/// | 本机模型 | `NativeLoopExecutor(MLXChatModel)`，后台优先级，与助手共用已加载的权重（同一个模型标签时） | `onDevice`，不需要授权 |
/// | Claude 订阅 | `ClaudeCodeExecutor`，转接进程是 App 里的 `amai-agent-relay` | `cloudEngine("claude-code:<模型>")` |
/// | API Key / ChatGPT 订阅 | `NativeLoopExecutor(GatedChatModel(云端 ChatModel))` | `cloudEngine(<模型标识>)` |
///
/// 云端引擎还要满足：用户在设置里对这个模型确认过发送范围（`MemoryGenerationConfiguration.confirmedCloudEngine`），
/// 存储层才有它的授权记录；否则这里不给执行器，调度方改跑兜底时间线。
enum MemoryGenerationEngineFactory {
    struct Context {
        let keychain: KeychainStore
        let chatGPT: ChatGPTSession
        /// 本机模型的标签（与抽取、本地整理共用）。
        let localModelTag: String
        /// App 里的转接进程；不在 App bundle 里运行（开发时直接跑可执行文件）时为 nil。
        let relay: URL?
    }

    /// 选定的引擎（还没检查是否已确认）。
    enum Resolved {
        case executor(any AgentExecutor)
        case unavailable(String)
    }

    /// App bundle 里的转接进程：与 App 的可执行文件同在 Contents/MacOS。
    static func bundledRelay(bundle: Bundle = .main) -> URL? {
        guard let executable = bundle.executableURL else { return nil }
        let relay = executable.deletingLastPathComponent().appendingPathComponent("amai-agent-relay")
        return FileManager.default.isExecutableFile(atPath: relay.path) ? relay : nil
    }

    static func make(_ config: ConsolidationModelConfiguration, context: Context) -> Resolved {
        switch config.mode {
        case .local:
            guard LocalInferenceBackend.isInstalled(tag: context.localModelTag) else {
                return .unavailable("local model not installed")
            }
            // 后台优先级：用户在用助手时让路（另由调度方的"能否做重活"整批推迟）。本机模型的请求经过闸门时原样通过。
            return .executor(NativeLoopExecutor(model: GatedChatModel(MLXChatModel(modelTag: context.localModelTag, priority: .background))))
        case .claudeCode:
            guard let exe = ClaudeCodeLocator.locate(configured: config.claudeCodePath) else { return .unavailable("claude not found") }
            guard let relay = context.relay else { return .unavailable("relay not bundled") }
            let model = config.claudeCodeModel.trimmingCharacters(in: .whitespaces)
            return .executor(ClaudeCodeExecutor(
                executable: exe, model: model, relay: [relay.path], principalName: "claude-code:\(model)"
            ))
        case .apiKey:
            guard let key = context.keychain.apiKey(for: config.provider), !key.isEmpty else { return .unavailable("no api key") }
            guard let model = config.apiKeyClient(apiKey: key) as? any ChatModel else { return .unavailable("no chat model") }
            // 外发闸门（ADR-0015）：system 与每条消息（工具结果）做凭据替换；图像不配过滤器，一律不发。
            return .executor(NativeLoopExecutor(model: GatedChatModel(model)))
        case .chatgptPlan:
            guard !config.chatgptModel.isEmpty else { return .unavailable("no chatgpt model") }
            let client = ChatGPTPlanClient(session: context.chatGPT, model: config.chatgptModel, reasoningEffort: config.chatgptReasoningEffort)
            return .executor(NativeLoopExecutor(model: GatedChatModel(client)))
        }
    }

    /// 设置界面显示与确认用：这个配置对应的访问主体名与它是否外发。本机模型与不可用时 `sendsDataOffDevice` 为 false。
    static func principal(_ config: ConsolidationModelConfiguration, context: Context) -> (name: String, sendsDataOffDevice: Bool)? {
        guard case .executor(let executor) = make(config, context: context) else { return nil }
        return (executor.principalName, executor.capabilities.sendsDataOffDevice)
    }
}

/// App 其余部分只经这个名字使用调度器：`AppModel` 不整个导入 AmaiMemoryAgent（避免与记忆层的类型同名）。
typealias MemoryGenerationRunner = MemoryGenerationScheduler

extension MemoryGenerationEngineFactory {
    /// 调度方每次运行前取一次。云端模型没有确认过发送范围时不给执行器（改跑兜底时间线）：存储层也没有它的授权。
    static func engine(_ config: ConsolidationModelConfiguration, confirmed: String?, context: Context) -> MemoryGenerationScheduler.Engine {
        switch make(config, context: context) {
        case .unavailable(let reason):
            return .fallback(reason: reason)
        case .executor(let executor):
            if executor.capabilities.sendsDataOffDevice, executor.principalName != confirmed {
                return .fallback(reason: "cloud engine not confirmed")
            }
            return .agent(executor)
        }
    }

    /// 让存储层的云端引擎授权与设置一致（`CloudEngineGrant`）。返回撤销的主体名。
    @discardableResult
    /// - Parameter assistant: 用户确认过使用云端模型的助手的引擎名（同样要能读主数据库）；本机助手或未确认时为 nil。
    static func syncGrant(
        _ database: AmaiDatabase, enabled: Bool, cloudEngine: String?, confirmed: String?, allowsImages: Bool, assistant: String? = nil
    ) async throws -> [String] {
        let desired = CloudEngineGrant.desiredPrincipal(
            generationEnabled: enabled, engineSendsDataOffDevice: cloudEngine != nil,
            principalName: cloudEngine, confirmedPrincipal: confirmed
        )
        return try await CloudEngineGrant.sync(database, desired: desired, keeping: Set([assistant].compactMap { $0 }), allowsImages: allowsImages)
    }
}
