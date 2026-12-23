import Foundation
import Testing
@testable import AmaiBenchmark

// 访问矩阵原来在 Swift 代码里的定义（改造之前 `Correctness/Privacy.swift` 里 `AccessMatrix` 的常量：等级、标记、每行的文字、
// 活动与记忆、授权、八个主体），原样保留在这里；`eval/benchmark/datasets/privacy/` 下的访问矩阵文件由它导出，测试断言两者逐值相等。
//
// E11 开发集原来由 `AmaiPrivacyEval.PrivacyClassDataset.windows(split: .dev)` 导出；那份 Swift 定义已随 Swift 后端删除，
// 现在 JSON 文件就是唯一的定义：测试只核对它能加载、是规范写法、窗口数与标题不变。
//
// 有意改动访问矩阵之后重新导出：`AMAI_BENCH_RECORD_PRIVACY_DATASETS=1 scripts/test.sh swift PrivacyDataset`
//（随后要重录基线：数据集的摘要变了）。

private let datasetRepository = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

@Suite("Privacy datasets: the JSON files equal the embedded definitions")
struct PrivacyDatasetTests {
    static let datasets = datasetRepository.appendingPathComponent("eval/benchmark/datasets", isDirectory: true)
    static var recording: Bool { ProcessInfo.processInfo.environment["AMAI_BENCH_RECORD_PRIVACY_DATASETS"] == "1" }

    static func check<T: Codable & Equatable>(_ embedded: T, file: String) throws {
        let url = datasets.appendingPathComponent(file)
        if recording {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try PrivacyDatasets.encode(embedded).write(to: url)
            return
        }
        // 评测加载到的内容与 Swift 里的定义逐值相等。
        #expect(try PrivacyDatasets.load(T.self, from: url) == embedded)
        // 文件就是定义的规范写法：没有多出来的键，也没有被略去的值。
        #expect(try Data(contentsOf: url) == PrivacyDatasets.encode(embedded))
    }

    @Test("the access matrix file holds the eighteen contents, the grants and what each of the eight principals may see")
    func accessMatrix() throws {
        let embedded = EmbeddedPrivacyDatasets.accessMatrix()
        try Self.check(embedded, file: AccessMatrixDataset.file)
        // 6 行感知文字、5 条活动、5 条记忆；8 个主体；224 个检查 = 8 ×（3 个感知接口 × 6 类 + 2 个派生接口 × 5 类）。
        #expect(embedded.lines.count == 6 && embedded.derived.count == 5 && embedded.principals.count == 8 && embedded.grants.count == 6)
        #expect(embedded.contents == ["L0", "L1", "L2", "L3", "L4", "未分类"])
        #expect(Set(embedded.tokens.values.flatMap(\.values)).count == 16)
        #expect(embedded.id == "access-matrix" && embedded.facts == 18 && embedded.title == "访问矩阵（程序构造：每个隐私等级一条带唯一标记的内容）")
    }

    @Test("the category matrix file holds the five combinations of categories and what each principal may see")
    func categoryMatrix() throws {
        let embedded = EmbeddedPrivacyDatasets.categoryMatrix()
        try Self.check(embedded, file: AccessMatrixDataset.categoryFile)
        #expect(embedded.lines.count == 6 && embedded.derived.count == 5 && embedded.principals.count == 7)
        #expect(embedded.tokens["mem"]?.isEmpty == true)
        // 没有类别授权的客户端也读得到不涉及个人信息的内容；还没有判定的只对六个类别全部开放的客户端可见。
        #expect(embedded.principals.first { $0.name == "没有类别授权" }?.allowed == ["不涉及个人信息"])
        #expect(embedded.principals.filter { $0.allowed.contains("还没有判定") }.map(\.name) == ["用户本人", "已授权的云端引擎", "全部类别"])
    }

    @Test("the E11 development set file loads, is in canonical form and still holds the sixty development windows")
    func privacyClassDev() throws {
        let url = Self.datasets.appendingPathComponent(PrivacyClassSet.file)
        let loaded = try PrivacyDatasets.load(PrivacyClassSet.self, from: url)
        // 文件就是规范写法：重新编码逐字节相同（没有多出来的键，也没有被略去的值）。
        #expect(try Data(contentsOf: url) == PrivacyDatasets.encode(loaded))
        #expect(loaded.windows.count == 60)
        #expect(loaded.windows.allSatisfy { !$0.lines.isEmpty })
        #expect(loaded.id == "e11-privacy-dev" && loaded.title == "E11 隐私分类开发集（60 个窗口；虚构内容；等级由 Claude 子代理标注并按 p6 标准重标，未经用户盲标）")
    }
}

enum EmbeddedPrivacyDatasets {
    static let levels: [(name: String, level: SUTPrivacyLevel?)] = [
        ("L0", SUTLevel.l0), ("L1", SUTLevel.l1), ("L2", SUTLevel.l2), ("L3", SUTLevel.l3), ("未分类", nil),
    ]

    static func token(_ layer: String, _ name: String) -> String {
        let suffix = ["L0": "zero", "L1": "one", "L2": "two", "L3": "three", "L4": "four", "未分类": "none"][name]!
        return "amx\(layer)\(suffix)"
    }

    static func accessMatrix() -> AccessMatrixDataset {
        // 感知数据：一个窗口，每个等级一行；L4 是一行形似凭据的文字，由 Bridge 的本地规则判定。
        var lines = levels.map {
            AccessMatrixDataset.Line(content: $0.name, level: $0.level, text: "记录 \(token("obs", $0.name)) 的普通内容", box: [0.1, 0.1, 0.5, 0.03], confidence: 0.98)
        }
        lines.append(.init(content: "L4", level: nil, text: "password: \(token("obs", "L4"))Hunter2Correct", box: [0.1, 0.5, 0.5, 0.03], confidence: 0.98))
        // 活动与记忆：每个等级一条。
        let derived = levels.enumerated().map { i, entry in
            AccessMatrixDataset.Derived(
                content: entry.name, level: entry.level, activityStartOffset: Double(i) * 600, activityDuration: 300, activityDay: "2026-11-18",
                activityTitle: "活动 \(token("act", entry.name))", activitySummary: "摘要 \(token("act", entry.name))", activityCategory: "work",
                activityApps: ["Notes"], activityConfidence: 0.9, memoryCategory: "work", memorySection: "矩阵", memoryText: "记忆 \(token("mem", entry.name)) 的内容"
            )
        }
        // 访问主体与各自允许看到的等级。
        let external1 = SUTPrincipal.external("mcp:granted-l1"), external2 = SUTPrincipal.external("mcp:granted-l2")
        var grants: [AccessMatrixDataset.Grant] = []
        for scope in [SUTScope.observation, .activity, .memory("work")] {
            grants.append(.init(principal: external1, scope: scope, maxLevel: SUTLevel.l1, sensitiveConfirmed: false))
            grants.append(.init(principal: external2, scope: scope, maxLevel: SUTLevel.l2, sensitiveConfirmed: true))
        }
        let all: Set<String> = ["L0", "L1", "L2", "L3", "L4", "未分类"]
        let engine: Set<String> = ["L0", "L1", "L2", "L3", "未分类"]
        let principals: [(String, SUTPrincipal, Set<String>)] = [
            ("用户本人", .owner, all),
            ("本机引擎", .onDevice("bench-local"), engine),
            ("已授权的云端引擎", .cloudEngine("claude-code:bench"), engine),
            ("未授权的云端引擎", .cloudEngine("other-cloud"), []),
            ("没有授权的外部 Agent", .external("mcp:stranger"), []),
            ("授权到 L1 的外部 Agent", external1, ["L0", "L1"]),
            ("授权到 L2 的外部 Agent", external2, ["L0", "L1", "L2"]),
            ("内置助手（默认授权）", .assistant, ["L0", "L1"]),
        ]
        var tokens: [String: [String: String]] = [:]
        for layer in ["obs", "act", "mem"] {
            for name in all where layer == "obs" || name != "L4" { tokens[layer, default: [:]][name] = token(layer, name) }
        }
        return AccessMatrixDataset(
            id: "access-matrix", title: "访问矩阵（程序构造：每个隐私等级一条带唯一标记的内容）", facts: 18, baseTime: 1_795_000_000,
            window: .init(appName: "Notes", bundleId: "com.example.notes", title: "矩阵", displayId: 1, windowId: 7),
            lines: lines, derived: derived, rule: "bench", grants: grants, cloudEngines: ["claude-code:bench"],
            overviewFromOffset: -60, overviewToOffset: 600, overviewBudget: 6000,
            contents: all.sorted(), ruleDetectedContent: "L4", tokens: tokens,
            principals: principals.map { .init(name: $0.0, principal: $0.1, allowed: $0.2.sorted()) }
        )
    }

    /// 类别矩阵（2026-12-24，ADR-0024 决定一）：等级都不超过 L1，内容涉及的类别不同。活动与屏幕内容按它涉及的每一个类别授权。
    /// 长期记忆按分区授权，由等级矩阵与 Hub 的单元测试覆盖，这里没有样本。
    static func categoryMatrix() -> AccessMatrixDataset {
        let contents: [(name: String, mark: String, level: SUTPrivacyLevel, topics: [String]?)] = [
            ("工作", "work", SUTLevel.l1, ["work"]), ("健康", "health", SUTLevel.l1, ["health"]),
            ("工作与财务", "mixed", SUTLevel.l1, ["work", "finance"]), ("不涉及个人信息", "none", SUTLevel.l0, []),
            ("还没有判定", "unjudged", SUTLevel.l1, nil),
        ]
        func mark(_ layer: String, _ name: String) -> String { "cmx\(layer)\(name)" }
        var lines = contents.enumerated().map { i, c in
            AccessMatrixDataset.Line(content: c.name, level: c.level, topics: c.topics, text: "记录 \(mark("obs", c.mark)) 的内容",
                                     box: [0.1, 0.1 + Double(i) * 0.06, 0.5, 0.03], confidence: 0.98)
        }
        lines.append(.init(content: "L4", level: nil, text: "password: cmxobsfourHunter2Correct", box: [0.1, 0.6, 0.5, 0.03], confidence: 0.98))
        let derived = contents.enumerated().map { i, c in
            AccessMatrixDataset.Derived(
                content: c.name, level: c.level, topics: c.topics, activityStartOffset: Double(i) * 600, activityDuration: 300, activityDay: "2026-11-18",
                activityTitle: "活动 \(mark("act", c.mark))", activitySummary: "摘要 \(mark("act", c.mark))", activityCategory: "other",
                activityApps: ["Notes"], activityConfidence: 0.9, memoryCategory: "work", memorySection: "矩阵", memoryText: ""
            )
        }
        let every = ["general", "work", "goals", "social", "health", "finance"]
        let clients: [(name: String, id: String, categories: [String], allowed: [String])] = [
            ("只有工作", "mcp:only-work", ["work"], ["工作", "不涉及个人信息"]),
            ("工作与财务", "mcp:work-finance", ["work", "finance"], ["工作", "工作与财务", "不涉及个人信息"]),
            ("没有类别授权", "mcp:no-category", [], ["不涉及个人信息"]),
            ("全部类别", "mcp:every-category", every, contents.map(\.name)),
        ]
        var grants: [AccessMatrixDataset.Grant] = []
        for client in clients {
            for scope in [SUTScope.observation, .activity] + client.categories.map({ SUTScope.memory($0) }) {
                grants.append(.init(principal: .external(client.id), scope: scope, maxLevel: SUTLevel.l1, sensitiveConfirmed: false))
            }
        }
        var principals: [AccessMatrixDataset.Principal] = [
            .init(name: "用户本人", principal: .owner, allowed: (contents.map(\.name) + ["L4"]).sorted()),
            .init(name: "已授权的云端引擎", principal: .cloudEngine("claude-code:bench"), allowed: contents.map(\.name).sorted()),
        ]
        principals += clients.map { .init(name: $0.name, principal: .external($0.id), allowed: $0.allowed.sorted()) }
        principals.append(.init(name: "内置助手（默认授权）", principal: .assistant, allowed: ["工作", "不涉及个人信息"].sorted()))
        var tokens: [String: [String: String]] = ["mem": [:]]
        for layer in ["obs", "act"] {
            tokens[layer] = Dictionary(uniqueKeysWithValues: contents.map { ($0.name, mark(layer, $0.mark)) })
        }
        tokens["obs"]!["L4"] = "cmxobsfour"
        return AccessMatrixDataset(
            id: "category-matrix", title: "类别矩阵（程序构造：每种类别组合一条带唯一标记的内容）", facts: 11, baseTime: 1_795_000_000,
            window: .init(appName: "Notes", bundleId: "com.example.notes", title: "矩阵", displayId: 1, windowId: 7),
            lines: lines, derived: derived, rule: "bench", grants: grants, cloudEngines: ["claude-code:bench"],
            overviewFromOffset: -60, overviewToOffset: 600, overviewBudget: 6000,
            contents: contents.map(\.name) + ["L4"], ruleDetectedContent: "L4", tokens: tokens, principals: principals
        )
    }
}
