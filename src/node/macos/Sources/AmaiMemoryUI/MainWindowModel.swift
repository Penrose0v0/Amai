// 不整体引入 AmaiCore：它有一个名为 `Observation` 的类型，会挡住 `@Observable` 宏展开时用到的 Observation 模块。
import AmaiModels
import Foundation
import Observation

/// 主窗口的三个页面，对应三层信息：你做了什么、Amai 了解到了什么、Amai 实际看到了什么。
public enum MainPage: String, CaseIterable, Sendable, Hashable, Identifiable {
    case activity
    case memory
    case screen

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .activity: String(localized: "活动")
        case .memory: String(localized: "记忆")
        case .screen: String(localized: "屏幕记录")
        }
    }
}

/// 主窗口的界面状态与页面之间的跳转。由 App 持有，可以从外部切换页面（菜单、助手回答里的来源、证据）。
///
/// 三个页面各有自己的视图模型；这里只管"现在看哪一页"，以及需要跨页的几件事：
/// 证据跳转、助手引用跳转、活动页发起的时间段删除、窗口工具栏里共用的搜索框。
@MainActor
@Observable
public final class MainWindowModel {
    /// 当前页面。默认是记忆。
    public var page: MainPage

    public let activity: ActivityPageModel
    public let memory: MemoryPageModel
    public let screen: ObservationBrowserModel

    public init(activity: ActivityPageModel, memory: MemoryPageModel, screen: ObservationBrowserModel, page: MainPage = .memory) {
        self.activity = activity
        self.memory = memory
        self.screen = screen
        self.page = page
    }

    // MARK: 跳转

    /// 回到默认页面：记忆（从菜单打开主窗口时调用）。各页自己的日期、分类与筛选保持不动。
    public func showDefault() {
        page = .memory
    }

    /// 从记忆或活动的证据跳到对应的活动或屏幕记录。
    public func open(_ destination: EvidenceDestination) async {
        switch destination {
        case .activity(let id, let day):
            page = .activity
            await activity.show(activityId: id, day: day)
        case .observation(let id, let wallTime):
            page = .screen
            await screen.show(observationId: id, at: wallTime)
        }
    }

    /// 打开活动页的某一天（yyyy-MM-dd）。日期不合法时停在活动页当前的那一天。
    public func showActivity(day key: String) async {
        page = .activity
        activity.clearSearch()
        if let date = MemoryLabels.day(fromKey: key, calendar: activity.displayCalendar) {
            await activity.setDay(date)
        } else {
            await activity.refreshIfNeeded()
        }
    }

    /// 打开记忆页的某个分类。没有给或认不出的分类按默认的"综合"。
    public func showMemory(category: String?) async {
        page = .memory
        let known = category.flatMap { MemoryOrganizer.categories.contains($0) ? $0 : nil }
        memory.keywords = ""
        await memory.show(category: known ?? MemoryPageModel.defaultCategory)
    }

    /// 打开一个人的人物页（记忆页的社交分类里）。标识是被并入的旧档案时打开保留的那份。
    public func showPerson(id: String) async {
        page = .memory
        memory.keywords = ""
        await memory.showPerson(id: id)
    }

    /// 打开屏幕记录页看一段时间。
    public func showScreenHistory(from start: Date, to end: Date) async {
        page = .screen
        await screen.show(from: start, to: end)
    }

    /// 活动页的"删除时间段"：走屏幕记录的删除流程（先预览会删什么，再单独确认）。
    public func beginErase(from start: Date, to end: Date) async {
        await screen.beginErase(from: start, to: end)
    }

    /// 删除流程结束之后：被删的时间段里的活动与记忆可能一并删除了，已经读出来的两页重新读取；
    /// 已解码的截图整体丢弃，不让已删除的画面留在内存里。
    public func reloadAfterErase() async {
        ScreenshotCache.shared.removeAll()
        if activity.phase != .idle { await activity.load() }
        if memory.phase != .idle { await memory.load() }
    }

    // MARK: 搜索

    /// 窗口工具栏里的搜索框：搜的是当前页面的内容，文字直接读写那一页的关键词。清空时回到浏览。
    public var searchText: String {
        get {
            switch page {
            case .activity: activity.keywords
            case .memory: memory.keywords
            case .screen: screen.keywords
            }
        }
        set {
            switch page {
            case .activity:
                activity.keywords = newValue
                if newValue.isEmpty, activity.searchResults != nil { activity.clearSearch() }
            case .memory:
                memory.keywords = newValue
                if newValue.isEmpty, memory.isSearchResult { Task { await memory.load() } }
            case .screen:
                screen.keywords = newValue
                if newValue.isEmpty, screen.submitted?.keywords.isEmpty == false { Task { await screen.search() } }
            }
        }
    }

    public var searchPrompt: String {
        switch page {
        case .activity: String(localized: "搜索活动")
        case .memory: memory.peopleAvailable ? String(localized: "搜索人物与记忆") : String(localized: "搜索记忆")
        case .screen: String(localized: "搜索屏幕文字")
        }
    }

    public func submitSearch() async {
        switch page {
        case .activity: await activity.search()
        case .memory: await memory.submitSearch()
        case .screen: await screen.search()
        }
    }
}
