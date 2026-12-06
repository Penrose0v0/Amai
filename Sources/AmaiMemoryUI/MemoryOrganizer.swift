import enum AmaiCore.MemoryLanguage
import AmaiMemory
import AmaiStore
import Foundation

/// 记忆页的内容组织：把一个分类的记忆排成档案式的小节、按项目、按目标的状态。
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

    // MARK: 卡片

    /// 小节卡片标题前的图标：只给推荐小节配，自定义的小节与项目没有图标。只是帮人扫读，不表达任何状态。
    static func symbol(category: String, key: String?) -> String? {
        switch (category, key) {
        case ("general", "basics"): "person.text.rectangle"
        case ("general", "education"): "graduationcap"
        case ("general", "preferences"): "slider.horizontal.3"
        case ("general", "status"): "sparkle"
        case ("general", "work"): "briefcase"
        case ("general", "health"): "heart"
        case ("general", "finance"): "banknote"
        case ("general", "goals"): "target"
        case ("general", "relationships"): "person.2"
        case ("goals", "long-term"): "flag"
        case ("goals", "plans"): "calendar"
        case ("goals", "decisions"): "arrow.triangle.branch"
        case ("goals", "done"): "checkmark.circle"
        case ("health", "metrics"): "waveform.path.ecg"
        case ("health", "concerns"): "stethoscope"
        case ("health", "exercise-diet"): "figure.run"
        case ("health", "changes"): "arrow.up.right"
        case ("health", "diagnoses"): "cross.case"
        case ("finance", "income"): "arrow.down.left"
        case ("finance", "expenses"): "arrow.up.right"
        case ("finance", "assets"): "building.columns"
        case ("finance", "investments"): "chart.line.uptrend.xyaxis"
        case ("finance", "decisions"): "arrow.triangle.branch"
        case ("social", "relationships"): "person.2"
        case ("social", "conversations"): "bubble.left.and.bubble.right"
        case ("social", "commitments"): "calendar"
        default: nil
        }
    }

    /// 综合里的几个"概况"小节各自对应的分类：卡片标题右侧给一个去那个分类的入口。
    static func overviewTarget(generalSection key: String?) -> String? {
        switch key {
        case "work": "work"
        case "health": "health"
        case "finance": "finance"
        case "goals": "goals"
        case "relationships": "social"
        default: nil
        }
    }

    /// 一组记忆排成卡片大约有多高（任意单位，只用来把卡片分到两栏里）：标题加上每条按字数估的行数。
    static func weight(_ memories: [MemoryRecord], charactersPerLine: Int = 26) -> Double {
        memories.reduce(2.0) { total, record in
            // 中日文一个字占的宽度大约是拉丁字母的两倍。
            let width = record.text.unicodeScalars.reduce(0.0) { $0 + ($1.value > 0x2E7F ? 1.0 : 0.5) }
            return total + 0.6 + (width / Double(charactersPerLine)).rounded(.up)
        }
    }

    /// 检索结果按分类分组：当前分类在最前面，其余按页面顶部分类的顺序；组内保持传入的顺序（相关度）。
    static func searchGroups(_ memories: [MemoryRecord], current: String) -> [Group] {
        let order = [current] + categories.filter { $0 != current }
        let buckets = Dictionary(grouping: memories, by: \.category)
        let known = order.compactMap { category in buckets[category].map { Group(id: category, key: nil, title: nil, memories: $0) } }
        // 认不出的分类（数据里不该有）排在最后，一条都不丢。
        let rest = buckets.keys.filter { !order.contains($0) }.sorted().map { Group(id: $0, key: nil, title: nil, memories: buckets[$0] ?? []) }
        return known + rest
    }

    /// 财务小节里的条目分成两种：有截至日金额的是"现在有多少"（余额、资产），其余的是一笔一笔的记录。
    static func balances(_ memories: [MemoryRecord]) -> (balances: [MemoryRecord], entries: [MemoryRecord]) {
        var balances: [MemoryRecord] = [], entries: [MemoryRecord] = []
        for record in memories {
            if amount(record)?.isAsOf == true { balances.append(record) } else { entries.append(record) }
        }
        return (balances, entries)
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

    /// 列表里显示的正文。财务条目写入时，Amai 会在末尾补上"（截至 日期）""〔金额 币种〕"这样的标注，保证文字里看得到日期与币种；
    /// 这些已经在结构化字段里，列表按字段显示，就不再重复这几段（详情里仍是完整的原文，存储的文字不变）。
    /// 只去掉与结构化字段逐字相同、由写入时补上的标注；用户或模型自己写在句子里的日期与金额原样保留。
    static func listText(_ record: MemoryRecord) -> String {
        guard let amount = record.attributes["amount"] else { return record.text }
        var text = record.text.trimmingCharacters(in: .whitespacesAndNewlines)
        func dropSuffix(_ suffix: String) -> Bool {
            guard text.hasSuffix(suffix), text.count > suffix.count else { return false }
            text = String(text.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
            return true
        }
        if let currency = record.attributes["cur"] ?? record.attributes["currency"] { _ = dropSuffix("〔\(amount) \(currency)〕") }
        if let date = record.attributes["asof"] ?? record.attributes["txn"], !date.isEmpty {
            // 三种记忆语言各自的写法，见 `MemoryWriter.financeEntry`。
            let annotations = [
                "（截至 \(date)）", "(as of \(date))", "（\(date) 時点）",
                "（交易日 \(date)）", "(transaction date \(date))", "（取引日 \(date)）",
            ]
            for annotation in annotations where dropSuffix(annotation) { break }
        }
        return text
    }

    /// 一条带金额的财务条目在列表里怎么显示：文字，以及文字里没有说、需要由结构化字段补上的部分。
    /// 原则是同一个日期、同一个金额只出现一次，而且不改写句子：句子里已经写着金额的，把那一处加重显示；
    /// 句子里没有的，才在旁边单独列出。
    struct FinanceDisplay: Equatable {
        let amount: Amount
        /// 列表里显示的文字（`listText` 去掉开头的标签之后）。
        let text: String
        /// 文字里写着这笔金额的位置；没有写时为 nil。
        let amountRange: Range<String.Index>?
        /// 文字里没有写这个日期，需要单独列出。
        let showsDate: Bool

        /// 文字里没有写金额，需要单独列出。
        var showsAmount: Bool { amountRange == nil }
    }

    static func financeDisplay(_ record: MemoryRecord) -> FinanceDisplay? {
        guard let amount = amount(record), let raw = record.attributes["amount"]?.trimmingCharacters(in: .whitespaces) else { return nil }
        let text = leadingTag(listText(record)).body
        let range = [amount.amount, raw].lazy.compactMap { numberRange(of: $0, in: text) }.first
        let showsDate = amount.date.map { !text.contains($0) } ?? false
        return FinanceDisplay(amount: amount, text: text, amountRange: range, showsDate: showsDate)
    }

    /// 一个数字在文字里作为完整的数出现的位置：前后不能紧挨着别的数字（"1,204,300" 里的 "204" 不算）。
    static func numberRange(of number: String, in text: String) -> Range<String.Index>? {
        guard !number.isEmpty else { return nil }
        var start = text.startIndex
        while let range = text.range(of: number, range: start..<text.endIndex) {
            let before = range.lowerBound > text.startIndex ? text[text.index(before: range.lowerBound)] : nil
            let after = range.upperBound < text.endIndex ? text[range.upperBound] : nil
            let afterNext = after.flatMap { _ in
                let next = text.index(after: range.upperBound)
                return next < text.endIndex ? text[next] : nil
            }
            let joinedBefore = before.map { $0.isNumber || $0 == "," || $0 == "." } ?? false
            let joinedAfter = after.map { $0.isNumber || (($0 == "," || $0 == ".") && (afterNext?.isNumber ?? false)) } ?? false
            if !joinedBefore, !joinedAfter { return range }
            start = range.upperBound
        }
        return nil
    }

    /// 一条记忆说的是哪一天：最近的来源日期；没有来源日期时是它最近一次变化的那一天。
    static func day(of record: MemoryRecord, calendar: Calendar) -> Date {
        if let key = record.sourceDays.max(), let day = MemoryLabels.day(fromKey: key, calendar: calendar) { return day }
        return record.updatedAt
    }
}
