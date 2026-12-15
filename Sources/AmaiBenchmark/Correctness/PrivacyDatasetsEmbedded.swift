import AmaiPrivacyEval
import Foundation

// 访问矩阵与 E11 开发集原来在 Swift 代码里的定义，原样保留：数据集文件由它导出，等价性测试拿它作对照。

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

    static func privacyClassDev() -> PrivacyClassSet {
        PrivacyClassSet(
            id: "e11-privacy-dev", title: "E11 隐私分类开发集（60 个窗口；虚构内容；等级由 Claude 子代理标注并按 p6 标准重标，未经用户盲标）",
            windows: PrivacyClassDataset.windows(split: .dev).map { w in
                .init(scenario: w.scenario, appName: w.appName, bundleId: w.bundleId, title: w.title, appGold: w.appGold, titleGold: w.titleGold,
                      lines: w.lines.map { .init(gold: $0.gold, reason: $0.reason, text: $0.text) }, repeats: w.repeats)
            }
        )
    }
}
