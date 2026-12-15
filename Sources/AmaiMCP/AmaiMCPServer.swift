import AmaiCore
import AmaiMemory
import AmaiCloud
import AmaiPrivacy
import AmaiStore
import Foundation
import MCP

/// 只读 MCP Server（ADR-0008）：把 `MemoryAPI` 暴露为三个 Tools；感知数据经主数据库暴露为另外两个（ADR-0015）。
///
/// - 感知数据的访问由主数据库按**访问主体**强制：每个 MCP 客户端是一个外部主体 `external:mcp:<客户端名>`，
///   没有授权记录就读不到任何感知数据；有授权时也只读得到等级不超过上限的内容块。客户端名由启动参数给出，
///   是自报的：它约束的是守规矩的客户端，不防本机上能直接读数据库文件的程序。
/// - 每次调用都重新读取 `config.json`：`mcp.enabled` 为 false、配置缺失或无效时一律拒绝（fail closed），
///   用户改配置后立即生效，不需要重启客户端；
/// - 检索用本进程内存中的 `MemoryIndex`，从 Markdown 原文增量构建，不读写 App 的索引数据库；
/// - 只读，不联网；日志不记录查询与记忆内容。
public actor AmaiMCPServer {
    public static let name = "amai"
    /// 随 App 打包时 `Bundle.main` 就是 Amai.app，版本与 App 一致；开发时直接运行构建产物则为 "dev"。
    public static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"

    let configURL: URL
    let storeDirectory: URL?
    /// 记忆与活动的来源。切换到主数据库之前是 Markdown。
    let memorySource: MCPMemorySource
    /// 这个连接代表的外部主体。
    let principal: AccessPrincipal
    private var index: (root: URL, index: MemoryIndex)?
    private let log = AmaiLog.logger("mcp")
    /// 按需分类（ADR-0015 第三次调整）：检索命中未分类的感知数据时，先用 Memory 层配置的云端模型分类、写回，再按权限交付。
    /// 测试注入分类器；正式运行按 `config.json` 的 `consolidationModel` 构造（`MemoryEngineClassifierFactory`）。
    private let classifierOverride: (@Sendable () async -> PrivacyClassificationService.Availability)?
    private var classification: PrivacyClassificationService?

    /// - Parameters:
    ///   - storeDirectory: 主数据库所在目录；为 nil 时感知数据工具不可用。
    ///   - client: 客户端名（`amai-mcp --client <名称>`），授权按它记。
    ///   - memorySource: 记忆与活动从哪里读，见 `MCPMemorySource`。
    public init(
        configURL: URL, storeDirectory: URL? = nil, client: String = "default", memorySource: MCPMemorySource = .markdown,
        classifier: (@Sendable () async -> PrivacyClassificationService.Availability)? = nil
    ) {
        self.classifierOverride = classifier
        self.configURL = configURL
        self.storeDirectory = storeDirectory
        self.memorySource = memorySource
        self.principal = .external("mcp:\(client)")
    }

    /// 配置文件中与 MCP 有关的部分。其余配置由 App 管理，这里不解析。
    struct Settings: Decodable {
        var memory: MemoryConfiguration?
        var mcp: MCPConfiguration?
        /// Memory 层的模型：按需分类用它（只读这一段，App 的其余配置不解析）。
        var consolidationModel: ConsolidationModelConfiguration?
    }

    enum Unavailable: Error, CustomStringConvertible {
        case disabled
        case unreadableConfig
        case noObservationStore
        case notGranted(String)

        var description: String {
            switch self {
            case .noObservationStore:
                "Amai's observation store is not available yet. It is created by the Amai app; make sure a recent version of Amai has been running."
            case .notGranted(let principal):
                "This MCP client (\(principal)) has not been granted access to this part of Amai's data. The user can grant it in Amai's settings."
            case .disabled:
                "Amai memory access over MCP is turned off. The user can enable it by setting \"mcp\": {\"enabled\": true} in Amai's config.json."
            case .unreadableConfig:
                "Amai's config.json is missing or invalid, so memory access over MCP is turned off."
            }
        }
    }

    // MARK: - MCP

    static let title = "Amai Memory"
    static let instructions = """
        Read-only access to the user's Amai memory: long-term memory categories, a searchable history and daily activity timelines.
        Timeline entries and most memory entries are inferred by a model from screen activity and may be inaccurate. Each memory entry lists its source dates; use get_timeline on those dates to see the underlying activity.
        Only the categories the user enabled are available.
        """
    static let capabilities = Server.Capabilities(tools: .init(listChanged: false))

    public func makeServer() -> Server {
        Server(
            name: Self.name,
            version: Self.version,
            title: Self.title,
            instructions: Self.instructions,
            capabilities: Self.capabilities
        )
    }

    public func register(on server: Server) async {
        let listed = Self.tools(for: memorySource)
        await server.withMethodHandler(ListTools.self) { _ in
            .init(tools: listed)
        }
        // Server 持有处理函数、处理函数持有本对象；本对象不持有 Server，没有循环引用。
        await server.withMethodHandler(CallTool.self) { params in
            await self.call(params)
        }
    }

    static let tools: [Tool] = [
        Tool(
            name: "search_memory",
            title: "Search memory",
            description: "Search the user's enabled Amai memory (long-term categories and, if enabled, daily records). Returns the best-matching entries, most relevant first, with category, section, content, date, source dates and a relevance score.",
            inputSchema: .object([
                "type": "object",
                "properties": .object([
                    "query": .object(["type": "string", "description": "Keywords or a short question. Entries matching more of the words rank higher; Chinese and Japanese text is supported."]),
                    "limit": .object(["type": "integer", "minimum": 1, "maximum": .int(MemoryAPI.maxSearchLimit), "default": 10]),
                ]),
                "required": .array(["query"]),
            ]),
            annotations: .init(readOnlyHint: true, idempotentHint: true, openWorldHint: false)
        ),
        Tool(
            name: "get_timeline",
            title: "Get daily timeline",
            description: "The user's activity timeline for one day (time ranges, titles, summaries, confidence) and the end-of-day summary if it exists. Requires the daily category to be enabled.",
            inputSchema: .object([
                "type": "object",
                "properties": .object([
                    "date": .object(["type": "string", "description": "YYYY-MM-DD in the user's local time zone, or today / yesterday."]),
                ]),
                "required": .array(["date"]),
            ]),
            annotations: .init(readOnlyHint: true, idempotentHint: true, openWorldHint: false)
        ),
        Tool(
            name: "get_memory",
            title: "Get long-term memory",
            description: "Read one long-term memory category: entries grouped by section, with source dates, plus the user's own notes. Pass topic to read a single section (for example a project name or Plans); the response lists available topics.",
            inputSchema: .object([
                "type": "object",
                "properties": .object([
                    "category": .object([
                        "type": "string",
                        "enum": .array(MemoryCategory.documents.map { .string($0.rawValue) }),
                    ]),
                    "topic": .object(["type": "string", "description": "Optional section name within the category."]),
                ]),
                "required": .array(["category"]),
            ]),
            annotations: .init(readOnlyHint: true, idempotentHint: true, openWorldHint: false)
        ),
        Tool(
            name: "search_observations",
            title: "Search screen observations",
            description: "Search what was on the user's screen (recognized text with app and window title), by keywords, time range, app or window title. Identical content seen repeatedly is merged into one result with first/last time and a count. Only content this client has been granted is returned; results marked partial contain content that was withheld. Screen text is raw and unverified.",
            inputSchema: .object([
                "type": "object",
                "properties": .object([
                    "query": .object(["type": "string", "description": "Keywords. Chinese and Japanese match as contiguous text; English matches whole words."]),
                    "from": .object(["type": "string", "description": "Start time, ISO 8601 with time zone."]),
                    "to": .object(["type": "string", "description": "End time, ISO 8601 with time zone."]),
                    "app": .object(["type": "string", "description": "Part of an app name."]),
                    "window_title": .object(["type": "string", "description": "Part of a window title."]),
                    "limit": .object(["type": "integer", "minimum": 1, "maximum": .int(MemoryAPI.maxSearchLimit), "default": 20]),
                ]),
            ]),
            annotations: .init(readOnlyHint: true, idempotentHint: true, openWorldHint: false)
        ),
        Tool(
            name: "get_observation",
            title: "Get one screen observation",
            description: "Read one screen observation in full: time, app, window title, the recognized text as content blocks (each with a stable id) and, for window observations, the text read from the app's accessibility tree (ax_blocks, which can include parts not visible on screen). Only blocks this client has been granted are returned.",
            inputSchema: .object([
                "type": "object",
                "properties": .object([
                    "id": .object(["type": "string", "description": "The id from search_observations."]),
                ]),
                "required": .array(["id"]),
            ]),
            annotations: .init(readOnlyHint: true, idempotentHint: true, openWorldHint: false)
        ),
    ]

    func call(_ params: CallTool.Parameters) async -> CallTool.Result {
        let args = params.arguments ?? [:]
        do {
            if params.name == "search_observations" || params.name == "get_observation" {
                return try await callObservationTool(params.name, args)
            }
            if memorySource == .database, Self.databaseMemoryTools.contains(params.name) {
                return try await callDatabaseMemoryTool(params.name, args)
            }
            let api = try currentAPI()
            switch params.name {
            case "search_memory":
                guard let query = args["query"]?.stringValue, !query.trimmingCharacters(in: .whitespaces).isEmpty else {
                    return Self.failure("query is required")
                }
                return try Self.success(["results": try await api.search(query, limit: Self.limit(args["limit"]))])
            case "get_timeline":
                guard let date = args["date"]?.stringValue else { return Self.failure("date is required") }
                return try Self.success(try api.timeline(on: date))
            case "get_memory":
                guard let name = args["category"]?.stringValue, let category = MemoryCategory(rawValue: name), category != .daily else {
                    return Self.failure("category must be one of: \(MemoryCategory.documents.map(\.rawValue).joined(separator: ", "))")
                }
                guard let memory = try api.memory(category, topic: args["topic"]?.stringValue) else {
                    return Self.failure("\(category.rawValue).md does not exist yet")
                }
                return try Self.success(memory)
            default:
                return Self.failure("Unknown tool \(params.name)")
            }
        } catch let error as Unavailable {
            return Self.failure(error.description)
        } catch let error as MemoryAPIError {
            return Self.failure(error.description)
        } catch StoreError.accessDenied {
            return Self.failure(Unavailable.notGranted(principal.identifier).description)
        } catch StoreError.unusable {
            return Self.failure(Unavailable.noObservationStore.description)
        } catch {
            log.error("tool \(params.name, privacy: .public) failed: \(String(describing: type(of: error)), privacy: .public)")
            return Self.failure("Amai could not read its memory: \(error.localizedDescription)")
        }
    }

    /// `search_memory` 的 `limit`。参数来自外部客户端，任何 JSON 数字都可能出现：超出 Int 范围的浮点数
    ///（1e300、2^63）直接 `Int(_:)` 会让进程 trap，NaN / 无穷不会出现在 JSON 里但同样处理。
    /// 先在 Double 上夹到允许范围再转换；缺失或类型不对时用默认值（与之前一致），由 `MemoryAPI.search` 再夹一次。
    static func limit(_ value: Value?, default fallback: Int = 10) -> Int {
        if let int = value?.intValue { return min(max(int, 1), MemoryAPI.maxSearchLimit) }
        guard let double = value?.doubleValue, double.isFinite else { return fallback }
        return Int(min(max(double.rounded(.down), 1), Double(MemoryAPI.maxSearchLimit)))
    }

    // MARK: - 感知数据

    struct ObservationResult: Encodable {
        var id: String
        var first_seen: Date
        var last_seen: Date
        var count: Int
        var app: String?
        var bundle_id: String?
        var window_title: String?
        var excerpt: String
        /// 这条数据里有这个客户端无权读取的内容。
        var partial: Bool
    }

    struct ObservationBlockResult: Encodable {
        var id: Int64
        var text: String
        var privacy_level: Int?
    }

    struct ObservationDetailResult: Encodable {
        var id: String
        var time: Date
        var trigger: String
        var app: String?
        var bundle_id: String?
        var window_title: String?
        var partial: Bool
        var blocks: [ObservationBlockResult]
        /// 辅助功能读到的界面文字（每个节点一块），可能包括屏幕上看不到的部分。只返回这个客户端有权读取的块。
        var ax_blocks: [ObservationBlockResult]
    }

    /// 总开关照旧先检查（`mcp.enabled`）；之后的权限全部由主数据库按访问主体判断。
    /// 每次调用重新只读打开数据库：授权的变更立即生效，也不在应用升级数据库期间握着旧的连接。
    private func callObservationTool(_ name: String, _ args: [String: Value]) async throws -> CallTool.Result {
        let database = try openDatabase()
        switch name {
        case "search_observations":
            var query = ObservationQuery()
            query.keywords = args["query"]?.stringValue
            query.appName = args["app"]?.stringValue
            query.windowTitle = args["window_title"]?.stringValue
            query.limit = Self.limit(args["limit"], default: 20)
            for (key, keyPath) in [("from", \ObservationQuery.from), ("to", \ObservationQuery.to)] {
                guard let text = args[key]?.stringValue else { continue }
                guard let date = Self.parseTime(text) else { return Self.failure("\(key) must be an ISO 8601 time such as 2026-11-27T09:30:00+09:00") }
                query[keyPath: keyPath] = date
            }
            // 先找出这次检索可能交付的感知数据（按用户本人的视角，只在这个进程里用，不交给客户端），把其中未分类的分好；
            // 再按这个客户端的权限检索。分类失败的内容保持未分类，权限检查不会交付它们。
            if try await database.hasAccess(principal, scope: .observation) {
                var candidates = query
                candidates.limit = min(100, query.limit * 2)
                let ids = try await database.searchObservations(candidates, as: .owner).map(\.id)
                if let keywords = query.keywords, !keywords.isEmpty {
                    // 有关键词：下游要看得见命中的块，这条结果才能交付；摘录以命中的行为中心向两边取。所以只分命中的块与相邻的块
                    //（连同它们所在上下文的应用与标题）。按窗口限量时命中的块常常排不进去：实测下游只拿到 27% 的结果（2026-11-28）。
                    let matched = try await database.pendingBlocksMatching(keywords, inObservations: ids, neighbors: 2, limit: 400)
                    await classifyOnDemand(blocks: matched, tool: name)
                } else {
                    // 没有关键词（按时间、应用、标题找）：摘录取开头的内容。每个窗口这次最多分 40 块（大窗口要分 500 多块）。
                    await classifyOnDemand(observations: ids, tool: name, pendingBlocksPerContext: 40)
                }
            }
            let hits = try await database.searchObservations(query, as: principal)
            return try Self.success(["results": hits.map { hit in
                ObservationResult(
                    id: hit.id, first_seen: hit.firstSeen, last_seen: hit.lastSeen, count: hit.count, app: hit.appName,
                    bundle_id: hit.bundleId, window_title: hit.windowTitle, excerpt: hit.excerpt, partial: hit.isPartial
                )
            }])
        default:
            guard let id = args["id"]?.stringValue, !id.isEmpty else { return Self.failure("id is required") }
            if try await database.hasAccess(principal, scope: .observation) {
                await classifyOnDemand(observations: [id], tool: name)
            }
            guard let detail = try await database.observation(id: id, as: principal) else {
                return Self.failure("No such observation, or this client may not read it")
            }
            return try Self.success(ObservationDetailResult(
                id: detail.id, time: detail.wallTime, trigger: detail.triggerKind, app: detail.appName, bundle_id: detail.bundleId,
                window_title: detail.windowTitle, partial: detail.isPartial,
                blocks: detail.blocks.map { ObservationBlockResult(id: $0.id, text: $0.text, privacy_level: $0.privacyLevel?.rawValue) },
                ax_blocks: detail.axBlocks.map { ObservationBlockResult(id: $0.id, text: $0.text, privacy_level: $0.privacyLevel?.rawValue) }
            ))
        }
    }

    /// 按需分类的服务：写回要用可写的连接，只开已存在、schema 一致的数据库，不迁移（`openExistingForWriting`）；
    /// 打不开时返回 nil，不分类（未分类的内容照旧不交付）。
    func onDemandClassification() -> PrivacyClassificationService? {
        if let classification { return classification }
        guard let storeDirectory, let writable = try? AmaiDatabase.openExistingForWriting(directory: storeDirectory) else {
            log.notice("on-demand privacy classification unavailable: store not writable")
            return nil
        }
        let configURL = configURL, override = classifierOverride
        let service = PrivacyClassificationService(store: writable) {
            if let override { return await override() }
            guard let data = try? Data(contentsOf: configURL), let settings = try? JSONDecoder().decode(Settings.self, from: data) else {
                return .unavailable("unreadable config")
            }
            // ChatGPT 订阅不在这个进程里用（令牌轮换），见 `MemoryEngineClassifierFactory`。
            return MemoryEngineClassifierFactory.make(settings.consolidationModel ?? .default, context: .init(keychain: KeychainStore()))
        }
        classification = service
        return service
    }

    /// 按需分类这些感知数据里未分类的内容。
    private func classifyOnDemand(observations ids: [String], tool: String, pendingBlocksPerContext: Int? = nil) async {
        guard !ids.isEmpty else { return }
        await onDemandClassification()?.classify(
            observations: ids, trigger: "downstream:\(tool)", principal: principal.identifier, pendingBlocksPerContext: pendingBlocksPerContext
        )
    }

    /// 按需分类这些内容块里未分类的（以及它们所在上下文的应用、标题）。
    private func classifyOnDemand(blocks ids: [Int64], tool: String) async {
        guard !ids.isEmpty else { return }
        await onDemandClassification()?.classify(blocks: ids, trigger: "downstream:\(tool)", principal: principal.identifier)
    }

    /// 按需分类这些派生数据（记忆、活动、笔记）里未分类的，包括从 Markdown 导入的旧记忆。
    func classifyOnDemand(derived targets: [DerivedClassificationTarget], tool: String) async {
        guard !targets.isEmpty else { return }
        await onDemandClassification()?.classify(derived: targets, trigger: "downstream:\(tool)", principal: principal.identifier)
    }

    /// 总开关关闭、配置读不出来、主数据库不存在时一律拒绝（fail closed）。只读打开，不替应用创建数据库。
    func openDatabase() throws -> AmaiDatabase {
        guard let data = try? Data(contentsOf: configURL), let settings = try? JSONDecoder().decode(Settings.self, from: data) else {
            throw Unavailable.unreadableConfig
        }
        guard (settings.mcp ?? .default).enabled else { throw Unavailable.disabled }
        guard let storeDirectory else { throw Unavailable.noObservationStore }
        return try AmaiDatabase.openReadOnly(directory: storeDirectory)
    }

    static func parseTime(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: text)
    }

    // MARK: - Private

    /// 按当前配置构建 API；记忆目录变了就换一个新的内存索引。
    private func currentAPI() throws -> MemoryAPI {
        guard let data = try? Data(contentsOf: configURL),
              let settings = try? JSONDecoder().decode(Settings.self, from: data)
        else { throw Unavailable.unreadableConfig }
        let mcp = settings.mcp ?? .default
        guard mcp.enabled else { throw Unavailable.disabled }
        let root = (settings.memory ?? .default).rootURL
        if index?.root != root {
            index = (root, MemoryIndex(root: root, database: try MemoryIndexDatabase.inMemory()))
        }
        return MemoryAPI(root: root, index: index?.index, access: mcp.access)
    }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    static func success(_ value: some Encodable) throws -> CallTool.Result {
        let json = String(decoding: try encoder.encode(value), as: UTF8.self)
        return .init(content: [.text(text: json, annotations: nil, _meta: nil)], isError: false)
    }

    static func failure(_ message: String) -> CallTool.Result {
        .init(content: [.text(text: message, annotations: nil, _meta: nil)], isError: true)
    }
}
