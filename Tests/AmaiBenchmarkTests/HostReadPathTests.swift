import AmaiBridge
@testable import AmaiBenchmark
import AmaiCore
import AmaiHostClient
import AmaiHostReadPath
import AmaiMemoryMigration
import AmaiMemoryUI
import AmaiStore
import Foundation
import Testing

// 阶段 4 读路径的对照测试（docs/host-client-architecture.md §8.7）：同一份合成数据，分别经进程内实现
// （`MemoryManagementEnvironment.database` 等）与协议实现（`.host`，起一个真实的 Go Host 子进程）取数，逐个读取方比较。
//
// 同一份数据的做法：先用 Swift 的存储层在临时目录里写好一个主数据库（感知数据经 Bridge 入库；活动、记忆、笔记、人物、
// 合并建议、证据关联按用户与 Agent 两种身份写入），复制一份给 Host，Host 以 `--adopt-swift-database` 接管副本。
// 两边的标识（含自增的内容块编号）因此相同，可以逐条比较。Host 用正式构建（没有测试控制服务），
// 经设备密钥认证（本机配对、挑战登录；身份存在内存里）。PATH 里没有 go 时跳过。
//
// 允许的差异（每条都在断言里显式处理）：
// - 感知数据详情的显示器编号、窗口编号、原始缓冲位置：契约里没有（平台相关、留在设备上），协议一侧为 nil；
// - 时间：契约的 Timestamp 与 SQLite 里的浮点秒在往返中可能差一微秒以内，比较时取到毫秒；
// - 图像的隐私概况：图像端点不返回它，协议一侧为 `Disclosure.nothing`（界面不用它）；
// - 统计里数据库文件与全文索引的字节数（Host 接管时追加了表）、引用行数与辅助功能内容块的分项（契约里没有）不比较；
// - 写入的时刻（更新时间、编辑时间、确认时间）两边各自取当时的时钟：写入之后的比较不含这些字段。

enum ReadPathFixture {
    /// 合成数据所在的时刻：三天前（Host 的记忆生成默认只往回处理 24 小时，接管之后不会在这份数据上写占位时间线）。
    static let base: Date = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let start = calendar.startOfDay(for: Date().addingTimeInterval(-3 * 86400))
        return start.addingTimeInterval(10 * 3600)
    }()

    static func at(_ minutes: Double) -> Date { base.addingTimeInterval(minutes * 60) }

    static var day: String { MemoryLabelsDay.key(base) }

    /// 写一份主数据库，返回感知数据的标识。
    static func seed(_ database: AmaiDatabase) async throws -> [String] {
        let bridge = ObservationBridge(store: database, origin: "test")
        func ingest(app: String, bundle: String, title: String, _ lines: [String], at minutes: Double) async throws {
            let ocr = OCRResult(lines: lines.enumerated().map {
                OCRLine(text: $1, confidence: 0.9, box: OCRBox(x: 0.1, y: 0.05 * Double($0) + 0.05, width: 0.5, height: 0.03))
            })
            try await bridge.ingest(CaptureBatch(
                id: CaptureBatch.makeId(at: at(minutes)), wallTime: at(minutes), monoTime: UInt64(minutes * 60e9) + 1, trigger: CaptureTrigger(.click),
                surfaces: [CapturedSurface(
                    id: UUID(), scope: .window, windowId: 7, appName: app, bundleId: bundle, windowTitle: title, isFocused: true, text: .fresh(ocr)
                )]
            ))
        }
        try await ingest(app: "Safari", bundle: "com.apple.Safari", title: "Stripe Docs", ["Stripe prorations guide", "proration_behavior create_prorations"], at: 0)
        try await ingest(app: "Xcode", bundle: "com.apple.dt.Xcode", title: "Lumen.xcodeproj", ["func syncLibrary()", "CloudKit container lumen"], at: 12)
        try await ingest(app: "Mail", bundle: "com.apple.mail", title: "Dinner with Aiko", ["Aiko: see you at 7 at Ramen Ichiban", "Kenji will join too"], at: 30)
        try await ingest(app: "Notes", bundle: "com.apple.Notes", title: "Passwords", ["router password hunter2-secret", "wifi name lumen-home"], at: 45)
        try await ingest(app: "Safari", bundle: "com.apple.Safari", title: "Stripe Docs", ["Stripe prorations guide", "proration_behavior none"], at: 60)

        let hits = try await database.searchObservations({ var q = ObservationQuery(); q.limit = 100; return q }(), as: .owner)
        let ids = hits.map(\.id)
        // 等级：一部分内容块与上下文由"模型"定级，一部分保持未分类。
        if let first = ids.last { try await database.setObservationPrivacy(id: first, level: .shareable, basis: .model("fake")) }
        if ids.count > 1 { try await database.setObservationPrivacy(id: ids[1], level: .personal, basis: .model("fake")) }

        let run = WriteAuthor.agent(run: "run-fixture")
        let inherited = DerivedPrivacy.inherited(floor: PrivacyFloor(level: .personal))
        let mail = try #require(hits.first { $0.windowTitle == "Dinner with Aiko" })
        let detail = try #require(try await database.observation(id: mail.id, as: .owner))
        let xcode = try #require(hits.first { $0.windowTitle == "Lumen.xcodeproj" })
        _ = try await database.upsertActivity(
            ActivityWrite(day: day, start: at(0), end: at(20), title: "研究 Stripe 的按比例计费", summary: "读 Stripe 文档，改 Lumen 的同步代码", category: "work",
                          apps: ["com.apple.Safari", "com.apple.dt.Xcode"], confidence: 0.8, privacy: inherited),
            links: [LinkWrite(.observation(xcode.id)), LinkWrite(.block(detail.blocks[0].id), role: .coverage)], by: run
        )
        _ = try await database.upsertActivity(
            ActivityWrite(day: day, start: at(30), end: at(40), title: "约 Aiko 吃晚饭", summary: "邮件确认 7 点在 Ramen Ichiban", category: "communication",
                          apps: ["com.apple.mail"], privacy: inherited),
            links: [LinkWrite(.observation(mail.id))], by: run
        )
        _ = try await database.upsertActivity(
            ActivityWrite(day: day, start: at(50), end: at(55), title: "整理笔记", summary: "", category: "other",
                          privacy: .fixed(PrivacyVerdict(level: .shareable, basis: .user))),
            by: .user
        )
        let lumen = try await database.createMemory(
            MemoryWrite(category: "work", section: "Lumen", text: "Lumen 放弃 CloudKit，改用自建同步", attributes: ["status": "decided"],
                        sourceDays: [day], privacy: inherited),
            links: [LinkWrite(.observation(xcode.id))], by: run
        )
        let aiko = try await database.createMemory(
            MemoryWrite(category: "social", text: "Aiko 喜欢拉面", sourceDays: [day], privacy: inherited), links: [LinkWrite(.observation(mail.id))], by: run
        )
        _ = try await database.createMemory(
            MemoryWrite(category: "goals", text: "年底前发布 Lumen 1.0", privacy: .fixed(PrivacyVerdict(level: .personal, basis: .user))), by: .user
        )
        let old = try await database.createMemory(
            MemoryWrite(category: "work", section: "Lumen", text: "Lumen 用 CloudKit 同步", sourceDays: [day], privacy: inherited), by: run
        )
        _ = try await database.updateMemory(id: lumen.id, MemoryChange(text: "Lumen 放弃 CloudKit，改用自建的同步服务"), by: run)
        _ = try await database.retireMemory(id: old.id, by: run)
        _ = try await database.createNote(
            scope: .category("work"), body: "手写：Lumen 的同步方案要再评估", privacy: PrivacyVerdict(level: .personal, basis: .user), by: .user
        )
        _ = try await database.createNote(
            scope: .day(day), body: "今天很顺利", privacy: PrivacyVerdict(level: .shareable, basis: .user), by: .user
        )
        let aikoPerson = try await database.createPerson(
            PersonWrite(displayName: "Aiko", aliases: ["愛子"], attributes: ["relationship": "朋友"], privacy: inherited),
            sources: [.observation(mail.id)], memories: [aiko.id], by: run
        )
        let kenji = try await database.createPerson(
            PersonWrite(displayName: "Kenji", privacy: inherited), sources: [.observation(mail.id)], by: run
        )
        let kenji2 = try await database.createPerson(
            PersonWrite(displayName: "Kenji T.", privacy: .fixed(PrivacyVerdict(level: .personal, basis: .user))), by: .user
        )
        _ = try await database.updatePerson(id: aikoPerson.id, PersonChange(attributes: ["relationship": "朋友", "location": "东京"]), by: .user)
        _ = try await database.proposePersonMerge(keeping: kenji.id, merging: kenji2.id, reason: "同一个人的两种写法", by: run)
        try await database.setGrant(principal: .external("viewer"), scope: .observation, maxLevel: .personal)
        try await database.setGrant(principal: .assistant, scope: .memory("work"), maxLevel: .sensitive, sensitiveConfirmed: true)
        return ids
    }
}

/// yyyy-MM-dd（本地时区），与界面的写法相同。
enum MemoryLabelsDay {
    static func key(_ date: Date) -> String {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }
}

/// 接管了一份 Swift 主数据库副本的 Host（缺省是正式构建）。`source` 为 nil 时从空的数据目录启动。
///
/// 记忆生成缺省以 `--memory-generation=off` 关掉（只影响这个进程，设置表不变）：接管之后不会在合成数据上写占位时间线，
/// 两边的活动可以逐条比较。
final class AdoptedHost: @unchecked Sendable {
    let process: Process
    let binary: URL
    let dataDirectory: URL
    let runtimeDirectory: URL
    let socket: String

    init(
        copying source: URL?, tags: [String] = [], memoryGeneration: Bool = false, extraEnvironment: [String: String] = [:]
    ) async throws {
        let fm = FileManager.default
        let binary = try HostTestSupport.build(tags: tags)
        self.binary = binary
        dataDirectory = HostTestSupport.temporary("adopted")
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
            // 测试进程被杀（来不及 stop 与 deinit）时 Host 自己退出。
            "--exit-with-parent",
        ] + (source == nil ? [] : ["--adopt-swift-database"])
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("AMAI_HOST_") }
        environment["TZ"] = TimeZone.current.identifier
        // 凭据存在数据目录里的文件中，不碰系统钥匙串。
        environment["AMAI_HOST_SECRETS"] = "file"
        environment["AMAI_HOST_BACKUP_DIR"] = "off"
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
                    throw HostDriverError.startFailed((try? String(contentsOf: log, encoding: .utf8)).map { String($0.suffix(2000)) } ?? "")
                }
                guard Date() < deadline else { throw HostDriverError.startFailed("not ready") }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
        } catch {
            Self.terminate(process)
            try? fm.removeItem(at: runtimeDirectory)
            try? fm.removeItem(at: dataDirectory)
            throw error
        }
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
    func readPath() -> HostReadPath {
        let auth = DeviceKeyAuthenticator(
            keyStore: InMemoryDeviceKeyStore(), enrollment: .localPairing(LocalTokenAuthenticator(dataDirectory: dataDirectory)), deviceName: "read-path-test"
        )
        return HostReadPath(client: HostClient(configuration: .init(socketPath: socket, defaultTimeout: 60), authenticator: auth))
    }

    /// 运行中 Host 的本机命令（`settings`、`mcp-token` 等），经本机 socket 与本地令牌。返回 stdout。
    /// `command` 是命令（与子命令），`arguments` 是其余的选项。
    @discardableResult
    func command(_ command: [String], _ arguments: [String] = []) throws -> String {
        let run = Process()
        run.executableURL = binary
        run.arguments = command + [
            "--config", runtimeDirectory.appendingPathComponent("host.toml").path, "--data-dir", dataDirectory.path, "--socket", socket,
        ] + arguments
        run.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("AMAI_HOST_") }
        let out = Pipe(), err = Pipe()
        run.standardOutput = out
        run.standardError = err
        try run.run()
        let output = out.fileHandleForReading.readDataToEndOfFile()
        let errors = err.fileHandleForReading.readDataToEndOfFile()
        run.waitUntilExit()
        guard run.terminationStatus == 0 else {
            throw HostDriverError.startFailed("amai-host \((command + arguments).joined(separator: " ")): \(String(decoding: errors, as: UTF8.self))")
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

@Suite("Host read path", .serialized, .enabled(if: HostTestSupport.goAvailable, "needs go to build amai-host"))
struct HostReadPathTests {
    /// 两边各一份：进程内的界面接口（Swift 主数据库）与协议的界面接口（接管了副本的 Go Host）。
    struct Sides {
        let database: AmaiDatabase
        let host: AdoptedHost
        let readPath: HostReadPath
        let local: MemoryManagementEnvironment
        let remote: MemoryManagementEnvironment
        let localBrowser: ObservationBrowserEnvironment
        let remoteBrowser: ObservationBrowserEnvironment
        let localPrivacy: PrivacySettingsEnvironment
        let remotePrivacy: PrivacySettingsEnvironment
        let observations: [String]
        let directory: URL

        var localPeople: PeopleEnvironment { local.people! }
        var remotePeople: PeopleEnvironment { remote.people! }

        func stop() {
            host.stop()
            try? FileManager.default.removeItem(at: directory)
        }
    }

    static func sides() async throws -> Sides {
        let directory = HostTestSupport.temporary("readpath-swift")
        let store = directory.appendingPathComponent("store", isDirectory: true)
        let observations: [String]
        do {
            // 写完就关掉：复制给 Host 的是一份没有在写的文件（WAL 一并复制）。
            let seeding = try AmaiDatabase(directory: store)
            observations = try await ReadPathFixture.seed(seeding)
        }
        let host = try await AdoptedHost(copying: store)
        let database = try AmaiDatabase(directory: store)
        let readPath = host.readPath()
        let config: @Sendable () async throws -> Int? = { nil }
        return Sides(
            database: database, host: host, readPath: readPath,
            local: .database(database, isPreview: false, markdownLanguage: .zhHans), remote: .host(readPath, isPreview: false),
            localBrowser: .database(database), remoteBrowser: .host(readPath),
            localPrivacy: .database(database, loadTextRetentionDays: config, saveTextRetentionDays: { _ in }, loadCloudEngineImages: { false }, saveCloudEngineImages: { _ in }),
            remotePrivacy: .host(readPath),
            observations: observations, directory: directory
        )
    }

    @Test("every wired reader returns the same as the in-process implementation")
    func reads() async throws {
        let s = try await Self.sides()
        defer { s.stop() }
        let from = ReadPathFixture.at(-60), to = ReadPathFixture.at(120)

        // 屏幕记录：检索（全部、关键词、应用、任意词）、详情、帧、最近时刻、图像。
        var queries: [ObservationQuery] = [ObservationQuery()]
        queries.append({ var q = ObservationQuery(); q.keywords = "prorations"; return q }())
        queries.append({ var q = ObservationQuery(); q.appName = "Safari"; q.limit = 1; q.offset = 1; return q }())
        queries.append({ var q = ObservationQuery(); q.keywords = "Aiko CloudKit"; q.match = .any; return q }())
        queries.append({ var q = ObservationQuery(); q.from = ReadPathFixture.at(10); q.to = ReadPathFixture.at(50); return q }())
        for query in queries {
            let local = try await s.localBrowser.search(query).map(Norm.hit)
            let remote = try await s.remoteBrowser.search(query).map(Norm.hit)
            #expect(local == remote, "search \(query)")
            #expect(!local.isEmpty)
        }
        for id in s.observations {
            let local = try #require(try await s.localBrowser.detail(id))
            let remote = try #require(try await s.remoteBrowser.detail(id))
            #expect(Norm.detail(local) == Norm.detail(remote), "detail \(id)")
            // 图像：合成数据没有画面，两边都是"没有图像"（Host 只对用户本人说明原因）。
            let localImage = try await s.localBrowser.image!(id, 200)
            let remoteImage = try await s.remoteBrowser.image!(id, 200)
            #expect(Self.describe(localImage) == Self.describe(remoteImage))
            #expect(Self.describe(remoteImage) == "unavailable(none)")
        }
        #expect(try await s.remoteBrowser.detail("o-does-not-exist") == nil)
        #expect(try await s.local.frames!(from, to, 10) == s.remote.frames!(from, to, 10))
        #expect(ms(try await s.local.latestObservation!(from, to)) == ms(try await s.remote.latestObservation!(from, to)))
        #expect(try await s.remote.latestObservation!(ReadPathFixture.at(-600), ReadPathFixture.at(-300)) == nil)
        let preview = try await s.database.previewErase(from: ReadPathFixture.at(25), to: ReadPathFixture.at(35), as: .owner)
        let remoteImpact = try await s.remoteBrowser.derivedImpact!(ReadPathFixture.at(25), ReadPathFixture.at(35))
        #expect(remoteImpact.removed == (preview.deletedActivities + preview.deletedMemories).map(\.text))
        #expect(remoteImpact.retained == (preview.retainedActivities + preview.retainedMemories).map(\.text))
        #expect(remoteImpact.removedPeople == preview.deletedPeople.map(\.text))

        // 活动：一天、单条、检索、证据与证据终点。
        let day = ReadPathFixture.day
        let localDay = try await s.local.activities(day).sorted { $0.id < $1.id }.map { Norm.activity($0) }
        let remoteDay = try await s.remote.activities(day).sorted { $0.id < $1.id }.map { Norm.activity($0) }
        #expect(localDay == remoteDay && localDay.count == 3)
        for activity in localDay {
            #expect(Norm.activity(try #require(try await s.remote.activity(activity.id))) == activity)
            try await Self.compareEvidence(.activity(activity.id), s)
        }
        #expect(try await s.remote.activity("00000000-0000-0000-0000-000000000000") == nil)
        for keywords in ["Stripe", "Aiko", "不存在的词"] {
            #expect(try await s.local.searchActivities!(keywords).map { Norm.activity($0) } == s.remote.searchActivities!(keywords).map { Norm.activity($0) })
        }

        // 记忆：各种检索、单条、历史版本、合并、证据。
        var memoryQueries: [MemoryQuery] = [MemoryQuery()]
        memoryQueries.append({ var q = MemoryQuery(); q.categories = ["work"]; q.statuses = [.active, .retired]; return q }())
        memoryQueries.append({ var q = MemoryQuery(); q.keywords = "CloudKit"; return q }())
        memoryQueries.append({ var q = MemoryQuery(); q.order = .recentlyUpdated; q.limit = 2; return q }())
        memoryQueries.append({ var q = MemoryQuery(); q.section = "Lumen"; q.statuses = Set(MemoryStatus.allCases); return q }())
        var memoryIds: [String] = []
        for query in memoryQueries {
            let local = try await s.local.searchMemories(query).map { Norm.memory($0) }
            #expect(local == (try await s.remote.searchMemories(query).map { Norm.memory($0) }), "memories \(query)")
            memoryIds += local.map(\.id)
        }
        for id in Set(memoryIds) {
            #expect(Norm.memory(try #require(try await s.local.memory(id))) == Norm.memory(try #require(try await s.remote.memory(id))))
            #expect(try await s.local.memoryRevisions(id).map(Norm.revision) == s.remote.memoryRevisions(id).map(Norm.revision))
            #expect(try await s.local.mergedMemories(id).map { Norm.memory($0) } == s.remote.mergedMemories(id).map { Norm.memory($0) })
            try await Self.compareEvidence(.memory(id), s)
        }
        #expect(try await s.remote.memory("m-does-not-exist") == nil)

        // 笔记。
        for scope in [NoteScope.category("work"), .day(day), .category("health")] {
            #expect(try await s.local.notes(scope).map { Norm.note($0) } == s.remote.notes(scope).map { Norm.note($0) })
        }

        // 人物。
        let overviewLocal = try await s.localPeople.overview()
        let overviewRemote = try await s.remotePeople.overview()
        #expect(overviewLocal.map { Norm.person($0.person) } == overviewRemote.map { Norm.person($0.person) })
        #expect(overviewLocal.map(\.memoryCount) == overviewRemote.map(\.memoryCount))
        #expect(overviewLocal.map { ms($0.lastMemoryAt) } == overviewRemote.map { ms($0.lastMemoryAt) })
        for person in overviewLocal.map(\.person) {
            #expect(Norm.person(try #require(try await s.remotePeople.person(person.id))) == Norm.person(person))
            #expect(try await s.localPeople.memories(person.id)?.map { Norm.memory($0) } == s.remotePeople.memories(person.id)?.map { Norm.memory($0) })
            #expect(try await s.localPeople.sources(person.id).map(Norm.link) == s.remotePeople.sources(person.id).map(Norm.link))
            #expect(try await s.localPeople.revisions(person.id).map(Norm.personRevision) == s.remotePeople.revisions(person.id).map(Norm.personRevision))
            #expect(try await s.localPeople.mergedProfiles(person.id).map(Norm.person) == s.remotePeople.mergedProfiles(person.id).map(Norm.person))
            let all = Set(PersonMergeStatus.allCases)
            #expect(try await s.localPeople.merges(all, person.id).map(Norm.merge) == s.remotePeople.merges(all, person.id).map(Norm.merge))
            // 空的状态集合：存储层返回空（契约里空表示全部，读路径保持存储层的语义）。
            #expect(try await s.remotePeople.merges([], person.id).isEmpty)
        }
        #expect(try await s.localPeople.merges([.proposed], nil).map(Norm.merge) == s.remotePeople.merges([.proposed], nil).map(Norm.merge))
        #expect(try await s.localPeople.links() == s.remotePeople.links())
        let linked = Array(Set(memoryIds))
        #expect(try await s.localPeople.linkedPeople(linked).mapValues { $0.map(Norm.person) } == s.remotePeople.linkedPeople(linked).mapValues { $0.map(Norm.person) })
        for keywords in ["Aiko", "愛子", "Kenji", "东京"] {
            #expect(try await s.localPeople.search(keywords).map(Norm.person) == s.remotePeople.search(keywords).map(Norm.person), "people \(keywords)")
        }
        #expect(try await s.remotePeople.person("p-does-not-exist") == nil)

        // 隐私与授权、统计（只比较两边口径相同的项）。
        #expect(try await s.localPrivacy.grants() == s.remotePrivacy.grants())
        let localStats = try await s.localPrivacy.statistics()
        let remoteStats = try await s.remotePrivacy.statistics()
        #expect(localStats.observations == remoteStats.observations && localStats.captures == remoteStats.captures)
        #expect(localStats.blocks == remoteStats.blocks && localStats.blockBytes == remoteStats.blockBytes)
        #expect(localStats.blocksByLevel == remoteStats.blocksByLevel && localStats.unclassifiedBlocks == remoteStats.unclassifiedBlocks)
        #expect(localStats.contexts == remoteStats.contexts && localStats.contents == remoteStats.contents)
        #expect(ms(localStats.earliest) == ms(remoteStats.earliest) && ms(localStats.latest) == ms(remoteStats.latest))
        #expect(try await s.remotePrivacy.loadTextRetentionDays() == nil)
        #expect(try await s.remotePrivacy.loadCloudEngineImages() == false)
    }

    @Test("writes through the protocol land like the in-process writes")
    func writes() async throws {
        let s = try await Self.sides()
        defer { s.stop() }
        let day = ReadPathFixture.day
        let memories = try await s.local.searchMemories(MemoryQuery())
        let lumen = try #require(memories.first { $0.text.hasPrefix("Lumen 放弃") })
        let goal = try #require(memories.first { $0.category == "goals" })
        let note = try #require(try await s.local.notes(.category("work")).first)
        let activity = try #require(try await s.local.activities(day).first { $0.title == "整理笔记" })
        let people = try await s.localPeople.overview().map(\.person)
        let aiko = try #require(people.first { $0.displayName == "Aiko" })
        let proposal = try #require(try await s.localPeople.merges([.proposed], nil).first)
        let detail = try #require(try await s.localBrowser.detail(s.observations[0]))

        for env in [s.local, s.remote] {
            #expect(try await env.updateMemory(lumen.id, MemoryChange(text: "Lumen 放弃 CloudKit（用户改过）", section: .moved(to: "同步"))))
            try await env.confirmMemory(goal.id)
            try await env.setMemoryPrivacy(goal.id, .sensitive)
            try await env.updateNote(note.id, "手写：已决定自建同步")
            try await env.setNotePrivacy(note.id, .shareable)
            try await env.setActivityPrivacy(activity.id, .personal)
            let saved = try await env.saveActivity(ActivityWrite(
                id: activity.id, day: day, start: activity.start, end: activity.end, title: "整理笔记（改）", summary: "补了摘要", category: "other",
                privacy: .fixed(PrivacyVerdict(level: .shareable, basis: .user))
            ))
            #expect(saved == .updated(id: activity.id))
            #expect(try await env.people!.update(aiko.id, PersonChange(aliases: ["愛子", "あいこ"])))
            try await env.people!.setPrivacy(aiko.id, .sensitive)
            _ = try await env.people!.merge(proposal.keptId, proposal.mergedId, proposal.id)
        }
        try await s.localBrowser.setBlockPrivacy([detail.blocks[0].id], .restricted)
        try await s.remoteBrowser.setBlockPrivacy([detail.blocks[0].id], .restricted)
        try await s.localBrowser.setContextPrivacy(detail.id, .title, .sensitive)
        try await s.remoteBrowser.setContextPrivacy(detail.id, .title, .sensitive)

        // 错误也一样：不存在的记录、空的文字。
        await #expect(throws: StoreError.self) { try await s.remote.confirmMemory("m-missing") }
        do {
            _ = try await s.remote.createMemory(MemoryWrite(category: "work", text: "  ", privacy: .fixed(PrivacyVerdict(level: .personal, basis: .user))))
            Issue.record("expected an error")
        } catch {
            #expect(MemoryUIError(error) == .emptyText)
        }

        // 写入之后读回来：除了写入的时刻（两边各自的时钟），逐条相同。
        var query = MemoryQuery()
        query.statuses = Set(MemoryStatus.allCases)
        #expect(try await s.local.searchMemories(query).map { Norm.memory($0, dropWriteTimes: true) }
            == s.remote.searchMemories(query).map { Norm.memory($0, dropWriteTimes: true) })
        #expect(try await s.local.notes(.category("work")).map { Norm.note($0, dropWriteTimes: true) }
            == s.remote.notes(.category("work")).map { Norm.note($0, dropWriteTimes: true) })
        #expect(try await s.local.activities(day).sorted { $0.id < $1.id }.map { Norm.activity($0, dropWriteTimes: true) }
            == s.remote.activities(day).sorted { $0.id < $1.id }.map { Norm.activity($0, dropWriteTimes: true) })
        let localPeople = try await s.localPeople.overview().map(\.person)
        let remotePeople = try await s.remotePeople.overview().map(\.person)
        #expect(localPeople.map { [$0.id, $0.displayName, $0.aliases.joined(separator: ","), "\($0.privacyLevel?.rawValue ?? -1)", $0.mergedIds.joined()] }
            == remotePeople.map { [$0.id, $0.displayName, $0.aliases.joined(separator: ","), "\($0.privacyLevel?.rawValue ?? -1)", $0.mergedIds.joined()] })
        #expect(try await s.localPeople.merges(Set(PersonMergeStatus.allCases), nil).map { [$0.keptId, $0.mergedId, $0.status.rawValue] }
            == s.remotePeople.merges(Set(PersonMergeStatus.allCases), nil).map { [$0.keptId, $0.mergedId, $0.status.rawValue] })
        #expect(Norm.detail(try #require(try await s.localBrowser.detail(detail.id))) == Norm.detail(try #require(try await s.remoteBrowser.detail(detail.id))))

        // 新建：标识由各自生成，比较其余内容。
        let localNew = try await s.local.createMemory(MemoryWrite(category: "health", text: "每天走一万步", privacy: .fixed(PrivacyVerdict(level: .personal, basis: .user))))
        let remoteNew = try await s.remote.createMemory(MemoryWrite(category: "health", text: "每天走一万步", privacy: .fixed(PrivacyVerdict(level: .personal, basis: .user))))
        #expect(!remoteNew.alreadyExisted)
        let a = try #require(try await s.local.memory(localNew.id)), b = try #require(try await s.remote.memory(remoteNew.id))
        #expect([a.category, a.text, a.origin, a.privacyBasis?.storageValue ?? ""] == [b.category, b.text, b.origin, b.privacyBasis?.storageValue ?? ""])
        #expect(a.privacyLevel == b.privacyLevel && a.isUserProtected == b.isUserProtected)
        #expect(try await s.remote.createMemory(MemoryWrite(category: "health", text: "每天走一万步", privacy: .fixed(PrivacyVerdict(level: .personal, basis: .user)))).alreadyExisted)

        // 删除时间段：两边删掉同样的内容、留下同样的内容。
        let eraseFrom = ReadPathFixture.at(25), eraseTo = ReadPathFixture.at(35)
        let localErase = try await s.localBrowser.erase(eraseFrom, eraseTo)
        let remoteErase = try await s.remoteBrowser.erase(eraseFrom, eraseTo)
        #expect(localErase == remoteErase && localErase.observations == 1)
        #expect(try await s.localBrowser.search(ObservationQuery()).map(Norm.hit) == s.remoteBrowser.search(ObservationQuery()).map(Norm.hit))
        #expect(try await s.local.activities(day).map(\.id).sorted() == s.remote.activities(day).map(\.id).sorted())
        #expect(try await s.local.searchMemories(query).map(\.text).sorted() == s.remote.searchMemories(query).map(\.text).sorted())
    }

    @Test("exports render the same files on both sides")
    func exports() async throws {
        let s = try await Self.sides()
        defer { s.stop() }
        let localDir = s.directory.appendingPathComponent("export-local", isDirectory: true)
        let remoteDir = s.directory.appendingPathComponent("export-remote", isDirectory: true)
        let localReport = try await s.local.exportMarkdown(localDir, [])
        let remoteReport = try await s.remote.exportMarkdown(remoteDir, [])
        #expect(localReport.written.sorted() == remoteReport.written.sorted() && !remoteReport.written.isEmpty)
        #expect([localReport.memories, localReport.activities, localReport.notes] as [Int] == [remoteReport.memories, remoteReport.activities, remoteReport.notes])
        for path in localReport.written {
            let localText = try String(contentsOf: localDir.appendingPathComponent(path), encoding: .utf8)
            let remoteText = try String(contentsOf: remoteDir.appendingPathComponent(path), encoding: .utf8)
            #expect(localText == remoteText, "export \(path)")
        }
        // 第二次导出：没有变化。用户改了一个文件：报冲突，不覆盖；同意替换之后另存用户的版本再写入。
        let again = try await s.remote.exportMarkdown(remoteDir, [])
        #expect(again.written.isEmpty && again.conflicts.isEmpty && again.unchanged.sorted() == remoteReport.written.sorted())
        let edited = try #require(remoteReport.written.first { $0 == "work.md" })
        let target = remoteDir.appendingPathComponent(edited)
        try Data("用户自己改的\n".utf8).write(to: target)
        _ = try await s.remote.createNote(.category("work"), "导出之后又写了一条", .personal)
        let conflicted = try await s.remote.exportMarkdown(remoteDir, [])
        #expect(conflicted.conflicts.map(\.path) == [edited] && conflicted.conflicts.first?.reason == .modifiedExternally)
        #expect(try String(contentsOf: target, encoding: .utf8) == "用户自己改的\n")
        let replaced = try await s.remote.exportMarkdown(remoteDir, [edited])
        #expect(replaced.replaced.map(\.path) == [edited] && replaced.written.contains(edited))
        #expect(try String(contentsOf: try #require(replaced.replaced.first).userCopy, encoding: .utf8) == "用户自己改的\n")

        // JSON：除导出时刻外逐字节相同。
        let localJSON = try await s.local.exportJSON(s.directory.appendingPathComponent("json-local", isDirectory: true))
        let remoteJSON = try await s.remote.exportJSON(s.directory.appendingPathComponent("json-remote", isDirectory: true))
        #expect([localJSON.memories, localJSON.activities] as [Int] == [remoteJSON.memories, remoteJSON.activities])
        #expect(remoteJSON.notes == localJSON.notes + 1)
        #expect(remoteJSON.file.lastPathComponent.hasPrefix("amai-memory-") && remoteJSON.file.pathExtension == "json")
    }

    // MARK: 工具

    static func describe(_ image: ObservationImage?) -> String {
        switch image {
        case .image(_, let masked, _)?: "image(\(masked))"
        case .denied(let denial)?: "denied(\(denial.rawValue))"
        case .unavailable(let reason)?: "unavailable(\(reason.rawValue))"
        case nil: "nil"
        }
    }

    static func compareEvidence(_ source: DerivedRef, _ s: Sides) async throws {
        let local = try await s.local.evidence(source)
        let remote = try await s.remote.evidence(source)
        #expect(local?.links.map(Norm.link) == remote?.links.map(Norm.link), "evidence \(source)")
        #expect(local?.hiddenCount == remote?.hiddenCount)
        for link in local?.links ?? [] {
            let a = Norm.description(try await s.local.describeEvidence(link.target))
            let b = Norm.description(try await s.remote.describeEvidence(link.target))
            #expect(a == b, "describe \(link.target)")
        }
    }
}
