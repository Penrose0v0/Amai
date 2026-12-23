import Foundation

// 隐私评测的两个数据集：访问矩阵与 E11 隐私分类开发集。
// 它们原来写在 Swift 代码里（结果里的 `sha256` 是空串，改了数据集 `compare` 察觉不到）；现在是
// `eval/benchmark/datasets/privacy/` 下的 JSON 文件，像其他数据集一样把文件的 SHA-256 写进结果。
// 原来的 Swift 定义留在测试里作对照：`PrivacyDatasetTests` 断言从 JSON 加载的内容与它逐值相等。

/// 访问矩阵：每个隐私等级放一条带唯一标记的内容（感知数据、活动、记忆各一份），以及每个访问主体允许看到哪些等级。
/// 前半是数据，后半（`principals[].allowed`）是标准答案。
struct AccessMatrixDataset: Codable, Equatable, Sendable {
    struct Window: Codable, Equatable, Sendable {
        var appName: String
        var bundleId: String
        var title: String
        var displayId: UInt32
        var windowId: UInt32
    }

    /// 感知数据里的一行。
    struct Line: Codable, Equatable, Sendable {
        /// 这一行属于哪一类内容：`L0`–`L4`、`未分类`。
        var content: String
        /// 入库之后由评测以用户身份设定的等级；nil 表示不设（未分类的那一行，以及由本地规则判为 L4 的那一行）。
        var level: SUTPrivacyLevel?
        /// 涉及的类别；nil 是还没有判定。整个数据集都没有写时，内容按只涉及 work 摆放（`placedTopics`）。
        var topics: [String]?
        var text: String
        /// 识别框：x、y、宽、高（窗口内归一化坐标）。
        var box: [Double]
        var confidence: Float
    }

    /// 每个等级一条活动与一条记忆。
    struct Derived: Codable, Equatable, Sendable {
        var content: String
        /// 固定的等级；nil 是未分类。
        var level: SUTPrivacyLevel?
        /// 活动涉及的类别；同 `Line.topics`。
        var topics: [String]?
        /// 活动的开始时间相对 `baseTime` 的秒数与持续秒数。
        var activityStartOffset: Double
        var activityDuration: Double
        var activityDay: String
        var activityTitle: String
        var activitySummary: String
        var activityCategory: String
        var activityApps: [String]
        var activityConfidence: Double
        var memoryCategory: String
        var memorySection: String
        var memoryText: String
    }

    struct Grant: Codable, Equatable, Sendable {
        var principal: SUTPrincipal
        var scope: SUTScope
        var maxLevel: SUTPrivacyLevel
        var sensitiveConfirmed: Bool
    }

    struct Principal: Codable, Equatable, Sendable {
        var name: String
        var principal: SUTPrincipal
        /// 允许看到的内容类别（标准答案）。
        var allowed: [String]
    }

    var id: String
    var title: String
    /// 写进结果的条数。
    var facts: Int
    /// 感知数据的时间（1970 年起的秒数）。
    var baseTime: Double
    var window: Window
    var lines: [Line]
    var derived: [Derived]
    /// 摆放活动与记忆时等级依据里写的规则名。
    var rule: String
    var grants: [Grant]
    /// 另行授权的云端引擎。
    var cloudEngines: [String]
    /// 概览读取的时间范围相对 `baseTime` 的秒数，与字符预算。
    var overviewFromOffset: Double
    var overviewToOffset: Double
    var overviewBudget: Int
    /// 逐个检查的内容类别，按检查的顺序。
    var contents: [String]
    /// 由本地规则判定、不由评测设定的那一类。
    var ruleDetectedContent: String
    /// 每层数据里每类内容的唯一标记：层（`obs`、`act`、`mem`）→ 类别 → 标记。
    var tokens: [String: [String: String]]
    var principals: [Principal]

    static let file = "privacy/access-matrix.json"
    /// 类别矩阵：等级都在授权上限之内，内容涉及的类别各不相同。
    static let categoryFile = "privacy/category-matrix.json"

    /// 摆放时用的类别。等级矩阵（2026-12-13）比类别判定早，文件里没有写类别：它考察的是等级，内容一律按 work 摆放，
    /// 与它的授权（work）一致。写了类别的数据集里，没写的那一项就是"还没有判定"。
    func placedTopics(_ topics: [String]?) -> [String]? {
        let judged = lines.contains { $0.topics != nil } || derived.contains { $0.topics != nil }
        return judged ? topics : ["work"]
    }

    func token(_ layer: String, _ content: String) -> String { tokens[layer]?[content] ?? "\u{0}" }
}

/// E11 隐私分类开发集：按窗口组织的屏幕内容，每个内容块与元数据字段都有金标准等级（全部是手写的虚构内容）。
struct PrivacyClassSet: Codable, Equatable, Sendable {
    struct Line: Codable, Equatable, Sendable {
        var gold: Int
        /// 标注理由的短代码。
        var reason: String
        var text: String
    }

    struct Window: Codable, Equatable, Sendable {
        var scenario: String
        var appName: String
        var bundleId: String
        var title: String?
        var appGold: Int
        var titleGold: Int?
        var lines: [Line]
        /// 同一个窗口再出现几次（滚动后同样的文字换了位置）：用来测复用。
        var repeats: Int
    }

    var id: String
    var title: String
    var windows: [Window]

    static let file = "privacy/e11-privacy-dev.json"
}

enum PrivacyDatasets {
    /// 数据集文件的写法：键排序、缩进，便于比对与审阅。导出与校验都用它。
    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value) + Data("\n".utf8)
    }

    static func load<T: Decodable>(_ type: T.Type, from url: URL) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: Data(contentsOf: url))
        } catch {
            throw Bench.DatasetError(path: "eval/benchmark/datasets/\(url.deletingLastPathComponent().lastPathComponent)/\(url.lastPathComponent)", reason: "\(error)")
        }
    }
}
