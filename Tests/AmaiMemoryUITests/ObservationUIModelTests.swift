import AmaiCore
import AmaiModels
import Foundation
import os
import Testing
@testable import AmaiMemoryUI

private typealias Fixture = ObservationUIFixture

@Suite("Observation browser · search and paging")
@MainActor
struct ObservationUISearchTests {
    @Test("the default view lists today's observations newest first, merging repeats")
    func todayNewestFirst() async throws {
        let model = Fixture.model(try await Fixture.seeded())
        #expect(model.phase == .idle)
        await model.search()
        #expect(model.phase == .loaded)
        #expect(model.hits.map(\.id) == ["finder-app", "xcode-other", "xcode-3", "safari-1"])
        #expect(!model.hasMore)

        let merged = try #require(model.hits.first { $0.id == "xcode-3" })
        #expect(merged.count == 3)
        #expect(merged.firstSeen == Fixture.time(-3600))
        #expect(merged.lastSeen == Fixture.time(-3480))
        #expect(merged.appName == "Xcode")
        #expect(merged.windowTitle == "AmaiDatabase.swift — Amai")
        #expect(model.knownApps == ["Finder", "Safari", "Xcode"])
    }

    @Test("keywords in Chinese, Japanese and English find the matching observation and excerpt")
    func keywords() async throws {
        let model = Fixture.model(try await Fixture.seeded())
        model.timeRange = .last7Days

        model.keywords = "酒店预订"
        await model.search()
        #expect(model.hits.map(\.id) == ["xcode-3"])
        #expect(model.hits.first?.excerpt.contains("酒店预订") == true)

        model.keywords = "東京"
        await model.search()
        #expect(model.hits.map(\.id) == ["safari-1"])

        model.keywords = "  planning  "
        await model.search()
        #expect(model.hits.map(\.id) == ["notes-1"])
        #expect(model.submitted?.keywords == "planning")

        model.keywords = "captureFrame"
        await model.search()
        #expect(model.hits.map(\.id) == ["xcode-other", "xcode-3"])
    }

    @Test("time ranges: today, yesterday, the last 7 days and a custom range")
    func timeRanges() async throws {
        let model = Fixture.model(try await Fixture.seeded())

        model.timeRange = .yesterday
        await model.search()
        #expect(model.hits.map(\.id) == ["notes-1"])

        model.timeRange = .last7Days
        await model.search()
        #expect(model.hits.map(\.id) == ["finder-app", "xcode-other", "xcode-3", "safari-1", "notes-1", "mail-1"])

        model.timeRange = .custom
        model.customStart = Fixture.time(-11 * 86_400)
        model.customEnd = Fixture.time(-9 * 86_400)
        await model.search()
        #expect(model.hits.map(\.id) == ["terminal-1"])

        // 起止填反了：按用户的意思调换。
        model.customStart = Fixture.time(-9 * 86_400)
        model.customEnd = Fixture.time(-11 * 86_400)
        await model.search()
        #expect(model.hits.map(\.id) == ["terminal-1"])
        #expect(model.submitted.map { $0.from < $0.to } == true)
    }

    @Test("keyword, time range and app filter combine")
    func combinedFilters() async throws {
        let model = Fixture.model(try await Fixture.seeded())
        model.timeRange = .last7Days
        model.appFilter = "xco"
        await model.search()
        #expect(model.hits.map(\.id) == ["xcode-other", "xcode-3"])

        model.keywords = "retentionDays"
        await model.search()
        #expect(model.hits.map(\.id) == ["xcode-3"])

        model.appFilter = "Safari"
        await model.search()
        #expect(model.hits.isEmpty)
        #expect(model.phase == .loaded)
        #expect(model.submitted?.hasFilters == true)

        // 关键词只在昨天出现：今天的范围里找不到，放宽到 7 天能找到。
        model.appFilter = ""
        model.keywords = "planning"
        model.timeRange = .today
        await model.search()
        #expect(model.hits.isEmpty)
        model.timeRange = .last7Days
        await model.search()
        #expect(model.hits.map(\.id) == ["notes-1"])
    }

    @Test("results load page by page without duplicates, and stay stable while new data arrives")
    func paging() async throws {
        let database = try AmaiDatabase.inMemory()
        try await Fixture.sequence(65, into: database)
        let model = Fixture.model(database, pageSize: 30)

        await model.search()
        #expect(model.hits.count == 30)
        #expect(model.hasMore)
        #expect(model.hits.first?.id == "seq-1")

        // 检索之后又写入了更新的数据：翻页时既不重复，也不把它插进来。
        _ = try await database.write(Fixture.capture(30, id: "later", app: "Editor", bundle: "test.editor", title: "notes.txt", lines: [("arrived later", .personal)]))

        await model.loadMore()
        #expect(model.hits.count == 60)
        #expect(model.hasMore)
        await model.loadMore()
        #expect(model.hits.count == 65)
        #expect(!model.hasMore)
        await model.loadMore()
        #expect(model.hits.count == 65)

        #expect(model.hits.map(\.id) == (1...65).map { "seq-\($0)" })
        #expect(Set(model.hits.map(\.id)).count == 65)
    }

    @Test("coming back to the page refreshes stale results, but not while an observation is being viewed")
    func refreshOnReturn() async throws {
        let database = try await Fixture.seeded()
        let clock = OSAllocatedUnfairLock(initialState: Fixture.now)
        var env = ObservationBrowserEnvironment.database(database)
        env.now = { clock.withLock { $0 } }
        let model = ObservationBrowserModel(env: env, calendar: Fixture.calendar)

        // 第一次出现：检索。
        await model.refreshIfNeeded()
        #expect(model.hits.count == 4)

        // 之后写入了新的数据。马上回来：不刷新。
        _ = try await database.write(Fixture.capture(30, id: "fresh", app: "Notes", bundle: "com.apple.Notes", title: "新笔记", lines: [("刚写下的一行", .personal)]))
        clock.withLock { $0 = Fixture.time(40) }
        await model.refreshIfNeeded()
        #expect(model.hits.count == 4)

        // 正在看某一条：过了很久也不刷新，免得把它换掉。
        await model.select("safari-1")
        clock.withLock { $0 = Fixture.time(600) }
        await model.refreshIfNeeded()
        #expect(model.hits.count == 4)

        // 没有在看的条目，结果也放了一阵：刷新，新数据出现在最前面。
        await model.select(nil)
        await model.refreshIfNeeded()
        #expect(model.hits.first?.id == "fresh")
        #expect(model.hits.count == 5)
    }

    @Test("a new search replaces the previous pages")
    func searchResetsPaging() async throws {
        let database = try AmaiDatabase.inMemory()
        try await Fixture.sequence(40, into: database)
        let model = Fixture.model(database, pageSize: 30)
        await model.search()
        await model.loadMore()
        #expect(model.hits.count == 40)

        model.keywords = "number7"
        await model.search()
        #expect(model.hits.map(\.id) == ["seq-7"])
        #expect(!model.hasMore)
    }
}

@Suite("Observation browser · detail and privacy levels")
@MainActor
struct ObservationUIPrivacyTests {
    private func loaded(_ model: ObservationBrowserModel) throws -> ObservationDetail {
        guard case .loaded(let detail) = model.detail else { throw ObservationUITestFailure() }
        return detail
    }

    @Test("the detail shows every block in reading order with its level and basis")
    func detail() async throws {
        let model = Fixture.model(try await Fixture.seeded())
        await model.search()
        await model.select("xcode-3")
        let detail = try loaded(model)
        #expect(detail.blocks.map(\.text) == Fixture.xcodeLines.map(\.0))
        #expect(detail.blocks.map(\.privacyLevel) == [.personal, .sensitive, nil])
        // 有等级的块由模型分类；未分类的块没有任何分类记录（刚入库时的常态）。
        #expect(detail.blocks.map(\.privacyBasis) == [Fixture.modelBasis, Fixture.modelBasis, nil])
        #expect(detail.appPrivacyLevel == .personal)
        #expect(model.selectedHit?.count == 3)

        await model.select(nil)
        #expect(model.detail == .none)
    }

    @Test("changing one block takes effect at once, is marked as the user's choice, and applies to every occurrence in the same context only")
    func blockLevel() async throws {
        let database = try await Fixture.seeded()
        let model = Fixture.model(database)
        await model.search()
        await model.select("xcode-3")
        let first = try loaded(model).blocks[0]

        await model.setBlockLevel(first.id, to: .cloudProhibited)
        let after = try loaded(model)
        #expect(after.blocks[0].privacyLevel == .cloudProhibited)
        #expect(after.blocks[0].privacyBasis == .user)
        #expect(after.blocks.dropFirst().map(\.privacyLevel) == [.sensitive, nil])
        #expect(after.blocks.dropFirst().map(\.privacyBasis) == [Fixture.modelBasis, nil])
        #expect(model.privacyError == nil)
        #expect(!model.isApplyingPrivacy)

        // 同一个上下文里更早的那次截图：同一个块，等级一起变了。
        let earlier = try #require(try await database.observation(id: "xcode-1", as: .owner))
        #expect(earlier.blocks[0].privacyLevel == .cloudProhibited)
        // 另一个窗口标题下同样的一行：另一个块，不受影响。
        let other = try #require(try await database.observation(id: "xcode-other", as: .owner))
        #expect(other.blocks[0].text == first.text)
        #expect(other.blocks[0].privacyLevel == .personal)
        // 立即生效：设成 L4 之后，连本机的引擎也读不到这一块。
        let onDevice = try #require(try await database.observation(id: "xcode-3", as: .onDevice("test")))
        #expect(!onDevice.blocks.contains { $0.id == first.id })
    }

    @Test("changing the whole observation sets every block, the app and the title")
    func observationLevel() async throws {
        let model = Fixture.model(try await Fixture.seeded())
        await model.select("notes-1")
        await model.setObservationLevel(.shareable)
        let detail = try loaded(model)
        #expect(detail.blocks.map(\.privacyLevel) == [.shareable, .shareable])
        #expect(detail.blocks.allSatisfy { $0.privacyBasis == .user })
        #expect(detail.appPrivacyLevel == .shareable)
        #expect(detail.titlePrivacyLevel == .shareable)
    }

    @Test("the app and the window title are adjusted separately")
    func metadataLevels() async throws {
        let model = Fixture.model(try await Fixture.seeded())
        await model.select("safari-1")
        await model.setMetadataLevel(.app, to: .sensitive)
        var detail = try loaded(model)
        #expect(detail.appPrivacyLevel == .sensitive)
        #expect(detail.titlePrivacyLevel == .personal)
        #expect(detail.blocks.map(\.privacyLevel) == [.shareable, .shareable])

        await model.setMetadataLevel(.title, to: .restricted)
        detail = try loaded(model)
        #expect(detail.appPrivacyLevel == .sensitive)
        #expect(detail.titlePrivacyLevel == .restricted)

        // 没有窗口标题的记录：没有标题的等级可调。
        await model.select("finder-app")
        await model.setMetadataLevel(.title, to: .shareable)
        #expect(try loaded(model).titlePrivacyLevel == nil)
    }

    /// 留给合并之后：`PrivacyLevel` 目前没有取值 4，这个测试在加上之前不会运行。
    @Test(
        "L4 can be assigned by the user to a block, the app and the title, and is never offered as a grant ceiling",
        .enabled(if: PrivacyLevel(rawValue: PrivacyLabels.onDeviceOnly) != nil, "PrivacyLevel 还没有取值 4（L4）")
    )
    func onDeviceOnlyLevel() async throws {
        let onDeviceOnly = try #require(PrivacyLevel(rawValue: PrivacyLabels.onDeviceOnly))
        #expect(PrivacyLabels.assignable.contains(onDeviceOnly))
        #expect(!PrivacyLabels.grantable.contains(onDeviceOnly))

        let model = Fixture.model(try await Fixture.seeded())
        await model.select("xcode-3")
        let block = try loaded(model).blocks[0]
        await model.setBlockLevel(block.id, to: onDeviceOnly)
        await model.setMetadataLevel(.app, to: onDeviceOnly)
        await model.setMetadataLevel(.title, to: onDeviceOnly)
        let detail = try loaded(model)
        #expect(detail.blocks[0].privacyLevel == onDeviceOnly)
        #expect(detail.blocks[0].privacyBasis == .user)
        #expect(detail.appPrivacyLevel == onDeviceOnly)
        #expect(detail.titlePrivacyLevel == onDeviceOnly)
        #expect(model.privacyError == nil)
    }

    @Test("a block that is not part of the shown observation is never written")
    func foreignBlock() async throws {
        let database = try await Fixture.seeded()
        let model = Fixture.model(database)
        await model.select("safari-1")
        let foreign = try #require(try await database.observation(id: "notes-1", as: .owner)).blocks[0]
        await model.setBlockLevel(foreign.id, to: .restricted)
        #expect(try #require(try await database.observation(id: "notes-1", as: .owner)).blocks[0].privacyLevel == .personal)
    }

    @Test("a failed change is reported and the shown level stays what the database has")
    func failedChange() async throws {
        let database = try await Fixture.seeded()
        var env = Fixture.environment(database)
        env.setBlockPrivacy = { _, _ in throw StoreError.unusable("test") }
        let model = ObservationBrowserModel(env: env, calendar: Fixture.calendar)
        await model.select("xcode-3")
        let block = try loaded(model).blocks[0]

        await model.setBlockLevel(block.id, to: .shareable)
        #expect(model.privacyError == .storeUnusable)
        #expect(try loaded(model).blocks[0].privacyLevel == .personal)
        #expect(try loaded(model).blocks[0].privacyBasis == Fixture.modelBasis)
    }

    @Test("an observation that no longer exists is shown as missing, not as empty")
    func missing() async throws {
        let model = Fixture.model(try await Fixture.seeded())
        await model.select("does-not-exist")
        #expect(model.detail == .missing)
    }
}

@Suite("Observation browser · erase")
@MainActor
struct ObservationUIEraseTests {
    /// 记录每次真正调用删除的环境。
    private func probed(_ database: AmaiDatabase) -> (ObservationBrowserEnvironment, ObservationUIProbe) {
        let probe = ObservationUIProbe()
        var env = Fixture.environment(database)
        env.erase = { from, to in
            probe.record(from, to)
            if probe.failing { throw StoreError.unusable("test") }
            return try await database.erase(from: from, to: to).report
        }
        return (env, probe)
    }

    @Test("nothing is erased until the user asks and then confirms")
    func confirmationIsRequired() async throws {
        let database = try await Fixture.seeded()
        let (env, probe) = probed(database)
        let model = ObservationBrowserModel(env: env, calendar: Fixture.calendar)
        await model.search()
        await model.select("xcode-3")

        await model.beginErase()
        var flow = try #require(model.erase)
        #expect(flow.scope == .moment)
        #expect(flow.moment == Fixture.time(-3480))
        #expect(flow.span == Fixture.time(-3600)...Fixture.time(-3480))
        #expect(flow.spanCount == 3)
        #expect(flow.preview == .ready(count: 1, isLowerBound: false, impact: nil))

        // 没有经过"删除…"这一步，直接确认：什么都不做。
        await model.confirmErase()
        #expect(probe.calls.isEmpty)

        // 按了"删除…"又取消。
        model.requestEraseConfirmation()
        #expect(model.erase?.awaitingConfirmation == true)
        model.cancelEraseConfirmation()
        await model.confirmErase()
        #expect(probe.calls.isEmpty)

        // 确认之前改了范围：之前的确认作废。
        model.requestEraseConfirmation()
        await model.setEraseScope(.span)
        flow = try #require(model.erase)
        #expect(!flow.awaitingConfirmation)
        #expect(flow.preview == .ready(count: 3, isLowerBound: false, impact: nil))
        await model.confirmErase()
        #expect(probe.calls.isEmpty)

        // 关掉窗口：同样没有删除。
        model.endErase()
        #expect(model.erase == nil)
        #expect(probe.calls.isEmpty)
        #expect(try await database.statistics().observations == 9)
    }

    @Test("confirming erases exactly the chosen span, reports it and refreshes the list")
    func eraseSpan() async throws {
        let database = try await Fixture.seeded()
        let (env, probe) = probed(database)
        let model = ObservationBrowserModel(env: env, calendar: Fixture.calendar)
        await model.search()
        await model.select("xcode-3")
        await model.beginErase()
        await model.setEraseScope(.span)
        model.requestEraseConfirmation()
        await model.confirmErase()

        #expect(probe.calls.count == 1)
        let range = try #require(probe.calls.first)
        #expect(abs(range.lowerBound.timeIntervalSince(Fixture.time(-3600))) < 0.001)
        #expect(abs(range.upperBound.timeIntervalSince(Fixture.time(-3480))) < 0.001)

        let flow = try #require(model.erase)
        #expect(flow.report?.observations == 3)
        #expect(flow.error == nil)
        #expect(!flow.isErasing)

        // 列表已刷新，选中的那条不在了；范围之外的数据还在。
        #expect(model.hits.map(\.id) == ["finder-app", "xcode-other", "safari-1"])
        #expect(model.selection == nil)
        #expect(model.detail == .none)
        #expect(try await database.observation(id: "xcode-1", as: .owner) == nil)
        #expect(try await database.observation(id: "xcode-other", as: .owner) != nil)

        model.endErase()
        #expect(model.erase == nil)
    }

    @Test("erasing one moment removes only that capture")
    func eraseMoment() async throws {
        let database = try await Fixture.seeded()
        let model = Fixture.model(database)
        await model.search()
        await model.select("xcode-3")
        await model.beginErase()
        model.requestEraseConfirmation()
        await model.confirmErase()
        #expect(model.erase?.report?.observations == 1)
        #expect(try await database.observation(id: "xcode-3", as: .owner) == nil)
        #expect(try await database.observation(id: "xcode-2", as: .owner) != nil)
        // 同一组还剩两次，列表里它仍然在（最新的一条换成了 xcode-2）。
        #expect(model.hits.contains { $0.id == "xcode-2" && $0.count == 2 })
    }

    @Test("without a selection the flow starts from a custom range, and an invalid range cannot be confirmed")
    func customRange() async throws {
        let database = try await Fixture.seeded()
        let (env, probe) = probed(database)
        let model = ObservationBrowserModel(env: env, calendar: Fixture.calendar)
        await model.beginErase()
        var flow = try #require(model.erase)
        #expect(flow.scope == .custom)
        #expect(flow.moment == nil)
        #expect(flow.customStart == Fixture.time(-3600))
        #expect(flow.customEnd == Fixture.now)
        // 最近一小时：Xcode 三次、另一个 Xcode 窗口、一次应用切换。
        #expect(flow.preview == .ready(count: 5, isLowerBound: false, impact: nil))

        await model.setEraseCustomRange(start: Fixture.now, end: Fixture.time(-3600))
        flow = try #require(model.erase)
        #expect(flow.range == nil)
        #expect(flow.preview == .invalidRange)
        model.requestEraseConfirmation()
        #expect(model.erase?.awaitingConfirmation == false)
        await model.confirmErase()
        #expect(probe.calls.isEmpty)

        // 一段没有数据的时间：可以删（留下墓碑），预览如实显示 0 条。
        await model.setEraseCustomRange(start: Fixture.time(-20 * 86_400), end: Fixture.time(-19 * 86_400))
        #expect(model.erase?.preview == .ready(count: 0, isLowerBound: false, impact: nil))
        model.requestEraseConfirmation()
        await model.confirmErase()
        #expect(probe.calls.count == 1)
        #expect(model.erase?.report?.observations == 0)
        #expect(try await database.isErased(Fixture.time(-19.5 * 86_400)))
    }

    @Test("the derived-content preview is shown only when the app injects one")
    func derivedImpact() async throws {
        let database = try await Fixture.seeded()
        var env = Fixture.environment(database)
        let impact = ObservationEraseImpact(removed: ["调试截图功能"], retained: ["Amai 项目进展"])
        env.derivedImpact = { _, _ in impact }
        let model = ObservationBrowserModel(env: env, calendar: Fixture.calendar)
        await model.beginErase()
        #expect(model.erase?.preview == .ready(count: 5, isLowerBound: false, impact: impact))
    }

    @Test("a failed erase is reported, deletes nothing and leaves the flow open")
    func eraseFailure() async throws {
        let database = try await Fixture.seeded()
        let (env, probe) = probed(database)
        let model = ObservationBrowserModel(env: env, calendar: Fixture.calendar)
        await model.search()
        await model.select("xcode-3")
        await model.beginErase()
        probe.setFailing(true)
        model.requestEraseConfirmation()
        await model.confirmErase()

        let flow = try #require(model.erase)
        #expect(flow.error == .storeUnusable)
        #expect(flow.report == nil)
        #expect(!flow.isErasing)
        #expect(try await database.statistics().observations == 9)
        #expect(model.hits.count == 4)
        #expect(model.selection == "xcode-3")
    }

    @Test("a preview that cannot be computed blocks the confirmation")
    func previewFailure() async throws {
        let model = ObservationBrowserModel(env: .unavailable(.unusable), calendar: Fixture.calendar)
        await model.beginErase()
        #expect(model.erase?.preview == .failed(.storeUnusable))
        model.requestEraseConfirmation()
        #expect(model.erase?.awaitingConfirmation == false)
    }

    @Test("very large ranges report a lower bound instead of counting everything")
    func lowerBound() async throws {
        let database = try AmaiDatabase.inMemory()
        let total = ObservationBrowserModel.countPageSize * ObservationBrowserModel.countPageLimit + 5
        try await Fixture.sequence(total, into: database, spacing: 1)
        let model = Fixture.model(database)
        await model.beginErase()
        await model.setEraseCustomRange(start: Fixture.time(-Double(total) - 10), end: Fixture.now)
        #expect(model.erase?.preview == .ready(
            count: ObservationBrowserModel.countPageSize * ObservationBrowserModel.countPageLimit, isLowerBound: true, impact: nil
        ))
    }
}

@Suite("Observation browser · failures")
@MainActor
struct ObservationUIFailureTests {
    @Test("an unusable database is an error state, never an empty list")
    func storeUnusable() async throws {
        let model = ObservationBrowserModel(env: .unavailable(.unusable), calendar: Fixture.calendar)
        await model.search()
        #expect(model.phase == .failed(.storeUnusable))
        #expect(model.hits.isEmpty)
        #expect(!ObservationUIError.storeUnusable.message.isEmpty)

        await model.select("anything")
        #expect(model.detail == .failed(.storeUnusable))
    }

    @Test("a store switched off in the configuration is told apart from a broken one")
    func storeDisabled() async throws {
        let model = ObservationBrowserModel(env: .unavailable(.disabled), calendar: Fixture.calendar)
        await model.search()
        #expect(model.phase == .failed(.storeDisabled))
        #expect(ObservationUIError.storeDisabled.message != ObservationUIError.storeUnusable.message)
    }

    @Test("the error thrown when the real database file cannot be opened maps to the same state")
    func realOpenFailure() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("amai-observation-ui-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("this is not a database".utf8).write(to: directory.appendingPathComponent(AmaiDatabase.databaseFileName))
        do {
            _ = try AmaiDatabase(directory: directory)
            Issue.record("a corrupt file should not open")
        } catch {
            #expect(ObservationUIError(error) == .storeUnusable)
        }
        #expect(ObservationUIError(StoreError.accessDenied(principal: "external:x", scope: "observation")) == .accessDenied)
        #expect(ObservationUIError(ObservationUITestFailure()) == .failed("ObservationUITestFailure"))
    }

    @Test("when a search fails after results were shown, the stale results are dropped and the error is shown")
    func failureAfterSuccess() async throws {
        let database = try await Fixture.seeded()
        let probe = ObservationUIProbe()
        var env = Fixture.environment(database)
        env.search = { query in
            if probe.failing { throw StoreError.unusable("test") }
            return try await database.searchObservations(query, as: .owner)
        }
        let model = ObservationBrowserModel(env: env, calendar: Fixture.calendar)
        await model.search()
        await model.select("xcode-3")
        #expect(model.hits.count == 4)

        probe.setFailing(true)
        await model.search()
        #expect(model.phase == .failed(.storeUnusable))
        #expect(model.hits.isEmpty)
        #expect(!model.hasMore)
        #expect(model.selection == nil)

        probe.setFailing(false)
        await model.search()
        #expect(model.phase == .loaded)
        #expect(model.hits.count == 4)
    }

    @Test("a failed next page keeps the loaded results and can be retried")
    func loadMoreFailure() async throws {
        let database = try AmaiDatabase.inMemory()
        try await Fixture.sequence(45, into: database)
        let probe = ObservationUIProbe()
        var env = Fixture.environment(database)
        env.search = { query in
            if probe.failing { throw ObservationUITestFailure() }
            return try await database.searchObservations(query, as: .owner)
        }
        let model = ObservationBrowserModel(env: env, pageSize: 30, calendar: Fixture.calendar)
        await model.search()
        probe.setFailing(true)
        await model.loadMore()
        #expect(model.phase == .loaded)
        #expect(model.hits.count == 30)
        #expect(model.hasMore)
        #expect(model.loadMoreError == .failed("ObservationUITestFailure"))
        #expect(!model.isLoadingMore)

        probe.setFailing(false)
        await model.loadMore()
        #expect(model.hits.count == 45)
        #expect(model.loadMoreError == nil)
        #expect(!model.hasMore)
    }
}
