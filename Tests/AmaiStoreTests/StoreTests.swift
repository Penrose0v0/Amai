import AmaiCore
import Foundation
import Testing
@testable import AmaiStore

/// 2026-10-19T03:00:00Z
let base = Date(timeIntervalSince1970: 1_792_378_800)
func at(_ seconds: TimeInterval) -> Date { base.addingTimeInterval(seconds) }

func verdict(_ level: PrivacyLevel?) -> PrivacyVerdict { PrivacyVerdict(level: level, basis: .auto(version: "test")) }

/// 一行一个内容块，带位置。`levels` 与行一一对应；缺省全部未分类。
func blocks(_ text: String, levels: [PrivacyLevel?]? = nil, boxes: Bool = true) -> [BlockWrite] {
    text.split(separator: "\n").enumerated().map { index, line in
        BlockWrite(
            text: String(line), box: boxes ? OCRBox(x: 0.1, y: 0.05 * Double(index), width: 0.5, height: 0.03) : nil,
            confidence: 0.9, privacy: levels.map { verdict($0[index]) }, cloudCheck: "test"
        )
    }
}

func capture(
    _ t: TimeInterval, id: String? = nil, text: String? = "func captureFrame() 实现截图", levels: [PrivacyLevel?]? = nil,
    app: String? = "Xcode", bundle: String? = "com.apple.dt.Xcode", title: String? = nil,
    appLevel: PrivacyLevel? = nil, titleLevel: PrivacyLevel? = nil,
    trigger: String = "timer", skip: String? = nil
) -> CaptureWrite {
    let captureId = id ?? "c-\(t)"
    var observations: [ObservationWrite] = []
    if skip == nil {
        observations.append(ObservationWrite(
            id: "o-\(captureId)", scope: "display", displayId: 1,
            context: ContextWrite(appName: app, bundleId: bundle, windowTitle: title, appPrivacy: verdict(appLevel), titlePrivacy: verdict(titleLevel), cloudCheck: "test"),
            isFocused: true, blocks: text.map { blocks($0, levels: levels) },
            ocrState: text == nil ? "empty" : "fresh", redactionVersion: 1
        ))
    }
    return CaptureWrite(
        id: captureId, wallTime: at(t), monoTime: UInt64(t * 1e9) + 1, triggerKind: trigger,
        skipReason: skip, origin: "test", observations: observations
    )
}

func temporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("amai-store-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

func search(_ store: AmaiDatabase, as principal: AccessPrincipal = .owner, _ configure: (inout ObservationQuery) -> Void = { _ in }) async throws -> [ObservationHit] {
    var query = ObservationQuery()
    query.limit = 100
    configure(&query)
    return try await store.searchObservations(query, as: principal)
}

@Suite struct StoreSchemaTests {
    @Test func dataSurvivesReopening() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        do {
            let store = try AmaiDatabase(directory: dir)
            _ = try await store.write(capture(0))
        }
        let reopened = try AmaiDatabase(directory: dir)
        #expect(try await reopened.statistics().observations == 1)
        #expect(try await reopened.integrityProblems().isEmpty)
    }

    /// 主数据库不可重建：打不开时必须报错并保全原文件，不能像派生索引那样删掉重来。
    @Test func unreadableDatabaseIsKeptNotRecreated() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent(AmaiDatabase.databaseFileName)
        let garbage = Data(repeating: 0x5A, count: 8192)
        try garbage.write(to: file)
        #expect(throws: StoreError.self) { _ = try AmaiDatabase(directory: dir) }
        #expect(try Data(contentsOf: file) == garbage)
    }

    @Test func migrationsAreAppendOnly() {
        // 已发布的迁移不得改名或重排；新增只能追加在末尾。
        #expect(AmaiDatabase.migrationNames.first == "v1-observations")
    }
}

@Suite struct ObservationWriteTests {
    @Test func identicalContentIsStoredOnceButEveryEventIsKept() async throws {
        let store = try AmaiDatabase.inMemory()
        for i in 0..<5 {
            let outcome = try await store.write(capture(Double(i) * 10))
            #expect(outcome == .written(observations: 1, newBlocks: i == 0 ? 1 : 0))
        }
        let stats = try await store.statistics()
        #expect(stats.captures == 5)
        #expect(stats.observations == 5)
        #expect(stats.contents == 1)
        #expect(stats.blocks == 1)
        let hits = try await search(store)
        #expect(hits.count == 1)
        #expect(hits[0].count == 5)
        #expect(hits[0].firstSeen == at(0))
        #expect(hits[0].lastSeen == at(40))
    }

    /// 画面只变了一行：新的一次提取只新增那一行，其余的行复用已有的块。
    @Test func unchangedLinesAreSharedBetweenExtractions() async throws {
        let store = try AmaiDatabase.inMemory()
        #expect(try await store.write(capture(0, text: "标题栏\n第一段\n金额 100")) == .written(observations: 1, newBlocks: 3))
        #expect(try await store.write(capture(10, text: "标题栏\n第一段\n金额 200")) == .written(observations: 1, newBlocks: 1))
        let stats = try await store.statistics()
        #expect(stats.contents == 2)
        #expect(stats.blocks == 4)
        #expect(stats.blockReferences == 6)
        #expect(try await store.observation(id: "o-c-10.0", as: .owner)?.text == "标题栏\n第一段\n金额 200")
    }

    /// 合并的是**连续**出现：上午与下午各看了一眼同一个页面是两条，不能合成"从上午到下午"。
    @Test func separateVisitsToTheSameContentAreSeparateResults() async throws {
        let store = try AmaiDatabase.inMemory()
        for t in [0.0, 10, 20, 3600, 3610] { _ = try await store.write(capture(t)) }
        let hits = try await search(store)
        #expect(hits.map(\.count) == [2, 3])
        #expect(hits.map(\.firstSeen) == [at(3600), at(0)])
        #expect(hits.map(\.lastSeen) == [at(3610), at(20)])
    }

    @Test func writingTheSameBatchTwiceIsIdempotent() async throws {
        let store = try AmaiDatabase.inMemory()
        #expect(try await store.write(capture(0)) == .written(observations: 1, newBlocks: 1))
        #expect(try await store.write(capture(0)) == .duplicate)
        #expect(try await store.statistics().observations == 1)
    }

    @Test func skippedCaptureKeepsOnlyTheReason() async throws {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.write(capture(0, skip: "secureInput"))
        let stats = try await store.statistics()
        #expect(stats.captures == 1)
        #expect(stats.skippedCaptures == 1)
        #expect(stats.observations == 0)
        #expect(stats.contexts == 0)
    }

    @Test func blocksKeepTheirPositionAndStableIds() async throws {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.write(capture(0, text: "第一行\n第二行"))
        let detail = try #require(try await store.observation(id: "o-c-0.0", as: .owner))
        #expect(detail.blocks.map(\.text) == ["第一行", "第二行"])
        #expect(abs((detail.blocks[1].box?.y ?? 0) - 0.05) < 0.0001)
        #expect(abs(Double(detail.blocks[0].confidence ?? 0) - 0.9) < 0.001)
        // 同一份内容再出现时，块的标识不变：来源关联引用的就是它。
        _ = try await store.write(capture(10, text: "第一行\n第二行"))
        #expect(try await store.observation(id: "o-c-10.0", as: .owner)?.blocks.map(\.id) == detail.blocks.map(\.id))
    }

    /// 文字不为模型截断：存进去多长，读出来就多长。
    @Test func longTextIsStoredInFull() async throws {
        let store = try AmaiDatabase.inMemory()
        let long = (0..<3000).map { "第 \($0) 行：酒店预订确认 confirmation line" }.joined(separator: "\n")
        _ = try await store.write(capture(0, text: long))
        let detail = try #require(try await store.observation(id: "o-c-0.0", as: .owner))
        #expect(detail.text == long)
        #expect(detail.truncated == false)
    }
}

@Suite struct ObservationSearchTests {
    private func seeded() async throws -> AmaiDatabase {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.write(capture(0, text: "酒店预订确认：东京站前酒店 3 晚\n截止日期 11 月 30 日", app: "Safari", bundle: "com.apple.Safari", title: "Booking"))
        _ = try await store.write(capture(60, text: "ミーティングで進捗を報告した。来週は歯医者に行く", app: "Notes", bundle: "com.apple.Notes"))
        _ = try await store.write(capture(120, text: "refactor-plan.md\nThe observation store uses SQLite FTS5", app: "Xcode", bundle: "com.apple.dt.Xcode", title: "refactor-plan.md"))
        _ = try await store.write(capture(180, text: "API 设计评审：感知数据的存储接口", app: "Xcode", bundle: "com.apple.dt.Xcode", trigger: "appSwitch"))
        return store
    }

    @Test func findsChineseJapaneseAndEnglish() async throws {
        let store = try await seeded()
        #expect(try await search(store) { $0.keywords = "酒店" }.map(\.appName) == ["Safari"])
        #expect(try await search(store) { $0.keywords = "截止日期" }.count == 1)
        #expect(try await search(store) { $0.keywords = "ミーティング" }.map(\.appName) == ["Notes"])
        #expect(try await search(store) { $0.keywords = "歯医者" }.count == 1)
        #expect(try await search(store) { $0.keywords = "sqlite" }.map(\.appName) == ["Xcode"])
        #expect(try await search(store) { $0.keywords = "API 设计" }.count == 1)
        // 两个词在同一份屏幕文字的不同行里也算命中。
        #expect(try await search(store) { $0.keywords = "东京站前酒店 截止日期" }.count == 1)
        // 两个词都要出现；"酒店" 与 "sqlite" 不在同一条里。
        #expect(try await search(store) { $0.keywords = "酒店 sqlite" }.isEmpty)
        #expect(try await search(store) { $0.keywords = "酒店 sqlite"; $0.match = .any }.count == 2)
        // 汉字按相邻两字索引，查询是连续的一段时要求原文里连续出现："酒店确认" 不是原文里的连续片段。
        #expect(try await search(store) { $0.keywords = "酒店确认" }.isEmpty)
    }

    @Test func excerptCentersOnTheMatch() async throws {
        let store = try AmaiDatabase.inMemory()
        let padding = (0..<40).map { "无关内容第 \($0) 行" }.joined(separator: "\n")
        _ = try await store.write(capture(0, text: padding + "\n截止日期是周五\n" + padding))
        let hit = try #require(try await search(store) { $0.keywords = "截止日期" }.first)
        #expect(hit.excerpt.contains("截止日期是周五"))
        #expect(hit.excerpt.count < 260)
    }

    @Test func combinesFilters() async throws {
        let store = try await seeded()
        #expect(try await search(store) { $0.bundleIds = ["com.apple.dt.Xcode"] }.count == 2)
        #expect(try await search(store) { $0.appName = "safari" }.count == 1)
        #expect(try await search(store) { $0.windowTitle = "refactor" }.count == 1)
        #expect(try await search(store) { $0.from = at(30); $0.to = at(130) }.count == 2)
        #expect(try await search(store) { $0.triggerKind = "appSwitch" }.count == 1)
        #expect(try await search(store) { $0.bundleIds = ["com.apple.dt.Xcode"]; $0.keywords = "sqlite"; $0.from = at(100) }.count == 1)
        #expect(try await search(store) { $0.limit = 2 }.map(\.lastSeen) == [at(180), at(120)])
        #expect(try await search(store) { $0.limit = 2; $0.offset = 2 }.count == 2)
    }

    @Test func wildcardCharactersInFiltersAreLiteral() async throws {
        let store = try await seeded()
        #expect(try await search(store) { $0.appName = "%" }.isEmpty)
        #expect(try await search(store) { $0.windowTitle = "_" }.isEmpty)
    }

    @Test func queriesWithNothingSearchableReturnNothing() async throws {
        let store = try await seeded()
        #expect(try await search(store) { $0.keywords = "the of ?!" }.isEmpty)
        // 引号等 FTS 语法字符不会被当成查询语法。
        #expect(try await search(store) { $0.keywords = "\" OR NEAR( *" }.isEmpty)
    }
}

@Suite struct BlockLevelAccessTests {
    static let cloud = AccessPrincipal.external("claude")
    static let local = AccessPrincipal.onDevice("gemma")

    /// 一张"截图"里同时有六种状态的内容：L0–L3、尚未分类、L4。
    private func mixed() async throws -> AmaiDatabase {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.write(capture(
            0, text: "公开的发布说明 release\n我的项目笔记 project\n工资条明细 salary\n保险箱口令 vault\n来历不明的一行 unknown\n网银登录口令 banking",
            levels: [.shareable, .personal, .sensitive, .restricted, nil, .cloudProhibited],
            app: "Safari", bundle: "com.apple.Safari", title: "混合页面", appLevel: .personal, titleLevel: .sensitive
        ))
        return store
    }

    @Test func ownerSeesEverything() async throws {
        let store = try await mixed()
        let detail = try #require(try await store.observation(id: "o-c-0.0", as: .owner))
        #expect(detail.blocks.count == 6)
        #expect(detail.isPartial == false)
        #expect(detail.windowTitle == "混合页面")
    }

    /// 没有授权的外部主体得到的是明确的拒绝，不是空结果。
    @Test func externalPrincipalWithoutGrantIsDenied() async throws {
        let store = try await mixed()
        await #expect(throws: StoreError.accessDenied(principal: "external:claude", scope: "observation")) {
            _ = try await store.searchObservations(ObservationQuery(), as: Self.cloud)
        }
        await #expect(throws: StoreError.self) {
            _ = try await store.observation(id: "o-c-0.0", as: Self.cloud)
        }
    }

    /// 核心：同一条感知数据里，低等级的内容可以被检索，高等级与未分类的内容逐块滤掉。
    @Test func externalPrincipalSeesOnlyTheBlocksItMayRead() async throws {
        let store = try await mixed()
        try await store.setGrant(principal: Self.cloud, scope: .observation, maxLevel: .personal)
        let detail = try #require(try await store.observation(id: "o-c-0.0", as: Self.cloud))
        #expect(detail.blocks.map(\.text) == ["公开的发布说明 release", "我的项目笔记 project"])
        #expect(detail.isPartial)
        #expect(detail.appName == "Safari")
        // 标题是 L2：不返回。
        #expect(detail.windowTitle == nil)
        #expect(detail.rawRef == nil)

        // 关键词只命中看不到的块时，这条数据搜不到。
        for hidden in ["salary", "vault", "unknown", "工资条", "banking"] {
            #expect(try await search(store, as: Self.cloud) { $0.keywords = hidden }.isEmpty, "\(hidden)")
        }
        let hit = try #require(try await search(store, as: Self.cloud) { $0.keywords = "project" }.first)
        #expect(hit.isPartial)
        #expect(hit.windowTitle == nil)
        // 摘录只由可见的块拼成。
        for hidden in ["salary", "vault", "unknown", "工资", "口令", "banking"] {
            #expect(!hit.excerpt.contains(hidden), "\(hidden) leaked into the excerpt")
        }
        // 可见的词与不可见的词取交集：不命中；不带关键词时照常返回这条数据。
        #expect(try await search(store, as: Self.cloud) { $0.keywords = "project salary" }.isEmpty)
        #expect(try await search(store, as: Self.cloud).count == 1)
    }

    /// 窗口标题不能成为绕过的渠道：看不到的标题既不返回，也不能用来筛选。
    @Test func hiddenMetadataCannotBeProbedThroughFilters() async throws {
        let store = try await mixed()
        try await store.setGrant(principal: Self.cloud, scope: .observation, maxLevel: .personal)
        #expect(try await search(store, as: Self.cloud) { $0.windowTitle = "混合" }.isEmpty)
        #expect(try await search(store, as: .owner) { $0.windowTitle = "混合" }.count == 1)
        // 应用是 L1，可以筛选。
        #expect(try await search(store, as: Self.cloud) { $0.appName = "safari" }.count == 1)
        // 把"用了这个应用"调成 L2 之后，应用名也不再可见、不可筛选。
        try await store.setContextPrivacy(observationId: "o-c-0.0", field: .app, level: .sensitive, basis: .user)
        #expect(try await search(store, as: Self.cloud) { $0.appName = "safari" }.isEmpty)
        #expect(try await search(store, as: Self.cloud) { $0.bundleIds = ["com.apple.Safari"] }.isEmpty)
        #expect(try await store.observation(id: "o-c-0.0", as: Self.cloud)?.appName == nil)
    }

    /// 没有任何可见内容的感知数据整条不返回，连"这个时刻有一条数据"也不透露。
    @Test func observationsWithNothingVisibleAreNotReturned() async throws {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.write(capture(0, text: "只有敏感内容", levels: [.sensitive], appLevel: .sensitive))
        _ = try await store.write(capture(10, text: "尚未分类的内容", bundle: "com.example.unknown"))
        try await store.setGrant(principal: Self.cloud, scope: .observation, maxLevel: .personal)
        #expect(try await search(store, as: Self.cloud).isEmpty)
        #expect(try await store.observation(id: "o-c-0.0", as: Self.cloud) == nil)
        #expect(try await store.observation(id: "o-c-10.0", as: Self.cloud) == nil)
    }

    /// 下游 Agent：L2 需要额外授权；L3 与 L4 不对任何下游 Agent 开放；未分类的内容在分类之前读不到。
    @Test func downstreamGrantsStopAtSensitiveAndNeedConfirmation() async throws {
        let store = try await mixed()
        await #expect(throws: StoreError.self) {
            try await store.setGrant(principal: Self.cloud, scope: .observation, maxLevel: .sensitive)
        }
        for level in [PrivacyLevel.restricted, .cloudProhibited] {
            await #expect(throws: StoreError.self) {
                try await store.setGrant(principal: Self.cloud, scope: .observation, maxLevel: level, sensitiveConfirmed: true)
            }
        }
        // 授权只给下游 Agent：用户本人、本机引擎、云端引擎都不走这个接口。
        for principal in [AccessPrincipal.owner, Self.local, .cloudEngine("claude")] {
            await #expect(throws: StoreError.self) {
                try await store.setGrant(principal: principal, scope: .observation, maxLevel: .personal)
            }
        }
        try await store.setGrant(principal: Self.cloud, scope: .observation, maxLevel: .sensitive, sensitiveConfirmed: true)
        let detail = try #require(try await store.observation(id: "o-c-0.0", as: Self.cloud))
        #expect(detail.blocks.map(\.privacyLevel) == [.shareable, .personal, .sensitive])
        #expect(detail.windowTitle == "混合页面")
        for hidden in ["vault", "unknown", "banking"] {
            #expect(try await search(store, as: Self.cloud) { $0.keywords = hidden }.isEmpty)
        }
    }

    /// Amai 自己的引擎（本机或云端）读得到 L4 之外的全部内容，包括尚未分类的：L0–L3 是给下游 Agent 用的，不限制引擎。
    @Test func enginesReadEverythingExceptCloudProhibited() async throws {
        let store = try await mixed()
        let engine = AccessPrincipal.cloudEngine("claude")
        // 云端引擎必须先由用户选定（写下授权记录）。
        await #expect(throws: StoreError.accessDenied(principal: "engine:claude", scope: "engine")) {
            _ = try await store.observation(id: "o-c-0.0", as: engine)
        }
        try await store.authorizeCloudEngine("claude")
        for principal in [engine, Self.local] {
            let detail = try #require(try await store.observation(id: "o-c-0.0", as: principal))
            #expect(detail.blocks.count == 5)
            #expect(!detail.blocks.contains { $0.text.contains("banking") })
            #expect(detail.isPartial)
            #expect(detail.windowTitle == "混合页面")
            #expect(try await search(store, as: principal) { $0.keywords = "banking" }.isEmpty)
            #expect(try await search(store, as: principal) { $0.keywords = "unknown" }.count == 1)
            #expect(try await search(store, as: principal) { $0.keywords = "vault" }.count == 1)
        }
        try await store.revokeCloudEngine("claude")
        await #expect(throws: StoreError.self) { _ = try await store.searchObservations(ObservationQuery(), as: engine) }
        // 图像是另一回事：默认不给云端。
        try await store.authorizeCloudEngine("claude")
        #expect(try await store.grants().first { $0.principal == "engine:claude" }?.allowsImages == false)
    }

    /// 授权是按范围的：记忆分区的授权不等于能读感知数据。
    @Test func grantsAreScoped() async throws {
        let store = try await mixed()
        let client = AccessPrincipal.external("mcp:atd")
        try await store.setGrant(principal: client, scope: .memory("work"), maxLevel: .personal)
        await #expect(throws: StoreError.self) {
            _ = try await store.searchObservations(ObservationQuery(), as: client)
        }
        #expect(try await store.grants() == [AccessGrant(principal: "external:mcp:atd", scope: "memory:work", maxLevel: .personal)])
        try await store.removeGrant(principal: client, scope: .memory("work"))
        #expect(try await store.grants().isEmpty)
    }

    /// 去重不共享权限：同样的文字在另一个上下文里是另一个内容块，各有等级。
    @Test func sameTextInAnotherContextIsClassifiedSeparately() async throws {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.write(capture(0, text: "余额 12,000", levels: [.personal], app: "Xcode", bundle: "com.apple.dt.Xcode", appLevel: .personal))
        _ = try await store.write(capture(10, text: "余额 12,000", levels: [.sensitive], app: "Bank", bundle: "com.example.bank", appLevel: .sensitive))
        #expect(try await store.statistics().blocks == 2)
        try await store.setGrant(principal: Self.cloud, scope: .observation, maxLevel: .personal)
        let hits = try await search(store, as: Self.cloud) { $0.keywords = "余额" }
        #expect(hits.map(\.appName) == ["Xcode"])
    }

    @Test func automaticClassificationDoesNotOverrideTheUser() async throws {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.write(capture(0, text: "第一行\n第二行"))
        let ids = try #require(try await store.observation(id: "o-c-0.0", as: .owner)).blocks.map(\.id)
        try await store.setBlockPrivacy(ids: [ids[0]], level: .restricted, basis: .user)
        let changed = try await store.setBlockPrivacy(ids: ids, level: .shareable, basis: .auto(version: "t1"))
        #expect(changed == 1)
        let detail = try #require(try await store.observation(id: "o-c-0.0", as: .owner))
        #expect(detail.blocks[0].privacyLevel == .restricted)
        #expect(detail.blocks[0].privacyBasis == .user)
        #expect(detail.blocks[1].privacyBasis == .auto(version: "t1"))
        // 用户自己可以再改；整条调整会覆盖各块与元数据。
        try await store.setObservationPrivacy(id: "o-c-0.0", level: .personal, basis: .user)
        let adjusted = try #require(try await store.observation(id: "o-c-0.0", as: .owner))
        #expect(adjusted.blocks.allSatisfy { $0.privacyLevel == .personal })
        #expect(adjusted.appPrivacyLevel == .personal)
    }

    /// 没有声明经过本地 L4 检测的内容按 L4 保存：对任何模型都不可见，只有用户本人读得到。
    @Test func contentWithoutALocalCheckIsStoredAsCloudProhibited() async throws {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.write(CaptureWrite(
            id: "c", wallTime: at(0), monoTime: 1, triggerKind: "timer", origin: "test",
            observations: [ObservationWrite(
                id: "o", scope: "display", context: ContextWrite(appName: "Xcode", bundleId: "com.apple.dt.Xcode", windowTitle: "没检测过的标题"),
                blocks: [BlockWrite(text: "没检测过的一行")], ocrState: "fresh", redactionVersion: 1
            )]
        ))
        let owner = try #require(try await store.observation(id: "o", as: .owner))
        #expect(owner.blocks.map(\.privacyLevel) == [.cloudProhibited])
        #expect(owner.titlePrivacyLevel == .cloudProhibited)
        // 引擎只看得到"用了哪个应用"。
        let engine = try #require(try await store.observation(id: "o", as: Self.local))
        #expect(engine.blocks.isEmpty)
        #expect(engine.windowTitle == nil)
        #expect(engine.appName == "Xcode")
        #expect(try await search(store, as: Self.local) { $0.keywords = "没检测过" }.isEmpty)
    }

    /// 本地检测的规则升级后重新检测：只改写本地检测给的结论，模型与用户给的等级不动。
    @Test func recheckingOnlyRewritesTheLocalVerdicts() async throws {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.write(capture(0, text: "甲\n乙\n丙\n丁\n戊"))
        let ids = try #require(try await store.observation(id: "o-c-0.0", as: .owner)).blocks.map(\.id)
        try await store.setBlockPrivacy(ids: [ids[0]], level: .personal, basis: .user)
        try await store.setBlockPrivacy(ids: [ids[1]], level: .sensitive, basis: .model("claude"))
        try await store.setBlockPrivacy(ids: [ids[2]], level: .cloudProhibited, basis: .cloudCheck(version: "old"))
        // 全部是旧版本（"test"）检测的。
        let pending = try await store.blocksNeedingCloudCheck(version: "v2")
        #expect(pending.map(\.id) == ids)
        #expect(pending.first?.context.bundleId == "com.apple.dt.Xcode")

        // 新规则：用户设的那块、模型分过类的那块都被检出；原先被旧规则判成 L4 的那块现在不算。
        try await store.applyCloudCheck(flagged: [ids[0], ids[1], ids[3]], cleared: [ids[2], ids[4]], version: "v2")
        let detail = try #require(try await store.observation(id: "o-c-0.0", as: .owner))
        #expect(detail.blocks.map(\.privacyLevel) == [.personal, .cloudProhibited, nil, .cloudProhibited, nil])
        #expect(detail.blocks[0].privacyBasis == .user)
        #expect(detail.blocks[1].privacyBasis == .cloudCheck(version: "v2"))
        #expect(try await store.blocksNeedingCloudCheck(version: "v2").isEmpty)
        // 没检出时，模型给的 L0–L3 不被清掉。
        try await store.setBlockPrivacy(ids: [ids[4]], level: .shareable, basis: .model("claude"))
        try await store.applyCloudCheck(flagged: [], cleared: [ids[4]], version: "v3")
        #expect(try await store.observation(id: "o-c-0.0", as: .owner)?.blocks[4].privacyLevel == .shareable)
    }
}

@Suite struct LifecycleTests {
    @Test func eraseRemovesRowsContentAndIndex() async throws {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.write(capture(0, text: "保留的内容 keepme"))
        _ = try await store.write(capture(100, text: "保留的内容 keepme\n要删除的内容 eraseme", title: "私密标题"))
        _ = try await store.write(capture(300, text: "之后的内容 later"))
        let report = try await store.erase(from: at(90), to: at(200))
        #expect(report.captures == 1)
        #expect(report.observations == 1)
        // 时间段内的两行都只属于被删的上下文（标题不同），一并删除；时间段外的同文块不受影响。
        #expect(report.blocks == 2)
        #expect(try await search(store) { $0.keywords = "eraseme" }.isEmpty)
        #expect(try await search(store) { $0.keywords = "keepme" }.first?.count == 1)
        let stats = try await store.statistics()
        #expect(stats.captures == 2)
        #expect(stats.blocks == 2)
        // 只被删除的数据用过的上下文（含它的标题）也删掉了。
        #expect(stats.contexts == 1)
    }

    /// 被删的内容里与时间段外共用的块保留，其余的块删除。
    @Test func sharedBlocksSurviveWhenStillReferenced() async throws {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.write(capture(0, text: "共用的一行\n只在这里的一行"))
        _ = try await store.write(capture(100, text: "共用的一行\n另一行"))
        let report = try await store.erase(from: at(-1), to: at(50))
        #expect(report.blocks == 1)
        #expect(try await store.observation(id: "o-c-100.0", as: .owner)?.text == "共用的一行\n另一行")
    }

    /// 删除时正在处理中的批次：提交时落在墓碑里，不会把数据写回来。
    @Test func writesIntoAnErasedRangeAreDropped() async throws {
        let store = try AmaiDatabase.inMemory()
        try await store.erase(from: at(0), to: at(100))
        #expect(try await store.write(capture(50)) == .tombstoned)
        #expect(try await store.write(capture(101)) == .written(observations: 1, newBlocks: 1))
        #expect(try await store.isErased(at(50)))
        #expect(try await store.isErased(at(101)) == false)
        #expect(try await store.statistics().observations == 1)
    }

    /// 结束时间在未来的删除：墓碑只覆盖到现在，之后正常采集到的数据不会被它丢掉。
    @Test func eraseNeverCoversTheFuture() async throws {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.write(capture(0))
        let report = try await store.erase(from: at(-10), to: at(86_400), now: at(100))
        #expect(report.captures == 1)
        #expect(try await store.isErased(at(50)))
        #expect(try await store.isErased(at(200)) == false)
        #expect(try await store.write(capture(200)) == .written(observations: 1, newBlocks: 1))
        // 整个范围都在未来：什么都不做。
        try await store.erase(from: at(500), to: at(600), now: at(300))
        #expect(try await store.isErased(at(550)) == false)
    }

    /// 删除时另一个连接正握着读事务（对外 MCP 的一次检索、界面的统计）：日志文件的截断会被挡住。
    /// 这时不能当作删除完成——等读事务结束后重试，被删内容最终不在任何文件里。
    @Test func eraseWaitsForReadersBeforeDeclaringTheFilesClean() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try AmaiDatabase(directory: dir)
        let canary = "CANARY-41d0c7e9-READER-RACE"
        _ = try await store.write(capture(0, text: "含有 \(canary) 的一行"))
        let reader = try AmaiDatabase.openReadOnly(directory: dir)
        // 另一个连接读了 300 毫秒才结束。
        let reading = Task { try await reader.holdReadTransaction(for: .milliseconds(300)) }
        try await Task.sleep(for: .milliseconds(50))
        try await store.erase(from: at(-1), to: at(10), now: at(100))
        try await reading.value
        for url in try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            #expect(try Data(contentsOf: url).range(of: Data(canary.utf8)) == nil, "\(url.lastPathComponent)")
        }
    }

    /// 用户删除之后，被删的文字与标题不应还能从数据库文件（含 WAL）里读出来。
    @Test func erasedTextIsGoneFromTheFiles() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try AmaiDatabase(directory: dir)
        let canary = "CANARY-7f3a91c2-PRIVATE-NOTE"
        let titleCanary = "TITLE-55e1b0aa-SECRET"
        _ = try await store.write(capture(0, text: "普通内容"))
        _ = try await store.write(capture(10, text: "这一段含有 \(canary) 以及相邻文字", title: titleCanary))
        func filesContain(_ needle: String) throws -> Bool {
            try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).contains { url in
                (try Data(contentsOf: url)).range(of: Data(needle.utf8)) != nil
            }
        }
        #expect(try filesContain(canary))
        #expect(try filesContain(titleCanary))
        try await store.erase(from: at(5), to: at(20))
        #expect(try filesContain(canary) == false)
        #expect(try filesContain(titleCanary) == false)
        // 索引里的词也清掉了（小写后的检索词）。
        #expect(try filesContain("7f3a91c2") == false)
    }

    @Test func retentionPurgesOnlyOlderData() async throws {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.write(capture(0, text: "旧内容 old"))
        _ = try await store.write(capture(100, text: "新内容 new"))
        let report = try await store.purgeObservations(before: at(100))
        #expect(report.captures == 1)
        #expect(report.blocks == 1)
        #expect(try await store.statistics().captures == 1)
        // 到期清理不留墓碑。
        #expect(try await store.isErased(at(0)) == false)
    }

    @Test func cursorsPersist() async throws {
        let store = try AmaiDatabase.inMemory()
        #expect(try await store.cursor("feeder") == nil)
        try await store.setCursor("feeder", to: at(10))
        try await store.setCursor("feeder", to: at(20))
        #expect(try await store.cursor("feeder") == at(20))
    }
}
