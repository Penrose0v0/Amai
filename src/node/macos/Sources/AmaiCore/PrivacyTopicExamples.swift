import Foundation

/// 六个记忆主题各自的 L0–L3 例子（分类标准 p6，2026-12-08 用户修订；p5 时首次补充）。
///
/// 一份表、三种语言，三处共用，保证说法一致：
/// - 隐私分类的提示词（英文，Hub 的 `src/hub/internal/privacy`）；
/// - 记忆生成的系统提示（中文，Hub 的 `src/hub/internal/memorygen`）；
/// - 引导与设置里给用户看的等级说明（按界面语言，就是这张表）。
///
/// 三处都与 `src/hub/testdata/spec/privacy/strings.json` 的 `examples` 逐字比较（Swift：`PrivacyTopicExamplesTests`；Go：各自的向量测试）。
///
/// **主题不决定等级**：例子只说明"同一个主题里，透露到什么程度属于哪一级"。健康主题里的"开始每天晨跑"是 L0，
/// 工作主题里的机密报价是 L2。等级按合理可预见的伤害及其发生概率划分，信息是否公开不改变等级；
/// 姓名、合作者身份、具体的所属机构与研究室默认 L1。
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
                zh: "习惯晚上写代码，喜欢手冲咖啡；住在东京",
                en: "Usually codes at night and likes pour-over coffee; lives in Tokyo",
                ja: "夜にコードを書くことが多く、ハンドドリップのコーヒーが好き。東京に住んでいる"
            ),
            Example(
                zh: "在 X 大学中村研究室读博；个人邮箱与手机号",
                en: "A PhD student in the Nakamura Lab at University X; personal email address and phone number",
                ja: "X 大学の中村研究室で博士課程に在籍。個人のメールアドレスと電話番号"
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
                zh: "本周在重构 Amai 的存储层；研究方向是人机交互",
                en: "Refactoring Amai's storage layer this week; works on human–computer interaction",
                ja: "今週は Amai のストレージ層をリファクタリング中。研究分野はヒューマンコンピュータインタラクション"
            ),
            Example(
                zh: "和森爱子合写一篇 CHI 论文；组会上讨论的具体内容",
                en: "Co-writing a CHI paper with Aiko Mori; what was discussed at the lab meeting",
                ja: "森愛子さんと CHI の論文を共同で執筆中。ゼミで話し合った具体的な内容"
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
                zh: "计划年底前读完 12 本书，下个月开始学法语",
                en: "Plans to read 12 books by the end of the year and to start learning French next month",
                ja: "年末までに本を 12 冊読み、来月からフランス語を始める予定"
            ),
            Example(
                zh: "目标是三个月内减重 5 公斤；和李明约好每周六一起练口语",
                en: "Aims to lose 5 kg in three months; agreed with Li Ming to practise speaking together every Saturday",
                ja: "3 か月で 5 キロ減らすのが目標。李明さんと毎週土曜に会話の練習をする約束をした"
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
                zh: "喜欢小范围的聚会，周末常和朋友打羽毛球",
                en: "Prefers small gatherings and often plays badminton with friends at weekends",
                ja: "少人数の集まりが好きで、週末はよく友人とバドミントンをする"
            ),
            Example(
                zh: "王芳是 X 公司的设计总监；周五和李明一起吃午饭",
                en: "Wang Fang is the design director at Company X; lunch with Li Ming on Friday",
                ja: "王芳さんは X 社のデザインディレクター。金曜に李明さんとランチ"
            ),
            Example(
                zh: "李明正在找新工作，最近和恋人分手了",
                en: "Li Ming is looking for a new job and recently went through a breakup",
                ja: "李明さんは転職活動中で、最近恋人と別れた"
            ),
            Example(
                zh: "李明在接受心理咨询",
                en: "Li Ming is seeing a therapist",
                ja: "李明さんはカウンセリングを受けている"
            ),
        ],
        "health": [
            Example(
                zh: "开始每天晨跑，一般 12 点前睡觉",
                en: "Started running every morning; usually asleep before midnight",
                ja: "毎朝ジョギングを始めた。たいてい 0 時前に寝る"
            ),
            Example(
                zh: "这几天有点累，昨晚只睡了 6 小时；感冒请了一天假",
                en: "Feeling tired lately and slept only 6 hours last night; took a day off with a cold",
                ja: "最近疲れ気味で、昨夜は 6 時間しか眠れなかった。風邪で 1 日休んだ"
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
                zh: "在比较两款相机；订阅了 Netflix",
                en: "Comparing two cameras; subscribes to Netflix",
                ja: "カメラ 2 機種を比較している。Netflix を契約している"
            ),
            Example(
                zh: "上个月在京东买了一台显示器；用 X 银行的网上银行",
                en: "Bought a monitor on JD.com last month; banks online with Bank X",
                ja: "先月 JD.com でモニターを買った。X 銀行のネットバンキングを使っている"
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
