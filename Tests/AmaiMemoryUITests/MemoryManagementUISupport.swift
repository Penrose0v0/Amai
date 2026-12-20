import AmaiCore
import AmaiModels
import AmaiPreviewStore
import Foundation
import os
import Testing
@testable import AmaiMemoryUI

/// 记忆页与活动页测试用的合成数据。全部是编出来的内容，不读取任何真实数据。
///
/// 在感知数据界面的标准场景（`ObservationUIFixture.seeded()`）之上加入：
/// - 活动 A1「实现截图采集」（今天 14:00–14:30，Agent 写的，关键证据是 xcode-1）；
/// - 活动 A2「阅读东京天气」（今天 13:00–13:10，旧版时间线导入，迁移初值 L1）；
/// - 记忆 M1 工作/Amai「正在开发 Amai 的截图采集」（Agent 写的；证据：A1、xcode 的一个内容块、safari-1 ——
///   safari-1 之后被删除，这条关联成为"来源已删除"）；旧条目 M5 被合并进 M1；
/// - 记忆 M2 综合/个人偏好「喜欢在早上写代码」（导入，迁移初值 L1，来源日期 2026-10-17）；
/// - 记忆 M3 财务/收入「11 月工资 30000 元」（用户写的，L2，字段 amount / currency）；
/// - 记忆 M4 目标「每天跑步 5 公里」（Agent 写的，已撤下）；
/// - 今天的用户笔记一条、日终摘要一条。
///
/// 数据在 `PreviewData` 里（写入规则照着已移除的 Swift 主数据库），`store` 把它接到界面的环境上。
struct MemoryUIScene: Sendable {
    let store: PreviewFixture
    let a1: String
    let a2: String
    let m1: String
    let m2: String
    let m3: String
    let m4: String
    let m5: String
    let note: String
    let digest: String
    let blockId: Int64

    static let now = ObservationUIFixture.now
    static let calendar = ObservationUIFixture.calendar
    static let today = MemoryLabels.dayKey(now, calendar: calendar)
    static let run = WriteAuthor.agent(run: "run-test")

    static func time(_ offset: TimeInterval) -> Date { ObservationUIFixture.time(offset) }

    static func make() async throws -> MemoryUIScene {
        var data = try ObservationUIFixture.seededData()
        let migration = DerivedPrivacy.fixed(PrivacyVerdict(level: .personal, basis: .rule("migration")))
        let blockId = try #require(data.observation(id: "xcode-1")?.blocks.first?.id)

        let a1 = try #require(try data.upsertActivity(
            ActivityWrite(
                day: today, start: time(-3600), end: time(-1800), title: "实现截图采集", summary: "在 Xcode 里写 captureFrame",
                category: "coding", apps: ["com.apple.dt.Xcode"], confidence: 0.82,
                privacy: .inherited(floor: PrivacyFloor(level: .personal))
            ),
            links: [LinkWrite(.observation("xcode-1"))], by: run
        ).id)
        let a2 = try #require(try data.upsertActivity(
            ActivityWrite(
                day: today, start: time(-7200), end: time(-6600), title: "阅读东京天气", summary: "", category: "browsing",
                confidence: 0.6, privacy: migration
            ),
            by: .system("legacy:extraction")
        ).id)

        let m1 = try data.createMemory(
            MemoryWrite(category: "work", section: "Amai", text: "正在开发 Amai 的截图采集", sourceDays: [today],
                        privacy: .inherited(floor: PrivacyFloor(level: .personal))),
            links: [LinkWrite(.activity(a1)), LinkWrite(.block(blockId)), LinkWrite(.observation("safari-1"), role: .coverage)],
            by: run
        ).id
        let m5 = try data.createMemory(
            MemoryWrite(category: "work", section: "Amai", text: "在做一个截图工具", privacy: .inherited(floor: PrivacyFloor(level: .personal))),
            by: run
        ).id
        try data.mergeMemories(keeping: m1, merging: [m5], by: run)
        let m2 = try data.createMemory(
            MemoryWrite(category: "general", section: "个人偏好", text: "喜欢在早上写代码", sourceDays: ["2026-10-17"], privacy: migration),
            by: .importer
        ).id
        let m3 = try data.createMemory(
            MemoryWrite(category: "finance", section: "收入", text: "11 月工资 30000 元", attributes: ["amount": "30000", "currency": "CNY"],
                        privacy: .fixed(PrivacyVerdict(level: .sensitive, basis: .user))),
            by: .user
        ).id
        let m4 = try data.createMemory(
            MemoryWrite(category: "goals", text: "每天跑步 5 公里", privacy: .inherited(floor: PrivacyFloor(level: .personal))), by: run
        ).id
        try data.retireMemory(id: m4, by: run)

        let note = try data.createNote(
            scope: .day(today), body: "今天和小林约了周五吃饭\n", privacy: PrivacyVerdict(level: .personal, basis: .user), by: .user
        )
        let digest = try data.createNote(
            scope: .day(today), body: "活跃 6 小时，主要在写代码。", privacy: PrivacyVerdict(level: .personal, basis: .rule("migration")),
            by: .importedDigest
        )

        // 删除 safari-1 被记录的那一刻：M1 还有其他关键证据，保留下来，指向它的关联成为"来源已删除"。
        let moment = time(-7200)
        data.erase(from: moment.addingTimeInterval(-0.0005), to: moment.addingTimeInterval(0.0005))

        return MemoryUIScene(
            store: PreviewFixture(data), a1: a1, a2: a2, m1: m1, m2: m2, m3: m3, m4: m4, m5: m5, note: note, digest: digest, blockId: blockId
        )
    }

    func environment(
        isPreview: Bool = false, reserved: [URL] = [], opened: EvidenceProbe? = nil
    ) -> MemoryManagementEnvironment {
        var open: (@MainActor @Sendable (EvidenceDestination) -> Void)?
        if let opened {
            open = { destination in opened.record(destination) }
        }
        // 导出（Markdown 与 JSON）由 Hub 完成，内存实现里没有：需要导出的测试自己接上替身。
        var env = store.memoryManagementEnvironment(reservedExportDirectories: reserved, openEvidence: open)
        env.isPreview = isPreview
        env.now = { Self.now }
        return env
    }

    @MainActor
    func memoryModel(isPreview: Bool = false, opened: EvidenceProbe? = nil) -> MemoryPageModel {
        MemoryPageModel(env: environment(isPreview: isPreview, opened: opened))
    }

    @MainActor
    func activityModel(isPreview: Bool = false, opened: EvidenceProbe? = nil) -> ActivityPageModel {
        ActivityPageModel(env: environment(isPreview: isPreview, opened: opened), calendar: Self.calendar)
    }

    func memory(_ id: String) async throws -> MemoryRecord? {
        await store.memory(id: id)
    }

    func activity(_ id: String) async -> ActivityRecord? {
        await store.read { $0.activity(id: id) }
    }

    func revisions(_ id: String) async -> [MemoryRevision] {
        await store.read { $0.memoryRevisions(id: id) }
    }
}

/// 记下界面请求的证据跳转。
final class EvidenceProbe: Sendable {
    private let state = OSAllocatedUnfairLock<[EvidenceDestination]>(initialState: [])
    var destinations: [EvidenceDestination] { state.withLock { $0 } }
    func record(_ destination: EvidenceDestination) { state.withLock { $0.append(destination) } }
}

func temporaryExportDirectory() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("amai-ui-export-\(UUID().uuidString)", isDirectory: true)
}
