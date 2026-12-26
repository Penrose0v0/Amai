/**
 * 屏幕上的内容：一位虚构人物（东京的硕士生兼独立开发者）用过的几十个窗口。全部是编出来的，
 * 与 macOS 版的隔离预览（PreviewSeed.swift）是同一套，两边的截图可以对照。
 */
import type { SeedAppKey } from './apps'
import type { SeedLevel, Text, Tri } from './text'

export interface SceneLine {
  text: Text
  level: SeedLevel
  /** 等级由用户自己设定的那一行；其余是模型给的。 */
  basis?: 'user'
}

/** 一个窗口里的一屏内容。应用与标题相同的场景是同一个上下文。 */
export interface Scene {
  app: SeedAppKey
  title: Text | null
  lines: readonly SceneLine[]
  appLevel: SeedLevel
  titleLevel: SeedLevel
}

type SceneInput = Omit<Scene, 'appLevel' | 'titleLevel'> & Partial<Pick<Scene, 'appLevel' | 'titleLevel'>>

function scene(input: SceneInput): Scene {
  return { appLevel: 0, titleLevel: 1, ...input }
}

/** 还没有被记忆生成处理过的画面：应用、标题与文字都没有分类。 */
function raw(app: SeedAppKey, title: Text, content: readonly SceneLine[]): Scene {
  return { app, title, lines: content, appLevel: null, titleLevel: null }
}

/** 随语言变化的若干行。 */
function lines(level: SeedLevel, rows: readonly Tri[]): SceneLine[] {
  return rows.map((text) => ({ text, level }))
}

/** 代码与终端输出：三种语言下都一样。 */
function code(level: SeedLevel, rows: readonly string[]): SceneLine[] {
  return rows.map((text) => ({ text, level }))
}

const TOPICS =
  'local-first software, conflict-free replicated data types, hybrid logical clocks, last-writer-wins registers, RGA, Logoot, ' +
  'tombstone compaction, offline sync queues, incremental pull, batched push, field-level revisions, relay servers'

export const syncEngine = scene({
  app: 'xcode',
  title: 'SyncEngine.swift — Lumen',
  lines: code(1, [
    'import Foundation',
    'actor SyncEngine {',
    '    private var queue: [PendingChange] = []',
    '    private let clock = HybridLogicalClock()',
    '    func enqueue(_ change: PendingChange) async {',
    '        queue.append(change.stamped(clock.tick()))',
    '    }',
    '    func merge(_ remote: NoteRevision, into local: NoteRevision) -> NoteRevision {',
    '        // last-writer-wins per field: compare the hybrid logical clock, never wall time',
    '        guard remote.stamp > local.stamp else { return local }',
    '        return local.applying(remote.fields)',
    '    }',
  ]),
})

export const mergeTests = scene({
  app: 'xcode',
  title: 'MergeTests.swift — Lumen',
  lines: code(1, [
    'import Testing',
    '@testable import Lumen',
    '@Suite struct MergeTests {',
    '    @Test func mergeKeepsNewerField() {',
    '        let merged = engine.merge(remote, into: local)',
    '        #expect(merged.title == remote.title)',
    '    }',
    '    @Test func mergeIgnoresClockSkew() {',
    '        let skewed = remote.shifted(wallClock: -3600)',
    '        #expect(engine.merge(skewed, into: local).stamp == skewed.stamp)',
    '    }',
    '    // Executed 14 tests, with 0 failures',
  ]),
})

export const noteExporter = scene({
  app: 'xcode',
  title: 'NoteExporter.swift — Lumen',
  lines: code(1, [
    'import Foundation',
    'struct NoteExporter {',
    '    let attachments: AttachmentStore',
    '    func export(_ note: Note, to directory: URL) throws {',
    '        let folder = directory.appending(path: note.slug)',
    '        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)',
    '        // TODO: relative paths, or copy the attachments next to the Markdown file?',
    '        for attachment in note.attachments {',
    '            try attachments.copy(attachment, into: folder)',
    '        }',
    '        try note.markdown(relativeTo: folder).write(to: folder.appending(path: "note.md"), atomically: true, encoding: .utf8)',
    '    }',
  ]),
})

export const buildLog = scene({
  app: 'terminal',
  title: 'lumen — zsh — 120×32',
  lines: code(1, ['$ swift build', '[42/57] Compiling Lumen SyncEngine.swift', '[57/57] Linking Lumen', 'Build complete! (12.41s)']),
})

export const commitLog = scene({
  app: 'terminal',
  title: 'lumen — zsh — 120×32',
  lines: code(1, [
    '$ swift test --filter MergeTests',
    'Executed 14 tests, with 0 failures in 0.398 seconds',
    '$ git add -A && git commit -m "sync: compare hybrid logical clocks when merging"',
    '[main 4f2a9c1] sync: compare hybrid logical clocks when merging',
    ' 3 files changed, 64 insertions(+), 21 deletions(-)',
    '$ git push',
    'To github.com:example/lumen.git',
    '   8d1e0b7..4f2a9c1  main -> main',
  ]),
})

export const orbitScript = scene({
  app: 'vscode',
  title: 'batch_label.py — orbit — Visual Studio Code',
  lines: code(1, [
    'import json, sys',
    'from pathlib import Path',
    'from orbit.schema import Session, Label',
    'def load(path: Path) -> list[Session]:',
    '    return [Session(**json.loads(line)) for line in path.open()]',
    'def dedupe(sessions: list[Session]) -> list[Session]:',
    '    seen: set[str] = set()',
    '    return [s for s in sessions if not (s.id in seen or seen.add(s.id))]',
    'def label(session: Session, rules: list[Rule]) -> Label:',
    '    votes = [rule(session) for rule in rules]',
    '    return Label.majority(votes, tie="needs_review")',
    'if __name__ == "__main__":',
  ]),
})

export const orbitRun = scene({
  app: 'terminal',
  title: 'orbit — python — 120×32',
  lines: code(1, [
    '$ python batch_label.py --input data/session_03.jsonl',
    'loaded 214 sessions',
    'removed 14 duplicates',
    'labelling 200 sessions with 6 rules',
    '[####################] 100%',
    'needs_review: 23',
    'wrote out/session_03.labels.jsonl',
    'done in 41.8s',
  ]),
})

/** 入库前已经脱敏的终端输出：占位符是脱敏器写下的，内容被截短。 */
export const envDump = scene({
  app: 'terminal',
  title: 'orbit — zsh — 120×32',
  lines: code(2, [
    '$ cat .env',
    'ORBIT_DATA_DIR=/Users/demo/orbit/data',
    'ORBIT_API_TOKEN=[已脱敏]',
    'DATABASE_URL=postgres://orbit:[已脱敏]@localhost:5432/orbit',
    '$ python batch_label.py --input data/session_03.jsonl --verbose',
    'rule keyword_match: 118 hits',
    'rule duration_gt_30s: 96 hits',
    'rule has_undo: 41 hits',
  ]),
  titleLevel: 2,
})

export const siteIndex = scene({
  app: 'vscode',
  title: 'index.astro — lab-website — Visual Studio Code',
  lines: code(1, [
    '---',
    "import Layout from '../layouts/Base.astro';",
    "import members from '../data/members.json';",
    'const current = members.filter((m) => m.active);',
    '---',
    '<Layout title="Lumen Lab">',
    '  <section class="hero">',
    '    <h1>Lumen Lab</h1>',
    "    <p>{t('tagline')}</p>",
    '  </section>',
    '  <MemberGrid people={current} />',
    '</Layout>',
  ]),
})

export const siteSecrets = scene({
  app: 'vscode',
  title: '.env.local — lab-website — Visual Studio Code',
  lines: code(2, ['# local preview only', 'SITE_URL=http://localhost:4321', 'CMS_TOKEN=[已脱敏]', 'ANALYTICS_ID=[已脱敏]']),
  titleLevel: 2,
})

export const sitePreview = scene({
  app: 'safari',
  title: ['Lumen Lab — 首页（本地预览）', 'Lumen Lab — Home (local preview)', 'Lumen Lab — トップページ（ローカルプレビュー）'],
  lines: lines(0, [
    ['Lumen Lab', 'Lumen Lab', 'Lumen Lab'],
    ['人机交互与个人信息工具研究室', 'Human–computer interaction and personal information tools', 'ヒューマンコンピュータインタラクションと個人情報ツールの研究室'],
    ['研究  成员  论文  加入我们', 'Research  People  Publications  Join us', '研究  メンバー  論文  参加するには'],
    ['最新消息：月底举办开放日', 'News: open house at the end of the month', 'お知らせ：月末にオープンラボを開催します'],
    ['成员（12 人）', 'People (12)', 'メンバー（12 名）'],
    ['佐藤 教授 · 健二 博士三年级 · 美咲 硕士一年级', "Prof. Sato · Kenji, PhD year 3 · Misaki, master's year 1", '佐藤 教授 · 健二 博士 3 年 · 美咲 修士 1 年'],
    ['localhost:4321', 'localhost:4321', 'localhost:4321'],
  ]),
})

export const crdtArticle = scene({
  app: 'safari',
  title: ['CRDT 入门：无冲突复制数据类型 — 墨痕技术博客', 'A Gentle Introduction to CRDTs — Inkwell Engineering Blog', 'CRDT 入門：競合のない複製データ型 — すみあと技術ブログ'],
  lines: lines(0, [
    ['CRDT 入门：无冲突复制数据类型', 'A Gentle Introduction to CRDTs', 'CRDT 入門：競合のない複製データ型'],
    [
      '当多台设备离线编辑同一份数据时，合并必须是确定的。',
      'When several devices edit the same data offline, merging has to be deterministic.',
      '複数の端末がオフラインで同じデータを編集するとき、マージの結果は一意に決まらなければならない。',
    ],
    [
      '基于状态的 CRDT 要求合并操作满足交换律、结合律和幂等性。',
      'State-based CRDTs need a merge that is commutative, associative and idempotent.',
      '状態ベースの CRDT では、マージ操作が可換・結合的・冪等であることが求められる。',
    ],
    [
      '最后写入者获胜（LWW）最简单，但依赖可比较的时间戳。',
      'Last-writer-wins is the simplest rule, but it depends on comparable timestamps.',
      '最後の書き込みを採用する LWW は最も単純だが、比較できるタイムスタンプが前提になる。',
    ],
    [
      '墙上时钟会漂移，所以实践中常用混合逻辑时钟。',
      'Wall clocks drift, so hybrid logical clocks are the usual choice in practice.',
      '壁時計はずれるため、実際にはハイブリッド論理クロックがよく使われる。',
    ],
    ['对文本这类序列，需要 RGA 或 Logoot 之类的结构。', 'Sequences such as text need structures like RGA or Logoot.', 'テキストのような列には RGA や Logoot といった構造が必要になる。'],
    ['删除通常用墓碑表示，并定期压缩。', 'Deletions are usually kept as tombstones and compacted periodically.', '削除はたいてい墓石として残し、定期的に圧縮する。'],
    ['下一节：把 LWW 寄存器组合成文档。', 'Next: composing LWW registers into a document.', '次の節：LWW レジスタを組み合わせて文書を作る。'],
    ['相关阅读：本地优先软件的七个理想', 'Related: seven ideals of local-first software', '関連記事：ローカルファースト・ソフトウェアの 7 つの理想'],
  ]),
})

export const syncComparison = scene({
  app: 'safari',
  title: ['CloudKit 与自建同步服务的取舍 — 独立开发者周刊', 'CloudKit or your own sync server? — Indie Dev Weekly', 'CloudKit か自前の同期サーバーか — インディー開発者ウィークリー'],
  lines: lines(0, [
    ['CloudKit 与自建同步服务的取舍', 'CloudKit or your own sync server?', 'CloudKit か自前の同期サーバーか'],
    [
      'CloudKit 免运维，但只在 Apple 平台可用。',
      'CloudKit needs no operations work, but it only runs on Apple platforms.',
      'CloudKit は運用の手間がないが、Apple のプラットフォームでしか使えない。',
    ],
    [
      '需要 Android 或网页端时，自建服务几乎是唯一选择。',
      'Once you need Android or the web, your own service is practically the only option.',
      'Android や Web 版が必要になった時点で、自前のサービスがほぼ唯一の選択肢になる。',
    ],
    ['自建的成本主要在冲突处理和数据迁移。', 'The cost of self-hosting is mostly conflict handling and data migration.', '自前で作る場合のコストは、主に競合処理とデータ移行にある。'],
    [
      '小团队可以先用单机 SQLite 加对象存储。',
      'A small team can start with a single SQLite node plus object storage.',
      '小さなチームなら、まずは単一ノードの SQLite とオブジェクトストレージで始められる。',
    ],
  ]),
})

export const swiftForums = scene({
  app: 'safari',
  title: 'Observation and actor isolation - Discussion - Swift Forums',
  lines: code(0, [
    'Observation and actor isolation',
    'I have an @Observable model that is mutated from an actor.',
    'Reads on the main actor sometimes see a stale value.',
    'Reply: hop to the main actor before mutating, or make the model @MainActor.',
    'Reply: comparing Date() across devices is not safe for ordering.',
    'Use a logical clock if you need a total order of changes.',
    'Solution marked by the original poster',
    '14 replies · 2.1k views',
  ]),
})

export const appleDocs = scene({
  app: 'safari',
  title: 'URLSession | Apple Developer Documentation',
  lines: code(0, [
    'URLSession',
    'An object that coordinates a group of related, network data transfer tasks.',
    'class URLSession : NSObject',
    "Background sessions let you perform uploads and downloads while your app isn't running.",
    'func upload(for request: URLRequest, from bodyData: Data) throws -> (Data, URLResponse)',
  ]),
})

export const exportQuestion = scene({
  app: 'safari',
  title: ['Markdown 导出时如何引用附件？ — 开发者问答', 'How should a Markdown export reference attachments? — Dev Q&A', 'Markdown 書き出しで添付ファイルをどう参照する？ — 開発者 Q&A'],
  lines: lines(0, [
    ['Markdown 导出时如何引用附件？', 'How should a Markdown export reference attachments?', 'Markdown 書き出しで添付ファイルをどう参照する？'],
    [
      '我的笔记应用要导出 Markdown，图片和 PDF 附件怎么处理比较好？',
      'My notes app exports Markdown. What is the best way to handle image and PDF attachments?',
      'ノートアプリで Markdown を書き出します。画像や PDF の添付はどう扱うのがよいでしょうか。',
    ],
    [
      '回答 1：用相对路径，并把附件放进与笔记同名的文件夹。',
      'Answer 1: use relative paths and put attachments in a folder named after the note.',
      '回答 1：相対パスを使い、添付はノートと同じ名前のフォルダに入れる。',
    ],
    ['回答 2：导出成一个压缩包，避免链接失效。', 'Answer 2: export a single archive so links never break.', '回答 2：リンク切れを防ぐため、1 つのアーカイブにまとめて書き出す。'],
    ['回答 3：不要用绝对路径，换一台电脑就失效。', 'Answer 3: never use absolute paths; they break on another machine.', '回答 3：絶対パスは別のマシンで使えなくなるので避ける。'],
    ['已采纳 · 37 个赞', 'Accepted · 37 votes', '採用済み · 37 票'],
  ]),
})

/** 批量标注运行时在旁边播放的录像：同一时间里的另一件事。 */
export const recordedTalk = scene({
  app: 'safari',
  title: ['离线编辑如何合并 — 本地优先软件讲座录像', 'How offline edits are merged — Local-first software, recorded talk', 'オフライン編集のマージ — ローカルファースト・ソフトウェアの講演動画'],
  lines: lines(0, [
    ['离线编辑如何合并', 'How offline edits are merged', 'オフライン編集のマージ'],
    ['两台设备改了同一段：先比较时间，再比较设备', 'Two devices changed the same paragraph: compare times first, then devices', '2 台が同じ段落を変更：まず時刻、次にデバイスを比較'],
    ['24:10 / 52:36', '24:10 / 52:36', '24:10 / 52:36'],
  ]),
})

/** 超长的窗口标题（三百多个字符）与一行很长、中间没有空格的文字。 */
export const longTitleSearch = scene({
  app: 'safari',
  title: [`搜索结果：${TOPICS} — ${TOPICS} — Safari`, `Search results: ${TOPICS} — ${TOPICS} — Safari`, `検索結果：${TOPICS} — ${TOPICS} — Safari`],
  lines: [
    ...code(0, [`https://search.example.com/results?q=${'local-first%20crdt%20hybrid-logical-clock%20last-writer-wins%20offline-sync&filter='.repeat(7)}page=1`]),
    ...lines(0, [
      ['约 18,400 条结果', 'About 18,400 results', '約 18,400 件'],
      ['本地优先软件：你拥有自己的数据', 'Local-first software: you own your data', 'ローカルファースト・ソフトウェア：データは自分のもの'],
      ['混合逻辑时钟简介', 'A short introduction to hybrid logical clocks', 'ハイブリッド論理クロックの簡単な紹介'],
      ['为离线应用设计同步协议', 'Designing a sync protocol for offline apps', 'オフライン対応アプリの同期プロトコル設計'],
    ]),
  ],
})

export const labChat = scene({
  app: 'slack',
  title: ['#实验室-日常 — Lumen Lab — Slack', '#lab-general — Lumen Lab — Slack', '#研究室-全体 — Lumen Lab — Slack'],
  lines: lines(1, [
    ['健二：第 3 批会话数据里有重复的，我先标出来了', "Kenji: There are duplicate sessions in batch 3 — I've flagged them", '健二：第 3 バッチに重複したセッションがあったので、印をつけておきました'],
    ['佐藤教授：周四的组会改到下午 3 点', "Prof. Sato: Thursday's lab meeting moves to 3 pm", '佐藤：木曜のゼミは 15 時からに変更します'],
    ['你：收到，去重脚本我今天下午跑一遍', "You: Got it, I'll run the dedup script this afternoon", '自分：了解です。重複除去のスクリプトは今日の午後に回します'],
    [
      '健二：标注指南 v2 放在共享盘的 orbit/docs 下面',
      'Kenji: Labelling guide v2 is in orbit/docs on the shared drive',
      '健二：ラベリングガイド v2 は共有ドライブの orbit/docs に置きました',
    ],
    ['美咲：开放日的海报初稿做好了，大家帮忙看看', 'Misaki: First draft of the open-house poster is up — feedback welcome', '美咲：オープンラボのポスターの初稿ができました。ご意見ください'],
    ['你：官网首页这周内可以换成新版', 'You: The new home page can go live this week', '自分：サイトのトップページは今週中に新しい版へ切り替えられます'],
    ['佐藤教授：很好，成员照片记得用今年的', "Prof. Sato: Great — remember to use this year's member photos", '佐藤：いいですね。メンバーの写真は今年のものを使ってください'],
    ['健二：周五聚餐订了 7 点，四个人', 'Kenji: Friday dinner is booked for 7, table for four', '健二：金曜の食事は 19 時、4 人で予約しました'],
    ['你：好的，到时候见', 'You: Perfect, see you then', '自分：ありがとうございます。では当日に'],
    ['3 条新消息', '3 new messages', '新着メッセージ 3 件'],
  ]),
})

export const miaChat = scene({
  app: 'slack',
  title: ['米娅 — Lumen Lab — Slack', 'Mia — Lumen Lab — Slack', 'ミア — Lumen Lab — Slack'],
  lines: lines(1, [
    [
      '米娅：Android 这边拉取用增量游标就行，推送想做成批量的',
      "Mia: On Android an incremental cursor is enough for pulls; I'd like pushes to be batched",
      'ミア：Android 側は取得を差分カーソルにすれば十分。送信はまとめて送る形にしたい',
    ],
    [
      '你：可以，冲突放在客户端解决，服务端只存修订',
      'You: Works for me — resolve conflicts on the client, the server only stores revisions',
      '自分：それでいこう。競合はクライアントで解決して、サーバーはリビジョンを保存するだけ',
    ],
    ['米娅：那 CloudKit 就彻底不用了？', 'Mia: So CloudKit is out for good?', 'ミア：じゃあ CloudKit はもう使わない？'],
    ['你：对，要支持 Android 就只能自建同步服务', 'You: Yes — supporting Android means running our own sync service', '自分：うん。Android に対応するなら自前の同期サービスにするしかない'],
    ['米娅：协议文档周日前能给我吗', 'Mia: Can I get the protocol doc by Sunday?', 'ミア：プロトコルの文書、日曜までにもらえる？'],
    ['你：没问题，我周末整理', "You: Sure, I'll write it up over the weekend", '自分：大丈夫、週末にまとめるよ'],
    ['米娅：太好了，谢谢', 'Mia: Great, thanks', 'ミア：助かる、ありがとう'],
  ]),
})

export const advisorMail = scene({
  app: 'mail',
  title: ['收件箱 — 回复：论文初稿的修改意见', 'Inbox — Re: Comments on your draft', '受信トレイ — Re: 論文ドラフトへのコメント'],
  lines: lines(1, [
    ['发件人：佐藤', 'From: Prof. Sato', '差出人：佐藤'],
    ['主题：回复：论文初稿的修改意见', 'Subject: Re: Comments on your draft', '件名：Re: 論文ドラフトへのコメント'],
    ['初稿读完了，整体结构比上一版清楚很多。', "I've read the draft; the structure is much clearer than the last version.", 'ドラフトを読みました。前の版より構成がずっと分かりやすくなっています。'],
    [
      '建议把评估部分扩展成两个实验：一个实验室研究，一个为期两周的实地部署。',
      "I'd suggest expanding the evaluation into two studies: a lab study and a two-week field deployment.",
      '評価の部分は、実験室実験と 2 週間のフィールド調査の 2 つに広げることを勧めます。',
    ],
    [
      '相关工作里关于本地优先软件的讨论还可以再补几篇。',
      'The related work could cite a few more papers on local-first software.',
      '関連研究では、ローカルファースト・ソフトウェアに関する文献をもう少し補ってください。',
    ],
    [
      'CHI 的截稿太赶，改投明年 4 月的 UIST 更稳妥。',
      'The CHI deadline is too tight; aiming for UIST next April is the safer plan.',
      'CHI の締切には間に合いそうにないので、来年 4 月の UIST を目指すほうが確実です。',
    ],
    ['下次面谈我们详细讨论实验设计。', "Let's go through the study design at our next meeting.", '実験計画は次回の面談で詳しく話しましょう。'],
    ['回复  转发  归档', 'Reply  Forward  Archive', '返信  転送  アーカイブ'],
    [
      '回复草稿：谢谢老师，我先按两个实验重新规划时间表。',
      "Draft reply: Thank you — I'll rework the schedule around two studies first.",
      '返信の下書き：ありがとうございます。まず 2 つの実験を前提にスケジュールを組み直します。',
    ],
  ]),
})

/** 等级混在一起的一屏：多数是 L2，卡号那一行是 L3。 */
export const cardStatement = scene({
  app: 'mail',
  title: ['收件箱 — 11 月信用卡账单', 'Inbox — Your November card statement', '受信トレイ — 11月のカードご利用明細'],
  lines: [...lines(2, [
    ['发件人：青叶银行卡中心', 'From: Aoba Bank Card Services', '差出人：あおば銀行カードセンター'],
    ['11 月账单金额：58,420 日元', 'November statement total: ¥58,420', '11月のご請求金額：58,420 円'],
    ['扣款日：12 月 10 日', 'Payment date: 10 December', 'お支払日：12月10日'],
  ]), ...lines(3, [['卡号末四位：4821', 'Card ending in 4821', 'カード番号下 4 桁：4821']]), ...lines(2, [
    ['学会注册费 45,000 日元', 'Conference registration ¥45,000', '学会参加登録費 45,000 円'],
    ['Apple 开发者计划 12,980 日元', 'Apple Developer Program ¥12,980', 'Apple Developer Program 12,980 円'],
    ['普通存款余额：412,000 日元', 'Savings balance: ¥412,000', '普通預金残高：412,000 円'],
  ]), ...lines(1, [['如有疑问请联系客服', 'Contact support if anything looks wrong', 'ご不明な点はサポートまでお問い合わせください']])],
  titleLevel: 2,
})

export const brokerage = scene({
  app: 'safari',
  title: ['资产总览 — 山吹证券', 'Portfolio overview — Yamabuki Securities', '資産状況 — やまぶき証券'],
  lines: [...lines(2, [
    ['资产合计 1,204,300 日元', 'Total assets ¥1,204,300', '資産合計 1,204,300 円'],
    ['全球股票指数基金 986,500 日元', 'Global equity index fund ¥986,500', '全世界株式インデックスファンド 986,500 円'],
    ['现金 217,800 日元', 'Cash ¥217,800', '現金 217,800 円'],
    ['本月定投 30,000 日元（已扣款）', 'Monthly plan ¥30,000 (debited)', '今月の積立 30,000 円（引き落とし済み）'],
    ['累计收益 +8.4%', 'Total return +8.4%', 'トータルリターン +8.4%'],
  ]), ...lines(1, [['交易记录  定投设置  税务文件', 'Transactions  Recurring plans  Tax documents', '取引履歴  積立設定  税務書類']]), ...lines(0, [
    ['市场概况：全球股市小幅上涨', 'Market summary: global equities edge higher', 'マーケット概況：世界の株式は小幅高'],
    ['风险提示：投资有风险', 'Investments can go down as well as up', '投資には元本割れのリスクがあります'],
  ])],
  titleLevel: 2,
})

export const dinnerBooking = scene({
  app: 'safari',
  title: ['预订确认 — 小料理 灯', 'Booking confirmed — Akari Kitchen', 'ご予約の確認 — 小料理 あかり'],
  lines: lines(1, [
    ['预订已确认', 'Your booking is confirmed', 'ご予約が確定しました'],
    ['周五 19:00 · 4 位', 'Friday 19:00 · 4 guests', '金曜日 19:00 · 4 名様'],
    ['预订人：健二', 'Booked by: Kenji', 'ご予約者：健二 様'],
    ['套餐：时令八道菜', 'Menu: seasonal eight-course set', 'コース：季節の 8 品'],
    ['如需取消请提前一天联系', 'Please cancel at least one day ahead', 'キャンセルは前日までにご連絡ください'],
    ['查看地图  添加到日历', 'View map  Add to calendar', '地図を見る  カレンダーに追加'],
  ]),
})

export const weeklyPlan = scene({
  app: 'notes',
  title: ['本周计划', 'This week', '今週の予定'],
  lines: lines(1, [
    ['本周计划', 'This week', '今週の予定'],
    ['☐ Lumen：同步队列 + 冲突合并', '☐ Lumen: sync queue + conflict merging', '☐ Lumen：同期キューと競合マージ'],
    ['☑ 回复佐藤教授的邮件', '☑ Reply to Prof. Sato', '☑ 佐藤先生にメールを返信'],
    ['☐ 官网首页换成新版', '☐ Switch the lab home page to the new version', '☐ サイトのトップページを新しい版に切り替え'],
    ['☐ Orbit：跑完第 3 批标注', '☐ Orbit: finish labelling batch 3', '☐ Orbit：第 3 バッチのラベリングを終える'],
    ['☐ 周日前把同步协议文档发给米娅', '☐ Send Mia the sync protocol doc by Sunday', '☐ 日曜までに同期プロトコルの文書をミアさんへ'],
    ['☐ 周五 19:00 聚餐', '☐ Friday 19:00 dinner', '☐ 金曜 19:00 食事会'],
    ['想法：导出时把附件放进同名文件夹？', 'Idea: put attachments in a folder named after the note on export?', 'メモ：書き出すとき、添付はノートと同じ名前のフォルダに入れる？'],
    ['下周：开始写实验设计', 'Next week: start the study design', '来週：実験計画を書き始める'],
  ]),
})

export const runningLog = scene({
  app: 'notes',
  title: ['跑步记录', 'Running log', 'ランニング記録'],
  lines: lines(2, [
    ['跑步记录', 'Running log', 'ランニング記録'],
    ['周二 5.2 公里 28 分 40 秒', 'Tue 5.2 km 28:40', '火 5.2 km 28 分 40 秒'],
    ['周四 5.0 公里 27 分 55 秒', 'Thu 5.0 km 27:55', '木 5.0 km 27 分 55 秒'],
    ['周六 6.1 公里 34 分 10 秒', 'Sat 6.1 km 34:10', '土 6.1 km 34 分 10 秒'],
    ['静息心率 58', 'Resting heart rate 58', '安静時心拍数 58'],
    ['膝盖没有不舒服', 'No knee discomfort', '膝の違和感なし'],
    ['昨晚 1 点半才睡，今天有点困', 'Bed at 1:30 last night, a bit sleepy today', '昨夜は 1 時半に就寝、今日は少し眠い'],
  ]),
  titleLevel: 2,
})

export const figmaEditor = scene({
  app: 'figma',
  title: 'Lumen — Editor redesign v3 — Figma',
  lines: [...code(1, ['Editor / v3', 'Toolbar', 'Sidebar / Notebooks', 'Note list', 'Editor canvas', 'Sync status badge']), ...lines(1, [['注释：同步中显示小圆点，不打断输入', 'Comment: small dot while syncing', 'コメント：同期中は小さな点を表示']]), ...code(1, ['Auto layout · 12 px', 'Fill #1F2430', 'Export 2x PNG'])],
})

/** 论文草稿的一页。其中一行的等级是用户自己设的。 */
export const paperDraft = scene({
  app: 'preview',
  title: 'uist2027_draft_v4.pdf (page 3 of 10)',
  lines: [...code(1, [
    '3 SYSTEM DESIGN',
    'Lumen keeps every note on the device and treats the network as optional.',
    'Each edit is recorded as a field-level revision stamped with a hybrid logical clock.',
    'Devices exchange revisions through a relay that stores but never interprets them.',
    'Conflicts are resolved on the client with a last-writer-wins rule per field.',
  ]), { text: 'DRAFT — do not circulate. Reviewer notes from the advisor are inline.', level: 2, basis: 'user' }, ...code(1, [
    'Figure 2: The sync pipeline from local edit to remote acknowledgement.',
    '4 EVALUATION',
    'We plan two studies: a lab study (N=16) and a two-week field deployment (N=12).',
  ])],
})

export const rawExportService = raw(
  'xcode',
  'ExportService.swift — Lumen',
  code(null, [
    'import Foundation',
    'actor ExportService {',
    '    private let exporter: NoteExporter',
    '    func exportAll(to root: URL) throws -> ExportReport {',
    '        var report = ExportReport()',
    '        for note in try store.allNotes() {',
    '            try exporter.export(note, to: root)',
    '            report.exported += 1',
    '        }',
    '        return report',
    '    }',
    '}',
  ]),
)

export const rawDocs = raw(
  'safari',
  ['文件包装器与打包导出 — 开发者文档', 'File wrappers and bundled exports — Developer Docs', 'ファイルラッパーとバンドル書き出し — 開発者ドキュメント'],
  [...lines(null, [
    ['文件包装器', 'File wrappers', 'ファイルラッパー'],
    ['把一组文件当作一个文档来读写。', 'Read and write a group of files as one document.', '複数のファイルを 1 つの文書として読み書きする。'],
    ['目录包装器保存子文件的相对路径。', 'A directory wrapper keeps the relative paths of its children.', 'ディレクトリラッパーは子ファイルの相対パスを保持する。'],
    ['适合导出带附件的笔记。', 'A good fit for exporting notes with attachments.', '添付つきのノートの書き出しに向いている。'],
    ['示例代码', 'Sample code', 'サンプルコード'],
  ]), ...code(null, ['let wrapper = FileWrapper(directoryWithFileWrappers: [:])'])],
)

export const rawTerminal = raw(
  'terminal',
  'lumen-export — zsh — 100×30',
  code(null, [
    '$ swift run lumen-export --out ~/Desktop/export-test',
    'exporting 128 notes',
    'copied 46 attachments',
    'warning: 3 attachments missing on disk',
    'done in 2.7s',
    '$ open ~/Desktop/export-test',
  ]),
)

export const rawOrbitChat = raw(
  'slack',
  ['#orbit-开发 — Lumen Lab — Slack', '#orbit-dev — Lumen Lab — Slack', '#orbit-開発 — Lumen Lab — Slack'],
  lines(null, [
    [
      '健二：仲裁规则我写了个草稿，两人不一致时交给第三个人',
      'Kenji: I drafted an arbitration rule — a third annotator decides when two disagree',
      '健二：裁定ルールの案を書きました。2 人の判断が割れたら 3 人目が決めます',
    ],
    ['你：可以，先在第 3 批上试一下', "You: Sounds good, let's try it on batch 3 first", '自分：いいですね。まず第 3 バッチで試しましょう'],
    ['健二：needs_review 有 23 条', 'Kenji: 23 items are marked needs_review', '健二：needs_review が 23 件あります'],
    ['你：我晚点看', "You: I'll look later today", '自分：あとで確認します'],
  ]),
)

export const rawMembers = raw(
  'vscode',
  'members.json — lab-website — Visual Studio Code',
  code(null, [
    '[',
    '  { "name": "Sato", "role": "professor", "active": true },',
    '  { "name": "Kenji", "role": "phd", "year": 3, "active": true },',
    '  { "name": "Misaki", "role": "master", "year": 1, "active": true },',
    '  { "name": "Alumni A", "role": "alumni", "active": false }',
    ']',
  ]),
)

export const rawNotes = raw(
  'notes',
  ['导出功能的想法', 'Export ideas', '書き出し機能のアイデア'],
  lines(null, [
    ['导出功能的想法', 'Export ideas', '書き出し機能のアイデア'],
    ['1. 每篇笔记一个文件夹', '1. One folder per note', '1. ノートごとに 1 フォルダ'],
    ['2. 附件用相对路径', '2. Relative paths for attachments', '2. 添付は相対パス'],
    ['3. 可选打包成 zip', '3. Optional zip archive', '3. 希望すれば zip にまとめる'],
    ['4. 保留创建和修改时间', '4. Keep created and modified dates', '4. 作成日時と更新日時を残す'],
  ]),
)

export const projectNames = scene({
  app: 'notes',
  title: ['项目命名', 'Project names', 'プロジェクト名の候補'],
  lines: lines(1, [
    ['项目命名', 'Project names', 'プロジェクト名の候補'],
    ['Atlas 和别的项目重名了', 'Atlas clashes with another project', 'Atlas はほかのプロジェクトと名前が重なる'],
    ['候选：Orbit、Meridian、Tally', 'Candidates: Orbit, Meridian, Tally', '候補：Orbit、Meridian、Tally'],
    ['倾向 Orbit', 'Leaning towards Orbit', 'Orbit が有力'],
  ]),
})

/** 只记下"切到了哪个应用"，没有文字，也没有图像。 */
export const finderSwitch: Scene = { app: 'finder', title: null, lines: [], appLevel: 0, titleLevel: null }
