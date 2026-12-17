import AmaiCloud
import enum AmaiCore.AccessScope
import enum AmaiCore.PrivacyLevel
import AmaiHostClient
import struct AmaiMemoryUI.PrivacySettingsEnvironment
import AmaiProtocol
import AmaiStore
import Foundation
import SwiftProtobuf

// 记忆生成归 Host（ADR-0019）：开关 hostReadPath 打开时，记忆模型、记忆生成开关、记忆语言、云端引擎的确认、API Key、
// ChatGPT 订阅的登录、Claude Code 的检测与测试连接都以 Host 为准（docs/host-client-architecture.md §8.7）。
// 这里是这些设置与账户在协议上的读写；App 把结果放进与进程内实现相同的类型里，设置页不变。

/// Host 上的记忆模型与记忆生成设置在这台设备上的镜像（只读的一份快照）。
public struct HostModelSettings: Sendable, Equatable {
    public var memoryModel: ConsolidationModelConfiguration
    /// Host 推理服务上的本机模型标签（契约的 `local_model_tag`）：App 的配置里没有对应的字段，写回时原样保留。
    public var localModelTag: String
    public var memoryLanguage: String
    public var memoryGenerationEnabled: Bool
    public var confirmedCloudEngine: String?
    public var cloudEngineImages: Bool
    public var storesImages: Bool
    public var imageRetentionDays: Int?
    /// 当前设置推出的记忆生成引擎。
    public var engine: HostMemoryEngine
    /// 助手的模型、云端确认、用户输入的检测开关，以及 Host 判断的"助手现在能不能用"。
    public var assistant: HostAssistantSettings
    public var version: Int64

    public init(_ reply: Amai_V1_GetSettingsResponse) {
        self.init(settings: reply.settings, engine: reply.memoryEngine, version: reply.version, assistantStatus: reply.assistantStatus)
    }

    public init(
        settings: Amai_V1_HostSettings, engine: Amai_V1_MemoryEngine, version: Int64,
        assistantStatus: Amai_V1_AssistantStatus = Amai_V1_AssistantStatus()
    ) {
        memoryModel = HostModelSettings.configuration(settings.memoryModel)
        localModelTag = settings.memoryModel.localModelTag
        memoryLanguage = settings.memoryLanguage
        memoryGenerationEnabled = settings.memoryGenerationEnabled
        confirmedCloudEngine = settings.hasConfirmedCloudEngine && !settings.confirmedCloudEngine.isEmpty ? settings.confirmedCloudEngine : nil
        cloudEngineImages = settings.cloudEngineImages
        storesImages = settings.storesImages
        imageRetentionDays = settings.hasImageRetentionDays ? Int(settings.imageRetentionDays) : nil
        self.engine = HostMemoryEngine(engine)
        assistant = HostAssistantSettings(settings.assistant, status: assistantStatus)
        self.version = version
    }

    /// 契约里的记忆模型设置 → App 的配置类型。来源未指定时按本机模型（契约的默认值）。
    public static func configuration(_ model: Amai_V1_MemoryModelSettings) -> ConsolidationModelConfiguration {
        var config = ConsolidationModelConfiguration()
        config.mode = switch model.source {
        case .apiKey: .apiKey
        case .chatgptPlan: .chatgptPlan
        case .claudeCode: .claudeCode
        default: .local
        }
        config.provider = model.provider == .openai ? .openai : .anthropic
        config.anthropicModel = model.anthropicModel
        config.anthropicEffort = model.anthropicEffort
        config.openaiModel = model.openaiModel
        config.openaiReasoningEffort = model.openaiReasoningEffort
        config.openaiBaseURL = model.openaiBaseURL
        config.chatgptModel = model.chatgptModel
        config.chatgptReasoningEffort = model.chatgptReasoningEffort
        config.claudeCodeModel = model.claudeCodeModel
        config.claudeCodePath = model.claudeCodePath
        return config
    }

    /// App 的配置类型 → 契约里的记忆模型设置。`localModelTag` 是 Host 上原来的本机模型标签（App 的配置里没有它）。
    public static func memoryModel(_ config: ConsolidationModelConfiguration, localModelTag: String) -> Amai_V1_MemoryModelSettings {
        var model = Amai_V1_MemoryModelSettings()
        model.source = switch config.mode {
        case .local: .local
        case .apiKey: .apiKey
        case .chatgptPlan: .chatgptPlan
        case .claudeCode: .claudeCode
        }
        model.provider = config.provider == .openai ? .openai : .anthropic
        model.anthropicModel = config.anthropicModel
        model.anthropicEffort = config.anthropicEffort
        model.openaiModel = config.openaiModel
        model.openaiReasoningEffort = config.openaiReasoningEffort
        model.openaiBaseURL = config.openaiBaseURL
        model.chatgptModel = config.chatgptModel
        model.chatgptReasoningEffort = config.chatgptReasoningEffort
        model.claudeCodeModel = config.claudeCodeModel
        model.claudeCodePath = config.claudeCodePath
        model.localModelTag = localModelTag
        return model
    }
}

/// Host 上的助手设置（契约的 `AssistantSettings` 与 `AssistantStatus`）。对应 App 的 `AssistantConfiguration` 里
/// 的 agent、cloudAcknowledged、screenUserInput；访问授权与快捷键不在这里。
public struct HostAssistantSettings: Sendable, Equatable {
    /// Host 判断的"助手现在能不能用"。
    public enum Readiness: Sendable, Equatable {
        case ready, noModel, cloudNotAcknowledged, localModelMissing
        /// 构造不出模型：原因类别与说明同 `ModelCallFailure`（`HostReadPath.cloudError` 还原成 `CloudError`）。
        case unavailable(kind: String, detail: String)
        /// Host 没有给出（旧版本，或没有接入助手）。
        case unknown
    }

    /// 助手模型的来源与参数；nil 表示还没有选（助手不可用）。来源是本机模型时用 `localModelTag`。
    public var model: ConsolidationModelConfiguration?
    public var localModelTag: String
    public var cloudAcknowledged: Bool
    public var screenUserInput: Bool
    public var readiness: Readiness

    public init(
        model: ConsolidationModelConfiguration?, localModelTag: String, cloudAcknowledged: Bool, screenUserInput: Bool,
        readiness: Readiness = .unknown
    ) {
        self.model = model
        self.localModelTag = localModelTag
        self.cloudAcknowledged = cloudAcknowledged
        self.screenUserInput = screenUserInput
        self.readiness = readiness
    }

    init(_ settings: Amai_V1_AssistantSettings, status: Amai_V1_AssistantStatus) {
        model = settings.hasModel ? HostModelSettings.configuration(settings.model) : nil
        localModelTag = settings.model.localModelTag
        cloudAcknowledged = settings.cloudAcknowledged
        screenUserInput = settings.screenUserInput
        readiness = switch status.readiness {
        case .ready: .ready
        case .noModel: .noModel
        case .cloudNotAcknowledged: .cloudNotAcknowledged
        case .localModelMissing: .localModelMissing
        case .unavailable: .unavailable(kind: status.failureKind, detail: status.failureDetail)
        default: .unknown
        }
    }

    /// 契约里的助手设置（整段写回时用）。
    var proto: Amai_V1_AssistantSettings {
        var out = Amai_V1_AssistantSettings()
        if let model { out.model = HostModelSettings.memoryModel(model, localModelTag: localModelTag) }
        out.cloudAcknowledged = cloudAcknowledged
        out.screenUserInput = screenUserInput
        return out
    }
}

/// 记忆生成引擎（契约的 `MemoryEngine`）。
public struct HostMemoryEngine: Sendable, Equatable {
    /// 会把内容发出 Host 所在的机器。
    public var cloud: Bool
    /// 云端引擎的访问主体名；本机模型为空。
    public var principalName: String
    public var confirmed: Bool

    public init(cloud: Bool, principalName: String, confirmed: Bool) {
        self.cloud = cloud
        self.principalName = principalName
        self.confirmed = confirmed
    }

    init(_ engine: Amai_V1_MemoryEngine) {
        self.init(cloud: engine.cloud, principalName: engine.principalName, confirmed: engine.confirmed)
    }
}

/// Host 上记忆生成的运行状态（契约的 `MemoryGenerationStatus`）。
public struct HostMemoryGenerationStatus: Sendable, Equatable {
    public enum Readiness: Sendable, Equatable {
        case ready, localModelMissing, cloudNotConfirmed, unavailable
        /// Host 没有接入记忆生成（或本次进程以 `--memory-generation=off` 启动）。
        case notWired
    }

    public var enabled: Bool
    public var running: Bool
    public var readiness: Readiness
    public var processedUntil: Date?
    public var lastRunAt: Date?
    public var agentRuns: Int
    public var fallbackRuns: Int
    public var consecutiveFailures: Int

    public init(_ status: Amai_V1_MemoryGenerationStatus) {
        enabled = status.enabled
        running = status.running
        readiness = switch status.engineReadiness {
        case .ready: .ready
        case .localModelMissing: .localModelMissing
        case .cloudNotConfirmed: .cloudNotConfirmed
        case .unavailable: .unavailable
        default: .notWired
        }
        processedUntil = status.hasProcessedUntil ? status.processedUntil.date : nil
        lastRunAt = status.hasLastRunTime ? status.lastRunTime.date : nil
        agentRuns = Int(status.agentRuns)
        fallbackRuns = Int(status.fallbackRuns)
        consecutiveFailures = Int(status.consecutiveFailures)
    }
}

extension HostReadPath {
    // MARK: 记忆模型与记忆生成

    public func modelSettings() async throws -> HostModelSettings {
        HostModelSettings(try await settings())
    }

    /// 改 Host 的设置。先读当前版本再写（界面没有"读到的版本"；同一个用户在两处同时改时后写的生效），
    /// 版本冲突（ABORTED）时重读一次再写。
    public func updateSettings(
        _ paths: [String], _ change: @Sendable (inout Amai_V1_HostSettings, Amai_V1_GetSettingsResponse) -> Void
    ) async throws -> HostModelSettings {
        let reply = try await updateSettingsReply(paths, change)
        return HostModelSettings(
            settings: reply.settings, engine: reply.memoryEngine, version: reply.version, assistantStatus: reply.assistantStatus
        )
    }

    /// `updateSettings` 的原始回复（含 `HostModelSettings` 里没有的项，例如定时备份）。
    func updateSettingsReply(
        _ paths: [String], _ change: @Sendable (inout Amai_V1_HostSettings, Amai_V1_GetSettingsResponse) -> Void
    ) async throws -> Amai_V1_UpdateSettingsResponse {
        var attempt = 0
        while true {
            let current = try await settings()
            var request = Amai_V1_UpdateSettingsRequest()
            change(&request.settings, current)
            request.updateMask = Google_Protobuf_FieldMask(protoPaths: paths)
            request.expectedVersion = current.version
            do {
                return try await client.unary("amai.v1.SettingsService/UpdateSettings", request)
            } catch let error as HostCallError where error.code == .aborted && attempt == 0 {
                attempt += 1
            } catch {
                throw Self.translate(error)
            }
        }
    }

    /// 保存记忆模型（与 `AppModel.applyConsolidationModel` 相同的三项：模型、可选的开关、可选的确认）。
    public func setMemoryModel(
        _ config: ConsolidationModelConfiguration, generation: Bool? = nil, confirmCloudEngine: String? = nil
    ) async throws -> HostModelSettings {
        var paths = ["memory_model"]
        if generation != nil { paths.append("memory_generation_enabled") }
        if confirmCloudEngine != nil { paths.append("confirmed_cloud_engine") }
        return try await updateSettings(paths) { settings, current in
            settings.memoryModel = HostModelSettings.memoryModel(config, localModelTag: current.settings.memoryModel.localModelTag)
            if let generation { settings.memoryGenerationEnabled = generation }
            if let confirmCloudEngine { settings.confirmedCloudEngine = confirmCloudEngine }
        }
    }

    public func setMemoryGeneration(enabled: Bool, confirmCloudEngine: String? = nil) async throws -> HostModelSettings {
        var paths = ["memory_generation_enabled"]
        if confirmCloudEngine != nil { paths.append("confirmed_cloud_engine") }
        return try await updateSettings(paths) { settings, _ in
            settings.memoryGenerationEnabled = enabled
            if let confirmCloudEngine { settings.confirmedCloudEngine = confirmCloudEngine }
        }
    }

    public func setMemoryLanguage(_ language: String) async throws -> HostModelSettings {
        try await updateSettings(["memory_language"]) { settings, _ in settings.memoryLanguage = language }
    }

    /// 保存助手的设置（整段：模型、云端确认、用户输入的检测开关）。对应 `AppModel.applyAssistant` 里写 `config.json` 的这三项。
    public func setAssistant(_ assistant: HostAssistantSettings) async throws -> HostModelSettings {
        let section = assistant.proto
        return try await updateSettings(["assistant"]) { settings, _ in settings.assistant = section }
    }

    // MARK: 定时备份

    /// Host 的定时备份设置（生效的取值与备份目录）。
    public func scheduledBackup() async throws -> PrivacySettingsEnvironment.ScheduledBackup {
        Self.scheduledBackup(try await settings().settings.backup)
    }

    /// 开启或关闭 Host 的定时备份（只写 `backup.enabled`），返回保存之后生效的设置。
    public func setScheduledBackup(enabled: Bool) async throws -> PrivacySettingsEnvironment.ScheduledBackup {
        let reply = try await updateSettingsReply(["backup.enabled"]) { settings, _ in settings.backup.enabled = enabled }
        return Self.scheduledBackup(reply.settings.backup)
    }

    static func scheduledBackup(_ backup: Amai_V1_BackupSettings) -> PrivacySettingsEnvironment.ScheduledBackup {
        PrivacySettingsEnvironment.ScheduledBackup(
            enabled: backup.enabled, keep: Int(backup.keep), intervalHours: Int(backup.intervalHours), directory: backup.directory
        )
    }

    /// 还没保存的记忆模型作为记忆生成引擎时是什么（引导与设置页在保存之前说明发送范围）。
    public func describeMemoryEngine(_ config: ConsolidationModelConfiguration, localModelTag: String) async throws -> HostMemoryEngine {
        var request = Amai_V1_DescribeMemoryEngineRequest()
        request.model = HostModelSettings.memoryModel(config, localModelTag: localModelTag)
        let reply: Amai_V1_DescribeMemoryEngineResponse = try await call("ModelAccountService/DescribeMemoryEngine", request)
        return HostMemoryEngine(reply.engine)
    }

    public func memoryGenerationStatus() async throws -> HostMemoryGenerationStatus {
        HostMemoryGenerationStatus(try await status().memoryGeneration)
    }

    // MARK: API Key

    static func secretName(_ provider: CloudProvider) -> Amai_V1_SecretName {
        provider == .openai ? .openaiApiKey : .anthropicApiKey
    }

    /// 已保存的 API Key 的掩码（末 4 位），按 Provider。没有保存的不在结果里。不含明文。
    public func apiKeys() async throws -> [CloudProvider: String] {
        let reply: Amai_V1_ListSecretsResponse = try await call("SettingsService/ListSecrets", Amai_V1_ListSecretsRequest())
        var out: [CloudProvider: String] = [:]
        for secret in reply.secrets where secret.isSet {
            switch secret.name {
            case .anthropicApiKey: out[.anthropic] = secret.masked
            case .openaiApiKey: out[.openai] = secret.masked
            default: break
            }
        }
        return out
    }

    /// 存进 Host 的凭据存储（不留在这台设备上）。返回掩码。
    @discardableResult
    public func setAPIKey(_ key: String, for provider: CloudProvider) async throws -> String {
        var request = Amai_V1_SetSecretRequest()
        request.name = Self.secretName(provider)
        request.value = key
        let reply: Amai_V1_SetSecretResponse = try await call("SettingsService/SetSecret", request)
        return reply.secret.masked
    }

    public func deleteAPIKey(for provider: CloudProvider) async throws {
        var request = Amai_V1_DeleteSecretRequest()
        request.name = Self.secretName(provider)
        let _: Amai_V1_DeleteSecretResponse = try await call("SettingsService/DeleteSecret", request)
    }

    // MARK: 助手的授权

    /// 整体同步助手（`assistant`）的授权，使 Host 的授权表与助手设置一致。对应 `AmaiDatabase.syncAssistantGrants`。
    public func syncAssistantGrants(_ access: AssistantAccess) async throws {
        var request = Amai_V1_SyncAssistantGrantsRequest()
        request.ceilings = access.ceilings.sorted { $0.key.storageValue < $1.key.storageValue }.map { scope, level in
            var ceiling = Amai_V1_AssistantGrantCeiling()
            ceiling.scope = scope.storageValue
            ceiling.maxLevel = Self.level(level)
            return ceiling
        }
        let _: Amai_V1_SyncAssistantGrantsResponse = try await call("PrivacyService/SyncAssistantGrants", request)
    }

    // MARK: ChatGPT 订阅（在 Host 上登录）

    static func account(_ account: Amai_V1_ChatGPTAccount) -> ChatGPTSession.Status {
        ChatGPTSession.Status(
            signedIn: account.signedIn, email: account.email.isEmpty ? nil : account.email,
            planUsageGranted: account.planUsageGranted, needsWelcome: account.needsWelcome
        )
    }

    public func chatGPTAccount() async throws -> ChatGPTSession.Status {
        let reply: Amai_V1_GetChatGPTAccountResponse = try await call("ModelAccountService/GetChatGPTAccount", Amai_V1_GetChatGPTAccountRequest())
        return Self.account(reply.account)
    }

    /// 浏览器登录：Host 在它所在机器的 127.0.0.1 上监听回调，这里用 `openURL` 打开授权页并等到登录完成。
    /// 只在这台设备与 Host 同机时可用（浏览器要能回调到 Host 的回环地址）。失败抛 `CloudError`。
    public func signInChatGPT(timeout: TimeInterval = 300, openURL: @escaping @Sendable (URL) async -> Void) async throws -> ChatGPTSession.Status {
        var request = Amai_V1_SignInChatGPTRequest()
        request.timeoutSeconds = Int32(timeout)
        let stream: AsyncThrowingStream<Amai_V1_SignInChatGPTResponse, Error> = client.serverStream(
            "amai.v1.ModelAccountService/SignInChatGPT", request
        )
        do {
            for try await event in stream {
                switch event.event {
                case .authorizeURL(let address):
                    guard let url = URL(string: address) else { throw CloudError.invalidResponse }
                    await openURL(url)
                case .account(let account):
                    return Self.account(account)
                case nil:
                    continue
                }
            }
        } catch let error as HostCallError {
            throw Self.cloudError(error)
        }
        throw CloudError.signInRequired("the sign-in did not finish")
    }

    /// 退出登录。返回撤销是否得到确认。
    public func signOutChatGPT() async throws -> Bool {
        let reply: Amai_V1_SignOutChatGPTResponse = try await call("ModelAccountService/SignOutChatGPT", Amai_V1_SignOutChatGPTRequest())
        return reply.revoked
    }

    public func chatGPTModels() async throws -> [ChatGPTModel] {
        do {
            let reply: Amai_V1_ListChatGPTModelsResponse = try await client.unary(
                "amai.v1.ModelAccountService/ListChatGPTModels", Amai_V1_ListChatGPTModelsRequest()
            )
            return reply.models.map { ChatGPTModel(slug: $0.slug, displayName: $0.displayName) }
        } catch let error as HostCallError {
            throw Self.cloudError(error)
        }
    }

    public func markChatGPTWelcomed() async throws {
        let _: Amai_V1_MarkChatGPTWelcomedResponse = try await call("ModelAccountService/MarkChatGPTWelcomed", Amai_V1_MarkChatGPTWelcomedRequest())
    }

    /// Host 对 ChatGPT 调用的结论 → `CloudError`（设置页的说法与进程内相同）。
    static func cloudError(_ error: HostCallError) -> CloudError {
        switch error.code {
        case .failedPrecondition, .unauthenticated: .signInRequired(error.message)
        case .deadlineExceeded: .signInRequired("timed out")
        case .unavailable: .network(error.message)
        default: .local(error.message)
        }
    }

    // MARK: 检测与测试连接（在 Host 所在的机器上）

    public func detectClaudeCode(configuredPath: String) async throws -> Result<ClaudeCodeStatus, CloudError> {
        var request = Amai_V1_DetectClaudeCodeRequest()
        request.configuredPath = configuredPath
        let reply: Amai_V1_DetectClaudeCodeResponse = try await call("ModelAccountService/DetectClaudeCode", request)
        switch reply.result {
        case .status(let status):
            return .success(ClaudeCodeStatus(
                executable: URL(fileURLWithPath: status.executable), version: status.version, loggedIn: status.loggedIn,
                authMethod: status.authMethod.isEmpty ? nil : status.authMethod,
                subscriptionType: status.subscriptionType.isEmpty ? nil : status.subscriptionType
            ))
        case .failure(let failure):
            return .failure(Self.cloudError(failure, provider: .anthropic))
        case nil:
            return .failure(.invalidResponse)
        }
    }

    public struct ConnectionTest: Sendable, Equatable {
        public var model: String
        public var inputTokens: Int
        public var outputTokens: Int
    }

    /// 用 Host 的凭据（或给出的、还没保存的 API Key）发一个极小的请求。
    public func testConnection(_ config: ConsolidationModelConfiguration, apiKey: String?, localModelTag: String) async throws -> Result<ConnectionTest, CloudError> {
        var request = Amai_V1_TestModelConnectionRequest()
        request.model = HostModelSettings.memoryModel(config, localModelTag: localModelTag)
        request.apiKey = apiKey ?? ""
        let reply: Amai_V1_TestModelConnectionResponse = try await call("ModelAccountService/TestModelConnection", request)
        switch reply.result {
        case .success(let success):
            return .success(ConnectionTest(model: success.model, inputTokens: Int(success.inputTokens), outputTokens: Int(success.outputTokens)))
        case .failure(let failure):
            return .failure(Self.cloudError(failure, provider: config.provider))
        case nil:
            return .failure(.invalidResponse)
        }
    }

    /// 失败类别与说明 → `CloudError`（助手状态的 `failure_kind`、`failure_detail` 用同一套类别）。
    public static func cloudError(kind: String, detail: String, provider: CloudProvider) -> CloudError {
        var failure = Amai_V1_ModelCallFailure()
        failure.kind = kind
        failure.detail = detail
        return cloudError(failure, provider: provider)
    }

    /// 契约的失败类别 → `CloudError`（与 Go 的 `llm.ErrorKind` 同一套类别）。
    static func cloudError(_ failure: Amai_V1_ModelCallFailure, provider: CloudProvider) -> CloudError {
        let detail = failure.detail
        switch failure.kind {
        case "missing_api_key": return .missingAPIKey(provider)
        case "missing_model": return .missingModel(provider)
        case "unauthorized": return .unauthorized(detail)
        case "bad_request": return .badRequest(detail)
        case "rate_limited": return .rateLimited()
        case "server": return .server(Int(failure.statusCode))
        case "network", "stream_interrupted": return .network(detail)
        case "refusal": return .refusal(detail.isEmpty ? nil : detail)
        case "truncated": return .truncated
        case "invalid_response": return .invalidResponse
        case "usage_limit": return .planUsageLimit(detail)
        case "plan_not_eligible": return .planNotEligible(detail)
        case "sign_in_required": return .signInRequired(detail)
        case "tool_not_found": return .toolNotFound(detail)
        default: return .local(detail.isEmpty ? failure.kind : detail)
        }
    }
}
