/** 助手的合成内容：按问题给出的回答，以及历史里已有的几段对话。与其余的合成内容是同一套人物与项目。 */
import type { Locale } from '@/lib/i18n'
import { DAY, SeedClock } from './clock'
import { resolveText, type Text, type Tri } from './text'

export interface SeedSource {
  category: string
  section?: string
  date?: string
}

export interface SeedAnswer {
  text: string
  sources: readonly SeedSource[]
}

export interface SeedConversation {
  id: string
  /** 以前的内置助手留下的。 */
  archived?: boolean
  /** 最后一条消息的时刻。 */
  updatedAt: number
  turns: readonly { question: string; answer?: SeedAnswer }[]
}

/** `ago` 是几天之前的每日记录。 */
type Source = { category: string; section?: Text; ago?: number }

const lumen: Source = { category: 'work', section: 'Lumen' }
const orbit: Source = { category: 'work', section: 'Orbit' }
const site: Source = { category: 'work', section: ['实验室官网', 'Lab website', '研究室サイト'] }
const plans: Source = { category: 'goals', section: ['计划', 'Plans', '計画'] }
const longTerm: Source = { category: 'goals', section: ['长期目标', 'Long-term goals', '長期目標'] }
const talks: Source = { category: 'social', section: ['重要交流', 'Key conversations', '重要なやりとり'] }
const exercise: Source = { category: 'health', section: ['运动与饮食', 'Exercise and diet', '運動と食事'] }
const day = (ago: number): Source => ({ category: 'daily', ago })

const screen: Tri = [
  `屏幕上是 Lumen 的 \`SyncEngine.swift\`，正在看合并两台设备修改的那一段：

- \`merge(_:into:)\` 按**混合逻辑时钟**比较两边的修改，相同时再比设备标识。
- 测试 \`testMergePrefersLaterEdit\` 刚刚通过，另有一个用例还没有写完。

下一步多半是补上附件的合并：文件末尾留着一处 \`TODO\`。`,
  `You have Lumen's \`SyncEngine.swift\` open, at the part that merges edits from two devices:

- \`merge(_:into:)\` compares both sides by **hybrid logical clock**, then by device ID when they are equal.
- \`testMergePrefersLaterEdit\` just passed, and one more test case is unfinished.

The next step is probably merging attachments: there is a \`TODO\` at the end of the file.`,
  `画面には Lumen の \`SyncEngine.swift\` が表示されていて、2 台のデバイスの変更をまとめる部分を見ています。

- \`merge(_:into:)\` は**ハイブリッド論理クロック**で両方の変更を比べ、同じときはデバイス ID で決めます。
- テスト \`testMergePrefersLaterEdit\` は通ったところで、書きかけのテストがもう 1 つあります。

次は添付ファイルの統合でしょう。ファイルの末尾に \`TODO\` が残っています。`,
]

const today: Tri = [
  `今天主要在三件事上：

| 时间 | 做了什么 | 用时 |
|---|---|---:|
| 上午 | 实现 Lumen 的离线同步队列 | 1 小时 35 分 |
| 中午 | 修复冲突合并里的时间戳比较错误 | 50 分钟 |
| 下午 | 阅读 CRDT 资料，比较同步方案 | 1 小时 10 分 |

另外回了一封关于论文的邮件，并确认了周五晚上聚餐的预订。`,
  `Today went mostly to three things:

| When | What | Time |
|---|---|---:|
| Morning | Implementing Lumen's offline sync queue | 1 h 35 min |
| Midday | Fixing the timestamp comparison in conflict merging | 50 min |
| Afternoon | Reading about CRDTs and comparing sync options | 1 h 10 min |

You also answered an email about the paper and confirmed Friday's dinner booking.`,
  `今日はおもに 3 つのことに取り組んでいます。

| 時間帯 | 内容 | 時間 |
|---|---|---:|
| 午前 | Lumen のオフライン同期キューを実装 | 1 時間 35 分 |
| 昼 | 競合マージのタイムスタンプ比較の不具合を修正 | 50 分 |
| 午後 | CRDT の資料を読み、同期方式を比較 | 1 時間 10 分 |

ほかに論文のメールに返信し、金曜の食事会の予約も確認しました。`,
]

const projects: Tri = [
  `最近一周主要在忙这几个项目：

### Lumen
离线同步是重点：队列已经能用，正在修合并冲突时的边界情况。编辑器的第三版改稿也在进行。

### Orbit
第 3 批数据的批量标注跑完了，去掉了 14 条重复的会话。

### 实验室官网
成员页改成从 \`members.json\` 读取，等导师确认后上线。

> 你在上周的计划里写过，月底之前想先把 Lumen 的同步做完。`,
  `These projects took most of the past week:

### Lumen
Offline sync is the focus: the queue works, and you are fixing edge cases in conflict merging. The third editor redesign is also under way.

### Orbit
Batch labelling on batch 3 is finished, with 14 duplicate sessions removed.

### Lab website
The people page now reads from \`members.json\` and goes live once your advisor confirms.

> In last week's plan you wrote that you want Lumen's sync finished before the end of the month.`,
  `この 1 週間は、おもに次のプロジェクトを進めています。

### Lumen
中心はオフライン同期です。キューは動くようになり、競合マージの細かいケースを直しています。エディタ画面の第 3 版も進行中です。

### Orbit
第 3 バッチの一括ラベリングが終わり、重複した 14 件のセッションを取り除きました。

### 研究室サイト
メンバーページは \`members.json\` から読むようになり、先生の確認を待って公開します。

> 先週の計画には、月末までに Lumen の同期を仕上げたいと書いてあります。`,
]

/** 各种排版都用到的一条：公式、代码、表格、有序列表与链接。 */
const clocks: Tri = [
  `混合逻辑时钟把物理时间 $pt$ 和一个逻辑计数合在一起，收到消息时按下面的规则更新：

$$
l_j' = \\max(l_j,\\; l_m,\\; pt_j), \\qquad
c_j' = \\begin{cases} \\max(c_j, c_m) + 1 & l_j' = l_j = l_m \\\\ 0 & \\text{其他情况} \\end{cases}
$$

所以 $l$ 与物理时间的差不会超过时钟误差 $\\varepsilon$。写成代码是：

\`\`\`swift
mutating func receive(_ message: Timestamp, now: UInt64) {
    let previous = wall
    wall = max(previous, message.wall, now)
    counter = wall == previous && wall == message.wall ? max(counter, message.counter) + 1 : 0
}
\`\`\`

与另外两种方案相比：

| 方案 | 能否离线排序 | 每条修改多出的大小 |
|:---|:---:|---:|
| 服务器时间 | 不能 | 8 字节 |
| 向量时钟 | 能 | 16 字节 × 设备数 |
| 混合逻辑时钟 | 能 | 12 字节 |

1. 先比较 $l$，相同时比较 $c$。
2. 还是相同时比较设备标识，保证两边的结论一致。

推导见 [Logical Physical Clocks](https://example.com/hybrid-logical-clocks.pdf)。`,
  `A hybrid logical clock combines the physical time $pt$ with a logical counter. On receiving a message it updates like this:

$$
l_j' = \\max(l_j,\\; l_m,\\; pt_j), \\qquad
c_j' = \\begin{cases} \\max(c_j, c_m) + 1 & l_j' = l_j = l_m \\\\ 0 & \\text{otherwise} \\end{cases}
$$

So $l$ never drifts from physical time by more than the clock error $\\varepsilon$. In code:

\`\`\`swift
mutating func receive(_ message: Timestamp, now: UInt64) {
    let previous = wall
    wall = max(previous, message.wall, now)
    counter = wall == previous && wall == message.wall ? max(counter, message.counter) + 1 : 0
}
\`\`\`

Compared with the other two options:

| Option | Orders offline edits | Extra size per edit |
|:---|:---:|---:|
| Server time | No | 8 bytes |
| Vector clock | Yes | 16 bytes × devices |
| Hybrid logical clock | Yes | 12 bytes |

1. Compare $l$ first, then $c$ when they are equal.
2. If they are still equal, compare device IDs so both sides reach the same result.

The derivation is in [Logical Physical Clocks](https://example.com/hybrid-logical-clocks.pdf).`,
  `ハイブリッド論理クロックは、物理時刻 $pt$ と論理カウンタを組み合わせたものです。メッセージを受け取ると次のように更新します。

$$
l_j' = \\max(l_j,\\; l_m,\\; pt_j), \\qquad
c_j' = \\begin{cases} \\max(c_j, c_m) + 1 & l_j' = l_j = l_m \\\\ 0 & \\text{それ以外} \\end{cases}
$$

したがって $l$ と物理時刻の差は、クロックの誤差 $\\varepsilon$ を超えません。コードにすると次のとおりです。

\`\`\`swift
mutating func receive(_ message: Timestamp, now: UInt64) {
    let previous = wall
    wall = max(previous, message.wall, now)
    counter = wall == previous && wall == message.wall ? max(counter, message.counter) + 1 : 0
}
\`\`\`

ほかの 2 つの方式と比べると次のようになります。

| 方式 | オフラインの順序付け | 変更ごとに増えるサイズ |
|:---|:---:|---:|
| サーバーの時刻 | 不可 | 8 バイト |
| ベクトルクロック | 可 | 16 バイト × 台数 |
| ハイブリッド論理クロック | 可 | 12 バイト |

1. まず $l$ を比べ、同じなら $c$ を比べます。
2. それでも同じならデバイス ID で決め、両方で同じ結果になるようにします。

導出は [Logical Physical Clocks](https://example.com/hybrid-logical-clocks.pdf) にあります。`,
]

const translation: Tri = [
  '同步引擎会先合并较新的修改；两边时间相同时，以设备标识较大的一方为准。',
  'The sync engine merges the later edit first; when both sides carry the same time, the higher device ID wins.',
  '同期エンジンは新しい変更を先に統合し、時刻が同じ場合はデバイス ID の大きいほうを優先します。',
]

const selection: Tri = [
  '这段文字说的是同步时怎样决定谁的修改生效：**时间较新的优先**，时间相同时比较设备标识。这样两台设备各自合并，也会得到同样的结果。',
  'The passage explains whose edit wins during sync: **the later one**, with the device ID as a tie-breaker. Two devices merging on their own therefore reach the same result.',
  'この文章は、同期のときにどちらの変更を採用するかを説明しています。**新しいほうが優先**され、時刻が同じならデバイス ID で決めます。そのため、それぞれのデバイスで統合しても同じ結果になります。',
]

const running: Tri = [
  '这一周跑了三次，一共 17.4 公里，比上周多 2 公里。周二那次最长，8 公里。',
  'You ran three times this week, 17.4 km in total and 2 km more than last week. Tuesday was the longest at 8 km.',
  '今週は 3 回走り、合計 17.4 km でした。先週より 2 km 多く、いちばん長かったのは火曜の 8 km です。',
]

const advisor: Tri = [
  '佐藤教授把周四的组会改到了下午 3 点，并请你在那之前把评估部分改成两个实验。',
  'Prof. Sato moved Thursday’s lab meeting to 3 pm and asked you to turn the evaluation into two studies before then.',
  '佐藤先生は木曜のゼミを 15 時からに変更し、それまでに評価を 2 つの実験に分けておくよう求めています。',
]

function answer(clock: SeedClock, locale: Locale, text: Tri, sources: readonly Source[] = []): SeedAnswer {
  return {
    text: resolveText(text, locale),
    sources: sources.map(({ category, section, ago }) => ({
      category,
      ...(section === undefined ? {} : { section: resolveText(section, locale) }),
      ...(ago === undefined ? {} : { date: clock.dayString(clock.day(-ago)) }),
    })),
  }
}

/** 按问题里的词挑一条回答：建议按钮上的几个问题各有各的，其余的用排版最丰富的那条。 */
export function answerTo(question: string, { locale, now }: { locale: Locale; now: Date }): SeedAnswer {
  const clock = new SeedClock(now)
  if (/翻译|润色|[Tt]ranslate|[Pp]olish|翻訳|推敲/.test(question)) return answer(clock, locale, translation)
  if (/选中|selected|選択/.test(question)) return answer(clock, locale, selection, [lumen])
  if (/屏幕|screen|画面/.test(question)) return answer(clock, locale, screen, [lumen, day(0)])
  if (/今天|today|今日/.test(question)) return answer(clock, locale, today, [day(0), lumen, talks])
  if (/项目|projects|プロジェクト/.test(question)) return answer(clock, locale, projects, [lumen, orbit, site, plans, longTerm, day(0), day(1), day(2)])
  return answer(clock, locale, clocks, [lumen, day(1)])
}

const HOUR = DAY / 24

export function seedConversations({ locale, now, large }: { locale: Locale; now: Date; large: boolean }): SeedConversation[] {
  const clock = new SeedClock(now)
  const text = (value: Text) => resolveText(value, locale)
  const reply = (value: Tri, sources: readonly Source[] = []) => answer(clock, locale, value, sources)
  const conversations: SeedConversation[] = [
    {
      id: 'seed-clocks',
      updatedAt: clock.ago(0.9 / 24),
      turns: [
        { question: text(['混合逻辑时钟是怎么更新的？和向量时钟比有什么好处', 'How does a hybrid logical clock update, and why use it instead of a vector clock?', 'ハイブリッド論理クロックはどう更新されますか？ベクトルクロックと比べた利点も教えてください']), answer: reply(clocks, [lumen, day(1)]) },
        { question: text(['那两台设备同时改了同一段呢', 'What if two devices edit the same paragraph at once?', '2 台のデバイスが同じ段落を同時に変えたらどうなりますか']), answer: reply(selection, [lumen]) },
      ],
    },
    { id: 'seed-today', updatedAt: clock.ago(3.2 / 24), turns: [{ question: text(['我今天都做了什么？', 'What did I do today?', '今日は何をしていましたか？']), answer: reply(today, [day(0), lumen, talks]) }] },
    {
      id: 'seed-advisor',
      updatedAt: clock.at(-1, 21, 5),
      turns: [{ question: text(['佐藤教授上次对论文说了什么', 'What did Prof. Sato say about the paper last time?', '佐藤先生は前回、論文について何と言っていましたか']), answer: reply(advisor, [talks, day(2)]) }],
    },
    {
      id: 'seed-running',
      archived: true,
      updatedAt: clock.at(-2, 20, 40),
      turns: [
        // 停下来又重问的一次：记录里留着两条同样的问题。
        { question: text(['这周跑步怎么样', 'How is my running going this week?', '今週のランニングはどうですか']) },
        { question: text(['这周跑步怎么样', 'How is my running going this week?', '今週のランニングはどうですか']), answer: reply(running, [exercise]) },
        { question: text(['下周怎么安排比较好', 'How should I plan next week?', '来週はどう組むのがいいでしょう']) },
      ],
    },
    { id: 'seed-projects', archived: true, updatedAt: clock.at(-5, 11, 20), turns: [{ question: text(['帮我概括一下最近一周的项目进展，按项目分开写，每个项目两三句话，最后提醒我计划里还没做的事', 'Summarize my projects over the past week, one section each in two or three sentences, and end with anything still open in my plans', 'この 1 週間のプロジェクトの進み具合を、プロジェクトごとに 2、3 文でまとめ、最後に計画で残っていることも教えてください']), answer: reply(projects, [lumen, orbit, site, plans, longTerm]) }] },
  ]
  if (!large) return conversations
  const questions = conversations.flatMap((conversation) => conversation.turns).filter((turn) => turn.answer)
  const numbered = (index: number) => {
    const turn = questions[index % questions.length]!
    return { ...turn, question: `${index + 1}. ${turn.question}` }
  }
  // 一段很长的对话，以及比列表能放下的更多的历史。
  conversations.push({ id: 'seed-long', updatedAt: clock.at(-6, 18, 0), turns: Array.from({ length: 200 }, (_, index) => numbered(index)) })
  for (let index = 0; index < 60; index += 1) conversations.push({ id: `seed-old-${index}`, archived: true, updatedAt: clock.ago(8 + index) - HOUR, turns: [numbered(index)] })
  return conversations
}
