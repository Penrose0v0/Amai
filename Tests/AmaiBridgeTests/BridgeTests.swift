import AmaiCore
import AmaiStore
import Foundation
import Testing
@testable import AmaiBridge

private func surface(
    _ text: String, title: String? = nil, id: UUID = UUID(), reused: Bool = false, boxes: Bool = true,
    scope: CapturedSurface.Scope = .display
) -> CapturedSurface {
    let lines = text.split(separator: "\n", omittingEmptySubsequences: true).enumerated().map { i, line in
        OCRLine(text: String(line), confidence: 0.9, box: boxes ? OCRBox(x: 0, y: 0.1 * Double(i), width: 0.5, height: 0.05) : nil)
    }
    let result = OCRResult(lines: lines)
    return CapturedSurface(
        id: id, scope: scope, displayId: 1, appName: "Terminal", bundleId: "com.apple.Terminal", windowTitle: title,
        isFocused: true, text: reused ? .reused(result) : .fresh(result)
    )
}

private func batch(_ t: TimeInterval, _ surfaces: [CapturedSurface], skip: String? = nil) -> CaptureBatch {
    CaptureBatch(id: UUID(), wallTime: at(t), monoTime: UInt64(t * 1e9) + 1, trigger: CaptureTrigger(.timer), skipReason: skip, surfaces: surfaces)
}

@Suite struct BridgeRedactionTests {
    static let secret = "sk-ant-api03-AbCdEfGhIjKlMnOpQrStUvWxYz0123456789abcd"

    /// 核心不变量：未脱敏的内容不落盘。直接在数据库文件的字节里找金丝雀。
    @Test func secretsNeverReachTheDatabaseFiles() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try AmaiDatabase(directory: dir)
        let bridge = ObservationBridge(store: store, origin: "test")
        let id = UUID()
        try await bridge.ingest(batch(0, [surface("export ANTHROPIC_API_KEY=\(Self.secret)\necho 完成", title: "zsh — \(Self.secret)", id: id)]))

        let detail = try #require(try await store.observation(id: id.uuidString, as: .owner))
        #expect(detail.text?.contains(SecretRedactor.placeholder) == true)
        #expect(detail.text?.contains("echo 完成") == true)
        #expect(detail.windowTitle?.contains(SecretRedactor.placeholder) == true)
        #expect(detail.redactionCount == 1)
        #expect(detail.redactionVersion == 2)
        for url in try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            let data = try Data(contentsOf: url)
            #expect(data.range(of: Data(Self.secret.utf8)) == nil, "secret found in \(url.lastPathComponent)")
            // 索引里的检索词是小写的。
            #expect(data.range(of: Data("abcdefghijklmnopqrstuvwxyz0123456789abcd".utf8)) == nil, "secret terms found in \(url.lastPathComponent)")
        }
        #expect(await bridge.statistics.redactions == 2)
    }

    /// 脱敏失败时不退回原文：那一段不保存，其余照常写入。
    @Test func failedRedactionWithholdsOnlyTheAffectedText() async throws {
        let store = try AmaiDatabase.inMemory()
        let bridge = ObservationBridge(store: store, redactor: FailingRedactor(failOn: "POISON"), origin: "test")
        let bad = UUID(), good = UUID(), badTitle = UUID()
        let outcome = try await bridge.ingest(batch(0, [
            surface("含有 POISON 的文字", id: bad),
            surface("正常的文字", id: good),
            surface("标题有问题的窗口", title: "POISON title", id: badTitle),
        ]))
        #expect(outcome == .written(observations: 3, newBlocks: 2))
        let withheld = try #require(try await store.observation(id: bad.uuidString, as: .owner))
        #expect(withheld.text == nil)
        #expect(withheld.ocrState == "failed")
        #expect(withheld.appName == "Terminal")
        #expect(try await store.observation(id: good.uuidString, as: .owner)?.text == "正常的文字")
        let titled = try #require(try await store.observation(id: badTitle.uuidString, as: .owner))
        #expect(titled.windowTitle == nil)
        #expect(titled.text == "标题有问题的窗口")
        #expect(try await allHits(store, keywords: "POISON").isEmpty)
        #expect(await bridge.statistics.withheldTexts == 2)
        #expect(try await store.observation(id: good.uuidString, as: .owner)?.redactionVersion == 7)
    }

    @Test func layoutIsKeptWhenLinesStillAlign() async throws {
        let store = try AmaiDatabase.inMemory()
        let bridge = ObservationBridge(store: store, origin: "test")
        let id = UUID()
        try await bridge.ingest(batch(0, [surface("第一行 \(Self.secret)\n第二行", id: id)]))
        let detail = try #require(try await store.observation(id: id.uuidString, as: .owner))
        #expect(detail.blocks.count == 2)
        #expect(detail.blocks.allSatisfy { $0.box != nil })
    }

    /// 跨行的密钥整段替换后行数变了，位置对不上：只保留文字，不保存错位的坐标。
    @Test func layoutIsDroppedWhenRedactionChangesLineCount() async throws {
        let store = try AmaiDatabase.inMemory()
        let bridge = ObservationBridge(store: store, origin: "test")
        let id = UUID()
        let pem = "-----BEGIN RSA PRIVATE KEY-----\nMIIEowIBAAKCAQEAxyzABCDEFGHIJKLMNOP\nQRSTUVWXYZabcdefghijklmnopqrstuv\n-----END RSA PRIVATE KEY-----\n之后的一行"
        try await bridge.ingest(batch(0, [surface(pem, id: id)]))
        let detail = try #require(try await store.observation(id: id.uuidString, as: .owner))
        #expect(detail.text?.contains("MIIEowIBAAKCAQEA") == false)
        #expect(detail.text?.contains("之后的一行") == true)
        #expect(detail.blocks.allSatisfy { $0.box == nil })
    }

    @Test func recordsExtractionState() async throws {
        let store = try AmaiDatabase.inMemory()
        let bridge = ObservationBridge(store: store, origin: "test")
        let fresh = UUID(), reused = UUID(), empty = UUID(), skippedId = UUID(), failed = UUID()
        try await bridge.ingest(batch(0, [
            surface("内容", id: fresh),
            surface("内容", id: reused, reused: true),
            CapturedSurface(id: empty, scope: .display, text: .fresh(OCRResult(lines: []))),
            CapturedSurface(id: skippedId, scope: .display, text: .skipped("expired")),
            CapturedSurface(id: failed, scope: .display, text: .failed),
        ]))
        func state(_ id: UUID) async throws -> String? { try await store.observation(id: id.uuidString, as: .owner)?.ocrState }
        #expect(try await state(fresh) == "fresh")
        #expect(try await state(reused) == "reused")
        #expect(try await state(empty) == "empty")
        #expect(try await state(skippedId) == "skipped:expired")
        #expect(try await state(failed) == "failed")
        // 沿用的结果带着值写入，与重新识别的那条共用同一份内容。
        #expect(try await store.statistics().blocks == 1)
        #expect(try await store.observation(id: reused.uuidString, as: .owner)?.text == "内容")
    }

    /// 没有本地 L4 检测时不放行：写入的内容全部按 L4 保存，任何模型都读不到。
    @Test func withoutADetectorNothingReachesAnyModel() async throws {
        let store = try AmaiDatabase.inMemory()
        let bridge = ObservationBridge(store: store, detector: nil, origin: "test")
        let id = UUID()
        try await bridge.ingest(batch(0, [surface("内容", title: "标题", id: id)]))
        #expect(try await store.observation(id: id.uuidString, as: .owner)?.blocks.first?.privacyLevel == .cloudProhibited)
        let engine = try #require(try await store.observation(id: id.uuidString, as: .onDevice("gemma")))
        #expect(engine.blocks.isEmpty)
        #expect(engine.windowTitle == nil)
        try await store.authorizeCloudEngine("claude")
        #expect(try await store.observation(id: id.uuidString, as: .cloudEngine("claude"))?.blocks.isEmpty == true)
    }

    /// 本地规则只做一件事：把凭据相关的内容标成 L4，不让它进任何模型。其余内容通过检测、不带 L0–L3 的等级——
    /// Amai 自己的引擎（本机或用户选定的云端模型）可以处理它，下游 Agent 要等分类之后才读得到。
    @Test func credentialLinesAreKeptFromEveryModelAndTheRestIsOpenToTheEngine() async throws {
        let store = try AmaiDatabase.inMemory()
        let bridge = ObservationBridge(store: store, origin: "test")
        let id = UUID()
        try await bridge.ingest(batch(0, [surface("git status\n工资条 2026-10 实发 12000\npassword: hunter2\n妈妈：周末回家吃饭吗", id: id)]))
        let detail = try #require(try await store.observation(id: id.uuidString, as: .owner))
        #expect(detail.blocks.map(\.privacyLevel) == [nil, nil, .cloudProhibited, nil])
        #expect(detail.blocks[2].privacyBasis == .cloudCheck(version: "rules-2"))

        // 引擎：L4 之外的全部，含尚未分类的。
        try await store.authorizeCloudEngine("claude")
        for engine in [AccessPrincipal.onDevice("gemma"), .cloudEngine("claude")] {
            let visible = try #require(try await store.observation(id: id.uuidString, as: engine))
            #expect(visible.blocks.map(\.text) == ["git status", "工资条 2026-10 实发 12000", "妈妈：周末回家吃饭吗"])
            #expect(visible.isPartial)
            #expect(try await store.searchObservations({ var q = ObservationQuery(); q.keywords = "hunter2"; return q }(), as: engine).isEmpty)
        }
        // 下游 Agent：即使有授权，分类之前什么内容都读不到。
        try await store.setGrant(principal: .external("mcp:agent"), scope: .observation, maxLevel: .sensitive, sensitiveConfirmed: true)
        #expect(try await store.observation(id: id.uuidString, as: .external("mcp:agent")) == nil)

        // 模型在整理时把分类回写到内容块之后，下游 Agent 按各自的上限读到相应的部分。
        let ids = detail.blocks.map(\.id)
        try await store.setBlockPrivacy(ids: [ids[0]], level: .personal, basis: .model("claude"))
        try await store.setBlockPrivacy(ids: [ids[1], ids[3]], level: .sensitive, basis: .model("claude"))
        let downstream = try #require(try await store.observation(id: id.uuidString, as: .external("mcp:agent")))
        #expect(downstream.blocks.count == 3)
        try await store.setGrant(principal: .external("mcp:agent"), scope: .observation, maxLevel: .personal)
        #expect(try await store.observation(id: id.uuidString, as: .external("mcp:agent"))?.blocks.map(\.text) == ["git status"])
    }

    /// 密码管理器里的内容整体只留在本机；整屏的面上前台是它时同样处理。
    @Test func passwordManagerContentStaysLocal() async throws {
        let store = try AmaiDatabase.inMemory()
        let bridge = ObservationBridge(store: store, origin: "test")
        let id = UUID()
        try await bridge.ingest(CaptureBatch(
            id: UUID(), wallTime: at(0), monoTime: 1, trigger: CaptureTrigger(.timer),
            surfaces: [CapturedSurface(
                id: id, scope: .display, appName: "1Password", bundleId: "com.1password.1password", windowTitle: "GitHub — 登录项",
                text: .fresh(OCRResult(lines: [OCRLine(text: "yang@example.com", confidence: 0.9), OCRLine(text: "Tr0ub4dor&3", confidence: 0.9)]))
            )]
        ))
        let detail = try #require(try await store.observation(id: id.uuidString, as: .owner))
        #expect(detail.blocks.allSatisfy { $0.privacyLevel == .cloudProhibited })
        #expect(detail.titlePrivacyLevel == .cloudProhibited)
        let engine = try #require(try await store.observation(id: id.uuidString, as: .onDevice("gemma")))
        #expect(engine.blocks.isEmpty)
        // "此刻在用密码管理器"这一事实本身不是 L4。
        #expect(engine.appName == "1Password")
        #expect(engine.windowTitle == nil)
    }

    /// 旧版规则：什么都不判为 L4。
    struct NothingProhibited: CloudProhibitionDetecting {
        let version = "rules-0"
        func isCloudProhibited(text: String, in context: PrivacyContext) -> Bool { false }
    }

    /// 规则升级后重新检测：旧规则放过的内容被确认为 L4；模型给的分类与用户设定的等级保留。
    /// （没检测过的内容按 L4 保存，模型读不到也就分不了类；所以这里从旧版规则开始。）
    @Test func recheckAfterARuleUpgrade() async throws {
        let store = try AmaiDatabase.inMemory()
        let unchecked = ObservationBridge(store: store, detector: NothingProhibited(), origin: "test")
        let id = UUID()
        try await unchecked.ingest(batch(0, [surface("git status\npassword: hunter2\n用户自己标过的一行\n模型分过类的一行", title: "终端", id: id)]))
        let ids = try #require(try await store.observation(id: id.uuidString, as: .owner)).blocks.map(\.id)
        try await store.setBlockPrivacy(ids: [ids[2]], level: .shareable, basis: .user)
        try await store.setBlockPrivacy(ids: [ids[3]], level: .sensitive, basis: .model("claude"))

        let bridge = ObservationBridge(store: store, origin: "test")
        // 四个内容块，加上这组窗口元数据。
        #expect(try await bridge.recheckCloudProhibition() == 5)
        let detail = try #require(try await store.observation(id: id.uuidString, as: .owner))
        #expect(detail.blocks.map(\.privacyLevel) == [nil, .cloudProhibited, .shareable, .sensitive])
        #expect(detail.blocks[2].privacyBasis == .user)
        #expect(detail.blocks[3].privacyBasis == .model("claude"))
        #expect(detail.titlePrivacyLevel == nil)
        #expect(try await store.observation(id: id.uuidString, as: .onDevice("gemma"))?.windowTitle == "终端")
        // 再跑一遍没有可做的。
        #expect(try await bridge.recheckCloudProhibition() == 0)
    }

    @Test func oversizedTextIsTruncatedAndFlagged() async throws {
        let store = try AmaiDatabase.inMemory()
        let bridge = ObservationBridge(store: store, origin: "test")
        let id = UUID()
        let line = String(repeating: "长", count: 1000)
        let huge = Array(repeating: line, count: ObservationBridge.maxTextBytes / 3000 + 50).joined(separator: "\n")
        try await bridge.ingest(batch(0, [surface(huge, id: id)]))
        let detail = try #require(try await store.observation(id: id.uuidString, as: .owner))
        #expect(detail.truncated)
        #expect((detail.text?.utf8.count ?? 0) <= ObservationBridge.maxTextBytes)
        #expect(!detail.blocks.isEmpty)
        #expect(detail.blocks.allSatisfy { $0.box == nil })
    }
}

@Suite struct LegacySpoolFeederTests {
    /// 核心原则：没有任何模型，感知数据照样入库并可检索。这里的依赖里根本没有模型。
    @Test func persistsObservationsWithoutAnyModel() async throws {
        let h = try Harness(events: (0..<6).map { frame(Double($0) * 10, index: $0) })
        h.ocr.setText("酒店预订确认：东京站前酒店 3 晚", index: 3)
        let report = await h.feeder.runOnce()
        #expect(report.batches == 6)
        #expect(report.recognized == 6)
        let stats = try await h.store.statistics()
        #expect(stats.captures == 6)
        #expect(stats.observations == 6)
        #expect(stats.contents == 2)
        let hit = try #require(try await allHits(h.store, keywords: "东京站前酒店").first)
        #expect(hit.firstSeen == at(30))
        #expect(hit.appName == "Xcode")
        let detail = try #require(try await h.store.observation(id: hit.id, as: .owner))
        #expect(detail.rawRef == "2026-10-19/seg_d1.mp4#3")
        #expect(detail.triggerKind == "timer")
        #expect(detail.blocks.count == 1)
        #expect(detail.blocks.first?.box != nil)
    }

    @Test func unchangedFramesReuseThePreviousResult() async throws {
        var events: [PerceptionEvent] = []
        var previous: UUID?
        for i in 0..<10 {
            let event = frame(Double(i) * 10, duplicateOf: previous, index: i)
            previous = event.id
            events.append(event)
        }
        let h = try Harness(events: events)
        let report = await h.feeder.runOnce()
        #expect(h.ocr.calls == 1)
        #expect(report.reused == 9)
        // 每次感知仍然各有一条记录：去重的是内容，不是事件。
        let hits = try await allHits(h.store)
        #expect(hits.map(\.count) == [10])
        #expect(try await h.store.observation(id: events[5].id.uuidString, as: .owner)?.ocrState == "reused")
    }

    /// 画面指纹有容忍度：连续沿用到上限后重新识别一次，真实的小变化不会被无限期地漏掉。
    @Test func longRunsOfUnchangedFramesAreRefreshed() async throws {
        var events: [PerceptionEvent] = []
        var previous: UUID?
        for i in 0..<10 {
            let event = frame(Double(i) * 10, duplicateOf: previous, index: i)
            previous = event.id
            events.append(event)
        }
        let h = try Harness(events: events) { $0.maxReuseChain = 3 }
        h.ocr.setText("金额 1299", index: 4)
        await h.feeder.runOnce()
        // 第 0、4、8 帧重新识别。
        #expect(h.ocr.calls == 3)
        #expect(try await allHits(h.store, keywords: "1299").first?.firstSeen == at(40))
    }

    @Test func displaysCapturedTogetherShareOneBatch() async throws {
        let events = [
            frame(0, display: 1, focus: 1),
            frame(0, index: 0, segment: "2026-10-19/seg_d5.mp4", display: 5, focus: 1),
        ]
        let h = try Harness(events: events)
        h.ocr.setText("副屏上的视频字幕", segment: "2026-10-19/seg_d5.mp4", index: 0)
        await h.feeder.runOnce()
        let stats = try await h.store.statistics()
        #expect(stats.captures == 1)
        #expect(stats.observations == 2)
        let main = try #require(try await h.store.observation(id: events[0].id.uuidString, as: .owner))
        let side = try #require(try await h.store.observation(id: events[1].id.uuidString, as: .owner))
        #expect(main.captureId == side.captureId)
        #expect(main.isFocused)
        #expect(side.isFocused == false)
        #expect(side.displayId == 5)
    }

    /// 被隐私策略跳过的时刻只留下原因，没有应用信息与内容。
    @Test func skippedFramesLeaveOnlyAPlaceholder() async throws {
        let h = try Harness(events: [frame(0), skipped(10), frame(20, index: 2)])
        await h.feeder.runOnce()
        let stats = try await h.store.statistics()
        #expect(stats.captures == 3)
        #expect(stats.skippedCaptures == 1)
        #expect(stats.observations == 2)
        #expect(h.reader.frameRequests == 2)
    }

    @Test func focusChangesBecomeAppObservations() async throws {
        let h = try Harness(events: [
            focusChange(5, app: "Safari", bundle: "com.apple.Safari"),
            // 被排除应用的切换：只有占位，不产生感知数据。
            focusChange(8, app: nil, bundle: nil),
        ])
        await h.feeder.runOnce()
        var query = ObservationQuery()
        query.triggerKind = "appSwitch"
        let hits = try await h.store.searchObservations(query, as: .owner)
        #expect(hits.count == 1)
        #expect(hits.first?.scope == "app")
        #expect(hits.first?.bundleId == "com.apple.Safari")
        #expect(h.ocr.calls == 0)
    }

    /// 画面所在的视频分段还在写入：停在它前面，水位不前移；分段收尾后从同一处续读，不丢、不重复。
    @Test func waitsForFramesStillBeingWritten() async throws {
        let h = try Harness(events: [
            frame(0, index: 0),
            frame(10, index: 0, segment: "2026-10-19/open_d1.mp4"),
            frame(20, index: 1, segment: "2026-10-19/open_d1.mp4"),
        ])
        h.reader.setAvailability(.pending, segment: "2026-10-19/open_d1.mp4")
        let first = await h.feeder.runOnce()
        #expect(first.stoppedAtPending)
        #expect(first.batches == 1)
        #expect(try await h.store.cursor(LegacySpoolFeeder.cursorName) == at(0))

        h.reader.setAvailability(.available(Data("2026-10-19/open_d1.mp4#0".utf8)), segment: "2026-10-19/open_d1.mp4")
        let second = await h.feeder.runOnce()
        #expect(second.batches == 2)
        #expect(try await h.store.statistics().captures == 3)
        #expect(try await h.store.cursor(LegacySpoolFeeder.cursorName) == at(20))
    }

    /// 两块显示器同一时刻的画面，一块可读、一块还在写入：等待期间不反复识别已经读到的那一块。
    @Test func waitingForOneDisplayDoesNotRepeatWorkOnTheOther() async throws {
        let h = try Harness(events: [
            frame(0, display: 1, focus: 1),
            frame(0, index: 0, segment: "2026-10-19/open_d5.mp4", display: 5, focus: 1),
        ])
        h.reader.setAvailability(.pending, segment: "2026-10-19/open_d5.mp4")
        for _ in 0..<3 { await h.feeder.runOnce() }
        #expect(h.ocr.calls == 1)
        #expect(try await h.store.statistics().captures == 0)
        h.reader.setAvailability(.available(Data("2026-10-19/open_d5.mp4#0".utf8)), segment: "2026-10-19/open_d5.mp4")
        await h.feeder.runOnce()
        #expect(h.ocr.calls == 2)
        #expect(try await h.store.statistics().observations == 2)
    }

    @Test func expiredFramesAreRecordedWithoutText() async throws {
        let event = frame(0, segment: "2026-10-19/gone_d1.mp4")
        let h = try Harness(events: [event])
        h.reader.setAvailability(.expired, segment: "2026-10-19/gone_d1.mp4")
        let report = await h.feeder.runOnce()
        #expect(report.expired == 1)
        let detail = try #require(try await h.store.observation(id: event.id.uuidString, as: .owner))
        #expect(detail.ocrState == "skipped:expired")
        #expect(detail.text == nil)
        #expect(detail.appName == "Xcode")
    }

    @Test func recognitionFailureDoesNotBlockTheRest() async throws {
        let events = [frame(0), frame(10, index: 1)]
        let h = try Harness(events: events) { $0.recognitionRetries = 1 }
        h.ocr.setFailing(true)
        let report = await h.feeder.runOnce()
        #expect(report.failed == 2)
        #expect(report.batches == 2)
        #expect(try await h.store.observation(id: events[0].id.uuidString, as: .owner)?.ocrState == "failed")
    }

    /// 识别偶发失败时不立刻放弃：水位停在这一帧，下一轮重试；画面还在原始缓冲里。一直失败才记为失败并继续。
    @Test func recognitionFailuresAreRetriedBeforeGivingUp() async throws {
        let events = [frame(0), frame(10, index: 1)]
        let h = try Harness(events: events)
        h.ocr.setFailing(true)
        let first = await h.feeder.runOnce()
        #expect(first.waitingToRetry)
        #expect(first.failed == 0)
        #expect(try await h.store.statistics().captures == 0)
        // 恢复之后补上，什么都没丢。
        h.ocr.setFailing(false)
        await h.feeder.runOnce()
        #expect(try await h.store.statistics().observationsWithText == 2)
        #expect(await h.feeder.totals.failed == 0)
    }

    /// 原始缓冲的时间戳只到秒，而且取自采集开始：水位推进之后才落盘的同一秒的事件不能丢。
    /// 做法是只消费早于"现在减去余量"的事件。
    @Test func eventsWrittenLateWithinTheSameSecondAreNotLost() async throws {
        let h = try Harness(events: [focusChange(100, app: "Safari", bundle: "com.apple.Safari")], now: 101)
        await h.feeder.runOnce()
        // 第 100 秒离"现在"不到余量：先不读，水位也不越过它。
        #expect(try await h.store.statistics().captures == 0)
        // 同一秒开始、稍后才写完的一帧到了。
        h.reader.append([frame(100, index: 0)])
        h.clock.set(at(110))
        await h.feeder.runOnce()
        let stats = try await h.store.statistics()
        #expect(stats.captures == 2)
        #expect(stats.observationsWithText == 1)
    }

    /// 回填范围设为 0 表示"从现在开始"：首次运行就把起点记为水位，之后的事件照常读到。
    @Test func zeroBackfillStartsFromNow() async throws {
        let h = try Harness(events: [frame(0)], now: 3600) { $0.backfill = 0 }
        await h.feeder.runOnce()
        #expect(try await h.store.statistics().captures == 0)
        #expect(try await h.store.cursor(LegacySpoolFeeder.cursorName) == at(3600))
        h.reader.append([frame(3610, index: 1)])
        h.clock.set(at(3700))
        await h.feeder.runOnce()
        #expect(try await h.store.statistics().captures == 1)
    }

    /// 重启后从水位续读：已处理的画面不再识别。
    @Test func resumesFromTheStoredCursor() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let events = (0..<4).map { frame(Double($0) * 10, index: $0) }
        do {
            let h = try Harness(events: Array(events.prefix(2)), store: try AmaiDatabase(directory: dir))
            await h.feeder.runOnce()
            #expect(h.ocr.calls == 2)
        }
        let h = try Harness(events: events, store: try AmaiDatabase(directory: dir))
        await h.feeder.runOnce()
        #expect(h.ocr.calls == 2)
        #expect(try await h.store.statistics().captures == 4)
    }

    /// 水位丢失后重新处理同一批事件：批次标识是确定的，不会写出重复的记录。
    @Test func reprocessingIsIdempotent() async throws {
        let events = (0..<3).map { frame(Double($0) * 10, index: $0) }
        let h = try Harness(events: events)
        await h.feeder.runOnce()
        try await h.store.setCursor(LegacySpoolFeeder.cursorName, to: at(-1))
        await h.feeder.runOnce()
        let stats = try await h.store.statistics()
        #expect(stats.captures == 3)
        #expect(stats.observations == 3)
        #expect(await h.bridge.statistics.duplicates == 3)
    }

    @Test func firstRunOnlyGoesBackAsFarAsConfigured() async throws {
        let h = try Harness(events: [frame(0), frame(3000, index: 1)], now: 3600) { $0.backfill = 900 }
        await h.feeder.runOnce()
        #expect(try await h.store.statistics().captures == 1)
        #expect(h.ocr.calls == 1)
    }

    /// 省电或用户正在用助手时推迟识别：水位不动，画面留在原始缓冲里，之后补上。
    @Test func defersWhenAskedNotToRun() async throws {
        let h = try Harness(events: [frame(0), frame(10, index: 1)])
        h.gate.set(false)
        let report = await h.feeder.runOnce()
        #expect(report.deferred)
        #expect(h.ocr.calls == 0)
        // 水位停在首次运行的起点（现在减去回填范围），没有前移。
        #expect(try await h.store.cursor(LegacySpoolFeeder.cursorName) == at(3600 - 24 * 3600))
        h.gate.set(true)
        await h.feeder.runOnce()
        #expect(try await h.store.statistics().captures == 2)
    }

    @Test func oneRunIsBoundedAndTheNextContinues() async throws {
        let h = try Harness(events: (0..<10).map { frame(Double($0) * 10, index: $0) }) { $0.maxRecognitionsPerRun = 4 }
        let first = await h.feeder.runOnce()
        #expect(first.hitBudget)
        #expect(first.recognized == 4)
        var runs = 1
        while try await h.store.statistics().captures < 10, runs < 10 {
            await h.feeder.runOnce()
            runs += 1
        }
        #expect(try await h.store.statistics().captures == 10)
        #expect(h.ocr.calls == 10)
    }

    /// 原始缓冲的时间戳只到秒：同一秒内的事件一起处理，水位不会停在它们中间。
    @Test func eventsInTheSameSecondAreProcessedTogether() async throws {
        let events = [
            frame(0, display: 1, focus: 1),
            focusChange(0, app: "Safari", bundle: "com.apple.Safari"),
            frame(0, index: 0, segment: "2026-10-19/seg_d5.mp4", display: 5, focus: 1),
        ]
        let h = try Harness(events: events) { $0.maxRecognitionsPerRun = 1 }
        await h.feeder.runOnce()
        let stats = try await h.store.statistics()
        #expect(stats.captures == 2)
        #expect(stats.observations == 3)
    }

    /// 用户删除一段时间的数据后：这段时间不再写入（即使事件还在读取结果里），内存里沿用的识别结果也被丢弃。
    @Test func erasedRangesAreNotWrittenBack() async throws {
        let first = frame(0, index: 0)
        let second = frame(10, duplicateOf: first.id, index: 1)
        let h = try Harness(events: [first])
        await h.feeder.runOnce()
        try await h.store.erase(from: at(-10), to: at(15))
        await h.feeder.forget()
        h.reader.append([second, frame(20, index: 2)])
        // 水位之后的第 10 秒落在已删除的时间段内。
        await h.feeder.runOnce()
        let stats = try await h.store.statistics()
        #expect(stats.captures == 1)
        #expect(try await allHits(h.store).first?.firstSeen == at(20))
        #expect(await h.bridge.statistics.tombstoned == 1)
    }

    @Test func batchIdentifiersAreDeterministic() {
        let a = UUID(), b = UUID()
        #expect(LegacySpoolFeeder.batchId(for: [a, b]) == LegacySpoolFeeder.batchId(for: [b, a]))
        #expect(LegacySpoolFeeder.batchId(for: [a]) != LegacySpoolFeeder.batchId(for: [b]))
    }
}
