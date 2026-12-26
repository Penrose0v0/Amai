@testable import AmaiBenchmark
import AmaiCore
import AmaiHubClient
import AmaiHubReadPath
import AmaiMemoryUI
import AmaiModels
import Foundation
import Testing

// 阶段 4 读路径的测试（docs/host-client-architecture.md §8.7）：Hub 接管一份冻结的 v0.3 主数据库（Swift 的存储层写的，
// `Fixtures/frozen-v0.3-store/`），经协议实现（`.hub`，起一个真实的 Go Hub 子进程）逐个读取方取数，与冻结的参照值比较。
//
// 参照值（`Fixtures/golden/readpath-*.json`）是删除 Swift 后端之前，同一份数据库经进程内实现（`MemoryManagementEnvironment.database`
// 等）取到的值；录制时核对过 Hub 一侧与它逐项相同（原来的测试就是这两边的对照）。Hub 用正式构建（没有测试控制服务），
// 经设备密钥认证（本机配对、挑战登录；身份存在内存里）。PATH 里没有 go 时跳过。
//
// 规范化（与原来的对照相同，见 `Norm`）：
// - 感知数据详情的显示器编号、窗口编号、原始缓冲位置：契约里没有（平台相关、留在设备上），不比较；
// - 时间：契约的 Timestamp 与 SQLite 里的浮点秒在往返中可能差一微秒以内，比较时取到毫秒；
// - 统计里数据库文件与全文索引的字节数（Hub 接管时追加了表）、引用行数与辅助功能内容块的分项（契约里没有）不比较；
// - 写入的时刻（更新时间、编辑时间、确认时间）取当时的时钟：写入之后的比较不含这些字段。

enum ReadPathFixture {
    /// 冻结的数据库所在的时刻：生成时（2026-12-20，Asia/Tokyo）的"三天前 10:00"，即 2026-12-17 10:00 JST。
    /// 已经过去很久：Hub 的记忆生成默认只往回处理 24 小时，接管之后不会在这份数据上写占位时间线。
    static let base = Date(timeIntervalSince1970: 1_797_469_200)

    /// 生成时的时区。数据里的日期（`day`、按天的笔记）按它写成；渲染时间的 Hub（导出的 Markdown）也固定用它。
    static let timeZone = "Asia/Tokyo"

    static func at(_ minutes: Double) -> Date { base.addingTimeInterval(minutes * 60) }

    static let day = "2026-12-17"

    /// 五条感知数据的标识，按生成时检索返回的顺序（最新在前）。
    static let observations = [
        "0DF75A74-AE96-4E55-9D54-78D6705E9EAA",
        "4CC12166-8B7C-4755-992E-CCA4EF3ECAAD",
        "3CE9F742-DA02-4098-821D-B7DAE973D717",
        "26CC15BD-5C06-420A-8851-00D9B2B269EE",
        "EDE7FC82-7AD1-4C0A-A060-242AA87B4D93",
    ]

    /// 冻结数据库里的数量：五次采集、五条感知数据、三条有效的记忆（另有一条已撤下）。
    static let captureCount = 5
    static let observationCount = 5
    static let activeMemoryCount = 3

    static let archive = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("Fixtures/frozen-v0.3-store/amai.sqlite.gz")

    /// 把冻结的数据库解压成 `<directory>/amai.sqlite`（Swift 应用的 store 目录布局），返回 `directory`。
    @discardableResult
    static func unpack(into directory: URL) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let target = directory.appendingPathComponent("amai.sqlite")
        FileManager.default.createFile(atPath: target.path, contents: nil)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/gunzip")
        process.arguments = ["-c", archive.path]
        let output = try FileHandle(forWritingTo: target)
        defer { try? output.close() }
        process.standardOutput = output
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: archive.path]) }
        return directory
    }
}

/// 接管了一份 Swift 主数据库副本的 Hub（缺省是正式构建）。`source` 为 nil 时从空的数据目录启动。
///
/// 记忆生成缺省以 `--memory-generation=off` 关掉（只影响这个进程，设置表不变）：接管之后不会在合成数据上写占位时间线，
/// 两边的活动可以逐条比较。
final class AdoptedHub: @unchecked Sendable {
    let process: Process
    let binary: URL
    let dataDirectory: URL
    let runtimeDirectory: URL
    let socket: String

    init(
        copying source: URL?, tags: [String] = [], memoryGeneration: Bool = false, extraEnvironment: [String: String] = [:]
    ) async throws {
        let fm = FileManager.default
        let binary = try HubTestSupport.build(tags: tags)
        self.binary = binary
        dataDirectory = HubTestSupport.temporary("adopted")
        if let source {
            for name in try fm.contentsOfDirectory(atPath: source.path) {
                try fm.copyItem(at: source.appendingPathComponent(name), to: dataDirectory.appendingPathComponent(name))
            }
        }
        var template = Array("/tmp/amai-rp-XXXXXX".utf8CString)
        guard let made = mkdtemp(&template) else { throw POSIXError(.EIO) }
        runtimeDirectory = URL(fileURLWithPath: String(cString: made), isDirectory: true)
        socket = runtimeDirectory.appendingPathComponent("h.sock").path
        let config = runtimeDirectory.appendingPathComponent("host.toml")
        try Data().write(to: config)
        let log = runtimeDirectory.appendingPathComponent("host.log")
        fm.createFile(atPath: log.path, contents: nil)
        process = Process()
        process.executableURL = binary
        process.arguments = [
            "serve", "--config", config.path, "--data-dir", dataDirectory.path, "--socket", socket, "--listen", "off", "--log-level", "warn",
            "--memory-generation=\(memoryGeneration ? "on" : "off")",
            // 测试进程被杀（来不及 stop 与 deinit）时 Hub 自己退出。
            "--exit-with-parent",
        ] + (source == nil ? [] : ["--adopt-swift-database"])
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("AMAI_HUB_") }
        environment["TZ"] = TimeZone.current.identifier
        // 凭据存在数据目录里的文件中，不碰系统钥匙串。
        environment["AMAI_HUB_SECRETS"] = "file"
        environment["AMAI_HUB_BACKUP_DIR"] = "off"
        environment.merge(extraEnvironment) { $1 }
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = try FileHandle(forWritingTo: log)
        try process.run()
        // 从这里起，初始化失败（含被取消）时 deinit 不会执行：自己结束进程。
        let deadline = Date().addingTimeInterval(60)
        do {
            while !(fm.fileExists(atPath: dataDirectory.appendingPathComponent("host.json").path)
                && fm.fileExists(atPath: dataDirectory.appendingPathComponent("local-token").path)) {
                guard process.isRunning else {
                    throw HubDriverError.startFailed((try? String(contentsOf: log, encoding: .utf8)).map { String($0.suffix(2000)) } ?? "")
                }
                guard Date() < deadline else { throw HubDriverError.startFailed("not ready") }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
        } catch {
            Self.terminate(process)
            try? fm.removeItem(at: runtimeDirectory)
            try? fm.removeItem(at: dataDirectory)
            throw error
        }
    }

    /// 接管冻结的 v0.3 数据库（`ReadPathFixture`）的 Hub。时区固定为数据生成时的时区（导出的渲染与它有关）。
    static func frozen(tags: [String] = [], memoryGeneration: Bool = false, extraEnvironment: [String: String] = [:]) async throws -> AdoptedHub {
        let source = HubTestSupport.temporary("frozen-store")
        defer { try? FileManager.default.removeItem(at: source) }
        try ReadPathFixture.unpack(into: source)
        return try await AdoptedHub(
            copying: source, tags: tags, memoryGeneration: memoryGeneration,
            extraEnvironment: ["TZ": ReadPathFixture.timeZone].merging(extraEnvironment) { $1 }
        )
    }

    /// 测试中途抛错、没有走到 `stop()` 时：随最后一个引用结束进程。
    deinit {
        Self.terminate(process)
        try? FileManager.default.removeItem(at: runtimeDirectory)
    }

    /// SIGTERM，10 秒内没有退出就 SIGKILL。不用 `waitUntilExit`：它在并发测试的线程上转 RunLoop，偶尔不返回。
    static func terminate(_ process: Process) {
        guard process.isRunning else { return }
        process.terminate()
        let deadline = Date().addingTimeInterval(10)
        while process.isRunning, Date() < deadline { usleep(20_000) }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
    }

    /// 经设备密钥认证的读路径：第一次调用时用本地令牌申请配对码完成本机配对，再挑战登录。
    func readPath() -> HubReadPath {
        let auth = DeviceKeyAuthenticator(
            keyStore: InMemoryDeviceKeyStore(), enrollment: .localPairing(LocalTokenAuthenticator(dataDirectory: dataDirectory)), deviceName: "read-path-test"
        )
        return HubReadPath(client: HubClient(configuration: .init(socketPath: socket, defaultTimeout: 60), authenticator: auth))
    }

    /// 运行中 Hub 的本机命令（`settings`、`mcp-token` 等），经本机 socket 与本地令牌。返回 stdout。
    /// `command` 是命令（与子命令），`arguments` 是其余的选项。
    @discardableResult
    func command(_ command: [String], _ arguments: [String] = []) throws -> String {
        let run = Process()
        run.executableURL = binary
        run.arguments = command + [
            "--config", runtimeDirectory.appendingPathComponent("host.toml").path, "--data-dir", dataDirectory.path, "--socket", socket,
        ] + arguments
        run.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("AMAI_HUB_") }
        let out = Pipe(), err = Pipe()
        run.standardOutput = out
        run.standardError = err
        try run.run()
        let output = out.fileHandleForReading.readDataToEndOfFile()
        let errors = err.fileHandleForReading.readDataToEndOfFile()
        run.waitUntilExit()
        guard run.terminationStatus == 0 else {
            throw HubDriverError.startFailed("amai-hub \((command + arguments).joined(separator: " ")): \(String(decoding: errors, as: UTF8.self))")
        }
        return String(decoding: output, as: UTF8.self)
    }

    func stop() {
        Self.terminate(process)
        try? FileManager.default.removeItem(at: runtimeDirectory)
        try? FileManager.default.removeItem(at: dataDirectory)
    }
}

// MARK: - 比较用的规范化

/// 时间取到毫秒（允许的差异：Timestamp 与 SQLite 浮点秒的往返）。
func ms(_ date: Date) -> Date { Date(timeIntervalSince1970: (date.timeIntervalSince1970 * 1000).rounded() / 1000) }
func ms(_ date: Date?) -> Date? { date.map(ms) }

enum Norm {
    static func hit(_ h: ObservationHit) -> ObservationHit {
        .restored(id: h.id, firstSeen: ms(h.firstSeen), lastSeen: ms(h.lastSeen), count: h.count, scope: h.scope, appName: h.appName, bundleId: h.bundleId,
                  windowTitle: h.windowTitle, excerpt: h.excerpt, visibleBytes: h.visibleBytes, isPartial: h.isPartial, disclosure: h.disclosure)
    }

    /// 显示器、窗口编号与原始缓冲位置不在契约里（允许的差异）。
    static func detail(_ d: ObservationDetail) -> ObservationDetail {
        .restored(id: d.id, captureId: d.captureId, wallTime: ms(d.wallTime), triggerKind: d.triggerKind, idleSeconds: d.idleSeconds,
                  keyIdleSeconds: d.keyIdleSeconds, axFocus: d.axFocus, scope: d.scope, displayId: nil, windowId: nil, appName: d.appName,
                  bundleId: d.bundleId, windowTitle: d.windowTitle, appPrivacyLevel: d.appPrivacyLevel, titlePrivacyLevel: d.titlePrivacyLevel,
                  isFocused: d.isFocused, ocrState: d.ocrState, blocks: d.blocks, axState: d.axState, axBlocks: d.axBlocks, axTruncated: d.axTruncated,
                  frame: d.frame, zOrder: d.zOrder, layer: d.layer, visibleFraction: d.visibleFraction, isPartial: d.isPartial,
                  redactionCount: d.redactionCount, truncated: d.truncated, rawRef: nil, redactionVersion: d.redactionVersion, disclosure: d.disclosure)
    }

    static func activity(_ a: ActivityRecord, dropWriteTimes: Bool = false) -> ActivityRecord {
        .restored(id: a.id, day: a.day, start: ms(a.start), end: ms(a.end), title: a.title, summary: a.summary, category: a.category, apps: a.apps,
                  confidence: a.confidence, origin: a.origin, status: a.status, userEditedAt: dropWriteTimes ? nil : ms(a.userEditedAt),
                  privacyLevel: a.privacyLevel, privacyBasis: a.privacyBasis, createdAt: ms(a.createdAt),
                  updatedAt: dropWriteTimes ? .distantPast : ms(a.updatedAt))
    }

    static func memory(_ m: MemoryRecord, dropWriteTimes: Bool = false) -> MemoryRecord {
        .restored(id: m.id, category: m.category, section: m.section, text: m.text, attributes: m.attributes, sourceDays: m.sourceDays, position: m.position,
                  status: m.status, mergedInto: m.mergedInto, origin: m.origin, confirmedAt: dropWriteTimes ? (m.confirmedAt == nil ? nil : .distantPast) : ms(m.confirmedAt),
                  userEditedAt: dropWriteTimes ? (m.userEditedAt == nil ? nil : .distantPast) : ms(m.userEditedAt), privacyLevel: m.privacyLevel,
                  privacyBasis: m.privacyBasis, createdAt: ms(m.createdAt), updatedAt: dropWriteTimes ? .distantPast : ms(m.updatedAt))
    }

    static func revision(_ r: MemoryRevision) -> MemoryRevision {
        .restored(memoryId: r.memoryId, text: r.text, attributes: r.attributes, section: r.section, status: r.status, changedBy: r.changedBy, changedAt: ms(r.changedAt))
    }

    static func note(_ n: NoteRecord, dropWriteTimes: Bool = false) -> NoteRecord {
        .restored(id: n.id, scope: n.scope, body: n.body, position: n.position, origin: n.origin, privacyLevel: n.privacyLevel, privacyBasis: n.privacyBasis,
                  createdAt: ms(n.createdAt), updatedAt: dropWriteTimes ? .distantPast : ms(n.updatedAt))
    }

    static func link(_ l: EvidenceLink) -> EvidenceLink {
        .restored(target: l.target, role: l.role, state: l.state, createdBy: l.createdBy, createdAt: ms(l.createdAt))
    }

    static func person(_ p: PersonRecord) -> PersonRecord {
        .restored(id: p.id, displayName: p.displayName, aliases: p.aliases, attributes: p.attributes, status: p.status, mergedInto: p.mergedInto,
                  mergedIds: p.mergedIds, origin: p.origin, userEditedAt: ms(p.userEditedAt), privacyLevel: p.privacyLevel, privacyBasis: p.privacyBasis,
                  createdAt: ms(p.createdAt), updatedAt: ms(p.updatedAt))
    }

    static func personRevision(_ r: PersonRevision) -> PersonRevision {
        .restored(personId: r.personId, displayName: r.displayName, aliases: r.aliases, attributes: r.attributes, changedBy: r.changedBy, changedAt: ms(r.changedAt))
    }

    static func merge(_ m: PersonMergeRecord) -> PersonMergeRecord {
        .restored(id: m.id, keptId: m.keptId, mergedId: m.mergedId, status: m.status, proposedBy: m.proposedBy, reason: m.reason, createdAt: ms(m.createdAt),
                  resolvedAt: ms(m.resolvedAt))
    }

    static func description(_ d: EvidenceDescription?) -> EvidenceDescription? {
        switch d {
        case .activity(let a)?: .activity(activity(a))
        case .observation(let o)?:
            .observation(ObservationEvidence(id: o.id, wallTime: ms(o.wallTime), appName: o.appName, windowTitle: o.windowTitle, excerpt: o.excerpt))
        case .block(let b)?:
            .block(.restored(blockId: b.blockId, text: b.text, privacyLevel: b.privacyLevel, observationId: b.observationId, wallTime: ms(b.wallTime),
                             appName: b.appName, windowTitle: b.windowTitle))
        case nil: nil
        }
    }
}

/// 一侧的界面接口：记忆管理、屏幕记录、隐私设置。测试里是协议实现（接管了冻结数据库的 Go Hub）。
struct ReadPathSide {
    let env: MemoryManagementEnvironment
    let browser: ObservationBrowserEnvironment
    let privacy: PrivacySettingsEnvironment
    var people: PeopleEnvironment { env.people! }
}

/// 读路径的三组检查。与具体的一侧无关：录制参照时交给进程内实现，测试时交给 Hub。
enum ReadPathScenario {
    static func reads(_ s: ReadPathSide, _ g: Golden) async throws {
        let from = ReadPathFixture.at(-60), to = ReadPathFixture.at(120)

        // 屏幕记录：检索（全部、关键词、应用、任意词、时间段）、详情、帧、最近时刻、图像。
        var queries: [ObservationQuery] = [ObservationQuery()]
        queries.append({ var q = ObservationQuery(); q.keywords = "prorations"; return q }())
        queries.append({ var q = ObservationQuery(); q.appName = "Safari"; q.limit = 1; q.offset = 1; return q }())
        queries.append({ var q = ObservationQuery(); q.keywords = "Aiko CloudKit"; q.match = .any; return q }())
        queries.append({ var q = ObservationQuery(); q.from = ReadPathFixture.at(10); q.to = ReadPathFixture.at(50); return q }())
        for (index, query) in queries.enumerated() {
            let hits = try await s.browser.search(query).map(Norm.hit)
            g.check("search \(index)", hits)
            #expect(!hits.isEmpty)
        }
        for id in ReadPathFixture.observations {
            let detail = try #require(try await s.browser.detail(id))
            g.check("detail \(id)", Norm.detail(detail))
            // 图像：合成数据没有画面，"没有图像"（Hub 只对用户本人说明原因）。
            #expect(describe(try await s.browser.image!(id, 200)) == "unavailable(none)")
        }
        #expect(try await s.browser.detail("o-does-not-exist") == nil)
        g.check("frames", try await s.env.frames!("", from, to, 10))
        g.check("latest observation", ms(try await s.env.latestObservation!(from, to)))
        #expect(try await s.env.latestObservation!(ReadPathFixture.at(-600), ReadPathFixture.at(-300)) == nil)
        let impact = try await s.browser.derivedImpact!(ReadPathFixture.at(25), ReadPathFixture.at(35))
        g.check("erase impact", ["removed": impact.removed, "retained": impact.retained, "removedPeople": impact.removedPeople])

        // 活动：一天、单条、检索、证据与证据终点。
        let day = try await s.env.activities(ReadPathFixture.day).sorted { $0.id < $1.id }.map { Norm.activity($0) }
        g.check("activities", day)
        #expect(day.count == 3)
        for activity in day {
            #expect(Norm.activity(try #require(try await s.env.activity(activity.id))) == activity)
            try await evidence(.activity(activity.id), s, g)
        }
        #expect(try await s.env.activity("00000000-0000-0000-0000-000000000000") == nil)
        for keywords in ["Stripe", "Aiko", "不存在的词"] {
            g.check("search activities \(keywords)", try await s.env.searchActivities!(keywords).map { Norm.activity($0) })
        }

        // 记忆：各种检索、单条、历史版本、合并、证据。
        var memoryQueries: [MemoryQuery] = [MemoryQuery()]
        memoryQueries.append({ var q = MemoryQuery(); q.categories = ["work"]; q.statuses = [.active, .retired]; return q }())
        memoryQueries.append({ var q = MemoryQuery(); q.keywords = "CloudKit"; return q }())
        memoryQueries.append({ var q = MemoryQuery(); q.order = .recentlyUpdated; q.limit = 2; return q }())
        memoryQueries.append({ var q = MemoryQuery(); q.section = "Lumen"; q.statuses = Set(MemoryStatus.allCases); return q }())
        var memoryIds: [String] = []
        for (index, query) in memoryQueries.enumerated() {
            let found = try await s.env.searchMemories(query).map { Norm.memory($0) }
            g.check("memories \(index)", found)
            memoryIds += found.map(\.id)
        }
        for id in Set(memoryIds).sorted() {
            g.check("memory \(id)", Norm.memory(try #require(try await s.env.memory(id))))
            g.check("memory revisions \(id)", try await s.env.memoryRevisions(id).map(Norm.revision))
            g.check("merged memories \(id)", try await s.env.mergedMemories(id).map { Norm.memory($0) })
            try await evidence(.memory(id), s, g)
        }
        #expect(try await s.env.memory("m-does-not-exist") == nil)

        // 笔记。
        for scope in [NoteScope.category("work"), .day(ReadPathFixture.day), .category("health")] {
            g.check("notes \(scope)", try await s.env.notes(scope).map { Norm.note($0) })
        }

        // 人物。
        let overview = try await s.people.overview()
        g.check("people overview", overview.map { Norm.person($0.person) })
        g.check("people memory counts", overview.map(\.memoryCount))
        g.check("people last memory", overview.map { ms($0.lastMemoryAt) })
        for person in overview.map(\.person) {
            #expect(Norm.person(try #require(try await s.people.person(person.id))) == Norm.person(person))
            g.check("person memories \(person.id)", try await s.people.memories(person.id)?.map { Norm.memory($0) })
            g.check("person sources \(person.id)", try await s.people.sources(person.id).map(Norm.link))
            g.check("person revisions \(person.id)", try await s.people.revisions(person.id).map(Norm.personRevision))
            g.check("person merged profiles \(person.id)", try await s.people.mergedProfiles(person.id).map(Norm.person))
            g.check("person merges \(person.id)", try await s.people.merges(Set(PersonMergeStatus.allCases), person.id).map(Norm.merge))
            // 空的状态集合：存储层返回空（契约里空表示全部，读路径保持存储层的语义）。
            #expect(try await s.people.merges([], person.id).isEmpty)
        }
        g.check("proposed merges", try await s.people.merges([.proposed], nil).map(Norm.merge))
        g.check("people links", try await s.people.links())
        g.check("linked people", try await s.people.linkedPeople(Array(Set(memoryIds))).mapValues { $0.map(Norm.person) })
        for keywords in ["Aiko", "愛子", "Kenji", "东京"] {
            g.check("search people \(keywords)", try await s.people.search(keywords).map(Norm.person))
        }
        #expect(try await s.people.person("p-does-not-exist") == nil)

        // 隐私与授权、统计（只比较与进程内口径相同的项）。
        g.check("grants", try await s.privacy.grants())
        let stats = try await s.privacy.statistics()
        g.check("statistics", [
            "observations": stats.observations, "captures": stats.captures, "blocks": stats.blocks, "blockBytes": stats.blockBytes,
            "blocksByLevel": stats.blocksByLevel, "unclassifiedBlocks": stats.unclassifiedBlocks, "contexts": stats.contexts,
            "contents": stats.contents, "earliest": ms(stats.earliest) as Any, "latest": ms(stats.latest) as Any,
        ] as [String: Any])
        #expect(try await s.privacy.loadTextRetentionDays() == nil)
        #expect(try await s.privacy.loadCloudEngineImages() == false)
    }

    static func writes(_ s: ReadPathSide, _ g: Golden) async throws {
        let day = ReadPathFixture.day
        let memories = try await s.env.searchMemories(MemoryQuery())
        let lumen = try #require(memories.first { $0.text.hasPrefix("Lumen 放弃") })
        let goal = try #require(memories.first { $0.category == "goals" })
        let note = try #require(try await s.env.notes(.category("work")).first)
        let activity = try #require(try await s.env.activities(day).first { $0.title == "整理笔记" })
        let people = try await s.people.overview().map(\.person)
        let aiko = try #require(people.first { $0.displayName == "Aiko" })
        let proposal = try #require(try await s.people.merges([.proposed], nil).first)
        let detail = try #require(try await s.browser.detail(ReadPathFixture.observations[0]))

        #expect(try await s.env.updateMemory(lumen.id, MemoryChange(text: "Lumen 放弃 CloudKit（用户改过）", section: .moved(to: "同步"))))
        try await s.env.confirmMemory(goal.id)
        try await s.env.setMemoryPrivacy(goal.id, .sensitive)
        try await s.env.updateNote(note.id, "手写：已决定自建同步")
        try await s.env.setNotePrivacy(note.id, .shareable)
        try await s.env.setActivityPrivacy(activity.id, .personal)
        let setTopics = try #require(s.env.setActivityTopics)
        try await setTopics(activity.id, ["work", "health"])
        #expect(try await s.env.activity(activity.id)?.topics == ActivityTopics(categories: ["work", "health"], byUser: true))
        try await setTopics(activity.id, nil)
        #expect(try await s.env.activity(activity.id)?.topics == nil)
        let saved = try await s.env.saveActivity(ActivityWrite(
            id: activity.id, day: day, start: activity.start, end: activity.end, title: "整理笔记（改）", summary: "补了摘要", category: "other",
            privacy: .fixed(PrivacyVerdict(level: .shareable, basis: .user))
        ))
        #expect(saved == .updated(id: activity.id))
        #expect(try await s.people.update(aiko.id, PersonChange(aliases: ["愛子", "あいこ"])))
        try await s.people.setPrivacy(aiko.id, .sensitive)
        _ = try await s.people.merge(proposal.keptId, proposal.mergedId, proposal.id)
        try await s.browser.setBlockPrivacy([detail.blocks[0].id], .restricted)
        try await s.browser.setContextPrivacy(detail.id, .title, .sensitive)

        // 错误：不存在的记录、空的文字。
        await #expect(throws: StoreError.self) { try await s.env.confirmMemory("m-missing") }
        do {
            _ = try await s.env.createMemory(MemoryWrite(category: "work", text: "  ", privacy: .fixed(PrivacyVerdict(level: .personal, basis: .user))))
            Issue.record("expected an error")
        } catch {
            #expect(MemoryUIError(error) == .emptyText)
        }

        // 写入之后读回来：除了写入的时刻，与参照逐条相同。
        var query = MemoryQuery()
        query.statuses = Set(MemoryStatus.allCases)
        g.check("memories", try await s.env.searchMemories(query).map { Norm.memory($0, dropWriteTimes: true) })
        g.check("notes", try await s.env.notes(.category("work")).map { Norm.note($0, dropWriteTimes: true) })
        g.check("activities", try await s.env.activities(day).sorted { $0.id < $1.id }.map { Norm.activity($0, dropWriteTimes: true) })
        g.check("people", try await s.people.overview().map(\.person).map {
            [$0.id, $0.displayName, $0.aliases.joined(separator: ","), "\($0.privacyLevel?.rawValue ?? -1)", $0.mergedIds.joined()]
        })
        g.check("merges", try await s.people.merges(Set(PersonMergeStatus.allCases), nil).map { [$0.keptId, $0.mergedId, $0.status.rawValue] })
        g.check("detail", Norm.detail(try #require(try await s.browser.detail(detail.id))))

        // 新建：标识每次新生成，比较其余内容。
        let created = try await s.env.createMemory(MemoryWrite(category: "health", text: "每天走一万步", privacy: .fixed(PrivacyVerdict(level: .personal, basis: .user))))
        #expect(!created.alreadyExisted)
        let new = try #require(try await s.env.memory(created.id))
        g.check("created memory", [new.category, new.text, new.origin, new.privacyBasis?.storageValue ?? ""])
        g.check("created memory privacy", ["level": new.privacyLevel as Any, "userProtected": new.isUserProtected])
        #expect(try await s.env.createMemory(MemoryWrite(category: "health", text: "每天走一万步", privacy: .fixed(PrivacyVerdict(level: .personal, basis: .user)))).alreadyExisted)

        // 删除时间段：删掉与留下的内容与参照相同。
        let erased = try await s.browser.erase(ReadPathFixture.at(25), ReadPathFixture.at(35))
        g.check("erase", erased)
        #expect(erased.observations == 1)
        g.check("after erase: observations", try await s.browser.search(ObservationQuery()).map(Norm.hit))
        g.check("after erase: activities", try await s.env.activities(day).map(\.id).sorted())
        g.check("after erase: memories", try await s.env.searchMemories(query).map(\.text).sorted())
    }

    static func exports(_ s: ReadPathSide, _ g: Golden, scratch: URL) async throws {
        let markdown = scratch.appendingPathComponent("export", isDirectory: true)
        let report = try await s.env.exportMarkdown(markdown, [])
        #expect(!report.written.isEmpty)
        g.check("markdown files", report.written.sorted())
        g.check("markdown counts", [report.memories, report.activities, report.notes])
        for path in report.written.sorted() {
            g.check("markdown \(path)", try String(contentsOf: markdown.appendingPathComponent(path), encoding: .utf8))
        }
        // 第二次导出：没有变化。用户改了一个文件：报冲突，不覆盖；同意替换之后另存用户的版本再写入。
        let again = try await s.env.exportMarkdown(markdown, [])
        #expect(again.written.isEmpty && again.conflicts.isEmpty && again.unchanged.sorted() == report.written.sorted())
        let edited = try #require(report.written.first { $0 == "work.md" })
        let target = markdown.appendingPathComponent(edited)
        try Data("用户自己改的\n".utf8).write(to: target)
        _ = try await s.env.createNote(.category("work"), "导出之后又写了一条", .personal)
        let conflicted = try await s.env.exportMarkdown(markdown, [])
        #expect(conflicted.conflicts.map(\.path) == [edited] && conflicted.conflicts.first?.reason == .modifiedExternally)
        #expect(try String(contentsOf: target, encoding: .utf8) == "用户自己改的\n")
        let replaced = try await s.env.exportMarkdown(markdown, [edited])
        #expect(replaced.replaced.map(\.path) == [edited] && replaced.written.contains(edited))
        #expect(try String(contentsOf: try #require(replaced.replaced.first).userCopy, encoding: .utf8) == "用户自己改的\n")

        // JSON：条数（含导出之后写的那条笔记）；文件名带导出时刻。
        let json = try await s.env.exportJSON(scratch.appendingPathComponent("json", isDirectory: true))
        g.check("json counts", [json.memories, json.activities, json.notes])
        #expect(json.file.lastPathComponent.hasPrefix("amai-memory-") && json.file.pathExtension == "json")
    }

    static func describe(_ image: ObservationImage?) -> String {
        switch image {
        case .image(_, let masked, _)?: "image(\(masked))"
        case .denied(let denial)?: "denied(\(denial.rawValue))"
        case .unavailable(let reason)?: "unavailable(\(reason.rawValue))"
        case nil: "nil"
        }
    }

    static func evidence(_ source: DerivedRef, _ s: ReadPathSide, _ g: Golden) async throws {
        let evidence = try await s.env.evidence(source)
        g.check("evidence \(source)", evidence?.links.map(Norm.link))
        g.check("evidence hidden \(source)", evidence?.hiddenCount)
        for link in evidence?.links ?? [] {
            g.check("describe \(source) \(link.target)", Norm.description(try await s.env.describeEvidence(link.target)))
        }
    }
}

@Suite("Hub read path", .serialized, .enabled(if: HubTestSupport.goAvailable, "needs go to build amai-hub"))
struct HubReadPathTests {
    /// 接管了冻结数据库的 Go Hub 与它的界面接口。
    static func hub() async throws -> (AdoptedHub, ReadPathSide) {
        let hub = try await AdoptedHub.frozen()
        let readPath = hub.readPath()
        return (hub, ReadPathSide(env: .hub(readPath, isPreview: false), browser: .hub(readPath), privacy: .hub(readPath)))
    }

    @Test("every wired reader returns what the in-process implementation returned")
    func reads() async throws {
        let (hub, side) = try await Self.hub()
        defer { hub.stop() }
        let golden = try Golden("readpath-reads")
        try await ReadPathScenario.reads(side, golden)
        try golden.finish()
    }

    @Test("writes through the protocol land like the in-process writes")
    func writes() async throws {
        let (hub, side) = try await Self.hub()
        defer { hub.stop() }
        let golden = try Golden("readpath-writes")
        try await ReadPathScenario.writes(side, golden)
        try golden.finish()
    }

    @Test("exports render the same files as the in-process export")
    func exports() async throws {
        let (hub, side) = try await Self.hub()
        let scratch = HubTestSupport.temporary("readpath-export")
        defer { hub.stop(); try? FileManager.default.removeItem(at: scratch) }
        let golden = try Golden("readpath-exports")
        try await ReadPathScenario.exports(side, golden, scratch: scratch)
        try golden.finish()
    }
}
