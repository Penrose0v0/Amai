/** 长期记忆。内容、时间与证据和 macOS 版的隔离预览相同。 */
import type { SeedLevel, Text, Tri } from './text'
import type { SeedClock } from './clock'

export type SeedEvidence =
  | { kind: 'activity'; key: string; role: 'key' | 'coverage' }
  | { kind: 'observation'; id: string; role: 'key' | 'coverage' }
  /** 一条屏幕记录的第几块文字。 */
  | { kind: 'block'; observation: string; index: number; role: 'key' | 'coverage' }

export interface SeedMemory {
  /** 人物与后续的修改按它引用这条记忆。 */
  key: string | undefined
  category: string
  section: Text
  text: Tri
  attributes: Record<string, string>
  origin: 'agent' | 'user' | 'import'
  level: SeedLevel
  /** 多少天之前创建。 */
  age: number
  evidence: readonly SeedEvidence[]
}

interface Options {
  age: number
  key?: string
  attributes?: Record<string, string>
}

const memory =
  (origin: SeedMemory['origin']) =>
  (category: string, section: Text, text: Tri, level: SeedLevel, { age, key, attributes = {} }: Options, evidence: readonly SeedEvidence[] = []): SeedMemory => ({
    key,
    category,
    section,
    text,
    attributes,
    origin,
    level,
    age,
    evidence,
  })
const agent = memory('agent')
const mine = memory('user')
const imported = memory('import')

type Role = 'key' | 'coverage'
const activity = (key: string, role: Role = 'key'): SeedEvidence => ({ kind: 'activity', key, role })
const observation = (id: string, role: Role = 'key'): SeedEvidence => ({ kind: 'observation', id, role })
const block = (from: string, index: number, role: Role = 'key'): SeedEvidence => ({ kind: 'block', observation: from, index, role })

/** 带金额的条目：币种与日期（交易日 txn 或截至日 asof）。 */
const money = (amount: number, kind: 'txn' | 'asof', date: string) => ({ amount: String(amount), cur: 'JPY', [kind]: date })

const chat = 'preview-slack-dm'
const mail = 'preview-advisor-mail'
const tests = 'preview-merge-tests'
const exporter = 'preview-exporter'
const labelling = 'preview-orbit-run'
const lab = 'preview-lab-chat'
const running = 'preview-running-log'
const statement = 'preview-restricted'

const basics = ['基本信息', 'Basic information', '基本情報'] as const
const education = ['教育背景', 'Education', '学歴'] as const
const preferences = ['个人偏好', 'Preferences', '好み'] as const
const status = ['当前状态', 'Current status', '現在の状況'] as const
const workOverview = ['工作概况', 'Work overview', '仕事の概要'] as const
const healthOverview = ['健康概况', 'Health overview', '健康の概要'] as const
const financeOverview = ['财务概况', 'Finance overview', '財務の概要'] as const
const goalsOverview = ['目标概况', 'Goals overview', '目標の概要'] as const
const keyPeople = ['重要关系', 'Key relationships', '大切な人間関係'] as const
const other = ['其他', 'Other', 'その他'] as const
const lumen = 'Lumen'
const site = ['实验室官网', 'Lab website', '研究室サイト'] as const
const orbit = 'Orbit'
const longTerm = ['长期目标', 'Long-term goals', '長期目標'] as const
const plans = ['计划', 'Plans', '計画'] as const
const done = ['已完成', 'Completed', '達成済み'] as const
const decisions = ['决策', 'Decisions', '決定'] as const
const people = ['关系', 'Relationships', '人間関係'] as const
const talks = ['重要交流', 'Key conversations', '重要なやりとり'] as const
const promises = ['约定', 'Commitments', '約束'] as const
const metrics = ['基本指标', 'Basic metrics', '基本指標'] as const
const concerns = ['健康关注', 'Health concerns', '気になること'] as const
const exercise = ['运动与饮食', 'Exercise and diet', '運動と食事'] as const
const changes = ['重要变化', 'Notable changes', '大きな変化'] as const
const diagnoses = ['医学诊断', 'Medical diagnoses', '医師の診断'] as const
const income = ['收入', 'Income', '収入'] as const
const expenses = ['支出', 'Expenses', '支出'] as const
const assets = ['资产', 'Assets', '資産'] as const
const investments = ['投资', 'Investments', '投資'] as const
const moneyDecisions = ['财务决策', 'Financial decisions', 'お金の決定'] as const
const decided = ['〔决策〕', '[Decision] ', '〔決定〕'] as const
const open = ['〔待解决〕', '[Open] ', '〔未解決〕'] as const


export function seedMemories(clock: SeedClock): SeedMemory[] {
  /** 往前第几天的日期。 */
  const day = (ago: number) => clock.dayString(clock.day(-ago))
  return [
    // General：各分区的高层概括。
    imported(
      'general',
      basics,
      [
        '东京某大学人机交互实验室的硕士二年级学生，同时是独立开发者',
        "Second-year master's student in an HCI lab in Tokyo, and an indie developer on the side",
        '東京の大学の HCI 研究室に所属する修士 2 年で、個人開発もしている',
      ],
      1,
      { age: 20.5 },
    ),
    imported(
      'general',
      education,
      [
        '本科读的是计算机科学，2025 年 4 月进入现在的实验室读硕士',
        "Studied computer science as an undergraduate; joined the current lab for a master's in April 2025",
        '学部はコンピュータサイエンス専攻で、2025 年 4 月に今の研究室の修士課程に入った',
      ],
      1,
      { age: 20.5 },
    ),
    agent(
      'general',
      preferences,
      ['习惯上午写代码，下午读论文和处理邮件', 'Prefers to code in the morning and leave papers and email for the afternoon', '午前中にコードを書き、午後に論文やメールを片付けるのが習慣'],
      1,
      { age: 12.4, key: 'morning-coding' },
      [activity('y-sync'), activity('y-reading', 'coverage')],
    ),
    mine('general', preferences, ['喜欢喝手冲咖啡', 'Likes pour-over coffee', 'ハンドドリップのコーヒーが好き'], 0, { age: 9.3 }),
    agent(
      'general',
      status,
      ['最近在做 Lumen', 'Currently working on Lumen', '最近は Lumen を作っている'],
      1,
      { age: 13.6, key: 'status' },
      [activity('y-sync'), activity('y-mail')],
    ),
    agent(
      'general',
      workOverview,
      [
        '同时推进三个项目：笔记应用 Lumen、实验室官网改版、数据标注工具 Orbit',
        'Juggling three projects: the note-taking app Lumen, the lab website redesign, and the data-labelling tool Orbit',
        'ノートアプリ Lumen、研究室サイトの改修、データラベリングツール Orbit の 3 つを並行して進めている',
      ],
      1,
      { age: 7.8 },
      [activity('y-sync'), activity('y-site'), activity('d2-orbit', 'coverage')],
    ),
    agent(
      'general',
      healthOverview,
      ['每周跑步两到三次，最近在留意睡眠时间', 'Runs two or three times a week and has been paying attention to sleep lately', '週に 2〜3 回走っていて、最近は睡眠時間を気にしている'],
      2,
      { age: 5.5 },
      [observation('preview-running-log')],
    ),
    agent(
      'general',
      financeOverview,
      [
        '收入主要是奖学金和助研津贴，固定支出里房租占比最大',
        'Income is mainly a scholarship and a research assistant stipend; rent is the largest fixed cost',
        '収入は主に奨学金と RA の手当で、固定費では家賃がいちばん大きい',
      ],
      2,
      { age: 10.1 },
    ),
    agent(
      'general',
      goalsOverview,
      [
        '毕业后打算直接工作，同时把 Lumen 做成可以长期维护的产品',
        'Plans to take a job after graduating while turning Lumen into a product that can be maintained for the long run',
        '修了後は就職するつもりで、Lumen を長く続けられるプロダクトに育てたい',
      ],
      1,
      { age: 8.6 },
    ),
    agent(
      'general',
      keyPeople,
      [
        '导师佐藤教授每两周面谈一次；Lumen 的合作者米娅负责 Android 端',
        'Meets advisor Prof. Sato every two weeks; Mia, the collaborator on Lumen, owns the Android client',
        '指導教員の佐藤先生とは隔週で面談している。Lumen の共同開発者ミアさんは Android 側を担当',
      ],
      1,
      { age: 6.7, key: 'key-people' },
      [block(chat, 0), block(mail, 0)],
    ),
    agent('general', other, ['周末常去神保町逛旧书店', 'Often browses the second-hand bookshops in Jimbocho at weekends', '週末はよく神保町の古書店を回る'], 0, { age: 15.3 }),
    // Work：三个项目，各有进展、决策与待解决的问题。
    agent(
      'work',
      lumen,
      [
        `${decided[0]}放弃 CloudKit，改用自建同步服务，因为需要支持 Android`,
        `${decided[1]}Dropped CloudKit in favour of a self-hosted sync service, because Android has to be supported`,
        `${decided[2]}Android 対応が必要なため、CloudKit をやめて自前の同期サービスに切り替える`,
      ],
      1,
      { age: 0.95, key: 'cloudkit' },
      [activity('y-reading'), observation('preview-erased'), block(chat, 3)],
    ),
    agent(
      'work',
      lumen,
      ['开始实现离线同步', 'Started on offline sync', 'オフライン同期の実装を始めた'],
      1,
      { age: 6.3, key: 'sync-queue' },
      [activity('y-sync'), observation('preview-sync-engine')],
    ),
    agent(
      'work',
      lumen,
      [
        '修复了冲突合并里用墙上时间比较时间戳的错误，MergeTests 的 14 个测试全部通过',
        'Fixed a merge bug that compared wall-clock timestamps; all 14 MergeTests now pass',
        '競合マージで壁時計の時刻を比較していた不具合を修正し、MergeTests の 14 件がすべて通った',
      ],
      1,
      { age: 0.92 },
      [activity('y-fix'), block(tests, 9), observation('preview-merge-tests', 'coverage')],
    ),
    agent(
      'work',
      lumen,
      [
        `${open[0]}笔记导出时附件路径如何处理：相对路径还是打包进同一目录`,
        `${open[1]}How to handle attachment paths when exporting notes: relative paths or bundling into one folder`,
        `${open[2]}ノート書き出し時の添付ファイルのパスをどうするか：相対パスか、同じフォルダにまとめるか`,
      ],
      1,
      { age: 0.05 },
      [activity('t-export'), block(exporter, 6)],
    ),
    agent(
      'work',
      lumen,
      ['计划 12 月初发出 TestFlight 内测版', 'Aiming to ship a TestFlight beta in early December', '12 月初めに TestFlight のベータ版を出す予定'],
      1,
      { age: 9.7, key: 'testflight' },
    ),
    agent(
      'work',
      lumen,
      [
        '同步协议已与米娅对齐：增量拉取、批量推送，冲突在客户端解决',
        'Sync protocol agreed with Mia: incremental pull, batched push, conflicts resolved on the client',
        '同期プロトコルはミアさんと合意済み：差分取得、まとめて送信、競合はクライアント側で解決',
      ],
      1,
      { age: 0.9, key: 'protocol' },
      [activity('y-sync'), block(chat, 1)],
    ),
    agent(
      'work',
      lumen,
      ['和米娅讨论了同步协议', 'Discussed the sync protocol with Mia', 'ミアさんと同期プロトコルについて話した'],
      1,
      { age: 3.4, key: 'protocol-old' },
      [block(chat, 0, 'coverage')],
    ),
    agent(
      'work',
      lumen,
      ['后端原型使用 Python 编写', 'The backend prototype is written in Python', 'バックエンドの試作は Python で書いている'],
      1,
      { age: 19.2, key: 'retired-work' },
    ),
    agent(
      'work',
      site,
      [
        '改版实验室官网首页，用 Astro 重写了布局并更新成员列表',
        "Redesigning the lab website's home page: rebuilt the layout in Astro and updated the member list",
        '研究室サイトのトップページを改修中。Astro でレイアウトを書き直し、メンバー一覧を更新した',
      ],
      1,
      { age: 0.8 },
      [activity('y-site'), observation('preview-site-code')],
    ),
    agent(
      'work',
      site,
      [
        `${decided[0]}成员信息改为从 members.json 生成，不再手写 HTML`,
        `${decided[1]}Member profiles are now generated from members.json instead of hand-written HTML`,
        `${decided[2]}メンバー情報は HTML の手書きをやめ、members.json から生成する`,
      ],
      1,
      { age: 0.04 },
      [activity('t-site'), observation('preview-members', 'coverage')],
    ),
    agent(
      'work',
      site,
      [`${open[0]}英文版页面由谁维护还没有定`, `${open[1]}Nobody has been assigned to maintain the English pages yet`, `${open[2]}英語版ページを誰が管理するかが決まっていない`],
      1,
      { age: 14.5 },
    ),
    agent(
      'work',
      site,
      [
        '佐藤教授希望新首页在月底的开放日之前上线',
        'Prof. Sato wants the new home page live before the open house at the end of the month',
        '佐藤先生は月末のオープンラボまでに新しいトップページを公開したい考え',
      ],
      1,
      { age: 2.1, key: 'site-deadline' },
      [activity('d2-chat'), block(lab, 1, 'coverage')],
    ),
    agent(
      'work',
      orbit,
      [
        'Orbit 是为实验室用户研究搭建的数据标注工具：原始数据是参与者使用笔记应用时的会话记录，每个会话一行 JSON，包含时间戳、操作序列和事后访谈的摘录。标注分两步，先由一组规则给出初步标签（关键词匹配、会话时长、是否出现撤销操作等六条规则投票，多数一致则直接采用，票数相同则标为“需要复核”），再由两位标注者独立检查“需要复核”的部分。目前的流程是：用 batch_label.py 读取一批会话，先按会话标识去重，再逐条套用规则，把结果写成 JSONL，每行一条，方便和之前的批次增量合并；复核界面还没有做，暂时用表格代替。第一批 200 条已经全部标完，第二批完成了规则标注，第三批在去重后剩下 200 条，其中 23 条需要复核。接下来要解决的问题有三个：两位标注者意见不一致时如何仲裁，规则的版本变化后旧批次是否要重新标注，以及标注指南第二版里新增的两个类别如何回填到已经完成的批次。整个工具只在实验室内部使用，数据不离开共享盘；等论文的评估部分定稿之后，再决定是否把标注规则和脚本一并开源。',
        "Orbit is the data-labelling tool built for the lab's user study. The raw data are session logs from participants using a note-taking app: one JSON object per session with timestamps, the sequence of actions and excerpts from the follow-up interview. Labelling happens in two passes. First a set of six rules (keyword match, session length, whether an undo occurred and so on) votes on a preliminary label; a clear majority is accepted as is and a tie is marked “needs review”. Then two annotators independently check everything marked for review. The current pipeline reads a batch with batch_label.py, removes duplicates by session id, applies the rules to each session and writes the result as JSONL, one record per line, so that it can be merged incrementally with earlier batches. The review interface does not exist yet and a spreadsheet stands in for it. Batch 1 (200 sessions) is fully labelled, batch 2 has been through the rules, and batch 3 has 200 sessions left after deduplication, 23 of which need review. Three questions are still open: how to arbitrate when the two annotators disagree, whether older batches must be relabelled when the rules change, and how to backfill the two categories added in version 2 of the labelling guide.",
        'Orbit は研究室のユーザー調査のために作っているデータラベリングツール。元データは参加者がノートアプリを使ったときのセッション記録で、1 セッションが 1 行の JSON になっており、タイムスタンプ、操作の列、事後インタビューの抜粋が入っている。ラベル付けは 2 段階。まず 6 つのルール（キーワード一致、セッションの長さ、取り消し操作の有無など）が投票して仮のラベルを決め、多数が一致すればそのまま採用、同数なら「要確認」とする。次に 2 人のアノテーターが「要確認」の分をそれぞれ独立に確認する。現在の流れは、batch_label.py で 1 バッチ分のセッションを読み込み、セッション ID で重複を取り除いてからルールを順に適用し、結果を 1 行 1 件の JSONL に書き出すというもので、以前のバッチと差分でまとめやすい。確認用の画面はまだなく、当面は表計算ソフトで代用している。第 1 バッチの 200 件はすべてラベル付けが済み、第 2 バッチはルールによるラベル付けまで完了、第 3 バッチは重複除去後に 200 件が残り、そのうち 23 件が要確認。残っている課題は 3 つ：2 人の判断が食い違ったときの裁定方法、ルールを改訂したときに過去のバッチを付け直すかどうか、ラベリングガイド第 2 版で追加された 2 つのカテゴリを完了済みのバッチにどう反映するか。',
      ],
      1,
      { age: 3.6, key: 'orbit-long' },
      [activity('d2-orbit'), activity('t-orbit', 'coverage')],
    ),
    agent(
      'work',
      orbit,
      [
        '批量标注脚本 batch_label.py 已能处理第 3 批会话数据',
        'The batch labelling script batch_label.py can now process the third batch of session data',
        '一括ラベリング用の batch_label.py が第 3 バッチのセッションデータを処理できるようになった',
      ],
      1,
      { age: 0.12 },
      [activity('t-orbit'), block(labelling, 2)],
    ),
    imported(
      'work',
      orbit,
      [
        `${decided[0]}标注结果用 JSONL 存储，每行一条，方便增量合并`,
        `${decided[1]}Labels are stored as JSONL, one record per line, so batches can be merged incrementally`,
        `${decided[2]}ラベル結果は 1 行 1 件の JSONL で保存し、差分でまとめやすくする`,
      ],
      0,
      { age: 17.8 },
    ),
    agent(
      'work',
      orbit,
      [`${open[0]}两位标注者意见不一致时的仲裁规则`, `${open[1]}The arbitration rule for when two annotators disagree`, `${open[2]}2 人のアノテーターの判断が食い違ったときの裁定ルール`],
      null,
      { age: 2.9, key: 'unclassified-work' },
    ),
    agent(
      'work',
      orbit,
      [
        '项目原名 Atlas，11 月初改名为 Orbit',
        'The project was called Atlas until it was renamed Orbit in early November',
        'プロジェクトは当初 Atlas という名前で、11 月初めに Orbit に改名した',
      ],
      1,
      { age: 18.9, key: 'orbit-name' },
    ),
    agent(
      'work',
      orbit,
      [
        '第 3 批里需要复核的 23 条由田中和健二分别独立标注',
        'The 23 sessions in batch 3 that need review are being labelled independently by Tanaka and Kenji',
        '第 3 バッチの要確認 23 件は、田中さんと健二さんがそれぞれ独立にラベルを付けている',
      ],
      1,
      { age: 1.4, key: 'orbit-review' },
      [activity('d2-chat', 'coverage')],
    ),
    // Goals
    mine(
      'goals',
      longTerm,
      ['把 Lumen 做成能覆盖自己生活开支的独立产品', 'Grow Lumen into an independent product that covers living costs', 'Lumen を生活費をまかなえる個人プロダクトに育てる'],
      1,
      { age: 19.6 },
    ),
    agent(
      'goals',
      longTerm,
      ['在毕业前以第一作者发表一篇顶会论文', 'Publish one first-author paper at a top venue before graduating', '修了までに筆頭著者でトップ会議に論文を 1 本通す'],
      1,
      { age: 13.2 },
    ),
    agent(
      'goals',
      plans,
      [
        '论文改投明年 4 月截稿的 UIST，不再赶 CHI',
        'Resubmit the paper to UIST, due next April, instead of rushing for CHI',
        '論文は CHI を見送り、来年 4 月締切の UIST に投稿し直す',
      ],
      1,
      { age: 0.88, key: 'uist-plan' },
      [activity('y-mail'), block(mail, 5)],
    ),
    agent(
      'goals',
      plans,
      ['12 月前完成 Lumen 同步功能并开始内测', "Finish Lumen's sync feature and start beta testing by December", '12 月までに Lumen の同期機能を仕上げてベータテストを始める'],
      1,
      { age: 11.4 },
      [activity('y-sync', 'coverage')],
    ),
    agent('goals', plans, ['每天早上跑步 5 公里', 'Run 5 km every morning', '毎朝 5 km 走る'], 1, { age: 18.2, key: 'retired-goal' }),
    agent(
      'goals',
      done,
      ['完成了 Orbit 第一批 200 条会话数据的标注', 'Finished labelling the first batch of 200 sessions in Orbit', 'Orbit で第 1 バッチ 200 件のセッションデータのラベリングを終えた'],
      0,
      { age: 12.7 },
    ),
    imported('goals', done, ['通过了硕士中期答辩', "Passed the master's mid-term review", '修士の中間発表を終えた'], 1, { age: 20.1 }),
    agent('goals', decisions, ['决定不读博士', 'Decided against a PhD', '博士課程には進まないことにした'], 1, { age: 15.8, key: 'no-phd' }),
    agent(
      'goals',
      decisions,
      ['把每周五下午固定留给 Lumen，不安排实验室的事', 'Friday afternoons are reserved for Lumen, with no lab work scheduled', '毎週金曜の午後は Lumen に充て、研究室の用事は入れない'],
      1,
      { age: 4.4 },
    ),
    // Social：出现在关系、重要交流与约定里的几个人。多数条目在 `writePeople` 里关联到人物；
    // 提到学妹早纪、房东来信的几条，以及健二的那条提醒，特意没有关联（"尚未关联人物"）。
    agent(
      'social',
      people,
      [
        '米娅是 Lumen 的合作者，负责 Android 客户端，平时在 Slack 上沟通',
        'Mia is the collaborator on Lumen; she owns the Android client and they talk mostly on Slack',
        'ミアさんは Lumen の共同開発者で Android クライアントを担当。普段は Slack でやりとりしている',
      ],
      1,
      { age: 6.9, key: 'mia-relation' },
      [block(chat, 0)],
    ),
    agent(
      'social',
      people,
      ['佐藤教授是导师，邮件回复通常在当天', 'Prof. Sato is the advisor and usually answers email the same day', '佐藤先生は指導教員で、メールにはたいていその日のうちに返信がある'],
      1,
      { age: 10.6, key: 'sato-relation' },
      [activity('y-mail', 'coverage')],
    ),
    agent(
      'social',
      people,
      [
        '健二是同实验室的博士生，Orbit 的标注方案主要和他讨论',
        "Kenji is a PhD student in the same lab and the main person to discuss Orbit's labelling scheme with",
        '健二さんは同じ研究室の博士課程の学生で、Orbit のラベリング方針は主に彼と相談している',
      ],
      1,
      { age: 8.2, key: 'kenji-relation' },
      [activity('d2-chat')],
    ),
    mine(
      'social',
      people,
      ['小林是大学时的朋友，现在在大阪工作', 'Lin is a friend from undergraduate days who now works in Osaka', '林さんは学部時代の友人で、今は大阪で働いている'],
      1,
      { age: 16.5, key: 'lin-relation' },
    ),
    agent(
      'social',
      people,
      [
        '学妹早纪在准备明年的交换申请，偶尔来问选校的事',
        'Saki, a junior in the lab, is preparing an exchange application for next year and sometimes asks about choosing schools',
        '後輩の早紀さんは来年の交換留学の出願を準備していて、ときどき学校選びの相談に来る',
      ],
      1,
      { age: 4.6 },
    ),
    agent(
      'social',
      talks,
      [
        '佐藤教授在邮件里建议把论文的评估部分扩展为两个实验',
        "Prof. Sato suggested by email that the paper's evaluation be expanded into two studies",
        '佐藤先生からメールで、論文の評価パートを 2 つの実験に広げるよう提案があった',
      ],
      1,
      { age: 0.86, key: 'sato-talk' },
      [activity('y-mail'), block(mail, 3)],
    ),
    agent(
      'social',
      talks,
      [
        'Mia Chen 在邮件里发来了 Android 测试包的下载链接，说周末前可以试用',
        'Mia Chen emailed a download link for the Android test build and said it can be tried before the weekend',
        'Mia Chen さんからメールで Android 版テストビルドのリンクが届いた。週末までに試せるとのこと',
      ],
      1,
      { age: 0.5, key: 'mia-mail' },
    ),
    agent(
      'social',
      talks,
      [
        '房东来信说 12 月中旬要检修楼里的热水器，当天上午需要有人在家',
        "The landlord wrote that the building's water heaters will be serviced in mid-December and someone has to be home that morning",
        '大家さんから、12 月中旬に建物の給湯器を点検するので当日の午前は在宅してほしいと連絡があった',
      ],
      1,
      { age: 2.6 },
    ),
    agent(
      'social',
      talks,
      [
        '健二提醒第 3 批数据里有重复的会话，需要先去重',
        'Kenji pointed out duplicate sessions in the third batch that need removing first',
        '健二さんから、第 3 バッチに重複したセッションがあるので先に取り除くよう指摘があった',
      ],
      1,
      { age: 1.95 },
      [activity('d2-chat'), block(lab, 0)],
    ),
    agent(
      'social',
      promises,
      ['周五晚上和小林、健二他们吃饭', 'Dinner with Lin, Kenji and others on Friday evening', '金曜の夜に林さん、健二さんたちと食事'],
      1,
      { age: 1.9, key: 'dinner' },
      [activity('d2-dinner'), observation('preview-dinner')],
    ),
    agent(
      'social',
      promises,
      ['答应米娅周日前把同步协议文档发给她', 'Promised Mia the sync protocol document by Sunday', '日曜までに同期プロトコルの文書をミアさんに送ると約束した'],
      1,
      { age: 0.93, key: 'mia-promise' },
      [block(chat, 4), block(chat, 5, 'coverage')],
    ),
    agent(
      'social',
      promises,
      ['答应帮早纪看一遍研究计划书，下周三前给意见', "Promised to read Saki's research plan and send comments by next Wednesday", '早紀さんの研究計画書に目を通し、来週水曜までにコメントを返すと約束した'],
      1,
      { age: 1.1 },
    ),
    // Health
    imported(
      'health',
      metrics,
      ['身高 172 厘米，体重约 64 公斤（10 月体检）', '172 cm tall, about 64 kg (October check-up)', '身長 172 cm、体重は約 64 kg（10 月の健康診断）'],
      2,
      { age: 20.3 },
    ),
    agent('health', metrics, ['静息心率大约 58 次/分', 'Resting heart rate is around 58 bpm', '安静時心拍数は 58 拍/分前後'], 2, { age: 0.82 }, [block(running, 4)]),
    agent('health', concerns, ['最近睡得比较晚', 'Has been going to bed late recently', '最近は寝るのが遅い'], 2, { age: 5.9, key: 'sleep' }, [block(running, 6)]),
    mine('health', concerns, ['长时间写代码后右手腕会酸', 'The right wrist aches after long coding sessions', '長時間コードを書くと右手首がだるくなる'], 2, { age: 7.4 }),
    agent(
      'health',
      exercise,
      [
        '每周二、四、六晚上沿隅田川跑步，每次 5 公里左右',
        'Runs about 5 km along the Sumida River on Tuesday, Thursday and Saturday evenings',
        '火・木・土の夜に隅田川沿いを 5 km ほど走っている',
      ],
      2,
      { age: 0.83 },
      [observation('preview-running-log'), activity('y-wrap', 'coverage')],
    ),
    agent(
      'health',
      exercise,
      ['工作日午饭多在学校食堂解决，晚饭自己做', 'Eats lunch at the campus canteen on weekdays and cooks dinner at home', '平日の昼は学食で済ませ、夜は自炊している'],
      1,
      { age: 11.8 },
    ),
    agent('health', exercise, ['每天早上喝一杯蛋白粉', 'Drinks a protein shake every morning', '毎朝プロテインを 1 杯飲んでいる'], 1, { age: 17.1, key: 'retired-health' }),
    agent(
      'health',
      changes,
      [
        '11 月起把跑步从每天改成每周三次，膝盖不适明显减轻',
        'Switched from daily runs to three a week in November; the knee discomfort eased noticeably',
        '11 月からランニングを毎日から週 3 回に減らし、膝の違和感がかなり軽くなった',
      ],
      2,
      { age: 6.4 },
    ),
    mine(
      'health',
      diagnoses,
      [
        '10 月体检结论：轻度近视加深，其余指标正常',
        'October check-up: mild myopia has progressed slightly; everything else was normal',
        '10 月の健康診断：軽い近視がやや進行、それ以外は異常なし',
      ],
      4,
      { age: 14.2, key: 'l4' },
    ),
    // Finance：提到金额的条目带金额、币种与日期（交易日 txn 或截至日 asof），与正式的写入一致。
    imported(
      'finance',
      income,
      [
        `${day(9)} 收到当月奖学金 144,000 日元〔144000 JPY〕`,
        `Received the monthly scholarship of 144,000 yen on ${day(9)} 〔144000 JPY〕`,
        `${day(9)} に今月分の奨学金 144,000 円を受け取った〔144000 JPY〕`,
      ],
      2,
      { age: 8.9, attributes: money(144_000, 'txn', day(9)) },
    ),
    agent(
      'finance',
      income,
      [
        `${day(4)} 收到助研津贴 62,000 日元〔62000 JPY〕`,
        `Received the research assistant stipend of 62,000 yen on ${day(4)} 〔62000 JPY〕`,
        `${day(4)} に RA の手当 62,000 円を受け取った〔62000 JPY〕`,
      ],
      2,
      { age: 3.8, attributes: money(62_000, 'txn', day(4)) },
    ),
    agent(
      'finance',
      expenses,
      [
        `${day(10)} 支付下月房租 78,000 日元〔78000 JPY〕`,
        `Paid next month's rent of 78,000 yen on ${day(10)} 〔78000 JPY〕`,
        `${day(10)} に翌月分の家賃 78,000 円を支払った〔78000 JPY〕`,
      ],
      2,
      { age: 9.9, key: 'rent', attributes: money(78_000, 'txn', day(10)) },
    ),
    agent(
      'finance',
      expenses,
      [
        `${day(6)} 替实验室垫付学会注册费 45,000 日元，下月报销〔45000 JPY〕`,
        `Paid a 45,000 yen conference registration fee for the lab on ${day(6)}, to be reimbursed next month 〔45000 JPY〕`,
        `${day(6)} に研究室の学会参加登録費 45,000 円を立て替えた。来月精算の予定〔45000 JPY〕`,
      ],
      2,
      { age: 0.78, attributes: money(45_000, 'txn', day(6)) },
      [activity('y-finance'), block(statement, 4)],
    ),
    agent(
      'finance',
      assets,
      [
        `普通存款余额约 412,000 日元（截至 ${day(1)}）〔412000 JPY〕`,
        `Savings balance was about 412,000 yen as of ${day(1)} 〔412000 JPY〕`,
        `普通預金の残高は約 412,000 円（${day(1)} 時点）〔412000 JPY〕`,
      ],
      3,
      { age: 0.77, attributes: money(412_000, 'asof', day(1)) },
      [block(statement, 6)],
    ),
    agent(
      'finance',
      investments,
      [
        `证券账户总额约 1,204,300 日元（截至 ${day(1)}）〔1204300 JPY〕`,
        `Brokerage account was about 1,204,300 yen as of ${day(1)} 〔1204300 JPY〕`,
        `証券口座の合計は約 1,204,300 円（${day(1)} 時点）〔1204300 JPY〕`,
      ],
      2,
      { age: 0.76, attributes: money(1_204_300, 'asof', day(1)) },
      [observation('preview-brokerage'), activity('y-finance', 'coverage')],
    ),
    agent(
      'finance',
      investments,
      [
        `${day(12)} 定投全球指数基金 30,000 日元〔30000 JPY〕`,
        `Put 30,000 yen into the global index fund on ${day(12)} as the monthly plan 〔30000 JPY〕`,
        `${day(12)} に全世界株式インデックスファンドへ 30,000 円を積み立てた〔30000 JPY〕`,
      ],
      2,
      { age: 11.6, attributes: money(30_000, 'txn', day(12)) },
    ),
    mine(
      'finance',
      moneyDecisions,
      ['房租以外的固定支出控制在收入的三成以内', 'Keep fixed costs other than rent under a third of income', '家賃以外の固定費は収入の 3 割以内に抑える'],
      2,
      { age: 18.4 },
    ),
    agent(
      'finance',
      moneyDecisions,
      ['Lumen 上架前不买新设备', 'No new hardware until Lumen ships', 'Lumen を公開するまで新しい機材は買わない'],
      null,
      { age: 5.2, key: 'unclassified-finance' },
    ),
  ]
}
