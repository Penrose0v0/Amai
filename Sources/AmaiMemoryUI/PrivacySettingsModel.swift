// 不整体引入 AmaiCore：它有一个名为 `Observation` 的类型，会挡住 `@Observable` 宏展开时用到的 Observation 模块。
import enum AmaiCore.AccessPrincipal
import enum AmaiCore.AccessScope
import enum AmaiCore.PrivacyLevel
import AmaiMemory
import AmaiStore
import Foundation
import Observation

// MARK: - 与 App 之间的接口

/// Amai 自己的记忆生成引擎。引擎在别的设置页选择，这里只读地显示它，用来说明内容会不会离开这台 Mac。
public enum MemoryEngineKind: Sendable, Equatable {
    case onDevice
    /// 用户选定的云端模型；`name` 是给用户看的名称。
    case cloud(name: String)
}

/// 隐私与授权设置页用到的操作：授权表与容量统计来自主数据库，保留期限与引擎相关的设置来自 App 的配置。
///
/// 两类主体分开处理：
/// - **记忆生成引擎**（本机模型，或用户选定的云端模型）：用户选定云端模型即构成授权，不走授权表。
///   这里只需要知道当前是哪一种，以及"是否允许把图像发给云端引擎"这一个开关；
/// - **外部 Agent**（MCP 客户端等，`external:…`）：按范围授权，记在主数据库的授权表里。
///
/// 保留期限与引擎的设置用回调交给 App：它们保存在 `config.json`，这个模块不依赖配置的实现。
public struct PrivacySettingsEnvironment: Sendable {
    public var grants: @Sendable () async throws -> [AccessGrant]
    public var setGrant: @Sendable (AccessPrincipal, AccessScope, PrivacyLevel, _ sensitiveConfirmed: Bool, _ allowsImages: Bool) async throws -> Void
    public var removeGrant: @Sendable (AccessPrincipal, AccessScope) async throws -> Void
    public var statistics: @Sendable () async throws -> StoreStatistics
    /// 感知文本的保留天数；nil 表示永久保留。
    public var loadTextRetentionDays: @Sendable () async throws -> Int?
    public var saveTextRetentionDays: @Sendable (Int?) async throws -> Void
    /// 当前的记忆生成引擎；App 没有提供时为 nil，界面只显示通用的说明。
    public var memoryEngine: @Sendable () async -> MemoryEngineKind?
    /// 是否允许把图像发给云端引擎。默认关闭。
    public var loadCloudEngineImages: @Sendable () async throws -> Bool
    public var saveCloudEngineImages: @Sendable (Bool) async throws -> Void
    /// 屏幕画面（脱敏后的图像）的保留方式。只读展示：期限保存在配置文件里（经 Host 时是 Host 的设置）。
    /// 与其他设置一样在 `load()` 时读取（经 Host 时要走一次网络）。App 没有提供、或读取失败时不显示这一行。
    public var imageRetention: (@Sendable () async throws -> ImageRetention)?
    /// Host 的定时备份（开关 `hostReadPath` 打开时由 Host 提供；v0.3.x 的进程内实现没有定时备份，为 nil 时不显示）。
    public var scheduledBackup: ScheduledBackupAccess?

    /// Host 的定时备份设置（生效的取值）。
    public struct ScheduledBackup: Sendable, Equatable {
        public var enabled: Bool
        /// 保留最近几份。
        public var keep: Int
        /// 两份之间的小时数。
        public var intervalHours: Int
        /// 备份目录（在 Host 所在的机器上）；为空表示 Host 没有配置备份目录。
        public var directory: String

        public init(enabled: Bool, keep: Int, intervalHours: Int, directory: String) {
            self.enabled = enabled
            self.keep = keep
            self.intervalHours = intervalHours
            self.directory = directory
        }
    }

    /// 定时备份的读写。
    public struct ScheduledBackupAccess: Sendable {
        public var load: @Sendable () async throws -> ScheduledBackup
        /// 改开关，返回保存之后生效的设置。
        public var setEnabled: @Sendable (Bool) async throws -> ScheduledBackup

        public init(
            load: @escaping @Sendable () async throws -> ScheduledBackup,
            setEnabled: @escaping @Sendable (Bool) async throws -> ScheduledBackup
        ) {
            self.load = load
            self.setEnabled = setEnabled
        }
    }

    /// 屏幕画面的保留方式。
    public enum ImageRetention: Sendable, Equatable {
        /// 不保存画面，只保存文字。
        case notStored
        case days(Int)
        case forever
    }

    public init(
        grants: @escaping @Sendable () async throws -> [AccessGrant],
        setGrant: @escaping @Sendable (AccessPrincipal, AccessScope, PrivacyLevel, _ sensitiveConfirmed: Bool, _ allowsImages: Bool) async throws -> Void,
        removeGrant: @escaping @Sendable (AccessPrincipal, AccessScope) async throws -> Void,
        statistics: @escaping @Sendable () async throws -> StoreStatistics,
        loadTextRetentionDays: @escaping @Sendable () async throws -> Int?,
        saveTextRetentionDays: @escaping @Sendable (Int?) async throws -> Void,
        memoryEngine: @escaping @Sendable () async -> MemoryEngineKind? = { nil },
        loadCloudEngineImages: @escaping @Sendable () async throws -> Bool,
        saveCloudEngineImages: @escaping @Sendable (Bool) async throws -> Void
    ) {
        self.grants = grants
        self.setGrant = setGrant
        self.removeGrant = removeGrant
        self.statistics = statistics
        self.loadTextRetentionDays = loadTextRetentionDays
        self.saveTextRetentionDays = saveTextRetentionDays
        self.memoryEngine = memoryEngine
        self.loadCloudEngineImages = loadCloudEngineImages
        self.saveCloudEngineImages = saveCloudEngineImages
    }

    /// 真实实现：授权与统计包一层主数据库。授权规则由数据库保证，这里不重复判断。
    public static func database(
        _ database: AmaiDatabase,
        loadTextRetentionDays: @escaping @Sendable () async throws -> Int?,
        saveTextRetentionDays: @escaping @Sendable (Int?) async throws -> Void,
        memoryEngine: @escaping @Sendable () async -> MemoryEngineKind? = { nil },
        loadCloudEngineImages: @escaping @Sendable () async throws -> Bool,
        saveCloudEngineImages: @escaping @Sendable (Bool) async throws -> Void
    ) -> PrivacySettingsEnvironment {
        PrivacySettingsEnvironment(
            grants: { try await database.grants() },
            setGrant: { principal, scope, level, sensitiveConfirmed, allowsImages in
                try await database.setGrant(
                    principal: principal, scope: scope, maxLevel: level,
                    sensitiveConfirmed: sensitiveConfirmed, allowsImages: allowsImages
                )
            },
            removeGrant: { try await database.removeGrant(principal: $0, scope: $1) },
            statistics: { try await database.statistics() },
            loadTextRetentionDays: loadTextRetentionDays,
            saveTextRetentionDays: saveTextRetentionDays,
            memoryEngine: memoryEngine,
            loadCloudEngineImages: loadCloudEngineImages,
            saveCloudEngineImages: saveCloudEngineImages
        )
    }

    /// 主数据库没有打开时使用。保留期限与引擎的设置在配置文件里，仍然可以查看和修改。
    public static func unavailable(
        _ reason: ObservationStoreUnavailable,
        loadTextRetentionDays: @escaping @Sendable () async throws -> Int?,
        saveTextRetentionDays: @escaping @Sendable (Int?) async throws -> Void,
        memoryEngine: @escaping @Sendable () async -> MemoryEngineKind? = { nil },
        loadCloudEngineImages: @escaping @Sendable () async throws -> Bool,
        saveCloudEngineImages: @escaping @Sendable (Bool) async throws -> Void
    ) -> PrivacySettingsEnvironment {
        PrivacySettingsEnvironment(
            grants: { throw reason },
            setGrant: { _, _, _, _, _ in throw reason },
            removeGrant: { _, _ in throw reason },
            statistics: { throw reason },
            loadTextRetentionDays: loadTextRetentionDays,
            saveTextRetentionDays: saveTextRetentionDays,
            memoryEngine: memoryEngine,
            loadCloudEngineImages: loadCloudEngineImages,
            saveCloudEngineImages: saveCloudEngineImages
        )
    }
}

// MARK: - 授权的呈现与编辑

/// 授权表里的主体与范围是字符串；这里把它们还原成类型，并给出界面上的写法。
enum GrantPresentation {
    /// `external:<名称>` 或 `device:<名称>`；其他写法认不出来，返回 nil。
    static func principal(_ identifier: String) -> AccessPrincipal? {
        if identifier.hasPrefix("external:") { return nonEmpty(identifier.dropFirst(9)).map(AccessPrincipal.external) }
        if identifier.hasPrefix("device:") { return nonEmpty(identifier.dropFirst(7)).map(AccessPrincipal.onDevice) }
        return nil
    }

    /// 可以授权给下游主体的范围；引擎的整体授权（`engine`）与认不出来的写法返回 nil。
    static func scope(_ value: String) -> AccessScope? {
        guard let scope = AccessScope(storageValue: value), scope != .engine else { return nil }
        return scope
    }

    private static func nonEmpty(_ text: Substring) -> String? {
        text.isEmpty ? nil : String(text)
    }

    /// 可以新增授权的范围：感知数据、活动记录、主数据库的六个记忆分区（含 social）。
    static let scopes: [AccessScope] = [.observation, .activity] + AmaiDatabase.memoryCategories.map { .memory($0) }

    static func scopeName(_ scope: AccessScope) -> String {
        switch scope {
        case .observation: String(localized: "感知数据")
        case .activity: String(localized: "活动记录")
        case .memory(let category):
            String(localized: "记忆 · \(MemoryCategory(rawValue: category)?.localizedName ?? category)")
        // 云端引擎的整体授权：不在"外部 Agent 的访问授权"里管理，只会出现在只读的"其他记录"里。
        case .engine: String(localized: "Amai 的记忆生成")
        }
    }

    /// 授权表里的这个主体是不是外部 Agent（`external:…`）。只有它们的授权在这个界面里管理。
    static func isAgent(_ identifier: String) -> Bool {
        principal(identifier)?.isExternal == true
    }

    /// 内置助手的授权（主体 `assistant`）：在「助手」设置里修改，这里只读显示。
    static func isAssistant(_ identifier: String) -> Bool {
        identifier == AccessPrincipal.assistant.identifier
    }

    /// 外部 Agent 的名称（去掉类别前缀）与类别说明。
    static func agentName(_ identifier: String) -> (name: String, kind: String) {
        if identifier.hasPrefix("external:mcp:") {
            return (String(identifier.dropFirst(13)), String(localized: "MCP 客户端"))
        }
        if identifier.hasPrefix("external:") {
            return (String(identifier.dropFirst(9)), String(localized: "外部 Agent"))
        }
        return (identifier, "")
    }
}

/// 新增或修改一条授权时的草稿。
public struct GrantDraft: Sendable, Equatable {
    public enum PrincipalKind: Hashable, Sendable {
        /// MCP 客户端：标识是 `external:mcp:<名称>`，名称即 `amai-mcp --client` 的参数。
        case mcpClient
        /// 其他外部 Agent：标识是 `external:<名称>`。
        case otherExternal
    }

    /// 正在修改的授权；nil 表示新增。修改时主体与范围不能变。
    public let editing: AccessGrant?
    public var kind = PrincipalKind.mcpClient
    public var name = ""
    public var scope = AccessScope.observation
    /// 外部 Agent 的默认上限是 L1。
    public var maxLevel = PrivacyLevel(rawValue: PrivacyLabels.agentDefaultCeiling) ?? .personal
    /// 图像授权默认关闭。
    public var allowsImages = false

    init(editing: AccessGrant? = nil) {
        self.editing = editing
    }

    /// 草稿对应的主体；名称没有填或不合法时为 nil。
    public var principal: AccessPrincipal? {
        if let editing { return GrantPresentation.principal(editing.principal) }
        // 用户可能把完整的标识粘贴进来：去掉重复的前缀。
        var text = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("external:") { text.removeFirst(9) }
        switch kind {
        case .mcpClient:
            if text.hasPrefix("mcp:") { text.removeFirst(4) }
            guard Self.isValidName(text) else { return nil }
            return .external("mcp:\(text)")
        case .otherExternal:
            guard Self.isValidName(text) else { return nil }
            return .external(text)
        }
    }

    static func isValidName(_ text: String) -> Bool {
        !text.isEmpty && !text.contains(where: \.isWhitespace)
    }
}

/// 感知文本保留期限的草稿。
public struct RetentionDraft: Sendable, Equatable {
    public var keepsForever: Bool
    public var days: Int

    public init(keepsForever: Bool = true, days: Int = 90) {
        self.keepsForever = keepsForever
        self.days = days
    }

    init(saved: Int?) {
        self.init(keepsForever: saved == nil, days: saved ?? 90)
    }

    /// 要保存的值；nil 表示永久保留。
    public var value: Int? { keepsForever ? nil : days }
}

// MARK: - 视图模型

/// 隐私与授权设置页的状态与操作：授权的新增 / 修改 / 撤销、保留期限、存储概况。
///
/// 访问规则由数据库保证（L3 不可授予、把 L2 授予外部 Agent需要确认）。这里做两件事：
/// 把需要用户单独确认的步骤做成明确的状态，以及把数据库拒绝时的错误翻译成用户看得懂的话。
@MainActor
@Observable
public final class PrivacySettingsModel {
    public enum Phase: Sendable, Equatable {
        case idle, loading, loaded
        case failed(ObservationUIError)
    }

    public enum EngineImagesPhase: Sendable, Equatable {
        case loading
        case loaded(allowed: Bool)
        case failed(ObservationUIError)
    }

    public enum ScheduledBackupPhase: Sendable, Equatable {
        case loading
        case loaded(PrivacySettingsEnvironment.ScheduledBackup)
        case failed(ObservationUIError)
    }

    public enum RetentionPhase: Sendable, Equatable {
        case loading
        /// 已保存的保留天数；nil 表示永久保留。
        case loaded(days: Int?)
        case failed(ObservationUIError)
    }

    /// 授权表与统计的读取状态。
    public private(set) var phase = Phase.idle
    public private(set) var grants: [AccessGrant] = []
    public private(set) var statistics: StoreStatistics?
    /// 撤销失败等列表上的错误。
    public private(set) var listError: String?

    /// 非 nil 时正在新增或修改一条授权。
    public private(set) var draft: GrantDraft?
    public private(set) var draftError: String?
    /// 草稿要把 L2 开放给外部 Agent，正在等用户单独确认。
    public private(set) var awaitingSensitiveConfirmation = false
    public private(set) var isSaving = false

    /// 当前的记忆生成引擎；App 没有提供时为 nil。
    public private(set) var memoryEngine: MemoryEngineKind?
    public private(set) var cloudEngineImages = EngineImagesPhase.loading
    public private(set) var cloudEngineImagesError: String?

    public private(set) var retention = RetentionPhase.loading
    public var retentionDraft = RetentionDraft()
    public private(set) var retentionError: String?
    /// 新的期限比原来短，会删除数据，正在等用户确认。
    public private(set) var awaitingRetentionConfirmation = false
    public private(set) var isSavingRetention = false

    private let env: PrivacySettingsEnvironment

    /// 屏幕画面的保留方式（只读）。读到之前、App 没有提供或读取失败时为 nil。
    public private(set) var imageRetention: PrivacySettingsEnvironment.ImageRetention?

    /// Host 的定时备份；App 没有提供（开关 `hostReadPath` 关闭）时为 nil，界面不显示这一段。
    public private(set) var scheduledBackup: ScheduledBackupPhase?
    public private(set) var scheduledBackupError: String?

    public init(env: PrivacySettingsEnvironment) {
        self.env = env
        scheduledBackup = env.scheduledBackup == nil ? nil : .loading
    }

    // MARK: 读取

    public func load() async {
        phase = .loading
        listError = nil
        do {
            // 先都取到再赋值：不让界面出现"授权是新的、统计是旧的"的中间状态。
            let grants = try await env.grants()
            let statistics = try await env.statistics()
            self.grants = grants
            self.statistics = statistics
            phase = .loaded
        } catch {
            grants = []
            statistics = nil
            phase = .failed(ObservationUIError(error))
        }
        // 引擎的设置与保留期限在配置文件里，与数据库能不能打开无关。
        memoryEngine = await env.memoryEngine()
        do {
            cloudEngineImages = .loaded(allowed: try await env.loadCloudEngineImages())
            cloudEngineImagesError = nil
        } catch {
            cloudEngineImages = .failed(ObservationUIError(error))
        }
        do {
            let days = try await env.loadTextRetentionDays()
            retention = .loaded(days: days)
            retentionDraft = RetentionDraft(saved: days)
            retentionError = nil
        } catch {
            retention = .failed(ObservationUIError(error))
        }
        imageRetention = try? await env.imageRetention?()
        if let access = env.scheduledBackup {
            do {
                scheduledBackup = .loaded(try await access.load())
                scheduledBackupError = nil
            } catch {
                scheduledBackup = .failed(ObservationUIError(error))
            }
        }
    }

    // MARK: 定时备份

    /// 开启或关闭 Host 的定时备份。立即保存；保存失败时界面上的值保持原样并给出原因。
    public func setScheduledBackup(_ enabled: Bool) async {
        guard let access = env.scheduledBackup, case .loaded(let current) = scheduledBackup, current.enabled != enabled else { return }
        do {
            scheduledBackup = .loaded(try await access.setEnabled(enabled))
            scheduledBackupError = nil
        } catch {
            scheduledBackupError = String(localized: "这项设置没有保存：\(ObservationUIError(error).message)")
        }
    }

    // MARK: 记忆生成引擎

    /// 是否允许把图像发给云端引擎。立即保存；保存失败时界面上的值保持原样并给出原因。
    public func setCloudEngineImages(_ allowed: Bool) async {
        guard case .loaded(let current) = cloudEngineImages, current != allowed else { return }
        do {
            try await env.saveCloudEngineImages(allowed)
            cloudEngineImages = .loaded(allowed: allowed)
            cloudEngineImagesError = nil
        } catch {
            cloudEngineImagesError = String(localized: "这项设置没有保存：\(ObservationUIError(error).message)")
        }
    }

    // MARK: 外部 Agent 的授权

    /// 外部 Agent 的授权（`external:…`）。这个界面只管理它们。
    public var agentGrants: [AccessGrant] {
        grants.filter { GrantPresentation.isAgent($0.principal) }
    }

    /// 内置助手的授权，按 `AssistantAccess.scopes` 的顺序。只显示，在「助手」设置里修改。
    public var assistantGrants: [AccessGrant] {
        let order = AssistantAccess.scopes.map(\.storageValue)
        return grants.filter { GrantPresentation.isAssistant($0.principal) }
            .sorted { (order.firstIndex(of: $0.scope) ?? order.count) < (order.firstIndex(of: $1.scope) ?? order.count) }
    }

    /// 授权表里既不属于外部 Agent、也不属于助手的记录。只显示，不在这里修改。
    public var otherGrants: [AccessGrant] {
        grants.filter { !GrantPresentation.isAgent($0.principal) && !GrantPresentation.isAssistant($0.principal) }
    }

    /// 新增授权。`principal` 非 nil 时为已有的主体再加一个范围（标识形如 `external:mcp:claude-desktop`）。
    public func beginAdd(principal identifier: String? = nil) {
        var draft = GrantDraft()
        if let identifier {
            if identifier.hasPrefix("external:mcp:") {
                draft.kind = .mcpClient
                draft.name = String(identifier.dropFirst(13))
            } else if identifier.hasPrefix("external:") {
                draft.kind = .otherExternal
                draft.name = String(identifier.dropFirst(9))
            }
        }
        // 默认选这个主体还没有授权的第一个范围。
        if let principal = draft.principal {
            let taken = Set(grants.filter { $0.principal == principal.identifier }.map(\.scope))
            draft.scope = GrantPresentation.scopes.first { !taken.contains($0.storageValue) } ?? .observation
        }
        present(draft)
    }

    public func beginEdit(_ grant: AccessGrant) {
        guard GrantPresentation.isAgent(grant.principal), let scope = GrantPresentation.scope(grant.scope) else { return }
        var draft = GrantDraft(editing: grant)
        draft.scope = scope
        draft.maxLevel = grant.maxLevel
        draft.allowsImages = grant.allowsImages
        present(draft)
    }

    private func present(_ draft: GrantDraft) {
        self.draft = draft
        draftError = nil
        awaitingSensitiveConfirmation = false
    }

    /// 修改草稿。草稿一变，之前的确认与错误都作废。
    public func updateDraft(_ change: (inout GrantDraft) -> Void) {
        guard var draft, !isSaving else { return }
        change(&draft)
        guard draft != self.draft else { return }
        present(draft)
    }

    public func cancelDraft() {
        guard !isSaving else { return }
        draft = nil
        draftError = nil
        awaitingSensitiveConfirmation = false
    }

    /// 保存草稿。要把 L2 开放给外部 Agent、而这条授权此前没有确认过时，不写入，转为等待单独确认。
    public func saveDraft() async {
        guard let draft, !isSaving else { return }
        guard let principal = draft.principal else {
            draftError = String(localized: "请填写 Agent 的名称，名称里不能有空格。")
            return
        }
        if draft.editing == nil,
           grants.contains(where: { $0.principal == principal.identifier && $0.scope == draft.scope.storageValue }) {
            draftError = String(localized: "这个 Agent 在这个范围已经有授权了，请直接修改那一条。")
            return
        }
        if Self.needsSensitiveConfirmation(draft, principal: principal) {
            draftError = nil
            awaitingSensitiveConfirmation = true
            return
        }
        // 已经确认过 L2 的授权在上限不变时保留确认。
        let confirmed = draft.maxLevel.rawValue > PrivacyLabels.agentDefaultCeiling
        await write(draft, principal: principal, sensitiveConfirmed: confirmed)
    }

    /// 用户在单独的确认里同意把 L2 开放给外部 Agent。
    public func confirmSensitiveGrant() async {
        guard let draft, awaitingSensitiveConfirmation, !isSaving, let principal = draft.principal else { return }
        awaitingSensitiveConfirmation = false
        await write(draft, principal: principal, sensitiveConfirmed: true)
    }

    public func cancelSensitiveConfirmation() {
        awaitingSensitiveConfirmation = false
    }

    static func needsSensitiveConfirmation(_ draft: GrantDraft, principal: AccessPrincipal) -> Bool {
        guard principal.isExternal, draft.maxLevel.rawValue > PrivacyLabels.agentDefaultCeiling else { return false }
        // 这条授权此前已经确认过同样或更高的上限：不必再问一遍。
        if let existing = draft.editing, existing.sensitiveConfirmed, existing.maxLevel >= draft.maxLevel { return false }
        return true
    }

    private func write(_ draft: GrantDraft, principal: AccessPrincipal, sensitiveConfirmed: Bool) async {
        isSaving = true
        defer { isSaving = false }
        do {
            // 图像授权只对感知数据有意义。
            try await env.setGrant(
                principal, draft.scope, draft.maxLevel, sensitiveConfirmed, draft.allowsImages && draft.scope == .observation
            )
            self.draft = nil
            draftError = nil
            await reloadGrants()
        } catch {
            draftError = Self.message(for: error, level: draft.maxLevel, principal: principal)
        }
    }

    /// 撤销一条授权。撤销之后这个 Agent 在这个范围什么都读不到。
    public func revoke(_ grant: AccessGrant) async {
        guard GrantPresentation.isAgent(grant.principal), let principal = GrantPresentation.principal(grant.principal),
              let scope = GrantPresentation.scope(grant.scope)
        else {
            listError = String(localized: "这条记录不属于外部 Agent，或者写法无法识别，不能在这里撤销。")
            return
        }
        do {
            try await env.removeGrant(principal, scope)
            listError = nil
        } catch {
            listError = String(localized: "没有撤销：\(ObservationUIError(error).message)")
        }
        await reloadGrants()
    }

    private func reloadGrants() async {
        do {
            grants = try await env.grants()
            phase = .loaded
        } catch {
            grants = []
            statistics = nil
            phase = .failed(ObservationUIError(error))
        }
    }

    /// 数据库拒绝一条授权时给用户看的话。拒绝的原因由这次请求本身推出，不解析错误里的文字。
    static func message(for error: any Error, level: PrivacyLevel, principal: AccessPrincipal) -> String {
        guard case StoreError.invalidGrant = error else { return ObservationUIError(error).message }
        if level.rawValue > PrivacyLabels.agentCeiling {
            return String(localized: "外部 Agent 的上限最高是 L2：L3 和 L4 的内容不能授权。")
        }
        if principal.isExternal, level.rawValue > PrivacyLabels.agentDefaultCeiling {
            return String(localized: "把 L2 开放给外部 Agent 需要你单独确认，这条授权没有保存。")
        }
        return String(localized: "这条授权不被允许，没有保存。")
    }

    // MARK: 保留期限

    public var retentionIsDirty: Bool {
        guard case .loaded(let saved) = retention else { return false }
        return saved != retentionDraft.value
    }

    public func resetRetentionDraft() {
        guard case .loaded(let saved) = retention else { return }
        retentionDraft = RetentionDraft(saved: saved)
        retentionError = nil
    }

    /// 保存保留期限。新的期限比原来短时会删除数据，先转为等待确认。
    public func saveRetention() async {
        guard case .loaded(let saved) = retention, retentionIsDirty, !isSavingRetention else { return }
        if let days = retentionDraft.value, days < 1 {
            retentionError = String(localized: "保留天数至少是 1 天。")
            return
        }
        if Self.shortens(from: saved, to: retentionDraft.value) {
            retentionError = nil
            awaitingRetentionConfirmation = true
            return
        }
        await writeRetention()
    }

    public func confirmRetention() async {
        guard awaitingRetentionConfirmation, !isSavingRetention else { return }
        awaitingRetentionConfirmation = false
        await writeRetention()
    }

    public func cancelRetentionConfirmation() {
        awaitingRetentionConfirmation = false
    }

    static func shortens(from saved: Int?, to new: Int?) -> Bool {
        guard let new else { return false }
        return saved.map { new < $0 } ?? true
    }

    private func writeRetention() async {
        let value = retentionDraft.value
        isSavingRetention = true
        defer { isSavingRetention = false }
        do {
            try await env.saveTextRetentionDays(value)
            retention = .loaded(days: value)
            retentionError = nil
        } catch {
            retentionError = String(localized: "保留期限没有保存：\(ObservationUIError(error).message)")
        }
    }
}
