import AmaiCore
import Foundation
import GRDB
import Testing
@testable import AmaiStore

/// 分类标准 p6 的数据迁移（`v7-p6-recheck-l0`，ADR-0018）：旧标准下由模型判为 L0 的内容改回未分类，等用到时按 p6 重新分类。
/// 只动"模型给的 L0"：用户设定的、沿用用户设定的、本地 L4 检测的、L1 以上的都不动——迁移不会降低任何等级。
@Suite struct P6RecheckMigrationTests {
    @Test func legacyModelL0BecomesUnclassifiedAndNothingElseChanges() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let rows = ["模型 L0", "模型 L1", "用户 L0", "沿用用户 L0", "本地 L4", "未分类"]
        var activities: [String: String] = [:]
        do {
            let old = try AmaiDatabase(directory: dir, migratingUpTo: "v6-people")
            _ = try await old.write(capture(0, text: rows.joined(separator: "\n"), title: "Members — Example Lab"))
            _ = try await old.write(capture(5, text: "第二个窗口", app: "Notes", bundle: "com.apple.Notes", title: "我的笔记"))
            for (index, name) in ["继承 L0", "继承 L1", "用户 L0"].enumerated() {
                activities[name] = try await old.addActivity(activityWrite(Double(index) * 1_000, title: name))
            }
            let ids = activities
            try await old.writer.write { db in
                func block(_ text: String, _ level: Int?, _ basis: String?) throws {
                    try db.execute(sql: "UPDATE block SET privacy_level = ?, privacy_basis = ? WHERE text = ?", arguments: [level, basis, text])
                }
                try block("模型 L0", 0, "auto:llm:claude-code:sonnet#p4.1-ordered")
                try block("模型 L1", 1, "auto:llm:claude-code:sonnet#p5.1-ordered")
                try block("用户 L0", 0, "user")
                try block("沿用用户 L0", 0, "auto:llm:reuse-user")
                try block("本地 L4", 4, "auto:l4-rules-2")
                try db.execute(sql: """
                    UPDATE context SET app_level = 0, app_basis = 'auto:llm:claude-code:sonnet#p5-ordered',
                                       title_level = 0, title_basis = 'auto:llm:claude-code:sonnet#p5-ordered'
                    WHERE window_title = 'Members — Example Lab'
                    """)
                try db.execute(sql: """
                    UPDATE context SET app_level = 0, app_basis = 'user', title_level = 1, title_basis = 'auto:llm:claude-code:sonnet#p4.1-ordered'
                    WHERE window_title = '我的笔记'
                    """)
                try db.execute(sql: "UPDATE activity SET privacy_level = 0, privacy_basis = 'inherited', privacy_floor = 0 WHERE id = ?", arguments: [ids["继承 L0"]])
                try db.execute(sql: "UPDATE activity SET privacy_level = 1, privacy_basis = 'inherited', privacy_floor = 1 WHERE id = ?", arguments: [ids["继承 L1"]])
                try db.execute(sql: "UPDATE activity SET privacy_level = 0, privacy_basis = 'user', privacy_floor = NULL WHERE id = ?", arguments: [ids["用户 L0"]])
            }
        }

        let store = try AmaiDatabase(directory: dir)
        let blockLevels = try await store.writer.read { db in
            try Row.fetchAll(db, sql: "SELECT text, privacy_level, privacy_basis FROM block").reduce(into: [String: (Int?, String?)]()) {
                $0[$1["text"]] = ($1["privacy_level"], $1["privacy_basis"])
            }
        }
        #expect(blockLevels["模型 L0"]?.0 == nil && blockLevels["模型 L0"]?.1 == nil)
        #expect(blockLevels["模型 L1"]?.0 == 1)
        #expect(blockLevels["用户 L0"]?.0 == 0 && blockLevels["用户 L0"]?.1 == "user")
        #expect(blockLevels["沿用用户 L0"]?.0 == 0)
        #expect(blockLevels["本地 L4"]?.0 == 4)
        #expect(blockLevels["未分类"]?.0 == nil)

        let contexts = try await store.writer.read { db in
            try Row.fetchAll(db, sql: "SELECT window_title, app_level, title_level FROM context").reduce(into: [String: (Int?, Int?)]()) {
                $0[$1["window_title"]] = ($1["app_level"], $1["title_level"])
            }
        }
        #expect(contexts["Members — Example Lab"]?.0 == nil && contexts["Members — Example Lab"]?.1 == nil)
        #expect(contexts["我的笔记"]?.0 == 0 && contexts["我的笔记"]?.1 == 1)

        let activityLevels = try await store.writer.read { db in
            try Row.fetchAll(db, sql: "SELECT id, privacy_level, privacy_basis, privacy_floor FROM activity")
                .reduce(into: [String: (level: Int?, basis: String?, floor: Int?)]()) {
                    $0[$1["id"]] = ($1["privacy_level"], $1["privacy_basis"], $1["privacy_floor"])
                }
        }
        let inheritedLow = try #require(activityLevels[activities["继承 L0"]!])
        #expect(inheritedLow.level == nil && inheritedLow.floor == nil && inheritedLow.basis == "inherited")
        #expect(activityLevels[activities["继承 L1"]!]?.level == 1)
        #expect(activityLevels[activities["用户 L0"]!]?.level == 0)

        // 改回未分类的内容对下游不开放，按需分类把它们当作待分类的内容。
        let pending = try await store.unclassifiedContextIds(observations: ["o-c-0.0"])
        #expect(pending.count == 1)
        #expect(try await store.unclassifiedDerived([.activity(activities["继承 L0"]!)]).count == 1)
        #expect(try await store.integrityProblems().isEmpty)
    }
}
