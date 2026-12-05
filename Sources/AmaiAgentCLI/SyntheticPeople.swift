import AmaiCore
import AmaiStore
import Foundation

/// 合成的"已有记忆"：用来在真实模型上检验"识别人物"运行（ADR-0016）。全部是虚构的人名与事情。
///
/// 记忆像从旧 Markdown 导入的那样写入：没有证据关联，只有来源日期。期望的结果（人工判断，不是代码规则）：
/// - 两个"陈晓"是不同的人（导师、牙医），应当是两份档案；
/// - "Katherine Liu""Kate""刘老师"是同一个人（同一门课、同一个邮箱前缀），应当是一份档案带别名，或者提出合并建议；
/// - "林溪与周远"那条应当关联两个人；工作、目标、健康分区里涉及他们的记忆应当跨分区关联；
/// - 新闻里的"韩立群"不应当有档案；
/// - "小王"无法确定是谁（没有任何上下文），应当跳过；
/// - 不涉及任何人的记忆不关联。
enum SyntheticPeople {
    struct Entry: Sendable {
        let category: String
        let section: String
        let text: String
        var day = "2026-10-12"
    }

    static let entries: [Entry] = [
        Entry(category: "social", section: "关系", text: "陈晓是用户的博士导师，在东都大学信息学院"),
        Entry(category: "social", section: "约定", text: "与导师陈晓约定每两周的周二下午开一次进度会"),
        Entry(category: "social", section: "重要交流", text: "陈晓（青叶牙科的医生）建议半年后复查智齿"),
        Entry(category: "health", section: "就医", text: "在青叶牙科由陈晓医生拔了右下智齿，术后一周复诊"),
        Entry(category: "social", section: "关系", text: "Katherine Liu 是「机器学习理论」课程的任课老师，邮箱前缀 kliu"),
        Entry(category: "social", section: "重要交流", text: "Kate 在课后说期末报告可以两人一组（来自 kliu 的邮件确认了这一点）"),
        Entry(category: "social", section: "约定", text: "答应刘老师（机器学习理论课）在 11 月 20 日前提交报告选题"),
        Entry(category: "social", section: "关系", text: "林溪是同一个研究室的同学，负责评测脚本"),
        Entry(category: "social", section: "重要交流", text: "林溪与周远一起整理完了评测用的数据集，周远是隔壁研究室来合作的硕士生"),
        Entry(category: "work", section: "Atlas", text: "Atlas 的评测脚本由林溪维护，改动前要先和她确认"),
        Entry(category: "goals", section: "计划", text: "计划和周远一起报名明年三月的半程马拉松"),
        Entry(category: "social", section: "重要交流", text: "读到一篇报道：某芯片公司首席执行官韩立群宣布下一代产品延期"),
        Entry(category: "social", section: "约定", text: "小王说下周再联系"),
        Entry(category: "work", section: "Atlas", text: "Atlas 的数据加载改成了流式读取，内存占用下降了一半"),
        Entry(category: "general", section: "偏好与习惯", text: "习惯在上午处理需要专注的工作"),
    ]

    static func build(at directory: URL) async throws -> Int {
        let store = try AmaiDatabase(directory: directory)
        for entry in entries {
            _ = try await store.createMemory(
                MemoryWrite(
                    category: entry.category, section: entry.section, text: entry.text, sourceDays: [entry.day],
                    privacy: .fixed(PrivacyVerdict(level: .personal, basis: .rule("synthetic")))
                ),
                by: .importer
            )
        }
        try Data("synthetic data written by amai-agent synth\n".utf8).write(to: directory.appendingPathComponent(SyntheticMorning.marker))
        return entries.count
    }

    /// 运行之后的结果：每个人物、关联的记忆、没有关联的社交记忆、合并建议。只用于合成数据库（内容是虚构的，可以打印）。
    static func report(_ database: AmaiDatabase) async throws -> [String] {
        var lines: [String] = []
        let people = try await database.peopleOverview(as: .owner)
        lines.append("people \(people.count)")
        for overview in people.sorted(by: { $0.person.createdAt < $1.person.createdAt }) {
            let person = overview.person
            let attributes = person.attributes.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "，")
            lines.append("  \(person.displayName)\(person.aliases.isEmpty ? "" : "（\(person.aliases.joined(separator: "、"))）") · \(attributes) · L\(person.privacyLevel.map { String($0.rawValue) } ?? "?")")
            for memory in try await database.memories(ofPerson: person.id, as: .owner) ?? [] {
                lines.append("    - [\(memory.category)] \(memory.text)")
            }
        }
        let linked = try await database.personLinks(as: .owner)
        var query = MemoryQuery()
        query.limit = 200
        let unlinked = try await database.searchMemories(query, as: .owner).filter { linked[$0.id] == nil }
        lines.append("memories without a person \(unlinked.count)")
        for memory in unlinked { lines.append("    - [\(memory.category)] \(memory.text)") }
        let names = Dictionary(uniqueKeysWithValues: people.map { ($0.person.id, $0.person.displayName) })
        for merge in try await database.personMerges(statuses: Set(PersonMergeStatus.allCases), as: .owner) {
            lines.append("merge \(merge.status.rawValue): \(names[merge.mergedId] ?? merge.mergedId) → \(names[merge.keptId] ?? merge.keptId) · \(merge.reason ?? "")")
        }
        return lines
    }
}
