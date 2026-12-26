/** 三天的活动。标题、摘要与时间跨度和 macOS 版的隔离预览相同。 */
import { SEED_APPS, type SeedAppKey } from './apps'
import type { SeedClock } from './clock'
import type { SeedLevel, Text, Tri } from './text'

export interface SeedActivity {
  /** 记忆与人物按它引用这条活动。 */
  key: string
  start: number
  end: number
  title: Text
  summary: Text
  category: string
  apps: readonly SeedAppKey[]
  confidence: number | undefined
  /** 模型声明的等级，再与关键证据取高。 */
  level: SeedLevel
  origin: 'agent' | 'fallback:overview' | 'rule:idle' | 'rule:privacy'
}

function agent(
  key: string,
  start: number,
  end: number,
  title: Tri,
  summary: Tri,
  category: string,
  apps: readonly SeedAppKey[],
  options: { confidence: number; level?: SeedLevel },
): SeedActivity {
  return { key, start, end, title, summary, category, apps, confidence: options.confidence, level: options.level ?? 1, origin: 'agent' }
}

/** 没有模型时的兜底：按窗口列出用了多久。 */
function overview(key: string, start: number, end: number, { windows }: { windows: readonly [SeedAppKey, string, number][] }): SeedActivity {
  const listed = (unit: string, separator: string) =>
    windows.map(([app, title, minutes]) => `${SEED_APPS[app].name} — ${title}（${minutes} ${unit}）`).join(separator)
  const [first] = windows
  return {
    key,
    start,
    end,
    title: first ? `${SEED_APPS[first[0]].name} — ${first[1]}` : '',
    summary: [
      `根据屏幕记录自动整理，未经模型理解。主要窗口：${listed('分钟', '、')}。`,
      `Assembled from screen records without a model. Main windows: ${listed('min', ', ')}.`,
      `画面の記録から自動で整理（モデル未使用）。主なウィンドウ：${listed('分', '、')}。`,
    ],
    category: 'other',
    apps: windows.map(([app]) => app),
    confidence: undefined,
    level: null,
    origin: 'fallback:overview',
  }
}

/** 离开电脑或暂停记录的一段：由规则写下，没有证据。 */
function placeholder(key: string, start: number, end: number, { paused }: { paused: boolean }): SeedActivity {
  return {
    key,
    start,
    end,
    title: paused ? ['已暂停记录', 'Recording paused', '記録を一時停止'] : ['离开或空闲', 'Away or idle', '離席・アイドル'],
    summary: '',
    category: 'idle',
    apps: [],
    confidence: undefined,
    level: null,
    origin: paused ? 'rule:privacy' : 'rule:idle',
  }
}

export function seedActivities(clock: SeedClock): SeedActivity[] {
  return [...twoDaysAgoActivities(clock), ...yesterdayActivities(clock), ...todayActivities(clock)]
}

function twoDaysAgoActivities(clock: SeedClock): SeedActivity[] {
  return [
    agent(
      'd2-orbit',
      clock.at(-2, 10, 0),
      clock.at(-2, 11, 10),
      ['给 Orbit 的批量标注脚本加去重', "Adding deduplication to Orbit's batch labelling script", 'Orbit の一括ラベリングスクリプトに重複除去を追加'],
      [
        '在 VS Code 里为 batch_label.py 写了 dedupe，并在终端用第 3 批数据试跑，去掉 14 条重复会话。',
        'Wrote dedupe for batch_label.py in VS Code and tried it on batch 3 in the terminal, removing 14 duplicate sessions.',
        'VS Code で batch_label.py に dedupe を実装し、ターミナルで第 3 バッチに試して、重複した 14 件のセッションを取り除いた。',
      ],
      'work',
      ['vscode', 'terminal'],
      { confidence: 0.9 },
    ),
    agent(
      'd2-chat',
      clock.at(-2, 11, 10),
      clock.at(-2, 11, 40),
      ['在实验室频道讨论标注进度和组会时间', 'Lab channel: labelling progress and the meeting time', '研究室チャンネルでラベリングの進み具合とゼミの時間を相談'],
      [
        '健二指出第 3 批有重复数据；佐藤教授把周四的组会改到下午 3 点。',
        "Kenji flagged duplicates in batch 3; Prof. Sato moved Thursday's lab meeting to 3 pm.",
        '健二さんが第 3 バッチの重複を指摘。佐藤先生は木曜のゼミを 15 時からに変更した。',
      ],
      'communication',
      ['slack'],
      { confidence: 0.84 },
    ),
    overview(
      'd2-overview',
      clock.at(-2, 11, 40),
      clock.at(-2, 12, 30),
      { windows: [['safari', 'URLSession | Apple Developer Documentation', 34], ['xcode', 'SyncEngine.swift — Lumen', 16]] },
    ),
    agent(
      'd2-figma',
      clock.at(-2, 13, 40),
      clock.at(-2, 15, 0),
      ['在 Figma 里做 Lumen 编辑器第三版改稿', 'Third pass on the Lumen editor redesign in Figma', 'Figma で Lumen エディタ画面の第 3 版を作成'],
      [
        '调整了工具栏和笔记列表的间距，给同步状态加了一个不打断输入的小圆点提示。',
        'Adjusted the spacing of the toolbar and note list, and added a small dot for sync status that never interrupts typing.',
        'ツールバーとノート一覧の間隔を調整し、同期状態を入力の邪魔にならない小さな点で示すようにした。',
      ],
      'work',
      ['figma'],
      { confidence: 0.81 },
    ),
    agent(
      'd2-paper',
      clock.at(-2, 15, 0),
      clock.at(-2, 15, 40),
      ['修改 UIST 论文草稿的系统设计一节', 'Revising the system design section of the UIST draft', 'UIST 論文ドラフトのシステム設計の節を修正'],
      [
        '通读草稿第 3 页，核对同步流程图的说明，并记下评估部分要改成两个实验。',
        'Read through page 3 of the draft, checked the description of the sync pipeline figure, and noted that the evaluation should become two studies.',
        'ドラフトの 3 ページ目を読み直し、同期パイプラインの図の説明を確認。評価を 2 つの実験にする点をメモした。',
      ],
      'research',
      ['preview'],
      { confidence: 0.77 },
    ),
    agent(
      'd2-dinner',
      clock.at(-2, 15, 40),
      clock.at(-2, 16, 30),
      ['确认周五聚餐的预订', "Confirming Friday's dinner booking", '金曜の食事会の予約を確認'],
      [
        '查看了餐厅的预订确认页：周五 19:00，四位；随后在 Slack 上回复了健二。',
        "Checked the restaurant's confirmation page — Friday 19:00, four guests — then replied to Kenji on Slack.",
        'お店の予約確認ページ（金曜 19:00、4 名）を確認し、そのあと Slack で健二さんに返信した。',
      ],
      'communication',
      ['safari', 'slack'],
      { confidence: 0.72 },
    ),
  ]
}

function yesterdayActivities(clock: SeedClock): SeedActivity[] {
  return [
    agent(
      'y-sync',
      clock.at(-1, 9, 0),
      clock.at(-1, 10, 50),
      ['实现 Lumen 的离线同步队列', "Implementing Lumen's offline sync queue", 'Lumen のオフライン同期キューを実装'],
      [
        '在 Xcode 里编写 SyncEngine 的入队与合并逻辑，用混合逻辑时钟给变更排序；期间在 Slack 上和米娅确认了同步协议的细节。',
        'Wrote the enqueue and merge logic for SyncEngine in Xcode, ordering changes with a hybrid logical clock; checked sync protocol details with Mia on Slack along the way.',
        'Xcode で SyncEngine のキュー追加とマージ処理を書き、変更をハイブリッド論理クロックで順序づけた。途中、Slack でミアさんと同期プロトコルの細部を確認した。',
      ],
      'work',
      ['xcode', 'terminal', 'slack'],
      { confidence: 0.91 },
    ),
    agent(
      'y-fix',
      clock.at(-1, 10, 50),
      clock.at(-1, 12, 10),
      ['修复冲突合并中的时间戳比较错误', 'Fixing the timestamp comparison bug in conflict merging', '競合マージのタイムスタンプ比較の不具合を修正'],
      [
        'MergeTests 有两个用例失败，原因是合并时比较了墙上时间。查了 Swift Forums 上的讨论后改为比较逻辑时钟，14 个测试全部通过。',
        'Two MergeTests cases were failing because the merge compared wall-clock time. After reading a Swift Forums thread, switched to comparing logical clocks and all 14 tests passed.',
        'MergeTests の 2 件が失敗していた。原因はマージ時に壁時計の時刻を比べていたこと。Swift Forums の議論を確認して論理クロックの比較に直し、14 件すべて通った。',
      ],
      'work',
      ['xcode', 'safari'],
      { confidence: 0.88 },
    ),
    placeholder('y-idle', clock.at(-1, 12, 10), clock.at(-1, 13, 15), { paused: false }),
    agent(
      'y-reading',
      clock.at(-1, 13, 15),
      clock.at(-1, 14, 20),
      ['阅读 CRDT 资料并比较同步方案', 'Reading about CRDTs and comparing sync options', 'CRDT の資料を読み、同期方式を比較'],
      [
        '读了一篇 CRDT 入门文章，对比 CloudKit 与自建同步服务后倾向于自建。',
        'Read an introduction to CRDTs, then compared CloudKit with a self-hosted sync service and leaned towards self-hosting.',
        'CRDT の入門記事を読み、CloudKit と自前の同期サービスを比べて、自前で作る方向に傾いた。',
      ],
      'reading',
      ['safari'],
      { confidence: 0.74 },
    ),
    placeholder('y-paused', clock.at(-1, 14, 20), clock.at(-1, 14, 50), { paused: true }),
    agent(
      'y-site',
      clock.at(-1, 14, 50),
      clock.at(-1, 16, 30),
      [
        '重写实验室官网首页的布局，把成员列表改为从 members.json 生成，并在本地预览里逐项核对导航、最新消息与成员照片在窄屏和宽屏下的显示效果',
        'Rebuilding the lab website home page layout, switching the member list to be generated from members.json, and checking navigation, news and member photos in the local preview at both narrow and wide widths',
        '研究室サイトのトップページのレイアウトを書き直し、メンバー一覧を members.json から生成する形に変更したうえで、ローカルプレビューでナビゲーション・お知らせ・メンバー写真の表示を狭い画面と広い画面の両方で確認',
      ],
      [
        '先在 VS Code 里把 index.astro 的首屏拆成 hero 和成员网格两个部分，标题与标语改为从翻译表读取。成员列表不再手写 HTML，而是过滤 members.json 里仍在读的成员后交给 MemberGrid 渲染。接着在 Safari 的本地预览里检查导航、最新消息和成员人数是否正确，发现窄屏下成员照片会被裁掉一部分，调整了网格的最小列宽。最后确认开放日的消息显示在首页顶部。英文版页面还没有动，留到之后处理。',
        "Started in VS Code by splitting the first screen of index.astro into a hero block and a member grid, with the heading and tagline now read from the translation table. The member list is no longer hand-written HTML: active members are filtered out of members.json and handed to MemberGrid. Then checked navigation, the news line and the member count in Safari's local preview, found that member photos were cropped at narrow widths, and adjusted the grid's minimum column width. Finally confirmed that the open-house notice appears at the top of the home page. The English pages are untouched and left for later.",
        'まず VS Code で index.astro のファーストビューをヒーローとメンバーグリッドの 2 つに分け、見出しとキャッチコピーを翻訳テーブルから読むようにした。メンバー一覧は HTML の手書きをやめ、members.json から在籍中のメンバーだけを抜き出して MemberGrid に渡している。続いて Safari のローカルプレビューでナビゲーション、お知らせ、メンバー数を確認したところ、狭い画面でメンバー写真の一部が切れていたため、グリッドの最小列幅を調整した。最後に、オープンラボのお知らせがトップページの先頭に出ることを確かめた。英語版ページにはまだ手をつけておらず、後日対応する。',
      ],
      'work',
      ['vscode', 'safari'],
      { confidence: 0.86 },
    ),
    agent(
      'y-mail',
      clock.at(-1, 16, 30),
      clock.at(-1, 17, 5),
      ['处理邮件', 'Handling email', 'メールの処理'],
      ['在 Mail 里阅读并回复了一封关于论文的邮件。', 'Read and answered an email about the paper in Mail.', 'Mail で論文に関するメールを読み、返信した。'],
      'communication',
      ['mail'],
      { confidence: 0.58 },
    ),
    agent(
      'y-finance',
      clock.at(-1, 20, 0),
      clock.at(-1, 20, 45),
      ['查看信用卡账单和证券账户', 'Checking the card statement and brokerage account', 'カードの利用明細と証券口座を確認'],
      ['', '', ''],
      'other',
      ['mail', 'safari'],
      { confidence: 0.69, level: 2 },
    ),
    agent(
      'y-wrap',
      clock.at(-1, 20, 45),
      clock.at(-1, 22, 30),
      ['记录跑步并整理本周计划', 'Logging runs and tidying the weekly plan', 'ランニングの記録と今週の予定の整理'],
      [
        '在备忘录里补了本周三次跑步的记录，更新了周计划；最后提交并推送了同步模块的修复。',
        "Added this week's three runs to the running log in Notes and updated the weekly plan, then committed and pushed the sync fix.",
        'メモに今週 3 回分のランニングを記録し、週の予定を更新。最後に同期モジュールの修正をコミットしてプッシュした。',
      ],
      'other',
      ['notes', 'terminal'],
      { confidence: 0.8, level: 2 },
    ),
  ]
}

function todayActivities(clock: SeedClock): SeedActivity[] {
  return [
    agent(
      't-export',
      clock.today(9, 10),
      clock.today(10, 20),
      ['实现笔记导出的附件处理', 'Implementing attachment handling for note export', 'ノート書き出しの添付ファイル処理を実装'],
      [
        '在 Xcode 里写 NoteExporter，把附件复制到与笔记同名的文件夹；查了问答网站后，路径用相对还是打包仍未定。',
        'Wrote NoteExporter in Xcode to copy attachments into a folder named after the note; after reading a Q&A thread, relative paths versus a bundled archive is still undecided.',
        'Xcode で NoteExporter を書き、添付をノートと同じ名前のフォルダへコピーするようにした。Q&A サイトも調べたが、相対パスにするかアーカイブにまとめるかはまだ決めていない。',
      ],
      'work',
      ['xcode', 'safari'],
      { confidence: 0.89 },
    ),
    agent(
      't-chat',
      clock.today(10, 20),
      clock.today(10, 50),
      ['在实验室频道同步进度', 'Catching up in the lab channel', '研究室チャンネルで進み具合を共有'],
      ['回复了去重脚本和官网上线的安排。', 'Replied about the dedup script and the plan for putting the new site live.', '重複除去スクリプトとサイト公開の段取りについて返信した。'],
      'communication',
      ['slack'],
      { confidence: 0.83 },
    ),
    agent(
      't-reading',
      clock.today(10, 50),
      clock.today(12, 0),
      ['精读 CRDT 入门文章', 'A close read of the CRDT introduction', 'CRDT 入門の記事を精読'],
      [
        '停在同一页反复读了几分钟，重点是 LWW 对时间戳的依赖和混合逻辑时钟；之后搜索了本地优先软件的相关资料。',
        'Stayed on the same page for several minutes, focusing on how LWW depends on timestamps and on hybrid logical clocks; then searched for material on local-first software.',
        '同じページを数分かけて読み込んだ。LWW がタイムスタンプに依存する点とハイブリッド論理クロックが中心。そのあとローカルファースト・ソフトウェアの資料を検索した。',
      ],
      'reading',
      ['safari'],
      { confidence: 0.78 },
    ),
    agent(
      't-orbit',
      clock.today(13, 0),
      clock.today(14, 10),
      ['用第 3 批数据跑 Orbit 批量标注', "Running Orbit's batch labelling on batch 3", '第 3 バッチで Orbit の一括ラベリングを実行'],
      [
        '脚本处理了 200 条会话，其中 23 条标为需要复核。',
        'The script handled 200 sessions and marked 23 of them as needing review.',
        'スクリプトで 200 件のセッションを処理し、うち 23 件が要確認になった。',
      ],
      'research',
      ['vscode', 'terminal'],
      { confidence: 0.92 },
    ),
    agent(
      't-talk',
      clock.today(13, 15),
      clock.today(13, 55),
      ['看本地优先软件的讲座录像', 'Watching a recorded talk on local-first software', 'ローカルファースト・ソフトウェアの講演動画を視聴'],
      [
        '标注脚本运行时在旁边的窗口播放，讲到离线编辑如何合并。',
        'Played in a window next to the running labelling script; covered how offline edits are merged.',
        'ラベリングのスクリプトを動かしながら隣のウィンドウで再生。オフライン編集のマージの話まで進んだ。',
      ],
      'reading',
      ['safari'],
      { confidence: 0.74 },
    ),
    agent(
      't-figma',
      clock.today(14, 10),
      clock.today(15, 0),
      ['调整编辑器改稿的同步状态提示', 'Refining the sync status indicator in the editor redesign', 'エディタ改修案の同期状態の表示を調整'],
      ['在 Figma 里给同步状态徽标试了两种位置。', 'Tried two placements for the sync status badge in Figma.', 'Figma で同期状態バッジの位置を 2 通り試した。'],
      'work',
      ['figma'],
      { confidence: 0.55 },
    ),
    agent(
      't-site',
      clock.today(15, 0),
      clock.today(16, 20),
      ['把官网成员页改为读取 members.json', "Switching the lab site's people page to members.json", '研究室サイトのメンバーページを members.json から読むように変更'],
      [
        '成员网格改为过滤 members.json 里在读的成员；在本地预览里确认了人数和照片。',
        'The member grid now filters active members out of members.json; the count and photos were checked in the local preview.',
        'メンバーグリッドは members.json から在籍中のメンバーを抜き出すようにし、ローカルプレビューで人数と写真を確認した。',
      ],
      'work',
      ['vscode', 'safari'],
      { confidence: 0.87 },
    ),
    agent(
      't-plan',
      clock.today(16, 20),
      clock.activityEnd,
      ['回复导师邮件并更新周计划', 'Replying to the advisor and updating the weekly plan', '指導教員に返信し、週の予定を更新'],
      [
        '给佐藤教授的回信写了草稿，按两个实验重新排时间；在备忘录里更新了本周计划。',
        "Drafted the reply to Prof. Sato with the schedule reworked around two studies, and updated this week's plan in Notes.",
        '佐藤先生への返信を下書きし、2 つの実験を前提に日程を組み直した。メモの今週の予定も更新した。',
      ],
      'communication',
      ['mail', 'notes'],
      { confidence: 0.82 },
    ),
  ]
}
