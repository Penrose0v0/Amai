import AmaiCore
import AmaiMemory
import AmaiStore
import Foundation

/// 切换之后助手读到的数据是否跟得上主数据库（2026-11-28）。
///
/// 助手经 `MemoryAPI` 读记忆目录（Markdown 导出）与它的索引：长期记忆检索、某一天的时间线。切换之前时间线由旧的同步写进 daily 文件，
/// 切换之后由导出器写。这里用与助手相同的 `MemoryAPI`（全部分区、没有向量模型）对照数据库：
/// - 某一天的时间线条目与数据库里当天的活动（条数与起止时间）；
/// - 数据库里有效的长期记忆，按分区，导出之后是否检索得到（用每条记忆自己的前几个字检索）。
/// 索引建在临时目录里，记忆目录只读。只输出数量与时间，不输出任何内容。
enum AssistantDataCheck {
    static func run(store: String?, memory: String?, day: String?) async throws {
        guard let memory else { fail("用法：amai-store assistant-data-check --memory <记忆目录> [--store <目录>] [--day YYYY-MM-DD]") }
        let root = URL(fileURLWithPath: (memory as NSString).expandingTildeInPath, isDirectory: true)
        let database = try openStore(store)
        let indexDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("amai-assistant-check-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: indexDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: indexDirectory) }
        let index = MemoryIndex(root: root, database: try MemoryIndexDatabase(path: indexDirectory.appendingPathComponent("memory.sqlite").path))
        let api = MemoryAPI(root: root, index: index, access: .all)

        // 时间线：导出的 daily 文件 vs 数据库里当天的活动。
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        let dayName = day ?? formatter.string(from: Date())
        guard let dayStart = formatter.date(from: dayName) else { fail("--day 需要 YYYY-MM-DD") }
        var query = ActivityQuery()
        query.from = dayStart
        query.to = dayStart.addingTimeInterval(86_400)
        query.limit = 2000
        let activities = try await database.searchActivities(query, as: .owner).filter { $0.day == dayName }
        let timeline = try api.timeline(on: dayName)
        let clock = DateFormatter()
        clock.dateFormat = "HH:mm"
        print("时间线 \(dayName)：daily 文件\(timeline.exists ? "存在" : "不存在")，助手读到 \(timeline.entries.count) 条；数据库当天活动 \(activities.count) 条")
        let byOrigin = Dictionary(grouping: activities) { $0.origin.hasPrefix("agent:") ? "agent" : $0.origin }.mapValues(\.count)
        print("  数据库按来源：" + byOrigin.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: "，"))
        let exported = Set(timeline.entries.map { "\($0.start)-\($0.end)" })
        let missing = activities.filter { !exported.contains("\(clock.string(from: $0.start))-\(clock.string(from: $0.end))") }
        print("  数据库里有、助手读到的时间线里没有（按起止时间对照）：\(missing.count) 条" + (missing.isEmpty ? "" : "：" + missing.prefix(8).map { "\(clock.string(from: $0.start))–\(clock.string(from: $0.end))（\($0.origin.hasPrefix("agent:") ? "agent" : $0.origin)）" }.joined(separator: "，")))

        // 长期记忆：每条有效记忆用自己的前几个字检索，看导出 + 索引之后助手是否找得到。
        var memoryQuery = MemoryQuery()
        memoryQuery.limit = 500
        let memories = try await database.searchMemories(memoryQuery, as: .owner).filter { $0.status == .active }
        var found: [String: (hit: Int, total: Int)] = [:]
        for record in memories {
            let probe = String(record.text.prefix(12))
            let hits = (try? await api.search(probe, limit: 50)) ?? []
            let hit = hits.contains { $0.content.contains(probe) }
            let current = found[record.category] ?? (0, 0)
            found[record.category] = (current.hit + (hit ? 1 : 0), current.total + 1)
        }
        print("长期记忆：数据库有效 \(memories.count) 条；助手检索得到（按分区）：" + found.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value.hit)/\($0.value.total)" }.joined(separator: "，"))
    }
}
