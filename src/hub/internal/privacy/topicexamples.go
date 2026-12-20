package privacy

import "github.com/Penrose0v0/Amai/src/hub/internal/domain"

// 六个记忆主题各自的 L0–L3 例子（分类标准 p6，2026-12-08 用户修订；p5 时首次补充）。
// 对应 Sources/AmaiCore/PrivacyTopicExamples.swift，逐字节一致（testdata/spec/privacy/strings.json）。
//
// 一份表、三种语言，三处共用，保证说法一致：
//   - 隐私分类的提示词（英文，本包的 StandardDefinitions）；
//   - 记忆生成的系统提示（中文）；
//   - 引导与设置里给用户看的等级说明（按界面语言，在 Client 一侧）。
//
// 主题不决定等级：例子只说明"同一个主题里，透露到什么程度属于哪一级"。健康主题里的"开始每天晨跑"是 L0，
// 工作主题里的机密报价是 L2。等级按合理可预见的伤害及其发生概率划分，信息是否公开不改变等级；
// 姓名、合作者身份、具体的所属机构与研究室默认 L1。
//
// 全部是虚构的例子，不来自任何真实用户的数据。

// Example 是同一个例子的三种语言的说法。
type Example struct {
	ZH string
	EN string
	JA string
}

// Topics 是主题的顺序，与主数据库的分区一致：综合、工作、目标、社交、健康、财务。
var Topics = []string{"general", "work", "goals", "social", "health", "finance"}

// TopicExample 返回某个主题在 L0–L3 的例子；level 不在 0–3、主题不认识时为 false。
func TopicExample(topic string, level domain.PrivacyLevel) (Example, bool) {
	examples, ok := topicExamples[topic]
	if !ok || !level.IsSemantic() {
		return Example{}, false
	}
	return examples[level], true
}

// 每个主题四个例子，依次是 L0、L1、L2、L3。
var topicExamples = map[string][4]Example{
	"general": {
		{
			ZH: "习惯晚上写代码，喜欢手冲咖啡；住在东京",
			EN: "Usually codes at night and likes pour-over coffee; lives in Tokyo",
			JA: "夜にコードを書くことが多く、ハンドドリップのコーヒーが好き。東京に住んでいる",
		},
		{
			ZH: "在 X 大学中村研究室读博；个人邮箱与手机号",
			EN: "A PhD student in the Nakamura Lab at University X; personal email address and phone number",
			JA: "X 大学の中村研究室で博士課程に在籍。個人のメールアドレスと電話番号",
		},
		{
			ZH: "住在世田谷区的一间公寓，正在照顾住院的父亲",
			EN: "Lives in an apartment in Setagaya and is caring for a hospitalised father",
			JA: "世田谷区のアパートに住み、入院中の父親の世話をしている",
		},
		{
			ZH: "在写私人日记，记录自己和焦虑相处的经历",
			EN: "Keeps a private diary about living with anxiety",
			JA: "不安との付き合い方をつづった私的な日記を書いている",
		},
	},
	"work": {
		{
			ZH: "本周在重构 Amai 的存储层；研究方向是人机交互",
			EN: "Refactoring Amai's storage layer this week; works on human–computer interaction",
			JA: "今週は Amai のストレージ層をリファクタリング中。研究分野はヒューマンコンピュータインタラクション",
		},
		{
			ZH: "和森爱子合写一篇 CHI 论文；组会上讨论的具体内容",
			EN: "Co-writing a CHI paper with Aiko Mori; what was discussed at the lab meeting",
			JA: "森愛子さんと CHI の論文を共同で執筆中。ゼミで話し合った具体的な内容",
		},
		{
			ZH: "给客户的合同报价是 300 万日元，属于内部信息",
			EN: "The contract quote to the client is 3 million yen and is internal only",
			JA: "顧客への契約見積もりは 300 万円で、社外秘",
		},
		{
			ZH: "与前雇主的劳动仲裁进入了开庭阶段",
			EN: "The labour arbitration against a former employer has reached the hearing stage",
			JA: "前の雇用主との労働審判が審理の段階に入った",
		},
	},
	"goals": {
		{
			ZH: "计划年底前读完 12 本书，下个月开始学法语",
			EN: "Plans to read 12 books by the end of the year and to start learning French next month",
			JA: "年末までに本を 12 冊読み、来月からフランス語を始める予定",
		},
		{
			ZH: "目标是三个月内减重 5 公斤；和李明约好每周六一起练口语",
			EN: "Aims to lose 5 kg in three months; agreed with Li Ming to practise speaking together every Saturday",
			JA: "3 か月で 5 キロ減らすのが目標。李明さんと毎週土曜に会話の練習をする約束をした",
		},
		{
			ZH: "打算明年辞职创业，还没告诉公司",
			EN: "Plans to quit next year to start a company and has not told the employer yet",
			JA: "来年退職して起業するつもりで、会社にはまだ伝えていない",
		},
		{
			ZH: "打算在年内和配偶办理离婚",
			EN: "Intends to file for divorce within the year",
			JA: "年内に配偶者と離婚の手続きをするつもり",
		},
	},
	"social": {
		{
			ZH: "喜欢小范围的聚会，周末常和朋友打羽毛球",
			EN: "Prefers small gatherings and often plays badminton with friends at weekends",
			JA: "少人数の集まりが好きで、週末はよく友人とバドミントンをする",
		},
		{
			ZH: "王芳是 X 公司的设计总监；周五和李明一起吃午饭",
			EN: "Wang Fang is the design director at Company X; lunch with Li Ming on Friday",
			JA: "王芳さんは X 社のデザインディレクター。金曜に李明さんとランチ",
		},
		{
			ZH: "李明正在找新工作，最近和恋人分手了",
			EN: "Li Ming is looking for a new job and recently went through a breakup",
			JA: "李明さんは転職活動中で、最近恋人と別れた",
		},
		{
			ZH: "李明在接受心理咨询",
			EN: "Li Ming is seeing a therapist",
			JA: "李明さんはカウンセリングを受けている",
		},
	},
	"health": {
		{
			ZH: "开始每天晨跑，一般 12 点前睡觉",
			EN: "Started running every morning; usually asleep before midnight",
			JA: "毎朝ジョギングを始めた。たいてい 0 時前に寝る",
		},
		{
			ZH: "这几天有点累，昨晚只睡了 6 小时；感冒请了一天假",
			EN: "Feeling tired lately and slept only 6 hours last night; took a day off with a cold",
			JA: "最近疲れ気味で、昨夜は 6 時間しか眠れなかった。風邪で 1 日休んだ",
		},
		{
			ZH: "体检血压 150/95，开始服用降压药",
			EN: "Blood pressure was 150/95 at the checkup; started on blood pressure medication",
			JA: "健康診断で血圧が 150/95 だった。降圧薬を飲み始めた",
		},
		{
			ZH: "因抑郁症定期去精神科复诊",
			EN: "Sees a psychiatrist regularly for depression",
			JA: "うつ病で精神科に定期的に通院している",
		},
	},
	"finance": {
		{
			ZH: "在比较两款相机；订阅了 Netflix",
			EN: "Comparing two cameras; subscribes to Netflix",
			JA: "カメラ 2 機種を比較している。Netflix を契約している",
		},
		{
			ZH: "上个月在京东买了一台显示器；用 X 银行的网上银行",
			EN: "Bought a monitor on JD.com last month; banks online with Bank X",
			JA: "先月 JD.com でモニターを買った。X 銀行のネットバンキングを使っている",
		},
		{
			ZH: "储蓄账户余额 320 万日元，月薪 45 万日元",
			EN: "Savings account balance of 3.2 million yen; monthly salary of 450,000 yen",
			JA: "普通預金の残高は 320 万円、月給は 45 万円",
		},
		{
			ZH: "因欠款被起诉，正在准备申请个人破产",
			EN: "Being sued over a debt and preparing to file for personal bankruptcy",
			JA: "借金で訴えられ、自己破産の申し立てを準備している",
		},
	},
}
