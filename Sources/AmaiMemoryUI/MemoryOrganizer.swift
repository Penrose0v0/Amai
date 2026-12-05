import enum AmaiCore.MemoryLanguage
import AmaiMemory
import AmaiStore
import Foundation

/// 记忆页的内容组织：把一页记忆排成"最近的变化"、档案式的小节、按项目、按目标的状态。
///
/// 只用主数据库里已有的字段（分区、小节、状态、创建与更新时间、结构化字段），不调用模型，也不推断实体：
/// - 工作按项目，是因为工作分区的小节名就是项目名；
/// - 社交按人物（ADR-0016）：谁关联了哪条记忆由存储层给出（`PersonOrganizer`），这里不从文字里猜人名——
///   那会把不同的人并在一起或把同一个人拆开；还没有关联到人物的社交记忆仍按小节（关系 / 重要交流 / 约定）；
/// - 条目开头的〔决策〕〔待解决〕是旧数据里写在文字里的标签，只把它单独排版，不据此分组。
enum MemoryOrganizer {
    /// 页面顶部分类的顺序：综合、工作、社交、目标、健康、财务。与存储层的顺序不同，这是给人看的顺序。
    static let categories = ["general", "work", "social", "goals", "health", "finance"]

    // MARK: 小节

    /// 一个推荐小节：稳定的键与三种语言的名称。
    struct KnownSection: Equatable {
        let key: String
        /// 简体中文、English、日本語。
        let names: [String]

        func name(_ language: MemoryLanguage) -> String {
            switch language {
            case .zhHans: names[0]
            case .en: names[1]
            case .ja: names[2]
            }
        }
    }

    /// 一个分区的推荐小节，按推荐顺序。工作按项目分节，没有推荐小节。
    static func knownSections(_ category: String) -> [KnownSection] {
        func convert(_ list: [MemorySchema.Section]) -> [KnownSection] {
            list.map { section in KnownSection(key: section.key, names: MemoryLanguage.allCases.map { section.name($0) }) }
        }
        switch category {
        case "general": return convert(MemorySchema.generalSectionList)
        case "goals": return convert(MemorySchema.goalsSectionList)
        case "health": return convert(MemorySchema.healthSectionList)
        case "finance": return convert(MemorySchema.financeSectionList)
        // 与记忆生成写入时用的名称相同（`MemorySections.social`）；那个模块不在界面的依赖里。
        case "social":
            return [
                KnownSection(key: "relationships", names: ["关系", "Relationships", "人間関係"]),
                KnownSection(key: "conversations", names: ["重要交流", "Key conversations", "重要なやりとり"]),
                KnownSection(key: "commitments", names: ["约定", "Commitments", "約束"]),
            ]
        default: return []
        }
    }

    /// 界面语言对应三种语言里的哪一种；其他语言按简体中文。
    static func language(for locale: Locale) -> MemoryLanguage {
        MemoryLanguage(languageTag: locale.identifier) ?? .zhHans
    }

    struct Group: Identifiable, Equatable {
        let id: String
        /// 推荐小节的键；项目名与其他自定义小节为 nil。
        let key: String?
        /// 显示的标题；没有小节时为 nil。
        let title: String?
        let memories: [MemoryRecord]
    }

    /// 按小节分组：推荐小节按推荐顺序在前（标题用界面语言），其余小节按出现的先后，不属于任何小节的排在最后。
    /// 小节内保持传入的顺序。同一个推荐小节在数据里有几种语言的写法时并成一组。
    static func sections(_ memories: [MemoryRecord], category: String, language: MemoryLanguage) -> [Group] {
        let known = knownSections(category)
        var order: [String] = []
        var buckets: [String: (key: String?, title: String?, items: [MemoryRecord])] = [:]
        for record in memories {
            let match = record.section.flatMap { name in known.first { $0.names.contains(name) } }
            let id = match.map { "known:\($0.key)" } ?? record.section.map { "custom:\($0)" } ?? "none"
            if buckets[id] == nil {
                order.append(id)
                buckets[id] = (match?.key, match?.name(language) ?? record.section, [])
            }
            buckets[id]?.items.append(record)
        }
        func rank(_ id: String) -> Int {
            if id == "none" { return Int.max }
            if let key = buckets[id]?.key, let index = known.firstIndex(where: { $0.key == key }) { return index }
            return known.count + (order.firstIndex(of: id) ?? 0)
        }
        return order.sorted { rank($0) < rank($1) }.compactMap { id in
            buckets[id].map { Group(id: id, key: $0.key, title: $0.title, memories: $0.items) }
        }
    }

    /// 工作：按项目（小节名）分组。最近有变化的项目在前；项目内新的在前。没有项目的归到最后一组。
    static func projects(_ memories: [MemoryRecord]) -> [Group] {
        var order: [String] = []
        var buckets: [String: [MemoryRecord]] = [:]
        for record in memories {
            let id = record.section.map { "project:\($0)" } ?? "none"
            if buckets[id] == nil { order.append(id) }
            buckets[id, default: []].append(record)
        }
        let groups = order.map { id -> Group in
            let items = (buckets[id] ?? []).sorted { ($0.updatedAt, $1.position) > ($1.updatedAt, $0.position) }
            return Group(id: id, key: nil, title: items.first?.section, memories: items)
        }
        return groups.sorted { a, b in
            if (a.title == nil) != (b.title == nil) { return b.title == nil }
            return (a.memories.first?.updatedAt ?? .distantPast) > (b.memories.first?.updatedAt ?? .distantPast)
        }
    }

    // MARK: 最近的变化

    /// 一条记忆最近发生了什么。只看状态与两个时间：没有被改过的是"新增"，改过的是"更新"，撤下的是"已撤下"。
    enum Change: Equatable {
        case added, updated, retired
    }

    static func change(_ record: MemoryRecord) -> Change {
        if record.status == .retired { return .retired }
        // 创建时两个时间写的是同一个值；之后每次改写、换小节、合并都会更新 updatedAt。
        return record.updatedAt > record.createdAt ? .updated : .added
    }

    enum Period: Hashable {
        case today, yesterday, lastWeek
        /// 更早的按月：这个月的第一天。
        case month(Date)
    }

    struct RecentGroup: Identifiable, Equatable {
        let period: Period
        let memories: [MemoryRecord]
        var id: Period { period }
    }

    /// 把按更新时间从新到旧排好的记忆分成：今天、昨天、过去 7 天、更早的各个月。保持传入的顺序。
    static func recent(_ memories: [MemoryRecord], now: Date, calendar: Calendar) -> [RecentGroup] {
        let today = calendar.startOfDay(for: now)
        let yesterday = calendar.date(byAdding: .day, value: -1, to: today) ?? today.addingTimeInterval(-86_400)
        let weekAgo = calendar.date(byAdding: .day, value: -6, to: today) ?? today.addingTimeInterval(-6 * 86_400)
        var order: [Period] = []
        var buckets: [Period: [MemoryRecord]] = [:]
        for record in memories {
            let period: Period
            if record.updatedAt >= today {
                period = .today
            } else if record.updatedAt >= yesterday {
                period = .yesterday
            } else if record.updatedAt >= weekAgo {
                period = .lastWeek
            } else {
                period = .month(calendar.dateInterval(of: .month, for: record.updatedAt)?.start ?? record.updatedAt)
            }
            if buckets[period] == nil { order.append(period) }
            buckets[period, default: []].append(record)
        }
        return order.map { RecentGroup(period: $0, memories: buckets[$0] ?? []) }
    }

    // MARK: 条目

    /// 条目开头写在文字里的标签（〔决策〕、〔待解决〕、[Decision] 等）与其余的正文。没有标签时 `tag` 为 nil。
    /// 标签只认开头的一对括号、不超过 12 个字符，免得把正文里普通的括号当成标签。
    static func leadingTag(_ text: String) -> (tag: String?, body: String) {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        for (open, close) in [("〔", "〕"), ("[", "]"), ("【", "】")] where trimmed.hasPrefix(open) {
            guard let end = trimmed.range(of: close) else { continue }
            let tag = trimmed[trimmed.index(after: trimmed.startIndex)..<end.lowerBound]
            let body = trimmed[end.upperBound...].trimmingCharacters(in: .whitespaces)
            guard !tag.isEmpty, tag.count <= 12, !tag.contains(where: \.isNewline), !body.isEmpty else { continue }
            return (String(tag), body)
        }
        return (nil, text)
    }

    /// 财务条目的结构化字段：金额、币种与日期（交易日或截至日）。字段不全时为 nil。
    struct Amount: Equatable {
        let amount: String
        let currency: String?
        /// yyyy-MM-dd
        let date: String?
        /// 日期是截至日（余额、资产）而不是交易日。
        let isAsOf: Bool
    }

    static func amount(_ record: MemoryRecord) -> Amount? {
        guard let raw = record.attributes["amount"]?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else { return nil }
        // 能当成数字的加上千位分隔；不能的（"约 3 万"）原样显示，不替用户改写。
        let amount = Decimal(string: raw, locale: Locale(identifier: "en_US_POSIX")).flatMap { value -> String? in
            NSDecimalNumber(decimal: value).stringValue == raw ? value.formatted(.number.grouping(.automatic)) : nil
        } ?? raw
        let currency = (record.attributes["cur"] ?? record.attributes["currency"]).flatMap { $0.isEmpty ? nil : $0 }
        if let date = record.attributes["asof"], !date.isEmpty { return Amount(amount: amount, currency: currency, date: date, isAsOf: true) }
        let date = record.attributes["txn"].flatMap { $0.isEmpty ? nil : $0 }
        return Amount(amount: amount, currency: currency, date: date, isAsOf: false)
    }

    /// 列表里显示的正文。财务条目写入时会在末尾补上"〔金额 币种〕"的标注；金额已经单独列在右侧，
    /// 列表里就不再重复这一段（详情里仍是完整的原文）。只去掉与结构化字段逐字相同的标注。
    static func listText(_ record: MemoryRecord) -> String {
        guard let amount = record.attributes["amount"], let currency = record.attributes["cur"] ?? record.attributes["currency"] else {
            return record.text
        }
        let suffix = "〔\(amount) \(currency)〕"
        let trimmed = record.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasSuffix(suffix), trimmed.count > suffix.count else { return record.text }
        return String(trimmed.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
    }

    /// 一条记忆说的是哪一天：最近的来源日期；没有来源日期时是它最近一次变化的那一天。
    static func day(of record: MemoryRecord, calendar: Calendar) -> Date {
        if let key = record.sourceDays.max(), let day = MemoryLabels.day(fromKey: key, calendar: calendar) { return day }
        return record.updatedAt
    }
}
