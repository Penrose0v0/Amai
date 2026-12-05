import AmaiCore
import Foundation

/// `MemoryWriter` 的全部阈值、上限与取值范围，集中在一处便于评测之后调整。
///
/// 分两类：
/// - **沿用**：原样取自旧记忆层（`AmaiMemory`，重构后移除），逐条注明出处。旧实现里这些值已经用了一段时间，
///   但它们是在"每天整理一次、按分区成批改写"的流程下定的；搬到"每次写入单独校验"之后是否仍然合适，同样要看评测。
/// - **新定**：这次新加的规则，没有任何评测依据，一律是**初值，待评测**（方案 §11 E8 的影子运行）。
///
/// 这里只有数值。判定逻辑在 `MemoryText`（文字度量与措辞模式）与 `MemoryWriter`（每条规则的检查顺序与拒绝说明）。
public struct MemoryPolicy: Sendable, Equatable {
    // MARK: 沿用旧实现

    /// 一条记忆的文字上限（字符）。出处：`MemoryItems.maxTextLength`（docs/memory.md §5.3"每条最多 160 字"）。
    /// 旧实现是悄悄截断；这里改为拒绝并说明上限：被截掉的后半句往往正是关键细节，模型应当自己决定怎么缩短。
    public var maxMemoryTextLength = 160
    /// 每个小节（Work 为每个项目）有效条目的上限。出处：`CategoryUpdater.maxItemsPerSection`（docs/memory.md §4.2 第 8 条）。
    public var maxItemsPerSection = 40
    /// 一次运行最多新建几个 Work 项目。出处：`Consolidator.Options.maxNewProjectsPerDay`。
    /// 旧实现按"每天"计，新流程一天有多次运行；这里按"每次运行"计，实际上比旧规则宽，待评测。
    public var maxNewProjectsPerRun = 3
    /// Work 项目名的长度上限（字符）。出处：`Consolidator.projectName`（旧实现截断，这里拒绝）。
    public var maxProjectNameLength = 40
    /// 防大量丢失：某个分区已有不少于 `lossGuardMinimumItems` 条有效记忆时，一次运行撤下 / 合并掉之后剩下的不得少于这个比例。
    /// 出处：`CategoryUpdater.minRetainedFraction` 与 `apply` 末尾的判定（docs/memory.md §5.3"防大量丢失"）。
    /// 旧实现是整批回滚；逐条写入没有"批"，这里改为：会越过界限的那一次撤下 / 合并被拒绝，此前已生效的保留。
    public var minRetainedFraction = 0.5
    public var lossGuardMinimumItems = 4
    /// 两段文字互相覆盖都达到这个比例视为同一条记忆。出处：`CategoryUpdater.duplicateElsewhere`（跨分区重复，docs/memory.md §5.3）。
    /// 同分区的近似重复沿用同一个度量与同一个值——这是把旧阈值用在了旧实现没有覆盖的地方，属于新定，待评测。
    public var duplicateCoverage = 0.8

    // MARK: 新定（初值，待评测）

    /// 一次运行撤下 / 合并掉的记忆总数上限（各分区合计）。比例规则管不到条目很少或很多的分区，这是绝对值的兜底。
    public var maxRemovalsPerRun = 20
    /// 活动标题与摘要的长度上限（字符）。旧抽取提示词要求标题"20 字以内"、摘要"1 到 2 句"，没有代码上限；
    /// 新提示词要求摘要保留名称、数字、期限等细节，所以上限放宽。
    public var maxActivityTitleLength = 80
    public var maxActivitySummaryLength = 600
    /// 活动的时间范围可以早于本次运行的开始多久：让"在这段时间之前开始、现在还在继续"的活动可以被延续，
    /// 同时不让一次运行改写很久以前的活动。
    public var activityLookback: TimeInterval = 12 * 3600
    /// 新活动与某条已有活动的重叠时长，占两者中较短一方的比例达到这个值时拒绝（应当更新已有的那条）。
    public var activityOverlapFraction = 0.5
    /// 照抄判定：文字里"与证据原文逐字相同、连续不少于 `verbatimRunLength` 个字符"的部分占全文的比例达到 `verbatimFraction` 时拒绝。
    /// 文字短于 `verbatimMinimumLength` 时不检查：一个名称、一个期限、一句结论与原文相同是正常的。
    /// 12 个字符大致是中文的一个短句、英文的两三个词；0.7 留出了"引用一个关键短语、其余自己概括"的余地。
    public var verbatimRunLength = 12
    public var verbatimFraction = 0.7
    public var verbatimMinimumLength = 40
    /// 模型可以声明的等级范围：L0–L3。L4（只在本地检测、任何 Agent 都读不到）不由模型声明。
    public var declarableLevels = 0...3
    /// `classify_content` 一次调用最多处理的条数；更多的分批调用。
    public var maxClassificationsPerCall = 50

    // 人物档案（ADR-0016）。**初值，待评测。**
    /// 名称与每个别名的最大长度（字符）。
    public var maxPersonNameLength = 60
    /// 一次调用最多给出的别名数。
    public var maxPersonAliasesPerCall = 8
    /// 每个属性（关系、机构、职务、所在地、备注）的最大长度。
    public var maxPersonAttributeLength = 80
    /// 一次运行最多新建的人物数：防止模型把屏幕上出现的每个名字都建成档案。"识别人物"运行另给上限。
    public var maxNewPeoplePerRun = 8
    /// 合并建议的理由的最大长度。
    public var maxMergeReasonLength = 200
    /// `link_person_memory` 一次最多关联的记忆数。
    public var maxPersonLinksPerCall = 20

    public init() {}
}

/// 长期记忆的分区与各自的推荐小节。
///
/// 出处：`MemorySchema`（Schema v1，ADR-0006）的 `generalSectionList`、`goalsSectionList`、`healthSectionList`、
/// `financeSectionList`，键与三种语言的名称原样搬来。Work 没有固定小节，按项目分节（`CategoryPolicy.policy(for: .work)`）。
/// Social 是新分区（方案 §7 D9），它的小节是这次新定的，**初值，待评测**。
public enum MemorySections {
    public struct Section: Sendable, Equatable {
        /// 稳定的键，不随语言变化。
        public let key: String
        let names: [String]

        init(_ key: String, _ zh: String, _ en: String, _ ja: String) {
            self.key = key
            self.names = [zh, en, ja]
        }

        public func name(_ language: MemoryLanguage) -> String { language.pick(names[0], names[1], names[2]) }

        /// 三种语言的名称（去掉相同的写法）。
        var allNames: [String] {
            var seen = Set<String>()
            return names.filter { seen.insert($0).inserted }
        }

        /// 模型写的小节名是否指这个小节：任一语言的名称或键，忽略首尾空白、`#` 与大小写。
        func matches(_ raw: String) -> Bool {
            let wanted = MemorySections.clean(raw).lowercased()
            return wanted == key || names.contains { $0.lowercased() == wanted }
        }
    }

    /// 与 `AmaiDatabase.memoryCategories` 相同的六个分区。
    public static let categories = ["general", "work", "goals", "social", "health", "finance"]

    /// 参与"跨分区重复"检查的分区。出处：`Consolidator.dailyCategories`（Health、Finance、Work、Goals），加上新分区 Social。
    /// General 是汇总，可以与各分区的内容相近，不在其中（docs/memory.md §5.3）。
    static let topicalCategories: Set<String> = ["work", "goals", "social", "health", "finance"]


    static let general: [Section] = [
        Section("basics", "基本信息", "Basic information", "基本情報"),
        Section("education", "教育背景", "Education", "学歴"),
        Section("preferences", "个人偏好", "Preferences", "好み"),
        Section("status", "当前状态", "Current status", "現在の状況"),
        Section("work", "工作概况", "Work overview", "仕事の概要"),
        Section("health", "健康概况", "Health overview", "健康の概要"),
        Section("finance", "财务概况", "Finance overview", "財務の概要"),
        Section("goals", "目标概况", "Goals overview", "目標の概要"),
        Section("relationships", "重要关系", "Key relationships", "大切な人間関係"),
        Section("other", "其他", "Other", "その他"),
    ]
    static let goals: [Section] = [
        Section("long-term", "长期目标", "Long-term goals", "長期目標"),
        Section("plans", "计划", "Plans", "計画"),
        Section("done", "已完成", "Completed", "達成済み"),
        Section("decisions", "决策", "Decisions", "決定"),
    ]
    static let health: [Section] = [
        Section("metrics", "基本指标", "Basic metrics", "基本指標"),
        Section("concerns", "健康关注", "Health concerns", "気になること"),
        Section("exercise-diet", "运动与饮食", "Exercise and diet", "運動と食事"),
        Section("changes", "重要变化", "Notable changes", "大きな変化"),
        Section("diagnoses", "医学诊断", "Medical diagnoses", "医師の診断"),
    ]
    static let finance: [Section] = [
        Section("income", "收入", "Income", "収入"),
        Section("expenses", "支出", "Expenses", "支出"),
        Section("assets", "资产", "Assets", "資産"),
        Section("investments", "投资", "Investments", "投資"),
        Section("decisions", "财务决策", "Financial decisions", "お金の決定"),
    ]
    /// 新定（初值，待评测）：D9 定下的三类内容各一个小节。
    static let social: [Section] = [
        Section("relationships", "关系", "Relationships", "人間関係"),
        Section("conversations", "重要交流", "Key conversations", "重要なやりとり"),
        Section("commitments", "约定", "Commitments", "約束"),
    ]

    /// 一个分区的推荐小节；Work 返回 nil（按项目分节）。
    static func list(for category: String) -> [Section]? {
        switch category {
        case "general": general
        case "goals": goals
        case "health": health
        case "finance": finance
        case "social": social
        default: nil
        }
    }

    /// 给模型看的小节清单（当前记忆语言）。
    public static func names(for category: String, language: MemoryLanguage) -> [String]? {
        list(for: category)?.map { $0.name(language) }
    }

    /// 旧实现的"变更记录"小节（`MemorySchema.historySection`）。新库用 `memory_revision` 留历史，不再有这个小节；
    /// 名称保留为不可用，免得模型把它当成一个项目或小节来写。
    static let historyNames: Set<String> = ["变更记录", "Change history", "変更履歴"]

    /// 去掉首尾的空白与 Markdown 标题符号。出处：`CategoryUpdater.validSection`、`Consolidator.projectName`。
    static func clean(_ raw: String) -> String {
        raw.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "#")))
    }
}
