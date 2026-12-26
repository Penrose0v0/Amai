/** 用户的笔记与导入的日终摘要。 */
import type { SeedClock } from './clock'
import type { Tri } from './text'

export interface SeedNote {
  scope: { category: string } | { day: string }
  body: Tri
  /** 用户写的，或从旧的 Markdown 记忆导入的日终摘要。 */
  origin: 'user' | 'import:digest'
  createdAt: number
}

export function seedNotes(clock: SeedClock): SeedNote[] {
  const day = (offset: number) => ({ day: clock.dayString(clock.day(offset)) })
  return [
    {
      scope: { category: 'general' },
      origin: 'user',
      createdAt: clock.ago(18.4),
      body: [
        '## 关于我\n\n这一段是我自己写的，Amai 不会改动。\n\n- 硕士二年级，研究个人信息工具\n- 业余时间做独立应用 **Lumen**\n- 喜欢跑步、手冲咖啡和旧书店\n',
        "## About me\n\nI wrote this part myself; Amai leaves it alone.\n\n- Second-year master's student working on personal information tools\n- Building the indie app **Lumen** in my spare time\n- Fond of running, pour-over coffee and second-hand bookshops\n",
        '## 自分について\n\nここは自分で書いたメモで、Amai は変更しない。\n\n- 修士 2 年。個人情報ツールを研究している\n- 空いた時間に個人開発アプリ **Lumen** を作っている\n- ランニング、ハンドドリップのコーヒー、古書店が好き\n',
      ],
    },
    {
      scope: { category: 'work' },
      origin: 'user',
      createdAt: clock.ago(6.2),
      body: [
        '每周五整理一次三个项目的进度。\n同步协议草案放在[设计文档](https://example.com/lumen/sync-protocol)。\n官网上线前要让佐藤教授过目。\n',
        'Review progress on all three projects every Friday.\nThe sync protocol draft lives in the [design doc](https://example.com/lumen/sync-protocol).\nProf. Sato has to see the lab site before it goes live.\n',
        '毎週金曜に 3 つのプロジェクトの進み具合を整理する。\n同期プロトコルの草案は[設計ドキュメント](https://example.com/lumen/sync-protocol)にある。\n研究室サイトは公開前に佐藤先生に見てもらう。\n',
      ],
    },
    {
      scope: day(-2),
      origin: 'import:digest',
      createdAt: Math.min(clock.at(-1, 0, 20), clock.now),
      body: [
        '活跃 5 小时 10 分，10:00–16:30，午间有一段没有记录。\n\n上午给 Orbit 的批量标注脚本加上了去重，用第 3 批数据试跑后去掉了 14 条重复会话；随后在实验室频道里确认了标注进度，组会改到周四下午 3 点。下午在 Figma 里做 Lumen 编辑器的第三版改稿，又通读了 UIST 论文草稿的系统设计一节。\n\n- batch_label.py 支持去重\n- 同步状态改用不打断输入的小圆点提示\n- 周五 19:00 的聚餐已订位，四个人\n',
        "Active for 5 h 10 min between 10:00 and 16:30, with a stretch around midday that was not recorded.\n\nIn the morning Orbit's batch labelling script gained deduplication; a trial run on batch 3 removed 14 duplicate sessions. Labelling progress was then confirmed in the lab channel, and the lab meeting moved to Thursday at 3 pm. The afternoon went to the third pass on the Lumen editor redesign in Figma, followed by a read-through of the system design section of the UIST draft.\n\n- batch_label.py now removes duplicates\n- Sync status is shown as a small dot that never interrupts typing\n- Friday's dinner is booked for 19:00, table for four\n",
        'アクティブ 5 時間 10 分（10:00–16:30）。昼ごろに記録のない時間帯がある。\n\n午前は Orbit の一括ラベリングスクリプトに重複除去を追加し、第 3 バッチで試して重複した 14 件のセッションを取り除いた。続いて研究室チャンネルでラベリングの進み具合を確認し、ゼミは木曜 15 時からに変更になった。午後は Figma で Lumen エディタ画面の第 3 版を進め、UIST 論文ドラフトのシステム設計の節を通して読んだ。\n\n- batch_label.py が重複を取り除けるようになった\n- 同期状態は入力を妨げない小さな点で示す\n- 金曜 19:00 の食事会は 4 名で予約済み\n',
      ],
    },
    {
      scope: day(-1),
      origin: 'import:digest',
      createdAt: Math.min(clock.at(0, 0, 20), clock.now),
      body: [
        '活跃 9 小时 5 分，09:00–22:30，中午离开约一小时，下午暂停记录 30 分钟。\n\n上午集中在 Lumen 的离线同步：写完了同步队列的入队与合并逻辑，并找到冲突合并里用墙上时间比较时间戳的错误，改为比较混合逻辑时钟后 MergeTests 全部通过。下午读了 CRDT 的入门资料，对比 CloudKit 与自建同步服务，随后重写了实验室官网首页的布局。傍晚回复了佐藤教授关于论文初稿的意见。\n\n- 决定放弃 CloudKit，改用自建同步服务\n- 论文改投明年 4 月的 UIST\n- 官网成员列表改为从 members.json 生成\n- 晚上记录了本周的跑步并更新周计划\n',
        "Active for 9 h 5 min between 09:00 and 22:30, with about an hour away at midday and recording paused for 30 minutes in the afternoon.\n\nThe morning went to Lumen's offline sync: the enqueue and merge logic for the sync queue is written, and the merge bug turned out to be a wall-clock timestamp comparison — after switching to hybrid logical clocks every MergeTests case passed. The afternoon was spent reading an introduction to CRDTs, weighing CloudKit against a self-hosted sync service, and rebuilding the lab website's home page layout. In the early evening there was a reply to Prof. Sato's comments on the paper draft.\n\n- Decided to drop CloudKit for a self-hosted sync service\n- The paper will go to UIST next April\n- The member list on the lab site is now generated from members.json\n- Logged this week's runs and updated the weekly plan in the evening\n",
        'アクティブ 9 時間 5 分（09:00–22:30）。昼に 1 時間ほど離席し、午後は 30 分間記録を一時停止。\n\n午前は Lumen のオフライン同期に集中した。同期キューの追加処理とマージ処理を書き上げ、競合マージで壁時計の時刻を比較していた不具合を特定。ハイブリッド論理クロックの比較に直したところ、MergeTests はすべて通った。午後は CRDT の入門資料を読み、CloudKit と自前の同期サービスを比較したあと、研究室サイトのトップページのレイアウトを書き直した。夕方には、論文ドラフトへの佐藤先生のコメントに返信した。\n\n- CloudKit をやめ、自前の同期サービスに切り替えると決めた\n- 論文は来年 4 月の UIST に投稿する\n- サイトのメンバー一覧は members.json から生成するようにした\n- 夜は今週のランニングを記録し、週の予定を更新した\n',
      ],
    },
    {
      scope: day(-1),
      origin: 'user',
      createdAt: clock.at(-1, 12, 5),
      body: [
        '合并的 bug 终于找到了，是拿墙上时间比的。以后凡是排序都用逻辑时钟。\n',
        'Finally found the merge bug — it compared wall-clock time. From now on anything about ordering uses the logical clock.\n',
        'マージのバグをやっと突き止めた。壁時計の時刻を比べていたのが原因。今後、順序に関わるところはすべて論理クロックを使う。\n',
      ],
    },
    {
      scope: day(-1),
      origin: 'user',
      createdAt: clock.at(-1, 22, 40),
      body: [
        '**今天没做完的：**\n\n- 同步协议文档（答应了米娅，*周日前*）\n- 官网英文页面\n- 给健二回复仲裁规则\n\n晚上跑步 5 公里，状态不错。\n',
        '**Left over from today:**\n\n- Sync protocol doc (promised Mia, *by Sunday*)\n- English pages for the lab site\n- Reply to Kenji about the arbitration rule\n\nRan 5 km in the evening and felt good.\n',
        '**今日やり残したこと：**\n\n- 同期プロトコルの文書（ミアさんに約束、*日曜まで*）\n- 研究室サイトの英語ページ\n- 裁定ルールについて健二さんに返信\n\n夜は 5 km 走った。調子は悪くない。\n',
      ],
    },
    {
      scope: day(0),
      origin: 'user',
      createdAt: clock.tail(0.5),
      body: [
        '下午把导出功能的几个想法记在备忘录里了，明天先做「每篇笔记一个文件夹」。\n周五聚餐记得把上次借的书带给小林。\n',
        "Jotted a few export ideas in Notes this afternoon; start with “one folder per note” tomorrow.\nRemember to bring Lin the book I borrowed to Friday's dinner.\n",
        '午後、書き出し機能のアイデアをいくつかメモに書いた。明日はまず「ノートごとに 1 フォルダ」から。\n金曜の食事会に、林さんから借りていた本を忘れずに持っていく。\n',
      ],
    },
  ]
}
