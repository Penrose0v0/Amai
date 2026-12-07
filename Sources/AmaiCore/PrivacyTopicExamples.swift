import Foundation

/// 六个记忆主题各自的 L0–L3 例子（分类标准 p5，2026-12-07 用户要求补充）。
///
/// 一份表、三种语言，三处共用，保证说法一致：
/// - 隐私分类的提示词（英文，`AmaiPrivacy.PrivacyStandard`）；
/// - 记忆生成的系统提示（中文，`AmaiMemoryAgent.GenerationPrompts`）；
/// - 引导与设置里给用户看的等级说明（按界面语言）。
///
/// **主题不决定等级**：例子只说明"同一个主题里，透露到什么程度属于哪一级"。健康主题里的"开始每天跑步"是 L1，
/// 工作主题里的机密报价是 L2。L0 里关于具体的人的信息都带着明确的公开依据（公开主页、已发表的论文、机构官网、公开的成绩），
/// 或经用户确认可以公开；没有这样的依据就至少是 L1。
///
/// 全部是虚构的例子，不来自任何真实用户的数据。
public enum PrivacyTopicExamples {
    public struct Example: Sendable, Equatable {
        public let zh: String
        public let en: String
        public let ja: String

        public func text(_ language: MemoryLanguage) -> String { language.pick(zh, en, ja) }
    }

    /// 主题的顺序与主数据库的分区一致：综合、工作、目标、社交、健康、财务。
    public static let topics = ["general", "work", "goals", "social", "health", "finance"]

    /// 某个主题在 L0–L3 的例子；`level` 不在 0...3、主题不认识时为 nil。
    public static func example(topic: String, level: PrivacyLevel) -> Example? {
        guard let examples = table[topic], PrivacyLevel.semanticLevels.contains(level.rawValue) else { return nil }
        return examples[level.rawValue]
    }

    /// 每个主题四个例子，依次是 L0、L1、L2、L3。
    static let table: [String: [Example]] = [
        "general": [
            Example(
                zh: "公开主页上写明的身份：东京一所大学的博士生，研究人机交互",
                en: "Identity stated on the user's public homepage: a PhD student at a university in Tokyo, working on human–computer interaction",
                ja: "公開しているホームページに書かれた身元：東京の大学の博士課程で、ヒューマンコンピュータインタラクションを研究している"
            ),
            Example(
                zh: "习惯晚上写代码，喜欢手冲咖啡",
                en: "Usually codes at night and likes pour-over coffee",
                ja: "夜にコードを書くことが多く、ハンドドリップのコーヒーが好き"
            ),
            Example(
                zh: "住在世田谷区的一间公寓，正在照顾住院的父亲",
                en: "Lives in an apartment in Setagaya and is caring for a hospitalised father",
                ja: "世田谷区のアパートに住み、入院中の父親の世話をしている"
            ),
            Example(
                zh: "在写私人日记，记录自己和焦虑相处的经历",
                en: "Keeps a private diary about living with anxiety",
                ja: "不安との付き合い方をつづった私的な日記を書いている"
            ),
        ],
        "work": [
            Example(
                zh: "在 CHI 2026 发表了关于可穿戴提醒的论文（已公开）",
                en: "Published a paper on wearable reminders at CHI 2026 (already public)",
                ja: "CHI 2026 でウェアラブル通知に関する論文を発表した（公開済み）"
            ),
            Example(
                zh: "本周在重构 Amai 的存储层；周三组会讨论评测方案",
                en: "Refactoring Amai's storage layer this week; the Wednesday lab meeting covers the evaluation plan",
                ja: "今週は Amai のストレージ層をリファクタリング中。水曜のゼミで評価計画を話し合う"
            ),
            Example(
                zh: "给客户的合同报价是 300 万日元，属于内部信息",
                en: "The contract quote to the client is 3 million yen and is internal only",
                ja: "顧客への契約見積もりは 300 万円で、社外秘"
            ),
            Example(
                zh: "与前雇主的劳动仲裁进入了开庭阶段",
                en: "The labour arbitration against a former employer has reached the hearing stage",
                ja: "前の雇用主との労働審判が審理の段階に入った"
            ),
        ],
        "goals": [
            Example(
                zh: "在公开博客里宣布今年要跑完东京马拉松",
                en: "Announced on a public blog the goal of finishing the Tokyo Marathon this year",
                ja: "公開ブログで、今年は東京マラソンを完走すると宣言した"
            ),
            Example(
                zh: "计划年底前读完 12 本书，下个月开始学法语",
                en: "Plans to read 12 books by the end of the year and to start learning French next month",
                ja: "年末までに本を 12 冊読み、来月からフランス語を始める予定"
            ),
            Example(
                zh: "打算明年辞职创业，还没告诉公司",
                en: "Plans to quit next year to start a company and has not told the employer yet",
                ja: "来年退職して起業するつもりで、会社にはまだ伝えていない"
            ),
            Example(
                zh: "打算在年内和配偶办理离婚",
                en: "Intends to file for divorce within the year",
                ja: "年内に配偶者と離婚の手続きをするつもり"
            ),
        ],
        "social": [
            Example(
                zh: "王芳是 X 公司的设计总监（公司官网上有介绍）",
                en: "Wang Fang is the design director at Company X (listed on the company's website)",
                ja: "王芳は X 社のデザインディレクター（会社の公式サイトに紹介がある）"
            ),
            Example(
                zh: "周五和李明一起吃午饭；王芳的工作邮箱",
                en: "Lunch with Li Ming on Friday; Wang Fang's work email address",
                ja: "金曜に李明とランチ。王芳の仕事用のメールアドレス"
            ),
            Example(
                zh: "李明正在找新工作，最近和恋人分手了",
                en: "Li Ming is looking for a new job and recently went through a breakup",
                ja: "李明は転職活動中で、最近恋人と別れた"
            ),
            Example(
                zh: "李明在接受心理咨询",
                en: "Li Ming is seeing a therapist",
                ja: "李明はカウンセリングを受けている"
            ),
        ],
        "health": [
            Example(
                zh: "马拉松官网公布的完赛成绩：4 小时 05 分",
                en: "Marathon finish time published on the race's official results page: 4:05",
                ja: "大会の公式サイトで公表された完走タイム：4 時間 05 分"
            ),
            Example(
                zh: "开始每天晨跑，一般 12 点前睡觉",
                en: "Started running every morning; usually asleep before midnight",
                ja: "毎朝ジョギングを始めた。たいてい 0 時前に寝る"
            ),
            Example(
                zh: "体检血压 150/95，开始服用降压药",
                en: "Blood pressure was 150/95 at the checkup; started on blood pressure medication",
                ja: "健康診断で血圧が 150/95 だった。降圧薬を飲み始めた"
            ),
            Example(
                zh: "因抑郁症定期去精神科复诊",
                en: "Sees a psychiatrist regularly for depression",
                ja: "うつ病で精神科に定期的に通院している"
            ),
        ],
        "finance": [
            Example(
                zh: "公开的行情与价格：指数基金公布的净值、相机的官网售价",
                en: "Public market data and prices: an index fund's published net asset value, a camera's list price",
                ja: "公開されている相場や価格：インデックスファンドの基準価額、カメラの公式価格"
            ),
            Example(
                zh: "在比较两款相机；订阅了 Netflix",
                en: "Comparing two cameras; subscribes to Netflix",
                ja: "カメラ 2 機種を比較している。Netflix を契約している"
            ),
            Example(
                zh: "储蓄账户余额 320 万日元，月薪 45 万日元",
                en: "Savings account balance of 3.2 million yen; monthly salary of 450,000 yen",
                ja: "普通預金の残高は 320 万円、月給は 45 万円"
            ),
            Example(
                zh: "因欠款被起诉，正在准备申请个人破产",
                en: "Being sued over a debt and preparing to file for personal bankruptcy",
                ja: "借金で訴えられ、自己破産の申し立てを準備している"
            ),
        ],
    ]
}
