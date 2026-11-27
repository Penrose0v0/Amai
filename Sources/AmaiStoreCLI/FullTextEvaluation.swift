import AmaiCore
import AmaiStore
import Foundation
import GRDB

/// E10：FTS5 在中日英混合文本上的检索效果（docs/refactor-plan.md §11）。
///
/// 同一份合成语料分别建三种索引：trigram（原文）、unicode61（原文）、预分词（`SearchTerms`，主数据库实际采用的方式）。
/// 真值是"查询里的每个词都作为子串出现在文档里"（NFKC + 小写后比较）。语料与查询由固定种子生成，结果可复现。
enum FullTextEvaluation {
    struct Query {
        let category: String
        /// 每个词都必须出现。
        let terms: [String]
    }

    struct Variant {
        let name: String
        let table: String
        let tokenizer: String
        let preTokenized: Bool
    }

    static let variants = [
        Variant(name: "trigram（原文）", table: "fts_trigram", tokenizer: "trigram", preTokenized: false),
        Variant(name: "unicode61（原文）", table: "fts_unicode", tokenizer: "unicode61", preTokenized: false),
        Variant(name: "预分词（现行）", table: "fts_terms", tokenizer: "unicode61", preTokenized: true),
    ]

    static let queries: [Query] = [
        Query(category: "中文两字词", terms: ["酒店"]), Query(category: "中文两字词", terms: ["发票"]),
        Query(category: "中文两字词", terms: ["签证"]), Query(category: "中文两字词", terms: ["体检"]),
        Query(category: "中文四字词", terms: ["截止日期"]), Query(category: "中文四字词", terms: ["数据迁移"]),
        Query(category: "中文单字", terms: ["钱"]), Query(category: "中文单字", terms: ["税"]),
        Query(category: "日文汉字词", terms: ["歯医者"]), Query(category: "日文汉字词", terms: ["進捗"]),
        Query(category: "日文汉字词", terms: ["予約"]),
        Query(category: "片假名词", terms: ["ミーティング"]), Query(category: "片假名词", terms: ["データベース"]),
        Query(category: "日文汉字+假名", terms: ["締め切り"]), Query(category: "日文汉字+假名", terms: ["確認しました"]),
        Query(category: "英文整词", terms: ["deadline"]), Query(category: "英文整词", terms: ["invoice"]),
        Query(category: "英文整词", terms: ["Tokenizer"]),
        Query(category: "英文词的前半", terms: ["refact"]), Query(category: "英文词的前半", terms: ["observ"]),
        Query(category: "英文词的中段", terms: ["base"]), Query(category: "英文词的中段", terms: ["grat"]),
        Query(category: "标识符", terms: ["refactor-plan.md"]), Query(category: "标识符", terms: ["com.apple.Safari"]),
        Query(category: "标识符", terms: ["capture_frame"]),
        Query(category: "多词混合", terms: ["API", "设计"]), Query(category: "多词混合", terms: ["酒店", "deadline"]),
        Query(category: "多词混合", terms: ["論文", "締め切り"]),
    ]

    static func run(documents count: Int) async throws {
        let corpus = makeCorpus(count: count)
        let normalized = corpus.map(normalize)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("amai-fts-eval-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let queue = try DatabaseQueue(path: directory.appendingPathComponent("eval.sqlite").path)

        var buildSeconds: [String: Double] = [:]
        for variant in variants {
            let started = Date()
            try await queue.write { db in
                if variant.preTokenized {
                    try db.execute(sql: "CREATE VIRTUAL TABLE \(variant.table) USING fts5(terms, content='', contentless_delete=1, tokenize='unicode61')")
                } else {
                    // 原文索引也用 contentless，只比较索引本身的大小，不把原文算进去。
                    try db.execute(sql: "CREATE VIRTUAL TABLE \(variant.table) USING fts5(body, content='', tokenize='\(variant.tokenizer)')")
                }
                for (index, text) in corpus.enumerated() {
                    let value = variant.preTokenized ? SearchTerms.indexTerms(text).joined(separator: " ") : text
                    try db.execute(sql: "INSERT INTO \(variant.table) (rowid, \(variant.preTokenized ? "terms" : "body")) VALUES (?, ?)", arguments: [index + 1, value])
                }
                try db.execute(sql: "INSERT INTO \(variant.table) (\(variant.table)) VALUES ('optimize')")
            }
            buildSeconds[variant.name] = Date().timeIntervalSince(started)
        }

        struct Score { var tp = 0, returned = 0, relevant = 0, queries = 0, empty = 0; var micros: [Double] = [] }
        var scores: [String: [String: Score]] = [:]
        var categories: [String] = []
        for query in queries {
            if !categories.contains(query.category) { categories.append(query.category) }
            let needles = query.terms.map(normalize)
            let truth = Set(normalized.enumerated().filter { _, text in needles.allSatisfy(text.contains) }.map { $0.offset + 1 })
            for variant in variants {
                let expression: String? = variant.preTokenized
                    ? AmaiDatabase.fullTextExpression(for: query.terms.joined(separator: " "))
                    : query.terms.map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }.joined(separator: " AND ")
                var found: Set<Int> = []
                var samples: [Double] = []
                if let expression {
                    for _ in 0..<15 {
                        let started = DispatchTime.now().uptimeNanoseconds
                        found = Set(try await queue.read { db in
                            try Int.fetchAll(db, sql: "SELECT rowid FROM \(variant.table) WHERE \(variant.table) MATCH ?", arguments: [expression])
                        })
                        samples.append(Double(DispatchTime.now().uptimeNanoseconds - started) / 1000)
                    }
                }
                var score = scores[variant.name]?[query.category] ?? Score()
                score.tp += found.intersection(truth).count
                score.returned += found.count
                score.relevant += truth.count
                score.queries += 1
                if found.isEmpty && !truth.isEmpty { score.empty += 1 }
                score.micros.append(samples.sorted()[safe: samples.count / 2] ?? 0)
                scores[variant.name, default: [:]][query.category] = score
            }
        }

        let sizes = try await queue.read { db in
            try Dictionary(uniqueKeysWithValues: variants.map { variant in
                (variant.name, try Int64.fetchOne(db, sql: "SELECT SUM(pgsize) FROM dbstat WHERE name LIKE ?", arguments: [variant.table + "%"]) ?? 0)
            })
        }
        let corpusBytes = corpus.reduce(0) { $0 + $1.utf8.count }

        print("语料：\(count) 篇合成文档，原文 \(corpusBytes) 字节（中 / 日 / 英混排，固定种子）")
        print("真值：查询的每个词都以子串形式出现（NFKC + 小写）。召回率 / 精确率按类别汇总（micro）。\n")
        print("| 查询类别 | 相关文档 | " + variants.map { "\($0.name) 召回 / 精确" }.joined(separator: " | ") + " |")
        print("|---|---|" + variants.map { _ in "---|" }.joined())
        for category in categories {
            let relevant = scores[variants[0].name]?[category]?.relevant ?? 0
            let cells = variants.map { variant -> String in
                guard let s = scores[variant.name]?[category] else { return "-" }
                let recall = s.relevant == 0 ? "-" : String(format: "%.0f%%", 100 * Double(s.tp) / Double(s.relevant))
                let precision = s.returned == 0 ? "-" : String(format: "%.0f%%", 100 * Double(s.tp) / Double(s.returned))
                return "\(recall) / \(precision)"
            }
            print("| \(category) | \(relevant) | " + cells.joined(separator: " | ") + " |")
        }
        print("\n| 索引 | 索引大小 | 占原文比例 | 建索引耗时 | 查询耗时中位数 |")
        print("|---|---|---|---|---|")
        for variant in variants {
            let all = (scores[variant.name] ?? [:]).values.flatMap(\.micros).filter { $0 > 0 }.sorted()
            let median = all.isEmpty ? "-" : String(format: "%.0f µs", all[all.count / 2])
            let size = sizes[variant.name] ?? 0
            print("| \(variant.name) | \(size) 字节 | \(String(format: "%.2f", Double(size) / Double(corpusBytes))) | \(String(format: "%.2f 秒", buildSeconds[variant.name] ?? 0)) | \(median) |")
        }
    }

    static func normalize(_ text: String) -> String {
        text.precomposedStringWithCompatibilityMapping.lowercased()
    }

    // MARK: - 合成语料

    /// 固定种子的伪随机数（SplitMix64），保证每次运行的语料相同。
    struct Generator: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    static let chinese = [
        "酒店", "预订", "会议", "论文", "截止日期", "显示器", "报销", "发票", "体检", "签证", "航班", "实验", "数据迁移", "重构",
        "方案", "感知", "存储", "检索", "东京", "研究室", "设计", "评审", "周报", "预算", "合同", "税", "钱", "花钱", "付款",
        "确认", "日程", "邮件", "回复", "导师", "组会", "代码", "测试", "部署", "文档", "需求",
    ]
    static let chineseGlue = ["的", "和", "已经", "需要", "在", "了", "关于", "明天", "今天", "，", "。", "：", "与"]
    static let japanese = [
        "ミーティング", "スケジュール", "歯医者", "報告", "進捗", "研究室", "論文", "締め切り", "予約", "確認しました",
        "行った", "データベース", "メール", "返信", "来週", "先生", "資料", "準備", "発表", "テスト", "東京", "会議",
    ]
    static let japaneseGlue = ["の", "を", "に", "で", "は", "が", "と", "から", "まで", "、", "。", "について"]
    static let english = [
        "refactor", "refactoring", "observation", "observability", "database", "schema", "migration", "deadline", "invoice",
        "meeting", "privacy", "redaction", "benchmark", "retrieval", "tokenizer", "Tokenizer", "API", "design", "review",
        "capture_frame", "refactor-plan.md", "com.apple.Safari", "integration", "gratitude", "baseline", "storage", "window",
        "the", "and", "for", "with", "pending", "merged", "commit", "branch", "release",
    ]

    static func makeCorpus(count: Int) -> [String] {
        var generator = Generator(state: 20_261_126)
        return (0..<count).map { _ in
            (0..<30).map { _ -> String in
                let length = Int.random(in: 3...8, using: &generator)
                switch Int.random(in: 0..<10, using: &generator) {
                case 0..<4:
                    return (0..<length).map { _ in
                        chinese.randomElement(using: &generator)! + (Bool.random(using: &generator) ? chineseGlue.randomElement(using: &generator)! : "")
                    }.joined()
                case 4..<6:
                    return (0..<length).map { _ in
                        japanese.randomElement(using: &generator)! + japaneseGlue.randomElement(using: &generator)!
                    }.joined()
                case 6..<9:
                    return (0..<length).map { _ in english.randomElement(using: &generator)! }.joined(separator: " ")
                default:
                    // 中英混排的一行，界面上很常见。
                    return (0..<length).map { _ in
                        Bool.random(using: &generator) ? chinese.randomElement(using: &generator)! : " " + english.randomElement(using: &generator)! + " "
                    }.joined()
                }
            }.joined(separator: "\n")
        }
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
