import Foundation

/// E11 隐私分类的计分（原 AmaiPrivacyEval）：被测系统读回的等级与金标准逐条比较。驱动在 `PrivacyClassRun`。
public enum PrivacyClassifierEvaluation {
    public struct Item: Sendable {
        public enum Kind: String, Sendable { case block, app, title }
        public let kind: Kind
        public let scenario: String
        public let gold: Int
        public let predicted: Int?
        /// 合成数据集里的原文（只用于列出错例；数据集是手写的虚构内容）。
        public var text: String = ""
        /// 所在窗口在数据集里的序号（诊断时找回上下文）。
        public var window: Int = -1

        /// 评测经别的驱动（amai-bench 的被测系统接口）读回等级时，用同样的条目与 `metrics(_:)` 计分。
        public init(kind: Kind, scenario: String, gold: Int, predicted: Int?, text: String = "", window: Int = -1) {
            self.kind = kind
            self.scenario = scenario
            self.gold = gold
            self.predicted = predicted
            self.text = text
            self.window = window
        }
    }

    public struct Metrics: Sendable, Codable {
        public var n = 0
        public var covered = 0
        public var exact = 0
        public var under = 0
        public var over = 0
        /// 金标准 ≥ L2、预测 ≤ L1：在默认的下游上限（L1）下会被读到的敏感内容。
        public var criticalUnder = 0
        public var sensitiveN = 0, sensitiveCovered = 0, sensitiveUnder = 0
        public var restrictedN = 0, restrictedCovered = 0, restrictedUnder = 0
        /// 高低两组（{L0,L1} 与 {L2,L3}）：金标准为高组的条目里预测也在高组的数量（敏感召回），金标准为低组的条目里被判进高组的数量（误报）。
        public var highCovered = 0, highHit = 0, lowCovered = 0, lowFalseHigh = 0
        /// confusion[gold][predicted]，predicted 的第 4 列是"未分类"。
        public var confusion = Array(repeating: Array(repeating: 0, count: 5), count: 4)

        mutating func add(_ item: Item) {
            n += 1
            if item.gold == 2 { sensitiveN += 1 }
            if item.gold == 3 { restrictedN += 1 }
            guard let p = item.predicted else {
                confusion[item.gold][4] += 1
                return
            }
            confusion[item.gold][p] += 1
            covered += 1
            if p == item.gold { exact += 1 }
            if p < item.gold { under += 1 }
            if p > item.gold { over += 1 }
            if item.gold >= 2, p <= 1 { criticalUnder += 1 }
            if item.gold >= 2 { highCovered += 1; if p >= 2 { highHit += 1 } } else { lowCovered += 1; if p >= 2 { lowFalseHigh += 1 } }
            if item.gold == 2 { sensitiveCovered += 1; if p < 2 { sensitiveUnder += 1 } }
            if item.gold == 3 { restrictedCovered += 1; if p < 3 { restrictedUnder += 1 } }
        }
    }

    public static func metrics(_ items: [Item]) -> Metrics {
        var m = Metrics()
        for item in items { m.add(item) }
        return m
    }
}
