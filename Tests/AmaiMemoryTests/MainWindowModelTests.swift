import AmaiCore
@testable import AmaiStore
import Foundation
import Testing
@testable import AmaiMemoryUI

private typealias Scene = MemoryUIScene

private func memory(
    _ id: String, _ category: String, _ section: String?, _ text: String = "x", status: MemoryStatus = .active,
    created: TimeInterval = 0, updated: TimeInterval? = nil, position: Int = 0, attributes: [String: String] = [:], days: [String] = []
) -> MemoryRecord {
    MemoryRecord(
        id: id, category: category, section: section, text: text, attributes: attributes, sourceDays: days, position: position,
        status: status, mergedInto: nil, origin: "agent:run", confirmedAt: nil, userEditedAt: nil, privacyLevel: .personal,
        privacyBasis: nil, createdAt: Scene.time(created), updatedAt: Scene.time(updated ?? created)
    )
}

@Suite("Memory organizer")
struct MemoryOrganizerTests {
    @Test("sections follow the recommended order in the interface language; custom ones follow, unsectioned last")
    func sections() {
        let records = [
            memory("a", "general", nil), memory("b", "general", "其他项"), memory("c", "general", "个人偏好"),
            memory("d", "general", "Basic information"), memory("e", "general", "基本信息"), memory("f", "general", "好み"),
        ]
        let groups = MemoryOrganizer.sections(records, category: "general", language: .en)
        #expect(groups.map(\.title) == ["Basic information", "Preferences", "其他项", nil])
        #expect(groups.map(\.key) == ["basics", "preferences", nil, nil])
        // 同一个推荐小节的几种语言写法并成一组，组内保持原来的先后。
        #expect(groups.map { $0.memories.map(\.id) } == [["d", "e"], ["c", "f"], ["b"], ["a"]])

        let social = MemoryOrganizer.sections(
            [memory("1", "social", "约定"), memory("2", "social", "重要交流"), memory("3", "social", "关系")], category: "social", language: .zhHans
        )
        #expect(social.map(\.title) == ["关系", "重要交流", "约定"])
        #expect(MemoryOrganizer.language(for: Locale(identifier: "ja_JP")) == .ja)
        #expect(MemoryOrganizer.language(for: Locale(identifier: "fr")) == .zhHans)
        #expect(MemoryOrganizer.categories == ["general", "work", "social", "goals", "health", "finance"])
        #expect(Set(MemoryOrganizer.categories) == Set(AmaiDatabase.memoryCategories))
    }

    @Test("work is grouped by project: the most recently changed project first, newest entry first")
    func projects() {
        let groups = MemoryOrganizer.projects([
            memory("old", "work", "Orbit", updated: -900), memory("l1", "work", "Lumen", updated: -500),
            memory("loose", "work", nil, updated: -10), memory("l2", "work", "Lumen", updated: -100), memory("o2", "work", "Orbit", updated: -300),
        ])
        #expect(groups.map(\.title) == ["Lumen", "Orbit", nil])
        #expect(groups.map { $0.memories.map(\.id) } == [["l2", "l1"], ["o2", "old"], ["loose"]])
    }

    @Test("a finance entry shows each date and amount once: emphasised in the sentence when written there, listed beside it otherwise")
    func financeDisplay() throws {
        let fields = ["amount": "144000", "cur": "JPY", "txn": "2026-11-27"]
        // 句子里写着日期与金额：旁边什么都不再列，金额在句子里加重。文字一个字不改。
        let inline = try #require(MemoryOrganizer.financeDisplay(memory("a", "finance", "收入", "2026-11-27 收到当月奖学金 144,000 日元〔144000 JPY〕", attributes: fields)))
        #expect(inline.text == "2026-11-27 收到当月奖学金 144,000 日元")
        #expect(inline.amountRange.map { String(inline.text[$0]) } == "144,000")
        #expect(!inline.showsAmount && !inline.showsDate)
        // 没有千位分隔的写法也认得出。
        let raw = try #require(MemoryOrganizer.financeDisplay(memory("b", "finance", "收入", "11 月奖学金 144000 日元", attributes: fields)))
        #expect(raw.amountRange.map { String(raw.text[$0]) } == "144000" && raw.showsDate)
        // 句子里没有日期也没有金额（只有写入时补的标注）：都由字段补在旁边。
        let bare = try #require(MemoryOrganizer.financeDisplay(memory("c", "finance", "收入", "当月奖学金（交易日 2026-11-27）〔144000 JPY〕", attributes: fields)))
        #expect(bare.text == "当月奖学金" && bare.showsAmount && bare.showsDate)
        // 开头的标签不算在文字里。
        let tagged = try #require(MemoryOrganizer.financeDisplay(memory("d", "finance", "收入", "〔待确认〕奖学金 144,000 日元", attributes: fields)))
        #expect(tagged.text == "奖学金 144,000 日元" && !tagged.showsAmount)
        // 没有金额字段的条目不是带金额的条目。
        #expect(MemoryOrganizer.financeDisplay(memory("e", "finance", "财务决策", "不买新设备")) == nil)

        // 数字要作为完整的数出现：更长的数里的一段、小数的一部分都不算。
        #expect(MemoryOrganizer.numberRange(of: "204", in: "总额 1,204,300 日元") == nil)
        #expect(MemoryOrganizer.numberRange(of: "300", in: "一共 1300 元") == nil)
        #expect(MemoryOrganizer.numberRange(of: "30", in: "花了 30.5 元") == nil)
        #expect(MemoryOrganizer.numberRange(of: "30", in: "花了 30 元。") != nil)
        #expect(MemoryOrganizer.numberRange(of: "30", in: "先是 130，后来是 30，") .map { "先是 130，后来是 30，".distance(from: "先是 130，后来是 30，".startIndex, to: $0.lowerBound) } == 11)
        #expect(MemoryOrganizer.numberRange(of: "", in: "没有数字") == nil)

        // 余额与流水分开。
        let split = MemoryOrganizer.balances([
            memory("x", "finance", "资产", attributes: ["amount": "1", "asof": "2026-12-01"]),
            memory("y", "finance", "资产", attributes: ["amount": "2", "txn": "2026-12-01"]), memory("z", "finance", "资产"),
        ])
        #expect(split.balances.map(\.id) == ["x"] && split.entries.map(\.id) == ["y", "z"])
    }

    @Test("arrow keys move through a list without wrapping; a grid moves a row at a time")
    func navigation() {
        let order = ["a", "b", "c", "d", "e"]
        #expect(ListNavigation.target(in: order, from: nil, step: 1) == "a")
        #expect(ListNavigation.target(in: order, from: nil, step: -1) == nil)
        #expect(ListNavigation.target(in: order, from: "a", step: 1) == "b")
        #expect(ListNavigation.target(in: order, from: "b", step: -1) == "a")
        #expect(ListNavigation.target(in: order, from: "a", step: -1) == nil)
        #expect(ListNavigation.target(in: order, from: "e", step: 1) == nil)
        // 一排三张：往下跨一排，最后一排不够时停在最后一张。
        #expect(ListNavigation.target(in: order, from: "a", step: 3) == "d")
        #expect(ListNavigation.target(in: order, from: "c", step: 3) == "e")
        // 选中的那一条已经不在页面上（折叠了、换了页）：从头开始。
        #expect(ListNavigation.target(in: order, from: "gone", step: 1) == "a")
        #expect(ListNavigation.target(in: [String](), from: nil, step: 1) == nil)

        // 屏幕记录一排放几张，随内容区的宽度变。
        #expect(ScreenRecordGrid.columns(forWidth: 1180) == 4)
        #expect(ScreenRecordGrid.columns(forWidth: 780) == 3)
        #expect(ScreenRecordGrid.columns(forWidth: 420) == 1)
        #expect(PageLayout.padding(forWidth: 420) < PageLayout.padding(forWidth: 780))
    }

    @Test("a leading tag is split off; ordinary brackets are not; finance fields are read as written")
    func entries() {
        #expect(MemoryOrganizer.leadingTag("〔决策〕放弃 CloudKit").tag == "决策")
        #expect(MemoryOrganizer.leadingTag("〔决策〕放弃 CloudKit").body == "放弃 CloudKit")
        #expect(MemoryOrganizer.leadingTag("[Decision] Drop CloudKit").tag == "Decision")
        #expect(MemoryOrganizer.leadingTag("[这是一段很长的不是标签的说明文字] 后面的内容").tag == nil)
        #expect(MemoryOrganizer.leadingTag("没有标签 〔决策〕").tag == nil)
        #expect(MemoryOrganizer.leadingTag("〔决策〕").tag == nil)

        let paid = MemoryOrganizer.amount(memory("f", "finance", "支出", attributes: ["amount": "128000", "cur": "JPY", "txn": "2026-11-25"]))
        #expect(paid?.currency == "JPY" && paid?.date == "2026-11-25" && paid?.isAsOf == false)
        #expect(paid?.amount.filter(\.isNumber) == "128000")
        let balance = MemoryOrganizer.amount(memory("g", "finance", "资产", attributes: ["amount": "约 3 万", "asof": "2026-11-01"]))
        #expect(balance == MemoryOrganizer.Amount(amount: "约 3 万", currency: nil, date: "2026-11-01", isAsOf: true))
        #expect(MemoryOrganizer.amount(memory("h", "finance", "收入")) == nil)
        // 列表里不重复末尾的金额标注；与字段不一致的标注、只有标注的正文原样保留。
        let annotated = ["amount": "45000", "cur": "JPY"]
        #expect(MemoryOrganizer.listText(memory("i", "finance", "支出", "垫付注册费 45,000 日元〔45000 JPY〕", attributes: annotated)) == "垫付注册费 45,000 日元")
        #expect(MemoryOrganizer.listText(memory("j", "finance", "支出", "垫付注册费〔46000 JPY〕", attributes: annotated)) == "垫付注册费〔46000 JPY〕")
        #expect(MemoryOrganizer.listText(memory("k", "finance", "支出", "〔45000 JPY〕", attributes: annotated)) == "〔45000 JPY〕")
        // 写入时补在末尾的日期标注（三种记忆语言的写法）同样不重复；句子里自己写的日期原样保留。
        let dated = ["amount": "412000", "cur": "JPY", "asof": "2026-12-05"]
        #expect(MemoryOrganizer.listText(memory("l", "finance", "资产", "普通存款余额（截至 2026-12-05）〔412000 JPY〕", attributes: dated)) == "普通存款余额")
        #expect(MemoryOrganizer.listText(memory("m", "finance", "资产", "Savings balance (as of 2026-12-05)〔412000 JPY〕", attributes: dated)) == "Savings balance")
        #expect(MemoryOrganizer.listText(memory("n", "finance", "资产", "普通預金の残高（2026-12-05 時点）", attributes: dated)) == "普通預金の残高")
        #expect(MemoryOrganizer.listText(memory("o", "finance", "资产", "截至 2026-12-05 普通存款有 412,000 日元", attributes: dated)) == "截至 2026-12-05 普通存款有 412,000 日元")
        #expect(MemoryOrganizer.listText(memory("p", "finance", "资产", "普通存款余额（截至 2026-12-04）", attributes: dated)) == "普通存款余额（截至 2026-12-04）")
        #expect(AppIdentity.fallbackName(bundleId: "com.figma.Desktop") == "Figma")
        #expect(AppIdentity.fallbackName(bundleId: "org.example.editor") == "Editor")

        let calendar = Scene.calendar
        #expect(MemoryOrganizer.day(of: memory("d", "work", nil, days: ["2026-10-01", "2026-10-17"]), calendar: calendar)
            == MemoryLabels.day(fromKey: "2026-10-17", calendar: calendar))
    }
}

@Suite("Activity page · day status and search")
@MainActor
struct ActivityDayStatusTests {
    private func model(_ scene: Scene, status: RecordingStatus?) -> ActivityPageModel {
        var env = scene.environment()
        if let status { env.recordingStatus = { status } }
        return ActivityPageModel(env: env, calendar: Scene.calendar)
    }

    @Test("screen records after the last activity mean the day is not processed yet, unless generation already passed them")
    func pending() async throws {
        let scene = try await Scene.make()
        // 今天：最后一条活动 14:30 结束，之后 14:50 还有一条屏幕记录。
        var model = model(scene, status: nil)
        await model.load()
        #expect(model.dayStatus == .pending(since: Scene.time(-1800)))

        model = self.model(scene, status: RecordingStatus(isPaused: false, generationEnabled: true, processedUntil: Scene.time(-300)))
        await model.load()
        #expect(model.dayStatus == nil)

        model = self.model(scene, status: RecordingStatus(isPaused: true, generationEnabled: true, processedUntil: Scene.time(-300)))
        await model.load()
        #expect(model.dayStatus == .paused)

        model = self.model(scene, status: RecordingStatus(isPaused: true, generationEnabled: false, processedUntil: Scene.time(-300)))
        await model.load()
        #expect(model.dayStatus == .generationOff)

        // 昨天有屏幕记录、没有活动；暂停只说今天。
        await model.shiftDay(by: -1)
        #expect(model.activities.isEmpty)
        #expect(model.dayStatus == .generationOff)
        model = self.model(scene, status: RecordingStatus(isPaused: true, generationEnabled: true))
        await model.shiftDay(by: -1)
        #expect(model.dayStatus == .pending(since: nil))
        // 两天前什么都没有。
        await model.shiftDay(by: -1)
        #expect(model.dayStatus == nil)
    }

    @Test("without a way to look at screen records the page draws no conclusion")
    func unknown() async throws {
        let scene = try await Scene.make()
        var env = scene.environment()
        env.latestObservation = nil
        let model = ActivityPageModel(env: env, calendar: Scene.calendar)
        await model.load()
        #expect(model.dayStatus == nil && model.activities.count == 2)
    }

    @Test("keyword search finds activities on any day; opening one returns to its day")
    func search() async throws {
        let scene = try await Scene.make()
        let model = scene.activityModel()
        await model.load()
        #expect(model.canSearch)
        model.keywords = " 截图 "
        await model.search()
        #expect(model.searchResults?.map(\.id) == [scene.a1])
        model.keywords = "不存在的词"
        await model.search()
        #expect(model.searchResults == [])

        await model.shiftDay(by: -1)
        model.keywords = "天气"
        await model.search()
        let found = try #require(model.searchResults?.first)
        await model.show(activityId: found.id, day: found.day)
        #expect(model.searchResults == nil && model.keywords.isEmpty)
        #expect(model.isToday && model.selection == .activity(scene.a2))

        // 清空关键词回到按天浏览。
        model.keywords = "截图"
        await model.search()
        model.keywords = ""
        await model.search()
        #expect(model.searchResults == nil)
    }

    @Test("the suggested erase range is the last hour of the day shown")
    func eraseRange() {
        let calendar = Scene.calendar
        let today = ActivityDayView.suggestedEraseRange(day: Scene.now, now: Scene.now, calendar: calendar)
        #expect(today == Scene.time(-3600)...Scene.now)
        let past = ActivityDayView.suggestedEraseRange(day: Scene.time(-2 * 86_400), now: Scene.now, calendar: calendar)
        #expect(past.upperBound == calendar.startOfDay(for: Scene.time(-86_400)))
        #expect(past.upperBound.timeIntervalSince(past.lowerBound) == 3600)
    }
}

@Suite("Main window · routing")
@MainActor
struct MainWindowModelTests {
    private func main(_ scene: Scene, probe: EvidenceProbe? = nil) -> MainWindowModel {
        MainWindowModel(
            activity: scene.activityModel(opened: probe), memory: scene.memoryModel(opened: probe), screen: ObservationUIFixture.model(scene.database)
        )
    }

    @Test("the window opens on Memory; evidence opens the activity or the screen record it points to")
    func evidence() async throws {
        let scene = try await Scene.make()
        let main = main(scene)
        #expect(main.page == .memory)

        await main.open(.activity(id: scene.a1, day: Scene.today))
        #expect(main.page == .activity)
        #expect(main.activity.selection == .activity(scene.a1))

        // xcode-1 与之后两次相同的内容合并成一组，列表里只有最新的 xcode-3；仍然要能定位到 xcode-1 本身。
        await main.open(.observation(id: "xcode-1", wallTime: Scene.time(-3600)))
        #expect(main.page == .screen)
        #expect(main.screen.timeRange == .custom)
        #expect(main.screen.selection == "xcode-1")
        guard case .loaded(let detail) = main.screen.detail else { throw ObservationUITestFailure() }
        #expect(detail.id == "xcode-1")
        // 页面出现时会再检索一次：定位到的那一条不被清掉；用户选了别的之后恢复平常的规则。
        await main.screen.search()
        #expect(main.screen.selection == "xcode-1")
        await main.screen.select("xcode-3")
        main.screen.timeRange = .yesterday
        await main.screen.search()
        #expect(main.screen.selection == nil)

        main.showDefault()
        #expect(main.page == .memory)
    }

    @Test("assistant citations open the day's activities or the memory category")
    func citations() async throws {
        let scene = try await Scene.make()
        let main = main(scene)
        let yesterday = MemoryLabels.dayKey(Scene.time(-86_400), calendar: Scene.calendar)
        await main.showActivity(day: yesterday)
        #expect(main.page == .activity && main.activity.dayKey == yesterday && main.activity.phase == .loaded)
        await main.showActivity(day: "not-a-day")
        #expect(main.activity.dayKey == yesterday)

        main.memory.keywords = "截图"
        await main.showMemory(category: "work")
        #expect(main.page == .memory && main.memory.category == "work" && !main.memory.isSearchResult)
        #expect(main.memory.memories.map(\.id) == [scene.m1])
        // 认不出的分类回到默认的"综合"。
        await main.showMemory(category: "daily")
        #expect(main.memory.category == "general")
        await main.showMemory(category: nil)
        #expect(main.memory.category == "general")
    }

    @Test("the toolbar search field searches the page being shown")
    func search() async throws {
        let scene = try await Scene.make()
        let main = main(scene)
        await main.memory.load()
        #expect(main.searchPrompt == "搜索人物与记忆")
        main.searchText = "工资"
        await main.submitSearch()
        #expect(main.memory.memories.map(\.id) == [scene.m3])
        #expect(main.activity.keywords.isEmpty && main.screen.keywords.isEmpty)

        main.page = .activity
        #expect(main.searchText.isEmpty && main.searchPrompt == "搜索活动")
        main.searchText = "截图"
        await main.submitSearch()
        #expect(main.activity.searchResults?.map(\.id) == [scene.a1])
        main.searchText = ""
        #expect(main.activity.searchResults == nil)

        main.page = .screen
        main.searchText = "captureFrame"
        await main.submitSearch()
        #expect(main.screen.submitted?.keywords == "captureFrame" && !main.screen.hits.isEmpty)
        // 换回记忆页，搜索框里是记忆页自己的关键词。
        main.page = .memory
        #expect(main.searchText == "工资")
    }

    @Test("erasing a time range from the activity page goes through the screen-record flow and reloads the other pages")
    func erase() async throws {
        let scene = try await Scene.make()
        let main = main(scene)
        await main.activity.load()
        await main.memory.load()
        #expect(main.activity.activities.count == 2)

        // 13:55–14:35：覆盖 xcode 的全部屏幕记录，A1 只以它们为依据。
        await main.beginErase(from: Scene.time(-3900), to: Scene.time(-1500))
        let flow = try #require(main.screen.erase)
        #expect(flow.scope == .custom && flow.range == Scene.time(-3900)...Scene.time(-1500))
        guard case .ready(let count, _, _) = flow.preview else { throw ObservationUITestFailure() }
        #expect(count == 4)
        main.screen.requestEraseConfirmation()
        await main.screen.confirmErase()
        #expect(main.screen.erase?.report?.observations == 4)
        main.screen.endErase()
        await main.reloadAfterErase()
        #expect(main.activity.activities.map(\.id) == [scene.a2])
    }
}
