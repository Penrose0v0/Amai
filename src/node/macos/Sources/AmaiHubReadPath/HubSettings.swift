import AmaiModels
import enum AmaiCore.AccessPrincipal
import enum AmaiCore.AccessScope
import enum AmaiCore.PrivacyLevel
import AmaiHubClient
import struct AmaiMemoryUI.PrivacySettingsEnvironment
import AmaiProtocol
import Foundation
import SwiftProtobuf

// 记忆生成归 Hub（ADR-0019）：记忆模型、记忆生成开关、记忆语言、云端引擎的确认、API Key、向量服务、
// ChatGPT 订阅的登录、Claude Code 的检测与测试连接都以 Hub 为准（docs/host-client-architecture.md §8.7）。
// 这里是这些设置与账户在协议上的读写；App 把结果放进设置页用的类型里。

/// Hub 上的记忆模型与记忆生成设置在这台设备上的镜像（只读的一份快照）。
public struct HubModelSettings: Sendable, Equatable {
    /// nil：还没有选记忆模型（契约里来源未指定；旧版的"本机模型"也读作未配置）。
    public var memoryModel: ConsolidationModelConfiguration?
    public var memoryLanguage: String
    public var memoryGenerationEnabled: Bool
    public var confirmedCloudEngine: String?
    public var cloudEngineImages: Bool
    public var storesImages: Bool
    public var imageRetentionDays: Int?
    /// 当前设置推出的记忆生成引擎。
    public var engine: HubMemoryEngine
    /// 助手的模型、云端确认、用户输入的检测开关，以及 Hub 判断的"助手现在能不能用"。
    public var assistant: HubAssistantSettings
    /// 检索用的向量服务（可选）与它现在能不能用。
    public var embedding: HubEmbeddingSettings
    public var version: Int64

    public init(_ reply: Amai_V1_GetSettingsResponse) {
        self.init(
            settings: reply.settings, engine: reply.memoryEngine, version: reply.version, assistantStatus: reply.assistantStatus,
            embeddingStatus: reply.embeddingStatus
        )
    }

    public init(
        settings: Amai_V1_HostSettings, engine: Amai_V1_MemoryEngine, version: Int64,
        assistantStatus: Amai_V1_AssistantStatus = Amai_V1_AssistantStatus(),
        embeddingStatus: Amai_V1_EmbeddingStatus = Amai_V1_EmbeddingStatus()
    ) {
        memoryModel = HubModelSettings.configuration(settings.memoryModel)
        memoryLanguage = settings.memoryLanguage
        memoryGenerationEnabled = settings.memoryGenerationEnabled
        confirmedCloudEngine = settings.hasConfirmedCloudEngine && !settings.confirmedCloudEngine.isEmpty ? settings.confirmedCloudEngine : nil
        cloudEngineImages = settings.cloudEngineImages
        storesImages = settings.storesImages
        imageRetentionDays = settings.hasImageRetentionDays ? Int(settings.imageRetentionDays) : nil
        self.engine = HubMemoryEngine(engine)
        assistant = HubAssistantSettings(settings.assistant, status: assistantStatus)
        embedding = HubEmbeddingSettings(settings.embedding, status: embeddingStatus)
        self.version = version
    }

    /// 契约里的记忆模型设置 → App 的配置类型。来源未指定（或不认识）时为 nil：还没有选模型。
    public static func configuration(_ model: Amai_V1_MemoryModelSettings) -> ConsolidationModelConfiguration? {
        var config = ConsolidationModelConfiguration()
        switch model.source {
        case .apiKey: config.mode = .apiKey
        case .chatgptPlan: config.mode = .chatgptPlan
        case .claudeCode: config.mode = .claudeCode
        default: return nil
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

    /// App 的配置类型 → 契约里的记忆模型设置。nil（以及已经没有的本机来源）写成未指定：未配置。
    public static func memoryModel(_ config: ConsolidationModelConfiguration?) -> Amai_V1_MemoryModelSettings {
        var model = Amai_V1_MemoryModelSettings()
        guard let config else { return model }
        model.source = switch config.mode {
        case .local: .unspecified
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
        return model
    }
}

/// Hub 上的助手设置（契约的 `AssistantSettings` 与 `AssistantStatus`）。对应 App 的 `AssistantConfiguration` 里
/// 的 agent、cloudAcknowledged、screenUserInput；访问授权与快捷键不在这里。
public struct HubAssistantSettings: Sendable, Equatable {
    /// Hub 判断的"助手现在能不能用"。
    public enum Readiness: Sendable, Equatable {
        case ready, noModel, cloudNotAcknowledged
        /// 构造不出模型：原因类别与说明同 `ModelCallFailure`（`HubReadPath.cloudError` 还原成 `CloudError`）。
        case unavailable(kind: String, detail: String)
        /// Hub 没有给出（旧版本，或没有接入助手）。
        case unknown
    }

    /// 助手模型的来源与参数；nil 表示还没有选（助手不可用）。
    public var model: ConsolidationModelConfiguration?
    public var cloudAcknowledged: Bool
    public var screenUserInput: Bool
    public var readiness: Readiness

    public init(
        model: ConsolidationModelConfiguration?, cloudAcknowledged: Bool, screenUserInput: Bool, readiness: Readiness = .unknown
    ) {
        self.model = model
        self.cloudAcknowledged = cloudAcknowledged
        self.screenUserInput = screenUserInput
        self.readiness = readiness
    }

    init(_ settings: Amai_V1_AssistantSettings, status: Amai_V1_AssistantStatus) {
        model = settings.hasModel ? HubModelSettings.configuration(settings.model) : nil
        cloudAcknowledged = settings.cloudAcknowledged
        screenUserInput = settings.screenUserInput
        readiness = switch status.readiness {
        case .ready: .ready
        case .noModel: .noModel
        case .cloudNotAcknowledged: .cloudNotAcknowledged
        case .unavailable: .unavailable(kind: status.failureKind, detail: status.failureDetail)
        default: .unknown
        }
    }

    /// 契约里的助手设置（整段写回时用）。
    var proto: Amai_V1_AssistantSettings {
        var out = Amai_V1_AssistantSettings()
        if let model, model.mode != .local { out.model = HubModelSettings.memoryModel(model) }
        out.cloudAcknowledged = cloudAcknowledged
        out.screenUserInput = screenUserInput
        return out
    }
}

/// 记忆生成引擎（契约的 `MemoryEngine`）。
public struct HubMemoryEngine: Sendable, Equatable {
    /// 会把内容发出 Hub 所在的机器。
    public var cloud: Bool
    /// 云端引擎的访问主体名；在 Hub 所在的机器上运行的模型（本机的外部服务）为空。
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

/// 检索用的向量服务（契约的 `EmbeddingSettings` 与 `EmbeddingStatus`）。地址为空表示没有配置：检索只用关键词。
public struct HubEmbeddingSettings: Sendable, Equatable {
    public enum Readiness: Sendable, Equatable {
        case notConfigured, ready
        /// 远程服务（不在 Hub 所在的机器上）还没有确认：确认之前不调用它，检索只用关键词。
        case remoteNotConfirmed
        /// Hub 没有给出（旧版本）。
        case unknown
    }

    public var baseURL: String
    public var model: String
    /// 用户确认过的远程地址（与 `baseURL` 相同时远程服务才会被调用）。
    public var confirmedRemote: String
    public var readiness: Readiness
    /// 服务不在 Hub 所在的机器上：被检索的内容会发给它。
    public var remote: Bool

    public init(baseURL: String = "", model: String = "", confirmedRemote: String = "", readiness: Readiness = .notConfigured, remote: Bool = false) {
        self.baseURL = baseURL
        self.model = model
        self.confirmedRemote = confirmedRemote
        self.readiness = readiness
        self.remote = remote
    }

    init(_ settings: Amai_V1_EmbeddingSettings, status: Amai_V1_EmbeddingStatus) {
        baseURL = settings.baseURL
        model = settings.model
        confirmedRemote = settings.confirmedRemote
        readiness = switch status.readiness {
        case .notConfigured: .notConfigured
        case .ready: .ready
        case .remoteNotConfirmed: .remoteNotConfirmed
        default: .unknown
        }
        remote = status.remote
    }
}

/// Hub 上记忆生成的运行状态（契约的 `MemoryGenerationStatus`）。
public struct HubMemoryGenerationStatus: Sendable, Equatable {
    public enum Readiness: Sendable, Equatable {
        case ready, notConfigured, cloudNotConfirmed, unavailable
        /// Hub 没有接入记忆生成（或本次进程以 `--memory-generation=off` 启动）。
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
        case .notConfigured: .notConfigured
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

extension HubReadPath {
    // MARK: 记忆模型与记忆生成

    public func modelSettings() async throws -> HubModelSettings {
        HubModelSettings(try await settings())
    }

    /// 改 Hub 的设置。先读当前版本再写（界面没有"读到的版本"；同一个用户在两处同时改时后写的生效），
    /// 版本冲突（ABORTED）时重读一次再写。
    public func updateSettings(
        _ paths: [String], _ change: @Sendable (inout Amai_V1_HostSettings, Amai_V1_GetSettingsResponse) -> Void
    ) async throws -> HubModelSettings {
        let reply = try await updateSettingsReply(paths, change)
        return HubModelSettings(
            settings: reply.settings, engine: reply.memoryEngine, version: reply.version, assistantStatus: reply.assistantStatus,
            embeddingStatus: reply.embeddingStatus
        )
    }

    /// `updateSettings` 的原始回复（含 `HubModelSettings` 里没有的项，例如定时备份）。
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
            } catch let error as HubCallError where error.code == .aborted && attempt == 0 {
                attempt += 1
            } catch {
                throw Self.translate(error)
            }
        }
    }

    /// 保存记忆模型（与 `AppModel.applyConsolidationModel` 相同的三项：模型、可选的开关、可选的确认）。
    public func setMemoryModel(
        _ config: ConsolidationModelConfiguration, generation: Bool? = nil, confirmCloudEngine: String? = nil
    ) async throws -> HubModelSettings {
        var paths = ["memory_model"]
        if generation != nil { paths.append("memory_generation_enabled") }
        if confirmCloudEngine != nil { paths.append("confirmed_cloud_engine") }
        return try await updateSettings(paths) { settings, _ in
            settings.memoryModel = HubModelSettings.memoryModel(config)
            if let generation { settings.memoryGenerationEnabled = generation }
            if let confirmCloudEngine { settings.confirmedCloudEngine = confirmCloudEngine }
        }
    }

    public func setMemoryGeneration(enabled: Bool, confirmCloudEngine: String? = nil) async throws -> HubModelSettings {
        var paths = ["memory_generation_enabled"]
        if confirmCloudEngine != nil { paths.append("confirmed_cloud_engine") }
        return try await updateSettings(paths) { settings, _ in
            settings.memoryGenerationEnabled = enabled
            if let confirmCloudEngine { settings.confirmedCloudEngine = confirmCloudEngine }
        }
    }

    public func setMemoryLanguage(_ language: String) async throws -> HubModelSettings {
        try await updateSettings(["memory_language"]) { settings, _ in settings.memoryLanguage = language }
    }

    /// 保存助手的设置（整段：模型、云端确认、用户输入的检测开关）。对应 `AppModel.applyAssistant` 里写 `config.json` 的这三项。
    public func setAssistant(_ assistant: HubAssistantSettings) async throws -> HubModelSettings {
        let section = assistant.proto
        return try await updateSettings(["assistant"]) { settings, _ in settings.assistant = section }
    }

    /// 保存向量服务（地址与模型；地址为空表示不用向量，检索只用关键词）。`confirmRemote` 为 true 时同时确认这个远程地址：
    /// 被检索的内容与问题会发给它（Hub 只在确认的地址与当前地址相同时调用远程服务）。
    public func setEmbedding(baseURL: String, model: String, confirmRemote: Bool) async throws -> HubModelSettings {
        try await updateSettings(["embedding"]) { settings, current in
            settings.embedding.baseURL = baseURL
            settings.embedding.model = model
            let previous = current.settings.embedding.confirmedRemote
            settings.embedding.confirmedRemote = confirmRemote ? baseURL : previous
        }
    }

    // MARK: 定时备份

    /// Hub 的定时备份设置（生效的取值与备份目录）。
    public func scheduledBackup() async throws -> PrivacySettingsEnvironment.ScheduledBackup {
        Self.scheduledBackup(try await settings().settings.backup)
    }

    /// 开启或关闭 Hub 的定时备份（只写 `backup.enabled`），返回保存之后生效的设置。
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
    public func describeMemoryEngine(_ config: ConsolidationModelConfiguration) async throws -> HubMemoryEngine {
        var request = Amai_V1_DescribeMemoryEngineRequest()
        request.model = HubModelSettings.memoryModel(config)
        let reply: Amai_V1_DescribeMemoryEngineResponse = try await call("ModelAccountService/DescribeMemoryEngine", request)
        return HubMemoryEngine(reply.engine)
    }

    public func memoryGenerationStatus() async throws -> HubMemoryGenerationStatus {
        HubMemoryGenerationStatus(try await status().memoryGeneration)
    }

    // MARK: API Key

    static func secretName(_ provider: CloudProvider) -> Amai_V1_SecretName {
        provider == .openai ? .openaiApiKey : .anthropicApiKey
    }

    /// 已保存的 API Key 的掩码（末 4 位），按 Provider。没有保存的不在结果里。不含明文。
    public func apiKeys() async throws -> [CloudProvider: String] {
        try await secrets().providers
    }

    /// 已保存的凭据的掩码：模型的 API Key 按 Provider，向量服务的 Key 单独一项。
    public func secrets() async throws -> (providers: [CloudProvider: String], embedding: String?) {
        let reply: Amai_V1_ListSecretsResponse = try await call("SettingsService/ListSecrets", Amai_V1_ListSecretsRequest())
        var out: [CloudProvider: String] = [:]
        var embedding: String?
        for secret in reply.secrets where secret.isSet {
            switch secret.name {
            case .anthropicApiKey: out[.anthropic] = secret.masked
            case .openaiApiKey: out[.openai] = secret.masked
            case .embeddingApiKey: embedding = secret.masked
            default: break
            }
        }
        return (out, embedding)
    }

    /// 向量服务的 API Key（可空：本机的服务通常不要）。存进 Hub 的凭据存储，返回掩码。
    @discardableResult
    public func setEmbeddingKey(_ key: String) async throws -> String {
        var request = Amai_V1_SetSecretRequest()
        request.name = .embeddingApiKey
        request.value = key
        let reply: Amai_V1_SetSecretResponse = try await call("SettingsService/SetSecret", request)
        return reply.secret.masked
    }

    public func deleteEmbeddingKey() async throws {
        var request = Amai_V1_DeleteSecretRequest()
        request.name = .embeddingApiKey
        let _: Amai_V1_DeleteSecretResponse = try await call("SettingsService/DeleteSecret", request)
    }

    /// 存进 Hub 的凭据存储（不留在这台设备上）。返回掩码。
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

    /// 助手（`assistant`）现在的授权。以 Hub 的授权表为准（ADR-0026），设备上不另存一份。
    public func assistantAccess() async throws -> AssistantAccess { try await access(of: .assistant) }

    /// 一个下游主体（内置助手、外部 Agent）现在的授权。
    public func access(of principal: AccessPrincipal) async throws -> AssistantAccess {
        AssistantAccess(try await grants().reduce(into: [:]) { ceilings, grant in
            guard grant.principal == principal.identifier, let scope = AccessScope(storageValue: grant.scope) else { return }
            ceilings[scope] = grant.maxLevel
        })
    }

    /// 用户修改了助手的授权：整体替换 Hub 上的。
    public func syncAssistantGrants(_ access: AssistantAccess) async throws {
        _ = try await sendAssistantGrants(access, onlyIfUnset: false)
    }

    /// 助手授权的初始值：只在 Hub 上从来没有设定过时写入，返回是否写入。由 Hub 所在机器上的 App 给出。
    @discardableResult
    public func initializeAssistantGrants(_ access: AssistantAccess) async throws -> Bool {
        try await sendAssistantGrants(access, onlyIfUnset: true)
    }

    private func sendAssistantGrants(_ access: AssistantAccess, onlyIfUnset: Bool) async throws -> Bool {
        var request = Amai_V1_SyncAssistantGrantsRequest()
        request.ceilings = access.ceilings.sorted { $0.key.storageValue < $1.key.storageValue }.map { scope, level in
            var ceiling = Amai_V1_AssistantGrantCeiling()
            ceiling.scope = scope.storageValue
            ceiling.maxLevel = Self.level(level)
            return ceiling
        }
        request.onlyIfUnset = onlyIfUnset
        let reply: Amai_V1_SyncAssistantGrantsResponse = try await call("PrivacyService/SyncAssistantGrants", request)
        return reply.applied
    }

    // MARK: ChatGPT 订阅（在 Hub 上登录）

    static func account(_ account: Amai_V1_ChatGPTAccount) -> ChatGPTAccountStatus {
        ChatGPTAccountStatus(
            signedIn: account.signedIn, email: account.email.isEmpty ? nil : account.email,
            planUsageGranted: account.planUsageGranted, needsWelcome: account.needsWelcome
        )
    }

    public func chatGPTAccount() async throws -> ChatGPTAccountStatus {
        let reply: Amai_V1_GetChatGPTAccountResponse = try await call("ModelAccountService/GetChatGPTAccount", Amai_V1_GetChatGPTAccountRequest())
        return Self.account(reply.account)
    }

    /// 浏览器登录：Hub 在它所在机器的 127.0.0.1 上监听回调，这里用 `openURL` 打开授权页并等到登录完成。
    /// 只在这台设备与 Hub 同机时可用（浏览器要能回调到 Hub 的回环地址）。失败抛 `CloudError`。
    public func signInChatGPT(timeout: TimeInterval = 300, openURL: @escaping @Sendable (URL) async -> Void) async throws -> ChatGPTAccountStatus {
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
        } catch let error as HubCallError {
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
        } catch let error as HubCallError {
            throw Self.cloudError(error)
        }
    }

    public func markChatGPTWelcomed() async throws {
        let _: Amai_V1_MarkChatGPTWelcomedResponse = try await call("ModelAccountService/MarkChatGPTWelcomed", Amai_V1_MarkChatGPTWelcomedRequest())
    }

    /// Hub 对 ChatGPT 调用的结论 → `CloudError`（设置页的说法与进程内相同）。
    static func cloudError(_ error: HubCallError) -> CloudError {
        switch error.code {
        case .failedPrecondition, .unauthenticated: .signInRequired(error.message)
        case .deadlineExceeded: .signInRequired("timed out")
        case .unavailable: .network(error.message)
        default: .local(error.message)
        }
    }

    // MARK: 检测与测试连接（在 Hub 所在的机器上）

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

    /// 用 Hub 的凭据（或给出的、还没保存的 API Key）发一个极小的请求。
    public func testConnection(_ config: ConsolidationModelConfiguration, apiKey: String?) async throws -> Result<ConnectionTest, CloudError> {
        var request = Amai_V1_TestModelConnectionRequest()
        request.model = HubModelSettings.memoryModel(config)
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
