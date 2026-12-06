import AmaiCore
import AmaiStore
import CoreGraphics
import CoreText
import Foundation

/// 隔离预览（--memory-preview）用的合成数据：往一个空的主数据库里写入一位虚构人物（东京的硕士生兼独立开发者，
/// 在做笔记应用 Lumen、实验室官网与标注工具 Orbit）几天里的屏幕记录、活动、记忆与笔记。
///
/// **全部内容都是编出来的**：不读取任何真实数据，不接触真实的数据目录；"截图"是用 CoreGraphics 画的示意图。
/// 除了常规数据，还特意放进了界面需要处理的各种边界情况（重复画面、没有图像、图像未保存或已过期、超长标题、
/// 用户改过的活动与记忆、撤下与合并的记忆、来源已删除的证据等），它们的标识以 `preview-` 开头、名字即含义。
/// 人物（ADR-0016）也是编的：七份档案，其中有两位同名的人、一位有好几个别名的人、一位在好几个分类里都有记忆的人、
/// 一条待确认的合并建议、一对已经合并的档案、一份用户自己建的与一份用户改过的；另外留了几条没有关联到人物的社交记忆。
enum PreviewDatabaseSeed {
    enum Language: String, Sendable { case zhHans = "zh-Hans", en, ja }

    enum SeedError: Error, Equatable { case rejected(String) }

    /// 写多少数据。`--preview-scale empty|large` 用来检查空状态与数据很多时的排版。
    enum Scale: String, Sendable {
        /// 平常的那一套。
        case normal
        /// 什么都不写：每一页都是空状态。
        case empty
        /// 平常的那一套之外，再加几百条记忆与几十份人物档案（十几个项目、有的项目几十条）。
        case large
    }

    /// 往一个空的主数据库里写入合成的感知数据、活动、记忆、笔记与来源关联。`now` 是"现在"，数据相对它往前排。
    /// `now` 不应晚于真实时间：删除一个时刻（墓碑）只覆盖真实的过去。数据库需要开在目录上（图像要有地方放）。
    static func populate(
        _ database: AmaiDatabase, language: Language, scale: Scale = .normal, now: Date = Date(), calendar: Calendar = .current
    ) async throws {
        guard scale != .empty else { return }
        var seeder = PreviewSeeder(database: database, language: language, clock: SeedClock(now: now, calendar: calendar))
        try await seeder.writeObservations()
        try await seeder.writeActivities()
        try await seeder.writeNotes()
        try await seeder.writeMemories()
        try await seeder.writePeople()
        if scale == .large { try await seeder.writeBulk() }
        // 放在最后：删除会留下墓碑，之后与那一刻重叠的活动就写不进去了。
        try await seeder.eraseOneMoment()
    }
}

// MARK: - 时间

/// 把"今天几点""昨天几点"换成具体时刻。今天的时间线按名义钟点（09:10–17:30）写，再整体缩放到已经过去的时段里，
/// 所以不管 `now` 是一天里的什么时候，都不会写出未来的时间。
private struct SeedClock: Sendable {
    let now: Date
    let calendar: Calendar
    /// 今天 0 点。
    let midnight: Date
    /// 今天的屏幕记录从何时开始、到何时为止（"现在"前约 5 分钟）。
    let sessionStart: Date
    let sessionEnd: Date
    /// 今天最后一条活动的结束时间（"现在"前约 45 分钟）：之后的屏幕记录还没有被整理成活动。
    let activityEnd: Date

    private static let nominalStart = 9.0 * 3600 + 10 * 60
    private static let nominalEnd = 17.0 * 3600 + 30 * 60

    init(now: Date, calendar: Calendar) {
        self.now = now
        self.calendar = calendar
        midnight = calendar.startOfDay(for: now)
        let elapsed = now.timeIntervalSince(midnight)
        // 刚过零点时按比例缩短，不写到昨天去。
        sessionEnd = now.addingTimeInterval(-min(300, elapsed * 0.1))
        var start = midnight.addingTimeInterval(Self.nominalStart)
        // 今天还没过去多少：把"今天"压进最近的三个小时里，最早到 0 点。
        if sessionEnd.timeIntervalSince(start) < 3 * 3600 { start = max(midnight, sessionEnd.addingTimeInterval(-3 * 3600)) }
        sessionStart = start
        let span = sessionEnd.timeIntervalSince(start)
        var lastActivity = now.addingTimeInterval(-45 * 60)
        if lastActivity.timeIntervalSince(start) < span * 0.5 { lastActivity = start.addingTimeInterval(span * 0.6) }
        activityEnd = lastActivity
    }

    /// 往前第几天的 0 点（0 是今天，-1 是昨天）。
    func day(_ offset: Int) -> Date {
        calendar.date(byAdding: .day, value: offset, to: midnight) ?? midnight.addingTimeInterval(Double(offset) * 86_400)
    }

    /// 过去某一天的钟点。
    func at(_ offset: Int, _ hour: Int, _ minute: Int) -> Date {
        day(offset).addingTimeInterval(Double(hour * 3600 + minute * 60))
    }

    /// 今天的名义钟点对应的真实时刻。
    func today(_ hour: Int, _ minute: Int) -> Date {
        let fraction = (Double(hour * 3600 + minute * 60) - Self.nominalStart) / (Self.nominalEnd - Self.nominalStart)
        return sessionStart.addingTimeInterval(fraction * activityEnd.timeIntervalSince(sessionStart))
    }

    /// 最后一条活动之后、还没被整理的那一段里的时刻（0…1）。
    func tail(_ fraction: Double) -> Date {
        activityEnd.addingTimeInterval(fraction * sessionEnd.timeIntervalSince(activityEnd))
    }

    /// 多少天之前（可以是小数）。记忆与笔记的创建、修改时间用它铺开。
    func ago(_ days: Double) -> Date { now.addingTimeInterval(-days * 86_400) }

    /// yyyy-MM-dd，按 `calendar` 的时区。
    func dayString(_ date: Date) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}

// MARK: - 屏幕记录的描述

/// 示意图的版式：不同的应用画成明显不同的样子。
private enum SeedLook: Sendable { case code, browser, chat, mail, terminal, notes, canvas, document, none }

private struct SeedApp: Sendable {
    let name: String
    /// 真实、常见的 bundle id：界面据此解析应用名与图标。
    let bundle: String
    /// 每个应用一个固定的窗口号：图像按"同一个面"去重。
    let windowId: UInt32
    let look: SeedLook
    let dark: Bool
    let accent: UInt32

    static let xcode = SeedApp(name: "Xcode", bundle: "com.apple.dt.Xcode", windowId: 101, look: .code, dark: false, accent: 0x1E6FE0)
    static let vscode = SeedApp(name: "Code", bundle: "com.microsoft.VSCode", windowId: 102, look: .code, dark: true, accent: 0x1C8AD6)
    static let safari = SeedApp(name: "Safari", bundle: "com.apple.Safari", windowId: 103, look: .browser, dark: false, accent: 0x0A84FF)
    static let slack = SeedApp(name: "Slack", bundle: "com.tinyspeck.slackmacgap", windowId: 104, look: .chat, dark: false, accent: 0x4A154B)
    static let mail = SeedApp(name: "Mail", bundle: "com.apple.mail", windowId: 105, look: .mail, dark: false, accent: 0x2F7DE1)
    static let terminal = SeedApp(name: "Terminal", bundle: "com.apple.Terminal", windowId: 106, look: .terminal, dark: true, accent: 0x33D17A)
    static let notes = SeedApp(name: "Notes", bundle: "com.apple.Notes", windowId: 107, look: .notes, dark: false, accent: 0xF2C037)
    static let figma = SeedApp(name: "Figma", bundle: "com.figma.Desktop", windowId: 108, look: .canvas, dark: true, accent: 0xA259FF)
    static let preview = SeedApp(name: "Preview", bundle: "com.apple.Preview", windowId: 109, look: .document, dark: false, accent: 0x8E8E93)
    static let finder = SeedApp(name: "Finder", bundle: "com.apple.finder", windowId: 110, look: .none, dark: false, accent: 0x8E8E93)
}

private struct SeedLine: Sendable {
    var text: String
    /// nil：还没有做 L0–L3 的分类。
    var privacy: PrivacyVerdict?
}

/// 一个窗口里的一屏内容。同一个 `app` + `title` 在主数据库里是同一个上下文。
private struct SeedScene: Sendable {
    var app: SeedApp
    var title: String?
    var lines: [SeedLine]
    /// 应用与标题的等级；nil 是未分类（还没被记忆生成处理过的画面）。
    var appLevel: PrivacyLevel? = .shareable
    var titleLevel: PrivacyLevel? = .personal
}

/// 一条要写入的屏幕记录。
private struct SeedShot: Sendable {
    enum Image: Sendable { case stored, none, withheld(ImageWithheldReason) }

    var id: String
    var time: Date
    var scene: SeedScene
    var image = Image.stored
    var scope = "window"
    var redactionCount = 0
    var truncated = false
    var axBlocks: [BlockWrite] = []
    var axFocus: AXFocusWrite?
}

private struct SeedActivity {
    var key: String
    var start: Date
    var end: Date
    var title: String
    var summary: String
    var category: ActivityCategory
    var apps: [SeedApp]
    var confidence: Double?
    /// 模型声明的等级（存储层再与关键证据取高）；nil 是没有声明。
    var level: PrivacyLevel?
    var author: WriteAuthor
    /// 是否引用时间范围内的屏幕记录作为证据。规则写下的"空闲""已暂停"没有证据。
    var cites = true
}

private struct SeedMemory {
    var key: String?
    var category: String
    var section: String
    var text: String
    var attributes: [String: String] = [:]
    var sourceDays: [String] = []
    var author: WriteAuthor
    var privacy: DerivedPrivacy
    /// 多少天之前创建。
    var age: Double
    var evidence: [LinkWrite] = []
}

// MARK: - 写入

private struct PreviewSeeder {
    typealias Tri = (String, String, String)

    let database: AmaiDatabase
    let language: PreviewDatabaseSeed.Language
    let clock: SeedClock
    var shots: [SeedShot] = []
    /// 活动与记忆的标识由存储层生成：按这里的名字记下，后面的关联与修改用它查。
    var activityIds: [String: String] = [:]
    var memoryIds: [String: String] = [:]

    /// 声明"做过本地 L4 检测"：不带它的内容块会被存成 L4。
    static let cloudCheck = "preview"
    static let model = PrivacyBasis.model("preview-model")

    func t(_ zh: String, _ en: String, _ ja: String) -> String {
        switch language {
        case .zhHans: zh
        case .en: en
        case .ja: ja
        }
    }

    func t(_ tri: Tri) -> String { t(tri.0, tri.1, tri.2) }

    /// 随语言变化的若干行，同一个等级（nil：未分类）。
    func lines(_ level: PrivacyLevel?, _ rows: [Tri]) -> [SeedLine] {
        rows.map { SeedLine(text: t($0), privacy: level.map { PrivacyVerdict(level: $0, basis: Self.model) }) }
    }

    /// 代码与终端输出：三种语言下都一样。
    func code(_ level: PrivacyLevel?, _ rows: [String]) -> [SeedLine] {
        rows.map { SeedLine(text: $0, privacy: level.map { PrivacyVerdict(level: $0, basis: Self.model) }) }
    }

    func code(_ rows: [String]) -> [SeedLine] { code(.personal, rows) }

    func require(_ ids: [String: String], _ key: String) throws -> String {
        guard let id = ids[key] else { throw PreviewDatabaseSeed.SeedError.rejected("unknown key \(key)") }
        return id
    }

    // MARK: 屏幕记录

    mutating func writeObservations() async throws {
        planEarlierDays()
        planYesterday()
        planToday()
        // 按时间先后写入：内容块与图像的去重都以更早的那一条为准，和真实的采集顺序一致。
        shots.sort { $0.time < $1.time }
        for (index, shot) in shots.enumerated() { try await write(shot, index: index) }
        // 昨天下午暂停记录的那半小时：感知层只留下被跳过的采集，没有任何内容。
        for (index, minute) in [21, 35, 49].enumerated() {
            _ = try await database.write(CaptureWrite(
                id: "capture-preview-paused-\(index + 1)", wallTime: clock.at(-1, 14, minute), monoTime: monoTime(clock.at(-1, 14, minute)),
                triggerKind: "timer", skipReason: "userPaused", origin: "batch"
            ))
        }
        // 图像的保留期限：界线划在十天前，只有二十天前的那一张过期（文字仍在）。
        _ = try await database.purgeImages(olderThan: clock.day(-10))
    }

    /// 记下一条屏幕记录。`count` 只取场景的前几行（同一个窗口在不同时刻写到、滚到了不同的位置）。
    mutating func add(
        _ time: Date, _ scene: SeedScene, _ count: Int? = nil, id: String? = nil, image: SeedShot.Image = .stored,
        configure: (inout SeedShot) -> Void = { _ in }
    ) {
        var scene = scene
        if let count { scene.lines = Array(scene.lines.prefix(count)) }
        // 不写未来的时间：今天被压得很短时，固定的秒数偏移可能越过"现在"。
        var shot = SeedShot(id: id ?? String(format: "preview-obs-%02d", shots.count + 1), time: min(time, clock.sessionEnd), scene: scene, image: image)
        configure(&shot)
        shots.append(shot)
    }

    func monoTime(_ time: Date) -> UInt64 {
        UInt64(max(0, time.timeIntervalSince(clock.day(-30))) * 1_000_000_000)
    }

    private func write(_ shot: SeedShot, index: Int) async throws {
        let scene = shot.scene
        let isAppSwitch = shot.scope == "app"
        let rendered = SeedScreen.render(scene.app, title: scene.title, lines: scene.lines.map(\.text), language: language)
        let blocks = zip(scene.lines, rendered.boxes).enumerated().map { ordinal, pair in
            BlockWrite(
                text: pair.0.text, box: pair.1, confidence: Float(0.99 - Double((ordinal * 7 + index) % 16) / 100),
                privacy: pair.0.privacy, cloudCheck: Self.cloudCheck
            )
        }
        let observation = ObservationWrite(
            id: shot.id, scope: shot.scope, displayId: 1, windowId: isAppSwitch ? nil : scene.app.windowId,
            context: ContextWrite(
                appName: scene.app.name, bundleId: scene.app.bundle, windowTitle: scene.title,
                appPrivacy: scene.appLevel.map { PrivacyVerdict(level: $0, basis: Self.model) },
                titlePrivacy: scene.titleLevel.map { PrivacyVerdict(level: $0, basis: Self.model) }, cloudCheck: Self.cloudCheck
            ),
            // 时间线挑的是焦点窗口的画面。
            isFocused: true, blocks: blocks.isEmpty ? nil : blocks, redactionCount: shot.redactionCount, truncated: shot.truncated,
            ocrState: isAppSwitch ? "skipped:app" : blocks.isEmpty ? "empty" : "fresh", redactionVersion: 1,
            frame: isAppSwitch ? nil : CGRect(x: 0, y: 0, width: SeedScreen.width, height: SeedScreen.height),
            zOrder: isAppSwitch ? nil : 0, layer: isAppSwitch ? nil : 0, visibleFraction: isAppSwitch ? nil : 1,
            axBlocks: shot.axBlocks.isEmpty ? nil : shot.axBlocks, axState: shot.axBlocks.isEmpty ? "none" : "fresh", axFocus: shot.axFocus
        )
        let triggers = ["timer", "typingPause", "windowFocus", "scrollStop", "click", "visualChange"]
        let outcome = try await database.write(CaptureWrite(
            id: "capture-\(shot.id)", wallTime: shot.time, monoTime: monoTime(shot.time),
            triggerKind: isAppSwitch ? "appSwitch" : triggers[index % triggers.count],
            idleSeconds: Double(index % 7) * 1.5, origin: "batch", observations: [observation], keyIdleSeconds: Double(index % 5) * 2.5
        ))
        guard case .written = outcome else { throw PreviewDatabaseSeed.SeedError.rejected("capture \(shot.id): \(outcome)") }

        switch shot.image {
        case .none:
            break
        case .withheld(let reason):
            _ = try await database.markImageWithheld(observationId: shot.id, reason: reason)
        case .stored:
            guard let image = rendered.image else { throw PreviewDatabaseSeed.SeedError.rejected("no image for \(shot.id)") }
            // `alreadyRedacted` 是"这张图已经脱敏"的声明：这里的像素是上面自己画出来的示意图，没有任何真实画面。
            switch try await database.attachImage(.alreadyRedacted(image, state: .noneNeeded, version: 1), to: shot.id) {
            case .stored, .reused: break
            case let other: throw PreviewDatabaseSeed.SeedError.rejected("image for \(shot.id): \(other)")
            }
        }
    }

    // MARK: 活动

    mutating func writeActivities() async throws {
        for activity in twoDaysAgoActivities() + yesterdayActivities() + todayActivities() { try await write(activity) }
        // 用户事后改过的一条：标题与摘要换成自己的说法，从此受用户修改保护。
        if var edited = yesterdayActivities().first(where: { $0.key == "y-mail" }) {
            edited.title = t("回复佐藤教授关于论文初稿的意见", "Replying to Prof. Sato's comments on the draft", "論文ドラフトへの佐藤先生のコメントに返信")
            edited.summary = t(
                "老师建议把评估扩展成两个实验，并改投 UIST。先回信确认，时间表周末再排。",
                "He suggests two studies for the evaluation and aiming for UIST instead. Replied to confirm; I'll redo the schedule at the weekend.",
                "評価を 2 つの実験に広げ、UIST を目指すよう勧められた。まず了承の返信を送り、スケジュールは週末に組み直す。"
            )
            _ = try await database.upsertActivity(
                write(of: edited, id: try require(activityIds, "y-mail")), by: .user, now: min(clock.at(-1, 21, 30), clock.now)
            )
        }
    }

    private func write(of activity: SeedActivity, id: String? = nil) -> ActivityWrite {
        ActivityWrite(
            id: id, day: clock.dayString(activity.start), start: activity.start, end: activity.end,
            title: activity.title, summary: activity.summary, category: activity.category.rawValue,
            apps: activity.apps.map(\.bundle), confidence: activity.confidence,
            privacy: .inherited(floor: PrivacyFloor(level: activity.level))
        )
    }

    private mutating func write(_ activity: SeedActivity) async throws {
        var links: [LinkWrite] = []
        if activity.cites {
            // 证据是时间范围内有内容的屏幕记录：前三条是关键证据，其余只算覆盖范围；模型写的活动再引用其中两个内容块。
            let inside = shots.filter { $0.time >= activity.start && $0.time <= activity.end && $0.scope != "app" }
            let isAgent = if case .agent = activity.author { true } else { false }
            links = inside.enumerated().map { LinkWrite(.observation($1.id), role: $0 < 3 || !isAgent ? .key : .coverage) }
            if isAgent, let first = inside.first {
                links += try await blockIds(first.id).prefix(2).map { LinkWrite(.block($0)) }
            }
        }
        let outcome = try await database.upsertActivity(
            write(of: activity), links: links, by: activity.author, now: min(activity.end.addingTimeInterval(12 * 60), clock.now)
        )
        guard let id = outcome.id else { throw PreviewDatabaseSeed.SeedError.rejected("activity \(activity.key): \(outcome)") }
        activityIds[activity.key] = id
    }

    func blockIds(_ observationId: String) async throws -> [Int64] {
        guard let detail = try await database.observation(id: observationId, as: .owner) else {
            throw PreviewDatabaseSeed.SeedError.rejected("observation \(observationId) is missing")
        }
        return detail.blocks.map(\.id)
    }

    // MARK: 笔记

    func writeNotes() async throws {
        let mine = PrivacyVerdict(level: .personal, basis: .user)
        let migrated = PrivacyVerdict(level: .personal, basis: .rule("migration"))
        let today = clock.dayString(clock.midnight), yesterday = clock.dayString(clock.day(-1)), earlier = clock.dayString(clock.day(-2))

        // 分区里的手写笔记（旧 Markdown 记忆里系统区块之外的内容）。
        _ = try await database.createNote(scope: .category("general"), body: t(
            "## 关于我\n\n这一段是我自己写的，Amai 不会改动。\n\n- 硕士二年级，研究个人信息工具\n- 业余时间做独立应用 **Lumen**\n- 喜欢跑步、手冲咖啡和旧书店\n",
            "## About me\n\nI wrote this part myself; Amai leaves it alone.\n\n- Second-year master's student working on personal information tools\n- Building the indie app **Lumen** in my spare time\n- Fond of running, pour-over coffee and second-hand bookshops\n",
            "## 自分について\n\nここは自分で書いたメモで、Amai は変更しない。\n\n- 修士 2 年。個人情報ツールを研究している\n- 空いた時間に個人開発アプリ **Lumen** を作っている\n- ランニング、ハンドドリップのコーヒー、古書店が好き\n"
        ), privacy: mine, by: .user, now: clock.ago(18.4))
        _ = try await database.createNote(scope: .category("work"), body: t(
            "每周五整理一次三个项目的进度。\n同步协议草案放在[设计文档](https://example.com/lumen/sync-protocol)。\n官网上线前要让佐藤教授过目。\n",
            "Review progress on all three projects every Friday.\nThe sync protocol draft lives in the [design doc](https://example.com/lumen/sync-protocol).\nProf. Sato has to see the lab site before it goes live.\n",
            "毎週金曜に 3 つのプロジェクトの進み具合を整理する。\n同期プロトコルの草案は[設計ドキュメント](https://example.com/lumen/sync-protocol)にある。\n研究室サイトは公開前に佐藤先生に見てもらう。\n"
        ), privacy: mine, by: .user, now: clock.ago(6.2))

        // 两天前与昨天：导入的日终摘要；今天还没有摘要。
        _ = try await database.createNote(scope: .day(earlier), body: t(
            "活跃 5 小时 10 分，10:00–16:30，午间有一段没有记录。\n\n上午给 Orbit 的批量标注脚本加上了去重，用第 3 批数据试跑后去掉了 14 条重复会话；随后在实验室频道里确认了标注进度，组会改到周四下午 3 点。下午在 Figma 里做 Lumen 编辑器的第三版改稿，又通读了 UIST 论文草稿的系统设计一节。\n\n- batch_label.py 支持去重\n- 同步状态改用不打断输入的小圆点提示\n- 周五 19:00 的聚餐已订位，四个人\n",
            "Active for 5 h 10 min between 10:00 and 16:30, with a stretch around midday that was not recorded.\n\nIn the morning Orbit's batch labelling script gained deduplication; a trial run on batch 3 removed 14 duplicate sessions. Labelling progress was then confirmed in the lab channel, and the lab meeting moved to Thursday at 3 pm. The afternoon went to the third pass on the Lumen editor redesign in Figma, followed by a read-through of the system design section of the UIST draft.\n\n- batch_label.py now removes duplicates\n- Sync status is shown as a small dot that never interrupts typing\n- Friday's dinner is booked for 19:00, table for four\n",
            "アクティブ 5 時間 10 分（10:00–16:30）。昼ごろに記録のない時間帯がある。\n\n午前は Orbit の一括ラベリングスクリプトに重複除去を追加し、第 3 バッチで試して重複した 14 件のセッションを取り除いた。続いて研究室チャンネルでラベリングの進み具合を確認し、ゼミは木曜 15 時からに変更になった。午後は Figma で Lumen エディタ画面の第 3 版を進め、UIST 論文ドラフトのシステム設計の節を通して読んだ。\n\n- batch_label.py が重複を取り除けるようになった\n- 同期状態は入力を妨げない小さな点で示す\n- 金曜 19:00 の食事会は 4 名で予約済み\n"
        ), privacy: migrated, by: .importedDigest, now: min(clock.at(-1, 0, 20), clock.now))
        _ = try await database.createNote(scope: .day(yesterday), body: t(
            "活跃 9 小时 5 分，09:00–22:30，中午离开约一小时，下午暂停记录 30 分钟。\n\n上午集中在 Lumen 的离线同步：写完了同步队列的入队与合并逻辑，并找到冲突合并里用墙上时间比较时间戳的错误，改为比较混合逻辑时钟后 MergeTests 全部通过。下午读了 CRDT 的入门资料，对比 CloudKit 与自建同步服务，随后重写了实验室官网首页的布局。傍晚回复了佐藤教授关于论文初稿的意见。\n\n- 决定放弃 CloudKit，改用自建同步服务\n- 论文改投明年 4 月的 UIST\n- 官网成员列表改为从 members.json 生成\n- 晚上记录了本周的跑步并更新周计划\n",
            "Active for 9 h 5 min between 09:00 and 22:30, with about an hour away at midday and recording paused for 30 minutes in the afternoon.\n\nThe morning went to Lumen's offline sync: the enqueue and merge logic for the sync queue is written, and the merge bug turned out to be a wall-clock timestamp comparison — after switching to hybrid logical clocks every MergeTests case passed. The afternoon was spent reading an introduction to CRDTs, weighing CloudKit against a self-hosted sync service, and rebuilding the lab website's home page layout. In the early evening there was a reply to Prof. Sato's comments on the paper draft.\n\n- Decided to drop CloudKit for a self-hosted sync service\n- The paper will go to UIST next April\n- The member list on the lab site is now generated from members.json\n- Logged this week's runs and updated the weekly plan in the evening\n",
            "アクティブ 9 時間 5 分（09:00–22:30）。昼に 1 時間ほど離席し、午後は 30 分間記録を一時停止。\n\n午前は Lumen のオフライン同期に集中した。同期キューの追加処理とマージ処理を書き上げ、競合マージで壁時計の時刻を比較していた不具合を特定。ハイブリッド論理クロックの比較に直したところ、MergeTests はすべて通った。午後は CRDT の入門資料を読み、CloudKit と自前の同期サービスを比較したあと、研究室サイトのトップページのレイアウトを書き直した。夕方には、論文ドラフトへの佐藤先生のコメントに返信した。\n\n- CloudKit をやめ、自前の同期サービスに切り替えると決めた\n- 論文は来年 4 月の UIST に投稿する\n- サイトのメンバー一覧は members.json から生成するようにした\n- 夜は今週のランニングを記録し、週の予定を更新した\n"
        ), privacy: migrated, by: .importedDigest, now: min(clock.at(0, 0, 20), clock.now))

        // 用户写在某一天里的笔记：昨天两条（其中一条带一点 Markdown），今天一条。
        _ = try await database.createNote(scope: .day(yesterday), body: t(
            "合并的 bug 终于找到了，是拿墙上时间比的。以后凡是排序都用逻辑时钟。\n",
            "Finally found the merge bug — it compared wall-clock time. From now on anything about ordering uses the logical clock.\n",
            "マージのバグをやっと突き止めた。壁時計の時刻を比べていたのが原因。今後、順序に関わるところはすべて論理クロックを使う。\n"
        ), privacy: mine, by: .user, now: clock.at(-1, 12, 5))
        _ = try await database.createNote(scope: .day(yesterday), body: t(
            "**今天没做完的：**\n\n- 同步协议文档（答应了米娅，*周日前*）\n- 官网英文页面\n- 给健二回复仲裁规则\n\n晚上跑步 5 公里，状态不错。\n",
            "**Left over from today:**\n\n- Sync protocol doc (promised Mia, *by Sunday*)\n- English pages for the lab site\n- Reply to Kenji about the arbitration rule\n\nRan 5 km in the evening and felt good.\n",
            "**今日やり残したこと：**\n\n- 同期プロトコルの文書（ミアさんに約束、*日曜まで*）\n- 研究室サイトの英語ページ\n- 裁定ルールについて健二さんに返信\n\n夜は 5 km 走った。調子は悪くない。\n"
        ), privacy: mine, by: .user, now: clock.at(-1, 22, 40))
        _ = try await database.createNote(scope: .day(today), body: t(
            "下午把导出功能的几个想法记在备忘录里了，明天先做「每篇笔记一个文件夹」。\n周五聚餐记得把上次借的书带给小林。\n",
            "Jotted a few export ideas in Notes this afternoon; start with “one folder per note” tomorrow.\nRemember to bring Lin the book I borrowed to Friday's dinner.\n",
            "午後、書き出し機能のアイデアをいくつかメモに書いた。明日はまず「ノートごとに 1 フォルダ」から。\n金曜の食事会に、林さんから借りていた本を忘れずに持っていく。\n"
        ), privacy: mine, by: .user, now: clock.tail(0.5))
    }

    // MARK: 记忆

    mutating func writeMemories() async throws {
        for memory in try await memoryList() {
            let created = try await database.createMemory(
                MemoryWrite(
                    category: memory.category, section: memory.section, text: memory.text, attributes: memory.attributes,
                    sourceDays: memory.sourceDays, privacy: memory.privacy
                ),
                links: memory.evidence, by: memory.author, now: clock.ago(memory.age)
            )
            guard !created.alreadyExisted else { throw PreviewDatabaseSeed.SeedError.rejected("duplicate memory text: \(memory.text)") }
            if let key = memory.key { memoryIds[key] = created.id }
        }
        try await reviseMemories()
    }

    /// 创建之后发生的事：模型的改写、用户的确认与修改、撤下、合并。顺序有讲究——用户碰过的记忆模型就不能再改。
    private func reviseMemories() async throws {
        func id(_ key: String) throws -> String { try require(memoryIds, key) }
        func rewrite(_ key: String, _ text: Tri, age: Double, level: PrivacyLevel? = nil) async throws {
            try await database.updateMemory(
                id: try id(key), MemoryChange(text: t(text), floor: PrivacyFloor(level: level)), by: run(age), now: clock.ago(age)
            )
        }

        // 模型改写过的四条（其中一条两次）：留下历史版本，修改时间很近。
        try await rewrite("status", (
            "这两周主要在做 Lumen 的离线同步", "The last two weeks have gone mostly to Lumen's offline sync", "この 2 週間は主に Lumen のオフライン同期を進めている"
        ), age: 4.3)
        try await rewrite("status", (
            "这几周主要精力在 Lumen 的离线同步和 UIST 论文修改上，另外抽空推进官网改版与 Orbit 的标注",
            "Recent weeks have gone mostly to Lumen's offline sync and revising the UIST paper, with the lab website redesign and Orbit's labelling fitted in around them",
            "ここ数週間は Lumen のオフライン同期と UIST 論文の修正が中心で、合間に研究室サイトの改修と Orbit のラベリングを進めている"
        ), age: 0.11)
        try await rewrite("sync-queue", (
            "正在实现离线同步队列，变更按混合逻辑时钟排序；入队与合并逻辑已经写完",
            "Building the offline sync queue, with changes ordered by a hybrid logical clock; the enqueue and merge logic is written",
            "オフライン同期キューを実装中。変更はハイブリッド論理クロックで順序づける。キューへの追加とマージの処理は書き終えた"
        ), age: 0.9)
        try await rewrite("orbit-name", (
            "项目原名 Atlas，因为和别的项目重名，11 月初改名为 Orbit",
            "The project was called Atlas until early November, when it was renamed Orbit because the old name clashed with another project",
            "プロジェクトは当初 Atlas という名前だったが、ほかのプロジェクトと重なるため 11 月初めに Orbit に改名した"
        ), age: 2.2)
        try await rewrite("sleep", (
            "最近经常凌晨 1 点后才睡，白天容易犯困",
            "Has often been going to bed after 1 am lately and feels drowsy during the day",
            "最近は午前 1 時過ぎに寝ることが多く、日中に眠くなりやすい"
        ), age: 0.6, level: .sensitive)

        // 用户确认过的两条。
        try await database.confirmMemory(id: try id("morning-coding"), now: clock.ago(5.1))
        try await database.confirmMemory(id: try id("site-deadline"), now: clock.ago(1.3))

        // 用户改过的三条：留下历史版本，并从此受用户修改保护。
        try await database.updateMemory(id: try id("testflight"), MemoryChange(text: t(
            "计划 12 月中旬发出 TestFlight 内测版", "Aiming to ship a TestFlight beta in mid-December", "12 月中旬に TestFlight のベータ版を出す予定"
        )), by: .user, now: clock.ago(1.6))
        try await database.updateMemory(id: try id("no-phd"), MemoryChange(text: t(
            "经过考虑，决定不读博士，毕业后直接工作",
            "After thinking it over, decided not to pursue a PhD and to take a job after graduating",
            "よく考えた結果、博士課程には進まず、修了後に就職することにした"
        )), by: .user, now: clock.ago(8.5))
        try await database.updateMemory(id: try id("dinner"), MemoryChange(text: t(
            "周五晚上 7 点和小林、健二他们四个人吃饭，餐厅已订位",
            "Dinner for four with Lin, Kenji and others on Friday at 7 pm; the table is booked",
            "金曜 19 時に林さん、健二さんたちと 4 人で食事。お店は予約済み"
        )), by: .user, now: clock.ago(0.3))

        // 撤下的三条（目标、健康、工作各一），与一对合并的记忆。
        try await database.retireMemory(id: try id("retired-goal"), by: run(6.4), now: clock.ago(6.4))
        try await database.retireMemory(id: try id("retired-health"), by: run(3.2), now: clock.ago(3.2))
        try await database.retireMemory(id: try id("retired-work"), by: run(11.5), now: clock.ago(11.5))
        try await database.mergeMemories(keeping: try id("protocol"), merging: [try id("protocol-old")], by: run(0.85), now: clock.ago(0.85))
    }

    // MARK: 人物

    /// 人物档案与它们关联的记忆。名字都是编的；谁关联了哪条记忆是这里直接写下的，不是从文字里认出来的。
    func writePeople() async throws {
        func memory(_ key: String) throws -> String { try require(memoryIds, key) }
        func values(_ attributes: [String: Tri]) -> [String: String] { attributes.mapValues { t($0) } }
        /// Amai 整理时建的档案：等级是它声明的下限，再与来源证据取高。
        func found(
            _ name: Tri, aliases: [Tri] = [], _ attributes: [String: Tri], age: Double, sources: [EvidenceTarget] = [], memories: [String]
        ) async throws -> PersonRecord {
            try await database.createPerson(
                PersonWrite(
                    displayName: t(name), aliases: aliases.map { t($0) }, attributes: values(attributes),
                    privacy: .inherited(floor: PrivacyFloor(level: .personal))
                ),
                sources: sources, memories: memories, by: run(age), now: clock.ago(age)
            )
        }
        let lab: Tri = ("东都大学 人机交互实验室", "HCI Lab, Toto University", "東都大学 HCI 研究室")
        let mail = try await blockIds("preview-advisor-mail"), chat = try await blockIds("preview-slack-dm")

        // 导师：好几个称呼，在社交、工作、综合、目标四个分类里都有记忆；用户后来补了一条备注（档案从此受保护）。
        let sato = try await found(
            ("佐藤 诚", "Makoto Sato", "佐藤 誠"),
            aliases: [("佐藤教授", "Prof. Sato", "佐藤先生"), ("佐藤老师", "Sato-sensei", "佐藤教授")],
            [
                PersonAttribute.relationship: ("导师", "Advisor", "指導教員"), PersonAttribute.organization: lab,
                PersonAttribute.role: ("教授", "Professor", "教授"),
            ],
            age: 10.5, sources: [.activity(try require(activityIds, "y-mail")), .block(mail[0])],
            memories: [try memory("sato-relation"), try memory("sato-talk"), try memory("site-deadline"), try memory("key-people"), try memory("uist-plan")]
        )
        try await database.updatePerson(
            id: sato.id,
            PersonChange(
                aliases: sato.aliases + ["Sato Makoto"],
                attributes: sato.attributes.merging([
                    PersonAttribute.contact: "sato@hci-lab.example",
                    PersonAttribute.note: t(
                        "每两周周四下午面谈一次；找他邮件比 Slack 快。", "We meet every other Thursday afternoon; email reaches him faster than Slack.",
                        "隔週木曜の午後に面談。Slack よりメールのほうが返信が早い。"
                    ),
                    "office": t("3 号馆 512 室", "Building 3, Room 512", "3 号館 512 号室"),
                ]) { _, new in new }
            ),
            by: .user, now: clock.ago(2.3)
        )

        // 合作者：Slack 里的"米娅"，与从邮件签名里记下的"Mia Chen"是两份档案——Amai 建议合并，等用户确认。
        let mia = try await found(
            ("米娅", "Mia", "ミア"),
            [
                PersonAttribute.relationship: ("Lumen 的合作者", "Collaborator on Lumen", "Lumen の共同開発者"),
                PersonAttribute.role: ("Android 开发", "Android developer", "Android 開発"),
            ],
            age: 6.8, sources: [.block(chat[0])],
            memories: [try memory("mia-relation"), try memory("mia-promise"), try memory("protocol"), try memory("key-people")]
        )
        let miaChen = try await found(
            ("Mia Chen", "Mia Chen", "Mia Chen"), [PersonAttribute.contact: ("mia.chen@lumen-lab.example", "mia.chen@lumen-lab.example", "mia.chen@lumen-lab.example")],
            age: 0.5, memories: [try memory("mia-mail")]
        )
        _ = try await database.proposePersonMerge(
            keeping: mia.id, merging: miaChen.id,
            reason: t(
                "两份档案都与 Lumen 的 Android 客户端有关；邮件的署名是 Mia Chen，Slack 里的显示名是米娅。",
                "Both profiles are tied to Lumen's Android client; the emails are signed Mia Chen and the Slack display name is Mia.",
                "どちらも Lumen の Android クライアントに関わっている。メールの署名は Mia Chen、Slack の表示名はミア。"
            ),
            by: run(0.45), now: clock.ago(0.45)
        )

        // 同实验室的博士生：早先只记了名字的一份旧档案，已经由用户并进来（人物页上可以撤销）。
        let kenji = try await found(
            ("高桥 健二", "Kenji Takahashi", "高橋 健二"),
            [PersonAttribute.relationship: ("同实验室的博士生", "PhD student in the same lab", "同じ研究室の博士課程の学生"), PersonAttribute.organization: lab],
            age: 8.1, sources: [.activity(try require(activityIds, "d2-chat"))], memories: [try memory("kenji-relation"), try memory("orbit-review")]
        )
        let kenjiOld = try await found(("健二", "Kenji", "健二さん"), [:], age: 1.9, memories: [try memory("dinner")])
        _ = try await database.mergePeople(keeping: kenji.id, merging: kenjiOld.id, by: .user, now: clock.ago(1.2))

        // 用户自己建的一份。
        _ = try await database.createPerson(
            PersonWrite(
                displayName: t("林 悠", "Lin Yu", "林 悠"), aliases: [t("小林", "Lin", "林さん")],
                attributes: values([
                    PersonAttribute.relationship: ("大学时的朋友", "Friend from undergraduate days", "学部時代の友人"),
                    PersonAttribute.location: ("大阪", "Osaka", "大阪"),
                ]),
                privacy: .fixed(PrivacyVerdict(level: .personal, basis: .user))
            ),
            memories: [try memory("lin-relation"), try memory("dinner")], by: .user, now: clock.ago(16.4)
        )

        // 两位同名的人：一位是一起做标注的本科生，一位是房东。同名不等于同一个人，各有各的档案与记忆。
        let tanaka: Tri = ("田中 大辅", "Daisuke Tanaka", "田中 大輔")
        _ = try await found(
            tanaka,
            [
                PersonAttribute.relationship: ("一起做标注的本科生", "Undergraduate helping with labelling", "ラベリングを手伝っている学部生"),
                PersonAttribute.organization: lab,
            ],
            age: 1.4, memories: [try memory("orbit-review")]
        )
        _ = try await found(tanaka, [PersonAttribute.relationship: ("房东", "Landlord", "大家")], age: 9.8, memories: [try memory("rent")])
    }

    // MARK: 大量数据

    /// 检查数据很多时的排版用：十四个项目（最大的四十条）、每个分类几十条、六十条没有关联人物的社交记忆、四十份人物档案。
    /// 内容是编号的占位句子，没有任何含义。
    func writeBulk() async throws {
        let privacy = DerivedPrivacy.inherited(floor: PrivacyFloor(level: .personal))
        var serial = 0
        func add(_ category: String, _ section: String?, _ text: Tri, attributes: [String: String] = [:]) async throws -> String {
            serial += 1
            let age = 0.3 + Double(serial) * 0.11
            return try await database.createMemory(
                MemoryWrite(category: category, section: section, text: t(text), attributes: attributes, privacy: privacy),
                by: run(age), now: clock.ago(age)
            ).id
        }
        for (project, count) in [40, 24, 16, 12, 9, 7, 6, 5, 4, 3, 3].enumerated() {
            let name = t("合成项目 \(project + 1)", "Sample project \(project + 1)", "サンプル計画 \(project + 1)")
            for index in 1...count {
                let lead = index % 7 == 0 ? t("〔决策〕", "[Decision] ", "〔決定〕") : (index % 11 == 0 ? t("〔待解决〕", "[Open] ", "〔未解決〕") : "")
                _ = try await add("work", name, (
                    "\(lead)\(name)的第 \(index) 件事：这是一句用来检查排版的占位文字，长度和平常的记忆差不多",
                    "\(lead)Item \(index) of \(name): a placeholder sentence about as long as an ordinary memory, used to check layout",
                    "\(lead)\(name)の \(index) 件目：レイアウト確認用の文章で、ふだんの記憶と同じくらいの長さ"
                ))
            }
        }
        let general = [t("基本信息", "Basic information", "基本情報"), t("个人偏好", "Preferences", "好み"), t("其他", "Other", "その他")]
        for index in 1...36 {
            _ = try await add("general", general[index % general.count], (
                "占位的个人信息第 \(index) 条\(index % 5 == 0 ? "，这一条特意写得长一些，用来看一张卡片里长短不一的条目排在一起是什么样子" : "")",
                "Placeholder profile fact \(index)\(index % 5 == 0 ? ", deliberately longer to see how entries of different lengths sit together in one card" : "")",
                "プロフィールの仮の項目 \(index)\(index % 5 == 0 ? "。長さの違う項目が 1 枚のカードに並んだときの見え方を確かめるため、わざと長くしてある" : "")"
            ))
        }
        let goals = [t("长期目标", "Long-term goals", "長期目標"), t("计划", "Plans", "計画"), t("决策", "Decisions", "決定"), t("已完成", "Completed", "達成済み")]
        for index in 1...28 {
            _ = try await add("goals", goals[index % goals.count], ("占位的目标第 \(index) 条", "Placeholder goal \(index)", "仮の目標 \(index)"))
        }
        let health = [t("基本指标", "Basic metrics", "基本指標"), t("健康关注", "Health concerns", "気になること"), t("运动与饮食", "Exercise and diet", "運動と食事")]
        for index in 1...27 {
            _ = try await add("health", health[index % health.count], ("占位的健康记录第 \(index) 条", "Placeholder health note \(index)", "仮の健康メモ \(index)"))
        }
        let expenses = t("支出", "Expenses", "支出"), assets = t("资产", "Assets", "資産")
        for index in 1...30 {
            let amount = 1000 + index * 370
            let date = clock.dayString(clock.day(-(index + 13)))
            // 一半把金额与日期写在句子里，一半只有写入时补上的标注：两种都要排得整齐。
            let text: Tri = index % 2 == 0
                ? ("\(date) 占位的一笔支出 \(amount.formatted(.number.grouping(.automatic))) 日元", "Placeholder expense of \(amount.formatted(.number.grouping(.automatic))) yen on \(date)", "\(date) に仮の支出 \(amount.formatted(.number.grouping(.automatic))) 円")
                : ("占位的一笔支出第 \(index) 笔（交易日 \(date)）〔\(amount) JPY〕", "Placeholder expense no. \(index) (transaction date \(date))〔\(amount) JPY〕", "仮の支出 \(index) 件目（取引日 \(date)）〔\(amount) JPY〕")
            _ = try await add("finance", expenses, text, attributes: ["amount": String(amount), "cur": "JPY", "txn": date])
        }
        for index in 1...5 {
            let amount = 50_000 * index + 1234
            let date = clock.dayString(clock.day(-index))
            _ = try await add("finance", assets, (
                "占位的账户 \(index)（截至 \(date)）〔\(amount) JPY〕", "Placeholder account \(index) (as of \(date))〔\(amount) JPY〕", "仮の口座 \(index)（\(date) 時点）〔\(amount) JPY〕"
            ), attributes: ["amount": String(amount), "cur": "JPY", "asof": date])
        }
        let social = [t("关系", "Relationships", "人間関係"), t("重要交流", "Key conversations", "重要なやりとり"), t("约定", "Commitments", "約束")]
        for index in 1...60 {
            _ = try await add("social", social[index % social.count], ("占位的社交记忆第 \(index) 条，没有关联到任何人", "Placeholder social memory \(index), not linked to anyone", "仮のソーシャル記憶 \(index)。誰にも関連付けられていない"))
        }
        for index in 1...40 {
            let memory = try await add("social", social[0], ("占位人物 \(index) 是一位虚构的联系人", "Sample person \(index) is a made-up contact", "サンプル人物 \(index) は架空の知り合い"))
            let age = 1.0 + Double(index) * 0.2
            _ = try await database.createPerson(
                PersonWrite(
                    displayName: t("占位人物 \(index)", "Sample Person \(index)", "サンプル人物 \(index)"),
                    aliases: index % 4 == 0 ? [t("别名 \(index)", "Alias \(index)", "別名 \(index)")] : [],
                    attributes: index % 3 == 0 ? [:] : [PersonAttribute.relationship: t("虚构的联系人", "Made-up contact", "架空の知り合い")],
                    privacy: privacy
                ),
                sources: [], memories: [memory], by: run(age), now: clock.ago(age)
            )
        }
    }

    /// 某个时刻的那次 Agent 运行。同一天创建的记忆来自同一次运行。
    func run(_ age: Double) -> WriteAuthor {
        .agent(run: "run-preview-" + clock.dayString(clock.ago(age)).replacingOccurrences(of: "-", with: ""))
    }

    // MARK: 删除一个时刻

    /// 删掉昨天下午的一个时刻。那一刻的屏幕记录是一条记忆（Lumen 的同步决策）与一条活动的关键证据之一，
    /// 两者都还有别的关键证据，所以保留下来，只是那条关联变成"来源已删除"。
    func eraseOneMoment() async throws {
        guard let moment = shots.first(where: { $0.id == "preview-erased" })?.time else { return }
        _ = try await database.erase(from: moment.addingTimeInterval(-0.0005), to: moment.addingTimeInterval(0.0005))
    }
}

// MARK: - 屏幕记录的内容

extension PreviewSeeder {
    // 三天前：有屏幕记录，没有活动（"还没整理"的状态）。二十天前：一条，图像已过期。
    // 两天前：较短的一天。
    private mutating func planEarlierDays() {
        add(clock.at(-20, 15, 12), SeedScene(app: .notes, title: t("项目命名", "Project names", "プロジェクト名の候補"), lines: lines(.personal, [
            ("项目命名", "Project names", "プロジェクト名の候補"),
            ("Atlas 和别的项目重名了", "Atlas clashes with another project", "Atlas はほかのプロジェクトと名前が重なる"),
            ("候选：Orbit、Meridian、Tally", "Candidates: Orbit, Meridian, Tally", "候補：Orbit、Meridian、Tally"),
            ("倾向 Orbit", "Leaning towards Orbit", "Orbit が有力"),
        ])), id: "preview-expired")

        add(clock.at(-3, 14, 5), rawMembers)
        add(clock.at(-3, 14, 32), rawDocs)
        add(clock.at(-3, 15, 10), rawExportService, 8)
        add(clock.at(-3, 15, 44), rawTerminal, 4)
        add(clock.at(-3, 16, 20), rawOrbitChat)
        add(clock.at(-3, 16, 52), rawNotes)

        add(clock.at(-2, 10, 8), orbitScript, 8)
        add(clock.at(-2, 10, 45), orbitRun, 4)
        add(clock.at(-2, 11, 15), labChat, 4, id: "preview-lab-chat")
        add(clock.at(-2, 11, 32), labChat, 5)
        add(clock.at(-2, 11, 45), appleDocs, 5)
        add(clock.at(-2, 12, 15), syncEngine, 4)
        add(clock.at(-2, 13, 50), figmaEditor, 6)
        add(clock.at(-2, 14, 35), figmaEditor, 9)
        add(clock.at(-2, 15, 5), paperDraft, 5)
        add(clock.at(-2, 15, 30), paperDraft, 9, id: "preview-user-level")
        add(clock.at(-2, 15, 48), dinnerBooking, id: "preview-dinner")
        add(clock.at(-2, 16, 12), labChat, 9)
    }

    // 昨天：完整的一个工作日，09:00–22:30。
    private mutating func planYesterday() {
        add(clock.at(-1, 9, 6), syncEngine, 6)
        add(clock.at(-1, 9, 48), syncEngine, 12, id: "preview-sync-engine")
        add(clock.at(-1, 10, 15), buildLog, 4)
        add(clock.at(-1, 10, 36), miaChat, id: "preview-slack-dm")
        add(clock.at(-1, 10, 58), mergeTests, 7)
        add(clock.at(-1, 11, 24), swiftForums)
        add(clock.at(-1, 11, 55), mergeTests, 12, id: "preview-merge-tests")
        add(clock.at(-1, 13, 22), crdtArticle, 5)
        // 这一条在最后被用户"删除"（见 `eraseOneMoment`）。
        add(clock.at(-1, 13, 58), syncComparison, id: "preview-erased")
        add(clock.at(-1, 14, 12), crdtArticle, 9)
        add(clock.at(-1, 14, 58), siteIndex, 7)
        add(clock.at(-1, 15, 40), sitePreview)
        add(clock.at(-1, 16, 12), siteIndex, 12, id: "preview-site-code")
        add(clock.at(-1, 16, 36), advisorMail, 7, id: "preview-advisor-mail")
        add(clock.at(-1, 16, 58), advisorMail, 9)
        add(clock.at(-1, 20, 6), cardStatement, id: "preview-restricted")
        add(clock.at(-1, 20, 28), brokerage, id: "preview-brokerage")
        add(clock.at(-1, 20, 58), runningLog, id: "preview-running-log")
        add(clock.at(-1, 21, 42), weeklyPlan, 7)
        add(clock.at(-1, 22, 14), commitLog)
    }

    // 今天：名义上 09:10–17:30 的活动，之后还有几条没被整理的屏幕记录，一直到"现在"前几分钟。
    private mutating func planToday() {
        add(clock.today(9, 16), noteExporter, 7, id: "preview-exporter")
        add(clock.today(9, 44), exportQuestion, id: "preview-no-image-2", image: .none)
        add(clock.today(10, 8), noteExporter, 12)

        add(clock.today(10, 26), labChat, 7)
        // 带辅助功能内容的一条：输入框里正在写的回复，以及键盘焦点。
        let personal = PrivacyVerdict(level: .personal, basis: Self.model)
        let axBlocks = [
            BlockWrite(kind: "ax_node", text: t("#实验室-日常", "#lab-general", "#研究室-全体"), box: OCRBox(x: 0.2, y: 0.06, width: 0.2, height: 0.03),
                       privacy: personal, cloudCheck: Self.cloudCheck, role: "AXStaticText"),
            BlockWrite(kind: "ax_node", text: t(
                "去重脚本下午跑完，结果我放到共享盘", "The dedup script will finish this afternoon; I'll put the results on the shared drive",
                "重複除去のスクリプトは午後に終わるので、結果は共有ドライブに置きます"
            ), box: OCRBox(x: 0.2, y: 0.9, width: 0.7, height: 0.06), privacy: personal, cloudCheck: Self.cloudCheck, role: "AXTextArea"),
            BlockWrite(kind: "ax_node", text: t("发送", "Send", "送信"), box: OCRBox(x: 0.93, y: 0.9, width: 0.04, height: 0.04),
                       privacy: PrivacyVerdict(level: .shareable, basis: Self.model), cloudCheck: Self.cloudCheck, role: "AXButton"),
        ]
        add(clock.today(10, 42), labChat, 10, id: "preview-ax") { shot in
            shot.axBlocks = axBlocks
            shot.axFocus = AXFocusWrite(role: "AXTextArea", blockOrdinal: 1)
        }

        // 同一屏内容连续几分钟各记了一次：检索时合并成一条，次数大于 1。间隔用真实的秒数，不随时间线缩放。
        for index in 0..<4 {
            add(clock.today(11, 0).addingTimeInterval(Double(index) * 60), crdtArticle, 8, id: "preview-repeat-\(index + 1)")
        }
        add(clock.today(11, 40), longTitleSearch, id: "preview-long-title")
        // 只记下"切到了哪个应用"，没有文字，也没有图像。
        add(clock.today(12, 52), SeedScene(app: .finder, title: nil, lines: [], titleLevel: nil), id: "preview-app-switch", image: .none) { $0.scope = "app" }

        add(clock.today(13, 6), orbitScript, 12)
        add(clock.today(13, 32), orbitRun, id: "preview-orbit-run")
        add(clock.today(13, 52), envDump, id: "preview-redacted") { shot in
            shot.redactionCount = 2
            shot.truncated = true
        }

        add(clock.today(14, 16), figmaEditor, 7)
        add(clock.today(14, 44), figmaEditor, 10)

        add(clock.today(15, 8), siteIndex, 9, id: "preview-members")
        // 画面上有定位不了的凭据：图像没有保存，文字（已脱敏）还在。
        add(clock.today(15, 38), siteSecrets, id: "preview-withheld", image: .withheld(.unlocatedSecret)) { $0.redactionCount = 2 }
        add(clock.today(16, 4), sitePreview)

        add(clock.today(16, 26), advisorMail, 8)
        add(clock.today(16, 52), weeklyPlan, 8, id: "preview-no-image-1", image: .none)
        add(clock.today(17, 12), weeklyPlan, 9)

        add(clock.tail(0.12), rawExportService, 12)
        add(clock.tail(0.4), rawDocs)
        add(clock.tail(0.7), rawTerminal, id: "preview-no-image-3", image: .none)
        add(clock.tail(1), rawNotes)
    }

    // MARK: 场景

    private var syncEngine: SeedScene {
        SeedScene(app: .xcode, title: "SyncEngine.swift — Lumen", lines: code([
            "import Foundation",
            "actor SyncEngine {",
            "    private var queue: [PendingChange] = []",
            "    private let clock = HybridLogicalClock()",
            "    func enqueue(_ change: PendingChange) async {",
            "        queue.append(change.stamped(clock.tick()))",
            "    }",
            "    func merge(_ remote: NoteRevision, into local: NoteRevision) -> NoteRevision {",
            "        // last-writer-wins per field: compare the hybrid logical clock, never wall time",
            "        guard remote.stamp > local.stamp else { return local }",
            "        return local.applying(remote.fields)",
            "    }",
        ]))
    }

    private var mergeTests: SeedScene {
        SeedScene(app: .xcode, title: "MergeTests.swift — Lumen", lines: code([
            "import Testing",
            "@testable import Lumen",
            "@Suite struct MergeTests {",
            "    @Test func mergeKeepsNewerField() {",
            "        let merged = engine.merge(remote, into: local)",
            "        #expect(merged.title == remote.title)",
            "    }",
            "    @Test func mergeIgnoresClockSkew() {",
            "        let skewed = remote.shifted(wallClock: -3600)",
            "        #expect(engine.merge(skewed, into: local).stamp == skewed.stamp)",
            "    }",
            "    // Executed 14 tests, with 0 failures",
        ]))
    }

    private var noteExporter: SeedScene {
        SeedScene(app: .xcode, title: "NoteExporter.swift — Lumen", lines: code([
            "import Foundation",
            "struct NoteExporter {",
            "    let attachments: AttachmentStore",
            "    func export(_ note: Note, to directory: URL) throws {",
            "        let folder = directory.appending(path: note.slug)",
            "        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)",
            "        // TODO: relative paths, or copy the attachments next to the Markdown file?",
            "        for attachment in note.attachments {",
            "            try attachments.copy(attachment, into: folder)",
            "        }",
            "        try note.markdown(relativeTo: folder).write(to: folder.appending(path: \"note.md\"), atomically: true, encoding: .utf8)",
            "    }",
        ]))
    }

    private var buildLog: SeedScene {
        SeedScene(app: .terminal, title: "lumen — zsh — 120×32", lines: code([
            "$ swift build",
            "[42/57] Compiling Lumen SyncEngine.swift",
            "[57/57] Linking Lumen",
            "Build complete! (12.41s)",
        ]))
    }

    private var commitLog: SeedScene {
        SeedScene(app: .terminal, title: "lumen — zsh — 120×32", lines: code([
            "$ swift test --filter MergeTests",
            "Executed 14 tests, with 0 failures in 0.398 seconds",
            "$ git add -A && git commit -m \"sync: compare hybrid logical clocks when merging\"",
            "[main 4f2a9c1] sync: compare hybrid logical clocks when merging",
            " 3 files changed, 64 insertions(+), 21 deletions(-)",
            "$ git push",
            "To github.com:example/lumen.git",
            "   8d1e0b7..4f2a9c1  main -> main",
        ]))
    }

    private var orbitScript: SeedScene {
        SeedScene(app: .vscode, title: "batch_label.py — orbit — Visual Studio Code", lines: code([
            "import json, sys",
            "from pathlib import Path",
            "from orbit.schema import Session, Label",
            "def load(path: Path) -> list[Session]:",
            "    return [Session(**json.loads(line)) for line in path.open()]",
            "def dedupe(sessions: list[Session]) -> list[Session]:",
            "    seen: set[str] = set()",
            "    return [s for s in sessions if not (s.id in seen or seen.add(s.id))]",
            "def label(session: Session, rules: list[Rule]) -> Label:",
            "    votes = [rule(session) for rule in rules]",
            "    return Label.majority(votes, tie=\"needs_review\")",
            "if __name__ == \"__main__\":",
        ]))
    }

    private var orbitRun: SeedScene {
        SeedScene(app: .terminal, title: "orbit — python — 120×32", lines: code([
            "$ python batch_label.py --input data/session_03.jsonl",
            "loaded 214 sessions",
            "removed 14 duplicates",
            "labelling 200 sessions with 6 rules",
            "[####################] 100%",
            "needs_review: 23",
            "wrote out/session_03.labels.jsonl",
            "done in 41.8s",
        ]))
    }

    /// 入库前已经脱敏的终端输出：占位符是脱敏器写下的，内容被截短。
    private var envDump: SeedScene {
        SeedScene(app: .terminal, title: "orbit — zsh — 120×32", lines: code(.sensitive, [
            "$ cat .env",
            "ORBIT_DATA_DIR=/Users/demo/orbit/data",
            "ORBIT_API_TOKEN=\(SecretRedactor.placeholder)",
            "DATABASE_URL=postgres://orbit:\(SecretRedactor.placeholder)@localhost:5432/orbit",
            "$ python batch_label.py --input data/session_03.jsonl --verbose",
            "rule keyword_match: 118 hits",
            "rule duration_gt_30s: 96 hits",
            "rule has_undo: 41 hits",
        ]), titleLevel: .sensitive)
    }

    private var siteIndex: SeedScene {
        SeedScene(app: .vscode, title: "index.astro — lab-website — Visual Studio Code", lines: code([
            "---",
            "import Layout from '../layouts/Base.astro';",
            "import members from '../data/members.json';",
            "const current = members.filter((m) => m.active);",
            "---",
            "<Layout title=\"Lumen Lab\">",
            "  <section class=\"hero\">",
            "    <h1>Lumen Lab</h1>",
            "    <p>{t('tagline')}</p>",
            "  </section>",
            "  <MemberGrid people={current} />",
            "</Layout>",
        ]))
    }

    private var siteSecrets: SeedScene {
        SeedScene(app: .vscode, title: ".env.local — lab-website — Visual Studio Code", lines: code(.sensitive, [
            "# local preview only",
            "SITE_URL=http://localhost:4321",
            "CMS_TOKEN=\(SecretRedactor.placeholder)",
            "ANALYTICS_ID=\(SecretRedactor.placeholder)",
        ]), titleLevel: .sensitive)
    }

    private var sitePreview: SeedScene {
        SeedScene(
            app: .safari,
            title: t("Lumen Lab — 首页（本地预览）", "Lumen Lab — Home (local preview)", "Lumen Lab — トップページ（ローカルプレビュー）"),
            lines: lines(.shareable, [
                ("Lumen Lab", "Lumen Lab", "Lumen Lab"),
                ("人机交互与个人信息工具研究室", "Human–computer interaction and personal information tools", "ヒューマンコンピュータインタラクションと個人情報ツールの研究室"),
                ("研究  成员  论文  加入我们", "Research  People  Publications  Join us", "研究  メンバー  論文  参加するには"),
                ("最新消息：月底举办开放日", "News: open house at the end of the month", "お知らせ：月末にオープンラボを開催します"),
                ("成员（12 人）", "People (12)", "メンバー（12 名）"),
                ("佐藤 教授 · 健二 博士三年级 · 美咲 硕士一年级", "Prof. Sato · Kenji, PhD year 3 · Misaki, master's year 1", "佐藤 教授 · 健二 博士 3 年 · 美咲 修士 1 年"),
                ("localhost:4321", "localhost:4321", "localhost:4321"),
            ])
        )
    }

    private var crdtArticle: SeedScene {
        SeedScene(
            app: .safari,
            title: t("CRDT 入门：无冲突复制数据类型 — 墨痕技术博客", "A Gentle Introduction to CRDTs — Inkwell Engineering Blog", "CRDT 入門：競合のない複製データ型 — すみあと技術ブログ"),
            lines: lines(.shareable, [
                ("CRDT 入门：无冲突复制数据类型", "A Gentle Introduction to CRDTs", "CRDT 入門：競合のない複製データ型"),
                ("当多台设备离线编辑同一份数据时，合并必须是确定的。", "When several devices edit the same data offline, merging has to be deterministic.", "複数の端末がオフラインで同じデータを編集するとき、マージの結果は一意に決まらなければならない。"),
                ("基于状态的 CRDT 要求合并操作满足交换律、结合律和幂等性。", "State-based CRDTs need a merge that is commutative, associative and idempotent.", "状態ベースの CRDT では、マージ操作が可換・結合的・冪等であることが求められる。"),
                ("最后写入者获胜（LWW）最简单，但依赖可比较的时间戳。", "Last-writer-wins is the simplest rule, but it depends on comparable timestamps.", "最後の書き込みを採用する LWW は最も単純だが、比較できるタイムスタンプが前提になる。"),
                ("墙上时钟会漂移，所以实践中常用混合逻辑时钟。", "Wall clocks drift, so hybrid logical clocks are the usual choice in practice.", "壁時計はずれるため、実際にはハイブリッド論理クロックがよく使われる。"),
                ("对文本这类序列，需要 RGA 或 Logoot 之类的结构。", "Sequences such as text need structures like RGA or Logoot.", "テキストのような列には RGA や Logoot といった構造が必要になる。"),
                ("删除通常用墓碑表示，并定期压缩。", "Deletions are usually kept as tombstones and compacted periodically.", "削除はたいてい墓石として残し、定期的に圧縮する。"),
                ("下一节：把 LWW 寄存器组合成文档。", "Next: composing LWW registers into a document.", "次の節：LWW レジスタを組み合わせて文書を作る。"),
                ("相关阅读：本地优先软件的七个理想", "Related: seven ideals of local-first software", "関連記事：ローカルファースト・ソフトウェアの 7 つの理想"),
            ])
        )
    }

    private var syncComparison: SeedScene {
        SeedScene(
            app: .safari,
            title: t("CloudKit 与自建同步服务的取舍 — 独立开发者周刊", "CloudKit or your own sync server? — Indie Dev Weekly", "CloudKit か自前の同期サーバーか — インディー開発者ウィークリー"),
            lines: lines(.shareable, [
                ("CloudKit 与自建同步服务的取舍", "CloudKit or your own sync server?", "CloudKit か自前の同期サーバーか"),
                ("CloudKit 免运维，但只在 Apple 平台可用。", "CloudKit needs no operations work, but it only runs on Apple platforms.", "CloudKit は運用の手間がないが、Apple のプラットフォームでしか使えない。"),
                ("需要 Android 或网页端时，自建服务几乎是唯一选择。", "Once you need Android or the web, your own service is practically the only option.", "Android や Web 版が必要になった時点で、自前のサービスがほぼ唯一の選択肢になる。"),
                ("自建的成本主要在冲突处理和数据迁移。", "The cost of self-hosting is mostly conflict handling and data migration.", "自前で作る場合のコストは、主に競合処理とデータ移行にある。"),
                ("小团队可以先用单机 SQLite 加对象存储。", "A small team can start with a single SQLite node plus object storage.", "小さなチームなら、まずは単一ノードの SQLite とオブジェクトストレージで始められる。"),
            ])
        )
    }

    private var swiftForums: SeedScene {
        SeedScene(app: .safari, title: "Observation and actor isolation - Discussion - Swift Forums", lines: code(.shareable, [
            "Observation and actor isolation",
            "I have an @Observable model that is mutated from an actor.",
            "Reads on the main actor sometimes see a stale value.",
            "Reply: hop to the main actor before mutating, or make the model @MainActor.",
            "Reply: comparing Date() across devices is not safe for ordering.",
            "Use a logical clock if you need a total order of changes.",
            "Solution marked by the original poster",
            "14 replies · 2.1k views",
        ]))
    }

    private var appleDocs: SeedScene {
        SeedScene(app: .safari, title: "URLSession | Apple Developer Documentation", lines: code(.shareable, [
            "URLSession",
            "An object that coordinates a group of related, network data transfer tasks.",
            "class URLSession : NSObject",
            "Background sessions let you perform uploads and downloads while your app isn't running.",
            "func upload(for request: URLRequest, from bodyData: Data) async throws -> (Data, URLResponse)",
        ]))
    }

    private var exportQuestion: SeedScene {
        SeedScene(
            app: .safari,
            title: t("Markdown 导出时如何引用附件？ — 开发者问答", "How should a Markdown export reference attachments? — Dev Q&A", "Markdown 書き出しで添付ファイルをどう参照する？ — 開発者 Q&A"),
            lines: lines(.shareable, [
                ("Markdown 导出时如何引用附件？", "How should a Markdown export reference attachments?", "Markdown 書き出しで添付ファイルをどう参照する？"),
                ("我的笔记应用要导出 Markdown，图片和 PDF 附件怎么处理比较好？", "My notes app exports Markdown. What is the best way to handle image and PDF attachments?", "ノートアプリで Markdown を書き出します。画像や PDF の添付はどう扱うのがよいでしょうか。"),
                ("回答 1：用相对路径，并把附件放进与笔记同名的文件夹。", "Answer 1: use relative paths and put attachments in a folder named after the note.", "回答 1：相対パスを使い、添付はノートと同じ名前のフォルダに入れる。"),
                ("回答 2：导出成一个压缩包，避免链接失效。", "Answer 2: export a single archive so links never break.", "回答 2：リンク切れを防ぐため、1 つのアーカイブにまとめて書き出す。"),
                ("回答 3：不要用绝对路径，换一台电脑就失效。", "Answer 3: never use absolute paths; they break on another machine.", "回答 3：絶対パスは別のマシンで使えなくなるので避ける。"),
                ("已采纳 · 37 个赞", "Accepted · 37 votes", "採用済み · 37 票"),
            ])
        )
    }

    /// 超长的窗口标题（三百多个字符）与一行很长、中间没有空格的文字。
    private var longTitleSearch: SeedScene {
        let topics = "local-first software, conflict-free replicated data types, hybrid logical clocks, last-writer-wins registers, RGA, Logoot, "
            + "tombstone compaction, offline sync queues, incremental pull, batched push, field-level revisions, relay servers"
        let title = t("搜索结果：", "Search results: ", "検索結果：") + topics + " — " + topics + " — Safari"
        let query = String(repeating: "local-first%20crdt%20hybrid-logical-clock%20last-writer-wins%20offline-sync&filter=", count: 7)
        return SeedScene(app: .safari, title: title, lines: code(.shareable, ["https://search.example.com/results?q=" + query + "page=1"]) + lines(.shareable, [
            ("约 18,400 条结果", "About 18,400 results", "約 18,400 件"),
            ("本地优先软件：你拥有自己的数据", "Local-first software: you own your data", "ローカルファースト・ソフトウェア：データは自分のもの"),
            ("混合逻辑时钟简介", "A short introduction to hybrid logical clocks", "ハイブリッド論理クロックの簡単な紹介"),
            ("为离线应用设计同步协议", "Designing a sync protocol for offline apps", "オフライン対応アプリの同期プロトコル設計"),
        ]))
    }

    private var labChat: SeedScene {
        SeedScene(
            app: .slack,
            title: t("#实验室-日常 — Lumen Lab — Slack", "#lab-general — Lumen Lab — Slack", "#研究室-全体 — Lumen Lab — Slack"),
            lines: lines(.personal, [
                ("健二：第 3 批会话数据里有重复的，我先标出来了", "Kenji: There are duplicate sessions in batch 3 — I've flagged them", "健二：第 3 バッチに重複したセッションがあったので、印をつけておきました"),
                ("佐藤教授：周四的组会改到下午 3 点", "Prof. Sato: Thursday's lab meeting moves to 3 pm", "佐藤：木曜のゼミは 15 時からに変更します"),
                ("你：收到，去重脚本我今天下午跑一遍", "You: Got it, I'll run the dedup script this afternoon", "自分：了解です。重複除去のスクリプトは今日の午後に回します"),
                ("健二：标注指南 v2 放在共享盘的 orbit/docs 下面", "Kenji: Labelling guide v2 is in orbit/docs on the shared drive", "健二：ラベリングガイド v2 は共有ドライブの orbit/docs に置きました"),
                ("美咲：开放日的海报初稿做好了，大家帮忙看看", "Misaki: First draft of the open-house poster is up — feedback welcome", "美咲：オープンラボのポスターの初稿ができました。ご意見ください"),
                ("你：官网首页这周内可以换成新版", "You: The new home page can go live this week", "自分：サイトのトップページは今週中に新しい版へ切り替えられます"),
                ("佐藤教授：很好，成员照片记得用今年的", "Prof. Sato: Great — remember to use this year's member photos", "佐藤：いいですね。メンバーの写真は今年のものを使ってください"),
                ("健二：周五聚餐订了 7 点，四个人", "Kenji: Friday dinner is booked for 7, table for four", "健二：金曜の食事は 19 時、4 人で予約しました"),
                ("你：好的，到时候见", "You: Perfect, see you then", "自分：ありがとうございます。では当日に"),
                ("3 条新消息", "3 new messages", "新着メッセージ 3 件"),
            ])
        )
    }

    private var miaChat: SeedScene {
        SeedScene(
            app: .slack,
            title: t("米娅 — Lumen Lab — Slack", "Mia — Lumen Lab — Slack", "ミア — Lumen Lab — Slack"),
            lines: lines(.personal, [
                ("米娅：Android 这边拉取用增量游标就行，推送想做成批量的", "Mia: On Android an incremental cursor is enough for pulls; I'd like pushes to be batched", "ミア：Android 側は取得を差分カーソルにすれば十分。送信はまとめて送る形にしたい"),
                ("你：可以，冲突放在客户端解决，服务端只存修订", "You: Works for me — resolve conflicts on the client, the server only stores revisions", "自分：それでいこう。競合はクライアントで解決して、サーバーはリビジョンを保存するだけ"),
                ("米娅：那 CloudKit 就彻底不用了？", "Mia: So CloudKit is out for good?", "ミア：じゃあ CloudKit はもう使わない？"),
                ("你：对，要支持 Android 就只能自建同步服务", "You: Yes — supporting Android means running our own sync service", "自分：うん。Android に対応するなら自前の同期サービスにするしかない"),
                ("米娅：协议文档周日前能给我吗", "Mia: Can I get the protocol doc by Sunday?", "ミア：プロトコルの文書、日曜までにもらえる？"),
                ("你：没问题，我周末整理", "You: Sure, I'll write it up over the weekend", "自分：大丈夫、週末にまとめるよ"),
                ("米娅：太好了，谢谢", "Mia: Great, thanks", "ミア：助かる、ありがとう"),
            ])
        )
    }

    private var advisorMail: SeedScene {
        SeedScene(
            app: .mail,
            title: t("收件箱 — 回复：论文初稿的修改意见", "Inbox — Re: Comments on your draft", "受信トレイ — Re: 論文ドラフトへのコメント"),
            lines: lines(.personal, [
                ("发件人：佐藤", "From: Prof. Sato", "差出人：佐藤"),
                ("主题：回复：论文初稿的修改意见", "Subject: Re: Comments on your draft", "件名：Re: 論文ドラフトへのコメント"),
                ("初稿读完了，整体结构比上一版清楚很多。", "I've read the draft; the structure is much clearer than the last version.", "ドラフトを読みました。前の版より構成がずっと分かりやすくなっています。"),
                ("建议把评估部分扩展成两个实验：一个实验室研究，一个为期两周的实地部署。", "I'd suggest expanding the evaluation into two studies: a lab study and a two-week field deployment.", "評価の部分は、実験室実験と 2 週間のフィールド調査の 2 つに広げることを勧めます。"),
                ("相关工作里关于本地优先软件的讨论还可以再补几篇。", "The related work could cite a few more papers on local-first software.", "関連研究では、ローカルファースト・ソフトウェアに関する文献をもう少し補ってください。"),
                ("CHI 的截稿太赶，改投明年 4 月的 UIST 更稳妥。", "The CHI deadline is too tight; aiming for UIST next April is the safer plan.", "CHI の締切には間に合いそうにないので、来年 4 月の UIST を目指すほうが確実です。"),
                ("下次面谈我们详细讨论实验设计。", "Let's go through the study design at our next meeting.", "実験計画は次回の面談で詳しく話しましょう。"),
                ("回复  转发  归档", "Reply  Forward  Archive", "返信  転送  アーカイブ"),
                ("回复草稿：谢谢老师，我先按两个实验重新规划时间表。", "Draft reply: Thank you — I'll rework the schedule around two studies first.", "返信の下書き：ありがとうございます。まず 2 つの実験を前提にスケジュールを組み直します。"),
            ])
        )
    }

    /// 等级混在一起的一屏：多数是 L2，卡号那一行是 L3。
    private var cardStatement: SeedScene {
        SeedScene(
            app: .mail,
            title: t("收件箱 — 11 月信用卡账单", "Inbox — Your November card statement", "受信トレイ — 11月のカードご利用明細"),
            lines: lines(.sensitive, [
                ("发件人：青叶银行卡中心", "From: Aoba Bank Card Services", "差出人：あおば銀行カードセンター"),
                ("11 月账单金额：58,420 日元", "November statement total: ¥58,420", "11月のご請求金額：58,420 円"),
                ("扣款日：12 月 10 日", "Payment date: 10 December", "お支払日：12月10日"),
            ]) + lines(.restricted, [
                ("卡号末四位：4821", "Card ending in 4821", "カード番号下 4 桁：4821"),
            ]) + lines(.sensitive, [
                ("学会注册费 45,000 日元", "Conference registration ¥45,000", "学会参加登録費 45,000 円"),
                ("Apple 开发者计划 12,980 日元", "Apple Developer Program ¥12,980", "Apple Developer Program 12,980 円"),
                ("普通存款余额：412,000 日元", "Savings balance: ¥412,000", "普通預金残高：412,000 円"),
            ]) + lines(.personal, [
                ("如有疑问请联系客服", "Contact support if anything looks wrong", "ご不明な点はサポートまでお問い合わせください"),
            ]),
            titleLevel: .sensitive
        )
    }

    private var brokerage: SeedScene {
        SeedScene(
            app: .safari,
            title: t("资产总览 — 山吹证券", "Portfolio overview — Yamabuki Securities", "資産状況 — やまぶき証券"),
            lines: lines(.sensitive, [
                ("资产合计 1,204,300 日元", "Total assets ¥1,204,300", "資産合計 1,204,300 円"),
                ("全球股票指数基金 986,500 日元", "Global equity index fund ¥986,500", "全世界株式インデックスファンド 986,500 円"),
                ("现金 217,800 日元", "Cash ¥217,800", "現金 217,800 円"),
                ("本月定投 30,000 日元（已扣款）", "Monthly plan ¥30,000 (debited)", "今月の積立 30,000 円（引き落とし済み）"),
                ("累计收益 +8.4%", "Total return +8.4%", "トータルリターン +8.4%"),
            ]) + lines(.personal, [
                ("交易记录  定投设置  税务文件", "Transactions  Recurring plans  Tax documents", "取引履歴  積立設定  税務書類"),
            ]) + lines(.shareable, [
                ("市场概况：全球股市小幅上涨", "Market summary: global equities edge higher", "マーケット概況：世界の株式は小幅高"),
                ("风险提示：投资有风险", "Investments can go down as well as up", "投資には元本割れのリスクがあります"),
            ]),
            titleLevel: .sensitive
        )
    }

    private var dinnerBooking: SeedScene {
        SeedScene(
            app: .safari,
            title: t("预订确认 — 小料理 灯", "Booking confirmed — Akari Kitchen", "ご予約の確認 — 小料理 あかり"),
            lines: lines(.personal, [
                ("预订已确认", "Your booking is confirmed", "ご予約が確定しました"),
                ("周五 19:00 · 4 位", "Friday 19:00 · 4 guests", "金曜日 19:00 · 4 名様"),
                ("预订人：健二", "Booked by: Kenji", "ご予約者：健二 様"),
                ("套餐：时令八道菜", "Menu: seasonal eight-course set", "コース：季節の 8 品"),
                ("如需取消请提前一天联系", "Please cancel at least one day ahead", "キャンセルは前日までにご連絡ください"),
                ("查看地图  添加到日历", "View map  Add to calendar", "地図を見る  カレンダーに追加"),
            ])
        )
    }

    private var weeklyPlan: SeedScene {
        SeedScene(
            app: .notes, title: t("本周计划", "This week", "今週の予定"),
            lines: lines(.personal, [
                ("本周计划", "This week", "今週の予定"),
                ("☐ Lumen：同步队列 + 冲突合并", "☐ Lumen: sync queue + conflict merging", "☐ Lumen：同期キューと競合マージ"),
                ("☑ 回复佐藤教授的邮件", "☑ Reply to Prof. Sato", "☑ 佐藤先生にメールを返信"),
                ("☐ 官网首页换成新版", "☐ Switch the lab home page to the new version", "☐ サイトのトップページを新しい版に切り替え"),
                ("☐ Orbit：跑完第 3 批标注", "☐ Orbit: finish labelling batch 3", "☐ Orbit：第 3 バッチのラベリングを終える"),
                ("☐ 周日前把同步协议文档发给米娅", "☐ Send Mia the sync protocol doc by Sunday", "☐ 日曜までに同期プロトコルの文書をミアさんへ"),
                ("☐ 周五 19:00 聚餐", "☐ Friday 19:00 dinner", "☐ 金曜 19:00 食事会"),
                ("想法：导出时把附件放进同名文件夹？", "Idea: put attachments in a folder named after the note on export?", "メモ：書き出すとき、添付はノートと同じ名前のフォルダに入れる？"),
                ("下周：开始写实验设计", "Next week: start the study design", "来週：実験計画を書き始める"),
            ])
        )
    }

    private var runningLog: SeedScene {
        SeedScene(
            app: .notes, title: t("跑步记录", "Running log", "ランニング記録"),
            lines: lines(.sensitive, [
                ("跑步记录", "Running log", "ランニング記録"),
                ("周二 5.2 公里 28 分 40 秒", "Tue 5.2 km 28:40", "火 5.2 km 28 分 40 秒"),
                ("周四 5.0 公里 27 分 55 秒", "Thu 5.0 km 27:55", "木 5.0 km 27 分 55 秒"),
                ("周六 6.1 公里 34 分 10 秒", "Sat 6.1 km 34:10", "土 6.1 km 34 分 10 秒"),
                ("静息心率 58", "Resting heart rate 58", "安静時心拍数 58"),
                ("膝盖没有不舒服", "No knee discomfort", "膝の違和感なし"),
                ("昨晚 1 点半才睡，今天有点困", "Bed at 1:30 last night, a bit sleepy today", "昨夜は 1 時半に就寝、今日は少し眠い"),
            ]),
            titleLevel: .sensitive
        )
    }

    private var figmaEditor: SeedScene {
        SeedScene(app: .figma, title: "Lumen — Editor redesign v3 — Figma", lines: code([
            "Editor / v3", "Toolbar", "Sidebar / Notebooks", "Note list", "Editor canvas", "Sync status badge",
        ]) + lines(.personal, [
            ("注释：同步中显示小圆点，不打断输入", "Comment: small dot while syncing", "コメント：同期中は小さな点を表示"),
        ]) + code(["Auto layout · 12 px", "Fill #1F2430", "Export 2x PNG"]))
    }

    /// 论文草稿的一页。其中一行的等级是用户自己设的。
    private var paperDraft: SeedScene {
        SeedScene(app: .preview, title: "uist2027_draft_v4.pdf (page 3 of 10)", lines: code([
            "3 SYSTEM DESIGN",
            "Lumen keeps every note on the device and treats the network as optional.",
            "Each edit is recorded as a field-level revision stamped with a hybrid logical clock.",
            "Devices exchange revisions through a relay that stores but never interprets them.",
            "Conflicts are resolved on the client with a last-writer-wins rule per field.",
        ]) + [
            SeedLine(text: "DRAFT — do not circulate. Reviewer notes from the advisor are inline.", privacy: PrivacyVerdict(level: .sensitive, basis: .user)),
        ] + code([
            "Figure 2: The sync pipeline from local edit to remote acknowledgement.",
            "4 EVALUATION",
            "We plan two studies: a lab study (N=16) and a two-week field deployment (N=12).",
        ]))
    }

    // 还没有被记忆生成处理过的画面：应用、标题、内容块都没有等级。用各自的窗口标题，不与已分类的上下文混在一起。

    private func raw(_ app: SeedApp, _ title: String, _ lines: [SeedLine]) -> SeedScene {
        SeedScene(app: app, title: title, lines: lines, appLevel: nil, titleLevel: nil)
    }

    private var rawExportService: SeedScene {
        raw(.xcode, "ExportService.swift — Lumen", code(nil, [
            "import Foundation",
            "actor ExportService {",
            "    private let exporter: NoteExporter",
            "    func exportAll(to root: URL) async throws -> ExportReport {",
            "        var report = ExportReport()",
            "        for note in try await store.allNotes() {",
            "            try exporter.export(note, to: root)",
            "            report.exported += 1",
            "        }",
            "        return report",
            "    }",
            "}",
        ]))
    }

    private var rawDocs: SeedScene {
        raw(.safari, t("文件包装器与打包导出 — 开发者文档", "File wrappers and bundled exports — Developer Docs", "ファイルラッパーとバンドル書き出し — 開発者ドキュメント"), lines(nil, [
            ("文件包装器", "File wrappers", "ファイルラッパー"),
            ("把一组文件当作一个文档来读写。", "Read and write a group of files as one document.", "複数のファイルを 1 つの文書として読み書きする。"),
            ("目录包装器保存子文件的相对路径。", "A directory wrapper keeps the relative paths of its children.", "ディレクトリラッパーは子ファイルの相対パスを保持する。"),
            ("适合导出带附件的笔记。", "A good fit for exporting notes with attachments.", "添付つきのノートの書き出しに向いている。"),
            ("示例代码", "Sample code", "サンプルコード"),
        ]) + code(nil, ["let wrapper = FileWrapper(directoryWithFileWrappers: [:])"]))
    }

    private var rawTerminal: SeedScene {
        raw(.terminal, "lumen-export — zsh — 100×30", code(nil, [
            "$ swift run lumen-export --out ~/Desktop/export-test",
            "exporting 128 notes",
            "copied 46 attachments",
            "warning: 3 attachments missing on disk",
            "done in 2.7s",
            "$ open ~/Desktop/export-test",
        ]))
    }

    private var rawOrbitChat: SeedScene {
        raw(.slack, t("#orbit-开发 — Lumen Lab — Slack", "#orbit-dev — Lumen Lab — Slack", "#orbit-開発 — Lumen Lab — Slack"), lines(nil, [
            ("健二：仲裁规则我写了个草稿，两人不一致时交给第三个人", "Kenji: I drafted an arbitration rule — a third annotator decides when two disagree", "健二：裁定ルールの案を書きました。2 人の判断が割れたら 3 人目が決めます"),
            ("你：可以，先在第 3 批上试一下", "You: Sounds good, let's try it on batch 3 first", "自分：いいですね。まず第 3 バッチで試しましょう"),
            ("健二：needs_review 有 23 条", "Kenji: 23 items are marked needs_review", "健二：needs_review が 23 件あります"),
            ("你：我晚点看", "You: I'll look later today", "自分：あとで確認します"),
        ]))
    }

    private var rawMembers: SeedScene {
        raw(.vscode, "members.json — lab-website — Visual Studio Code", code(nil, [
            "[",
            "  { \"name\": \"Sato\", \"role\": \"professor\", \"active\": true },",
            "  { \"name\": \"Kenji\", \"role\": \"phd\", \"year\": 3, \"active\": true },",
            "  { \"name\": \"Misaki\", \"role\": \"master\", \"year\": 1, \"active\": true },",
            "  { \"name\": \"Alumni A\", \"role\": \"alumni\", \"active\": false }",
            "]",
        ]))
    }

    private var rawNotes: SeedScene {
        raw(.notes, t("导出功能的想法", "Export ideas", "書き出し機能のアイデア"), lines(nil, [
            ("导出功能的想法", "Export ideas", "書き出し機能のアイデア"),
            ("1. 每篇笔记一个文件夹", "1. One folder per note", "1. ノートごとに 1 フォルダ"),
            ("2. 附件用相对路径", "2. Relative paths for attachments", "2. 添付は相対パス"),
            ("3. 可选打包成 zip", "3. Optional zip archive", "3. 希望すれば zip にまとめる"),
            ("4. 保留创建和修改时间", "4. Keep created and modified dates", "4. 作成日時と更新日時を残す"),
        ]))
    }
}

// MARK: - 活动的内容

extension PreviewSeeder {
    private func agent(
        _ key: String, _ start: Date, _ end: Date, _ title: Tri, _ summary: Tri, _ category: ActivityCategory, _ apps: [SeedApp],
        confidence: Double, level: PrivacyLevel = .personal
    ) -> SeedActivity {
        SeedActivity(
            key: key, start: start, end: end, title: t(title), summary: t(summary), category: category, apps: apps,
            confidence: confidence, level: level, author: .agent(run: "run-preview-" + clock.dayString(start).replacingOccurrences(of: "-", with: ""))
        )
    }

    /// 无模型的兜底时间线写下的活动：标题是最主要的窗口，摘要列出主要窗口与时长（措辞同 `FallbackTimeline`）。
    private func overview(_ key: String, _ start: Date, _ end: Date, windows: [(SeedApp, String, Int)]) -> SeedActivity {
        let listed = windows.map { "\($0.0.name) — \($0.1)（\(t("\($0.2) 分钟", "\($0.2) min", "\($0.2) 分"))）" }.joined(separator: t("、", ", ", "、"))
        return SeedActivity(
            key: key, start: start, end: end, title: windows.first.map { "\($0.0.name) — \($0.1)" } ?? "",
            summary: t(
                "根据屏幕记录自动整理，未经模型理解。主要窗口：\(listed)。",
                "Assembled from screen records without a model. Main windows: \(listed).",
                "画面の記録から自動で整理（モデル未使用）。主なウィンドウ：\(listed)。"
            ),
            category: .other, apps: windows.map(\.0), confidence: nil, level: nil, author: .system("fallback:overview")
        )
    }

    /// 规则写下的占位：离开或空闲、暂停记录。没有摘要，也没有证据。
    private func placeholder(_ key: String, _ start: Date, _ end: Date, paused: Bool) -> SeedActivity {
        SeedActivity(
            key: key, start: start, end: end,
            title: paused ? t("已暂停记录", "Recording paused", "記録を一時停止") : t("离开或空闲", "Away or idle", "離席・アイドル"),
            summary: "", category: .idle, apps: [], confidence: nil, level: nil,
            author: .system(paused ? "rule:privacy" : "rule:idle"), cites: false
        )
    }

    private func twoDaysAgoActivities() -> [SeedActivity] {
        [
            agent("d2-orbit", clock.at(-2, 10, 0), clock.at(-2, 11, 10),
                  ("给 Orbit 的批量标注脚本加去重", "Adding deduplication to Orbit's batch labelling script", "Orbit の一括ラベリングスクリプトに重複除去を追加"),
                  ("在 VS Code 里为 batch_label.py 写了 dedupe，并在终端用第 3 批数据试跑，去掉 14 条重复会话。",
                   "Wrote dedupe for batch_label.py in VS Code and tried it on batch 3 in the terminal, removing 14 duplicate sessions.",
                   "VS Code で batch_label.py に dedupe を実装し、ターミナルで第 3 バッチに試して、重複した 14 件のセッションを取り除いた。"),
                  .work, [.vscode, .terminal], confidence: 0.9),
            agent("d2-chat", clock.at(-2, 11, 10), clock.at(-2, 11, 40),
                  ("在实验室频道讨论标注进度和组会时间", "Lab channel: labelling progress and the meeting time", "研究室チャンネルでラベリングの進み具合とゼミの時間を相談"),
                  ("健二指出第 3 批有重复数据；佐藤教授把周四的组会改到下午 3 点。",
                   "Kenji flagged duplicates in batch 3; Prof. Sato moved Thursday's lab meeting to 3 pm.",
                   "健二さんが第 3 バッチの重複を指摘。佐藤先生は木曜のゼミを 15 時からに変更した。"),
                  .communication, [.slack], confidence: 0.84),
            overview("d2-overview", clock.at(-2, 11, 40), clock.at(-2, 12, 30), windows: [
                (.safari, "URLSession | Apple Developer Documentation", 34), (.xcode, "SyncEngine.swift — Lumen", 16),
            ]),
            agent("d2-figma", clock.at(-2, 13, 40), clock.at(-2, 15, 0),
                  ("在 Figma 里做 Lumen 编辑器第三版改稿", "Third pass on the Lumen editor redesign in Figma", "Figma で Lumen エディタ画面の第 3 版を作成"),
                  ("调整了工具栏和笔记列表的间距，给同步状态加了一个不打断输入的小圆点提示。",
                   "Adjusted the spacing of the toolbar and note list, and added a small dot for sync status that never interrupts typing.",
                   "ツールバーとノート一覧の間隔を調整し、同期状態を入力の邪魔にならない小さな点で示すようにした。"),
                  .work, [.figma], confidence: 0.81),
            agent("d2-paper", clock.at(-2, 15, 0), clock.at(-2, 15, 40),
                  ("修改 UIST 论文草稿的系统设计一节", "Revising the system design section of the UIST draft", "UIST 論文ドラフトのシステム設計の節を修正"),
                  ("通读草稿第 3 页，核对同步流程图的说明，并记下评估部分要改成两个实验。",
                   "Read through page 3 of the draft, checked the description of the sync pipeline figure, and noted that the evaluation should become two studies.",
                   "ドラフトの 3 ページ目を読み直し、同期パイプラインの図の説明を確認。評価を 2 つの実験にする点をメモした。"),
                  .research, [.preview], confidence: 0.77),
            agent("d2-dinner", clock.at(-2, 15, 40), clock.at(-2, 16, 30),
                  ("确认周五聚餐的预订", "Confirming Friday's dinner booking", "金曜の食事会の予約を確認"),
                  ("查看了餐厅的预订确认页：周五 19:00，四位；随后在 Slack 上回复了健二。",
                   "Checked the restaurant's confirmation page — Friday 19:00, four guests — then replied to Kenji on Slack.",
                   "お店の予約確認ページ（金曜 19:00、4 名）を確認し、そのあと Slack で健二さんに返信した。"),
                  .communication, [.safari, .slack], confidence: 0.72),
        ]
    }

    private func yesterdayActivities() -> [SeedActivity] {
        [
            agent("y-sync", clock.at(-1, 9, 0), clock.at(-1, 10, 50),
                  ("实现 Lumen 的离线同步队列", "Implementing Lumen's offline sync queue", "Lumen のオフライン同期キューを実装"),
                  ("在 Xcode 里编写 SyncEngine 的入队与合并逻辑，用混合逻辑时钟给变更排序；期间在 Slack 上和米娅确认了同步协议的细节。",
                   "Wrote the enqueue and merge logic for SyncEngine in Xcode, ordering changes with a hybrid logical clock; checked sync protocol details with Mia on Slack along the way.",
                   "Xcode で SyncEngine のキュー追加とマージ処理を書き、変更をハイブリッド論理クロックで順序づけた。途中、Slack でミアさんと同期プロトコルの細部を確認した。"),
                  .work, [.xcode, .terminal, .slack], confidence: 0.91),
            agent("y-fix", clock.at(-1, 10, 50), clock.at(-1, 12, 10),
                  ("修复冲突合并中的时间戳比较错误", "Fixing the timestamp comparison bug in conflict merging", "競合マージのタイムスタンプ比較の不具合を修正"),
                  ("MergeTests 有两个用例失败，原因是合并时比较了墙上时间。查了 Swift Forums 上的讨论后改为比较逻辑时钟，14 个测试全部通过。",
                   "Two MergeTests cases were failing because the merge compared wall-clock time. After reading a Swift Forums thread, switched to comparing logical clocks and all 14 tests passed.",
                   "MergeTests の 2 件が失敗していた。原因はマージ時に壁時計の時刻を比べていたこと。Swift Forums の議論を確認して論理クロックの比較に直し、14 件すべて通った。"),
                  .work, [.xcode, .safari], confidence: 0.88),
            placeholder("y-idle", clock.at(-1, 12, 10), clock.at(-1, 13, 15), paused: false),
            agent("y-reading", clock.at(-1, 13, 15), clock.at(-1, 14, 20),
                  ("阅读 CRDT 资料并比较同步方案", "Reading about CRDTs and comparing sync options", "CRDT の資料を読み、同期方式を比較"),
                  ("读了一篇 CRDT 入门文章，对比 CloudKit 与自建同步服务后倾向于自建。",
                   "Read an introduction to CRDTs, then compared CloudKit with a self-hosted sync service and leaned towards self-hosting.",
                   "CRDT の入門記事を読み、CloudKit と自前の同期サービスを比べて、自前で作る方向に傾いた。"),
                  .reading, [.safari], confidence: 0.74),
            placeholder("y-paused", clock.at(-1, 14, 20), clock.at(-1, 14, 50), paused: true),
            // 标题与摘要都很长的一条。
            agent("y-site", clock.at(-1, 14, 50), clock.at(-1, 16, 30),
                  ("重写实验室官网首页的布局，把成员列表改为从 members.json 生成，并在本地预览里逐项核对导航、最新消息与成员照片在窄屏和宽屏下的显示效果",
                   "Rebuilding the lab website home page layout, switching the member list to be generated from members.json, and checking navigation, news and member photos in the local preview at both narrow and wide widths",
                   "研究室サイトのトップページのレイアウトを書き直し、メンバー一覧を members.json から生成する形に変更したうえで、ローカルプレビューでナビゲーション・お知らせ・メンバー写真の表示を狭い画面と広い画面の両方で確認"),
                  ("先在 VS Code 里把 index.astro 的首屏拆成 hero 和成员网格两个部分，标题与标语改为从翻译表读取。成员列表不再手写 HTML，而是过滤 members.json 里仍在读的成员后交给 MemberGrid 渲染。接着在 Safari 的本地预览里检查导航、最新消息和成员人数是否正确，发现窄屏下成员照片会被裁掉一部分，调整了网格的最小列宽。最后确认开放日的消息显示在首页顶部。英文版页面还没有动，留到之后处理。",
                   "Started in VS Code by splitting the first screen of index.astro into a hero block and a member grid, with the heading and tagline now read from the translation table. The member list is no longer hand-written HTML: active members are filtered out of members.json and handed to MemberGrid. Then checked navigation, the news line and the member count in Safari's local preview, found that member photos were cropped at narrow widths, and adjusted the grid's minimum column width. Finally confirmed that the open-house notice appears at the top of the home page. The English pages are untouched and left for later.",
                   "まず VS Code で index.astro のファーストビューをヒーローとメンバーグリッドの 2 つに分け、見出しとキャッチコピーを翻訳テーブルから読むようにした。メンバー一覧は HTML の手書きをやめ、members.json から在籍中のメンバーだけを抜き出して MemberGrid に渡している。続いて Safari のローカルプレビューでナビゲーション、お知らせ、メンバー数を確認したところ、狭い画面でメンバー写真の一部が切れていたため、グリッドの最小列幅を調整した。最後に、オープンラボのお知らせがトップページの先頭に出ることを確かめた。英語版ページにはまだ手をつけておらず、後日対応する。"),
                  .work, [.vscode, .safari], confidence: 0.86),
            // 模型写得很笼统；之后被用户改过（见 `writeActivities`）。
            agent("y-mail", clock.at(-1, 16, 30), clock.at(-1, 17, 5),
                  ("处理邮件", "Handling email", "メールの処理"),
                  ("在 Mail 里阅读并回复了一封关于论文的邮件。", "Read and answered an email about the paper in Mail.", "Mail で論文に関するメールを読み、返信した。"),
                  .communication, [.mail], confidence: 0.58),
            // 摘要为空的一条；证据里有 L3 的内容块，等级随之升高。
            agent("y-finance", clock.at(-1, 20, 0), clock.at(-1, 20, 45),
                  ("查看信用卡账单和证券账户", "Checking the card statement and brokerage account", "カードの利用明細と証券口座を確認"),
                  ("", "", ""), .other, [.mail, .safari], confidence: 0.69, level: .sensitive),
            agent("y-wrap", clock.at(-1, 20, 45), clock.at(-1, 22, 30),
                  ("记录跑步并整理本周计划", "Logging runs and tidying the weekly plan", "ランニングの記録と今週の予定の整理"),
                  ("在备忘录里补了本周三次跑步的记录，更新了周计划；最后提交并推送了同步模块的修复。",
                   "Added this week's three runs to the running log in Notes and updated the weekly plan, then committed and pushed the sync fix.",
                   "メモに今週 3 回分のランニングを記録し、週の予定を更新。最後に同期モジュールの修正をコミットしてプッシュした。"),
                  .other, [.notes, .terminal], confidence: 0.8, level: .sensitive),
        ]
    }

    private func todayActivities() -> [SeedActivity] {
        [
            agent("t-export", clock.today(9, 10), clock.today(10, 20),
                  ("实现笔记导出的附件处理", "Implementing attachment handling for note export", "ノート書き出しの添付ファイル処理を実装"),
                  ("在 Xcode 里写 NoteExporter，把附件复制到与笔记同名的文件夹；查了问答网站后，路径用相对还是打包仍未定。",
                   "Wrote NoteExporter in Xcode to copy attachments into a folder named after the note; after reading a Q&A thread, relative paths versus a bundled archive is still undecided.",
                   "Xcode で NoteExporter を書き、添付をノートと同じ名前のフォルダへコピーするようにした。Q&A サイトも調べたが、相対パスにするかアーカイブにまとめるかはまだ決めていない。"),
                  .work, [.xcode, .safari], confidence: 0.89),
            agent("t-chat", clock.today(10, 20), clock.today(10, 50),
                  ("在实验室频道同步进度", "Catching up in the lab channel", "研究室チャンネルで進み具合を共有"),
                  ("回复了去重脚本和官网上线的安排。", "Replied about the dedup script and the plan for putting the new site live.", "重複除去スクリプトとサイト公開の段取りについて返信した。"),
                  .communication, [.slack], confidence: 0.83),
            agent("t-reading", clock.today(10, 50), clock.today(12, 0),
                  ("精读 CRDT 入门文章", "A close read of the CRDT introduction", "CRDT 入門の記事を精読"),
                  ("停在同一页反复读了几分钟，重点是 LWW 对时间戳的依赖和混合逻辑时钟；之后搜索了本地优先软件的相关资料。",
                   "Stayed on the same page for several minutes, focusing on how LWW depends on timestamps and on hybrid logical clocks; then searched for material on local-first software.",
                   "同じページを数分かけて読み込んだ。LWW がタイムスタンプに依存する点とハイブリッド論理クロックが中心。そのあとローカルファースト・ソフトウェアの資料を検索した。"),
                  .reading, [.safari], confidence: 0.78),
            agent("t-orbit", clock.today(13, 0), clock.today(14, 10),
                  ("用第 3 批数据跑 Orbit 批量标注", "Running Orbit's batch labelling on batch 3", "第 3 バッチで Orbit の一括ラベリングを実行"),
                  ("脚本处理了 200 条会话，其中 23 条标为需要复核。", "The script handled 200 sessions and marked 23 of them as needing review.", "スクリプトで 200 件のセッションを処理し、うち 23 件が要確認になった。"),
                  .research, [.vscode, .terminal], confidence: 0.92),
            agent("t-figma", clock.today(14, 10), clock.today(15, 0),
                  ("调整编辑器改稿的同步状态提示", "Refining the sync status indicator in the editor redesign", "エディタ改修案の同期状態の表示を調整"),
                  ("在 Figma 里给同步状态徽标试了两种位置。", "Tried two placements for the sync status badge in Figma.", "Figma で同期状態バッジの位置を 2 通り試した。"),
                  .work, [.figma], confidence: 0.55),
            agent("t-site", clock.today(15, 0), clock.today(16, 20),
                  ("把官网成员页改为读取 members.json", "Switching the lab site's people page to members.json", "研究室サイトのメンバーページを members.json から読むように変更"),
                  ("成员网格改为过滤 members.json 里在读的成员；在本地预览里确认了人数和照片。",
                   "The member grid now filters active members out of members.json; the count and photos were checked in the local preview.",
                   "メンバーグリッドは members.json から在籍中のメンバーを抜き出すようにし、ローカルプレビューで人数と写真を確認した。"),
                  .work, [.vscode, .safari], confidence: 0.87),
            agent("t-plan", clock.today(16, 20), clock.activityEnd,
                  ("回复导师邮件并更新周计划", "Replying to the advisor and updating the weekly plan", "指導教員に返信し、週の予定を更新"),
                  ("给佐藤教授的回信写了草稿，按两个实验重新排时间；在备忘录里更新了本周计划。",
                   "Drafted the reply to Prof. Sato with the schedule reworked around two studies, and updated this week's plan in Notes.",
                   "佐藤先生への返信を下書きし、2 つの実験を前提に日程を組み直した。メモの今週の予定も更新した。"),
                  .communication, [.mail, .notes], confidence: 0.82),
        ]
    }
}

// MARK: - 记忆的内容

extension PreviewSeeder {
    private func memoryList() async throws -> [SeedMemory] {
        func level(_ level: PrivacyLevel?) -> DerivedPrivacy { .inherited(floor: PrivacyFloor(level: level)) }
        /// 模型写的记忆：等级是它声明的下限，再与关键证据取高。`level` 为 nil 且没有关键证据时保持未分类。
        func agent(
            _ category: String, _ section: String, _ text: Tri, _ declared: PrivacyLevel? = .personal, age: Double, key: String? = nil,
            attributes: [String: String] = [:], _ evidence: [LinkWrite] = []
        ) -> SeedMemory {
            SeedMemory(key: key, category: category, section: section, text: t(text), attributes: attributes, author: run(age),
                   privacy: level(declared), age: age, evidence: evidence)
        }
        /// 从旧的 Markdown 记忆导入的：只有来源日期，等级是迁移规则给的初值。
        func imported(
            _ category: String, _ section: String, _ text: Tri, _ initial: PrivacyLevel = .personal, age: Double,
            attributes: [String: String] = [:]
        ) -> SeedMemory {
            SeedMemory(key: nil, category: category, section: section, text: t(text), attributes: attributes,
                   sourceDays: [clock.dayString(clock.ago(age + 2)), clock.dayString(clock.ago(age))], author: .importer,
                   privacy: .fixed(PrivacyVerdict(level: initial, basis: .rule("migration"))), age: age)
        }
        /// 用户自己写的。
        func mine(
            _ category: String, _ section: String, _ text: Tri, _ chosen: PrivacyLevel = .personal, age: Double, key: String? = nil,
            attributes: [String: String] = [:]
        ) -> SeedMemory {
            SeedMemory(key: key, category: category, section: section, text: t(text), attributes: attributes, author: .user,
                   privacy: .fixed(PrivacyVerdict(level: chosen, basis: .user)), age: age)
        }
        func activity(_ key: String, _ role: LinkRole = .key) throws -> LinkWrite { LinkWrite(.activity(try require(activityIds, key)), role: role) }
        func observation(_ id: String, _ role: LinkRole = .key) -> LinkWrite { LinkWrite(.observation(id), role: role) }
        func day(_ daysAgo: Int) -> String { clock.dayString(clock.day(-daysAgo)) }

        // 被引用的内容块：标识由存储层分配，按屏幕记录读回来。
        let chat = try await blockIds("preview-slack-dm"), mail = try await blockIds("preview-advisor-mail")
        let tests = try await blockIds("preview-merge-tests"), exporter = try await blockIds("preview-exporter")
        let labelling = try await blockIds("preview-orbit-run"), lab = try await blockIds("preview-lab-chat")
        let running = try await blockIds("preview-running-log"), statement = try await blockIds("preview-restricted")
        func block(_ ids: [Int64], _ index: Int, _ role: LinkRole = .key) -> LinkWrite { LinkWrite(.block(ids[min(index, ids.count - 1)]), role: role) }

        // 小节名与 `MemorySections` 里当前语言的名称一致；Work 按项目分节。
        let basics = t("基本信息", "Basic information", "基本情報"), education = t("教育背景", "Education", "学歴")
        let preferences = t("个人偏好", "Preferences", "好み"), status = t("当前状态", "Current status", "現在の状況")
        let workOverview = t("工作概况", "Work overview", "仕事の概要"), healthOverview = t("健康概况", "Health overview", "健康の概要")
        let financeOverview = t("财务概况", "Finance overview", "財務の概要"), goalsOverview = t("目标概况", "Goals overview", "目標の概要")
        let keyPeople = t("重要关系", "Key relationships", "大切な人間関係"), other = t("其他", "Other", "その他")
        let lumen = "Lumen", site = t("实验室官网", "Lab website", "研究室サイト"), orbit = "Orbit"
        let longTerm = t("长期目标", "Long-term goals", "長期目標"), plans = t("计划", "Plans", "計画")
        let done = t("已完成", "Completed", "達成済み"), decisions = t("决策", "Decisions", "決定")
        let people = t("关系", "Relationships", "人間関係"), talks = t("重要交流", "Key conversations", "重要なやりとり")
        let promises = t("约定", "Commitments", "約束")
        let metrics = t("基本指标", "Basic metrics", "基本指標"), concerns = t("健康关注", "Health concerns", "気になること")
        let exercise = t("运动与饮食", "Exercise and diet", "運動と食事"), changes = t("重要变化", "Notable changes", "大きな変化")
        let diagnoses = t("医学诊断", "Medical diagnoses", "医師の診断")
        let income = t("收入", "Income", "収入"), expenses = t("支出", "Expenses", "支出"), assets = t("资产", "Assets", "資産")
        let investments = t("投资", "Investments", "投資"), moneyDecisions = t("财务决策", "Financial decisions", "お金の決定")
        // 旧数据里表示"决策""待解决"的前缀。
        let decided = t("〔决策〕", "[Decision] ", "〔決定〕"), open = t("〔待解决〕", "[Open] ", "〔未解決〕")

        var list: [SeedMemory] = []

        // General：各分区的高层概括。
        list += [
            imported("general", basics, ("东京某大学人机交互实验室的硕士二年级学生，同时是独立开发者", "Second-year master's student in an HCI lab in Tokyo, and an indie developer on the side", "東京の大学の HCI 研究室に所属する修士 2 年で、個人開発もしている"), age: 20.5),
            imported("general", education, ("本科读的是计算机科学，2025 年 4 月进入现在的实验室读硕士", "Studied computer science as an undergraduate; joined the current lab for a master's in April 2025", "学部はコンピュータサイエンス専攻で、2025 年 4 月に今の研究室の修士課程に入った"), age: 20.5),
            agent("general", preferences, ("习惯上午写代码，下午读论文和处理邮件", "Prefers to code in the morning and leave papers and email for the afternoon", "午前中にコードを書き、午後に論文やメールを片付けるのが習慣"), age: 12.4, key: "morning-coding",
                  [try activity("y-sync"), try activity("y-reading", .coverage)]),
            // 只有一行、很短的一条。
            mine("general", preferences, ("喜欢喝手冲咖啡", "Likes pour-over coffee", "ハンドドリップのコーヒーが好き"), .shareable, age: 9.3),
            agent("general", status, ("最近在做 Lumen", "Currently working on Lumen", "最近は Lumen を作っている"), age: 13.6, key: "status",
                  [try activity("y-sync"), try activity("y-mail")]),
            agent("general", workOverview, ("同时推进三个项目：笔记应用 Lumen、实验室官网改版、数据标注工具 Orbit", "Juggling three projects: the note-taking app Lumen, the lab website redesign, and the data-labelling tool Orbit", "ノートアプリ Lumen、研究室サイトの改修、データラベリングツール Orbit の 3 つを並行して進めている"), age: 7.8,
                  [try activity("y-sync"), try activity("y-site"), try activity("d2-orbit", .coverage)]),
            agent("general", healthOverview, ("每周跑步两到三次，最近在留意睡眠时间", "Runs two or three times a week and has been paying attention to sleep lately", "週に 2〜3 回走っていて、最近は睡眠時間を気にしている"), .sensitive, age: 5.5, [observation("preview-running-log")]),
            agent("general", financeOverview, ("收入主要是奖学金和助研津贴，固定支出里房租占比最大", "Income is mainly a scholarship and a research assistant stipend; rent is the largest fixed cost", "収入は主に奨学金と RA の手当で、固定費では家賃がいちばん大きい"), .sensitive, age: 10.1),
            agent("general", goalsOverview, ("毕业后打算直接工作，同时把 Lumen 做成可以长期维护的产品", "Plans to take a job after graduating while turning Lumen into a product that can be maintained for the long run", "修了後は就職するつもりで、Lumen を長く続けられるプロダクトに育てたい"), age: 8.6),
            agent("general", keyPeople, ("导师佐藤教授每两周面谈一次；Lumen 的合作者米娅负责 Android 端", "Meets advisor Prof. Sato every two weeks; Mia, the collaborator on Lumen, owns the Android client", "指導教員の佐藤先生とは隔週で面談している。Lumen の共同開発者ミアさんは Android 側を担当"), age: 6.7, key: "key-people",
                  [block(chat, 0), block(mail, 0)]),
            agent("general", other, ("周末常去神保町逛旧书店", "Often browses the second-hand bookshops in Jimbocho at weekends", "週末はよく神保町の古書店を回る"), .shareable, age: 15.3),
        ]

        // Work：三个项目，各有进展、决策与待解决的问题。
        list += [
            // 这一条的证据之一会在最后被删除：它还有别的关键证据，所以保留，那条关联变成"来源已删除"。
            agent("work", lumen, ("\(decided)放弃 CloudKit，改用自建同步服务，因为需要支持 Android", "\(decided)Dropped CloudKit in favour of a self-hosted sync service, because Android has to be supported", "\(decided)Android 対応が必要なため、CloudKit をやめて自前の同期サービスに切り替える"), age: 0.95, key: "cloudkit",
                  [try activity("y-reading"), observation("preview-erased"), block(chat, 3)]),
            agent("work", lumen, ("开始实现离线同步", "Started on offline sync", "オフライン同期の実装を始めた"), age: 6.3, key: "sync-queue",
                  [try activity("y-sync"), observation("preview-sync-engine")]),
            agent("work", lumen, ("修复了冲突合并里用墙上时间比较时间戳的错误，MergeTests 的 14 个测试全部通过", "Fixed a merge bug that compared wall-clock timestamps; all 14 MergeTests now pass", "競合マージで壁時計の時刻を比較していた不具合を修正し、MergeTests の 14 件がすべて通った"), age: 0.92,
                  [try activity("y-fix"), block(tests, 9), observation("preview-merge-tests", .coverage)]),
            agent("work", lumen, ("\(open)笔记导出时附件路径如何处理：相对路径还是打包进同一目录", "\(open)How to handle attachment paths when exporting notes: relative paths or bundling into one folder", "\(open)ノート書き出し時の添付ファイルのパスをどうするか：相対パスか、同じフォルダにまとめるか"), age: 0.05,
                  [try activity("t-export"), block(exporter, 6)]),
            agent("work", lumen, ("计划 12 月初发出 TestFlight 内测版", "Aiming to ship a TestFlight beta in early December", "12 月初めに TestFlight のベータ版を出す予定"), age: 9.7, key: "testflight"),
            // 一对说的是同一件事的记忆：后一条合并进前一条。
            agent("work", lumen, ("同步协议已与米娅对齐：增量拉取、批量推送，冲突在客户端解决", "Sync protocol agreed with Mia: incremental pull, batched push, conflicts resolved on the client", "同期プロトコルはミアさんと合意済み：差分取得、まとめて送信、競合はクライアント側で解決"), age: 0.9, key: "protocol",
                  [try activity("y-sync"), block(chat, 1)]),
            agent("work", lumen, ("和米娅讨论了同步协议", "Discussed the sync protocol with Mia", "ミアさんと同期プロトコルについて話した"), age: 3.4, key: "protocol-old", [block(chat, 0, .coverage)]),
            agent("work", lumen, ("后端原型使用 Python 编写", "The backend prototype is written in Python", "バックエンドの試作は Python で書いている"), age: 19.2, key: "retired-work"),

            agent("work", site, ("改版实验室官网首页，用 Astro 重写了布局并更新成员列表", "Redesigning the lab website's home page: rebuilt the layout in Astro and updated the member list", "研究室サイトのトップページを改修中。Astro でレイアウトを書き直し、メンバー一覧を更新した"), age: 0.8,
                  [try activity("y-site"), observation("preview-site-code")]),
            agent("work", site, ("\(decided)成员信息改为从 members.json 生成，不再手写 HTML", "\(decided)Member profiles are now generated from members.json instead of hand-written HTML", "\(decided)メンバー情報は HTML の手書きをやめ、members.json から生成する"), age: 0.04,
                  [try activity("t-site"), observation("preview-members", .coverage)]),
            agent("work", site, ("\(open)英文版页面由谁维护还没有定", "\(open)Nobody has been assigned to maintain the English pages yet", "\(open)英語版ページを誰が管理するかが決まっていない"), age: 14.5),
            agent("work", site, ("佐藤教授希望新首页在月底的开放日之前上线", "Prof. Sato wants the new home page live before the open house at the end of the month", "佐藤先生は月末のオープンラボまでに新しいトップページを公開したい考え"), age: 2.1, key: "site-deadline",
                  [try activity("d2-chat"), block(lab, 1, .coverage)]),

            // 四百多个字的一条。
            agent("work", orbit, (
                "Orbit 是为实验室用户研究搭建的数据标注工具：原始数据是参与者使用笔记应用时的会话记录，每个会话一行 JSON，包含时间戳、操作序列和事后访谈的摘录。标注分两步，先由一组规则给出初步标签（关键词匹配、会话时长、是否出现撤销操作等六条规则投票，多数一致则直接采用，票数相同则标为“需要复核”），再由两位标注者独立检查“需要复核”的部分。目前的流程是：用 batch_label.py 读取一批会话，先按会话标识去重，再逐条套用规则，把结果写成 JSONL，每行一条，方便和之前的批次增量合并；复核界面还没有做，暂时用表格代替。第一批 200 条已经全部标完，第二批完成了规则标注，第三批在去重后剩下 200 条，其中 23 条需要复核。接下来要解决的问题有三个：两位标注者意见不一致时如何仲裁，规则的版本变化后旧批次是否要重新标注，以及标注指南第二版里新增的两个类别如何回填到已经完成的批次。整个工具只在实验室内部使用，数据不离开共享盘；等论文的评估部分定稿之后，再决定是否把标注规则和脚本一并开源。",
                "Orbit is the data-labelling tool built for the lab's user study. The raw data are session logs from participants using a note-taking app: one JSON object per session with timestamps, the sequence of actions and excerpts from the follow-up interview. Labelling happens in two passes. First a set of six rules (keyword match, session length, whether an undo occurred and so on) votes on a preliminary label; a clear majority is accepted as is and a tie is marked “needs review”. Then two annotators independently check everything marked for review. The current pipeline reads a batch with batch_label.py, removes duplicates by session id, applies the rules to each session and writes the result as JSONL, one record per line, so that it can be merged incrementally with earlier batches. The review interface does not exist yet and a spreadsheet stands in for it. Batch 1 (200 sessions) is fully labelled, batch 2 has been through the rules, and batch 3 has 200 sessions left after deduplication, 23 of which need review. Three questions are still open: how to arbitrate when the two annotators disagree, whether older batches must be relabelled when the rules change, and how to backfill the two categories added in version 2 of the labelling guide.",
                "Orbit は研究室のユーザー調査のために作っているデータラベリングツール。元データは参加者がノートアプリを使ったときのセッション記録で、1 セッションが 1 行の JSON になっており、タイムスタンプ、操作の列、事後インタビューの抜粋が入っている。ラベル付けは 2 段階。まず 6 つのルール（キーワード一致、セッションの長さ、取り消し操作の有無など）が投票して仮のラベルを決め、多数が一致すればそのまま採用、同数なら「要確認」とする。次に 2 人のアノテーターが「要確認」の分をそれぞれ独立に確認する。現在の流れは、batch_label.py で 1 バッチ分のセッションを読み込み、セッション ID で重複を取り除いてからルールを順に適用し、結果を 1 行 1 件の JSONL に書き出すというもので、以前のバッチと差分でまとめやすい。確認用の画面はまだなく、当面は表計算ソフトで代用している。第 1 バッチの 200 件はすべてラベル付けが済み、第 2 バッチはルールによるラベル付けまで完了、第 3 バッチは重複除去後に 200 件が残り、そのうち 23 件が要確認。残っている課題は 3 つ：2 人の判断が食い違ったときの裁定方法、ルールを改訂したときに過去のバッチを付け直すかどうか、ラベリングガイド第 2 版で追加された 2 つのカテゴリを完了済みのバッチにどう反映するか。"
            ), age: 3.6, key: "orbit-long", [try activity("d2-orbit"), try activity("t-orbit", .coverage)]),
            agent("work", orbit, ("批量标注脚本 batch_label.py 已能处理第 3 批会话数据", "The batch labelling script batch_label.py can now process the third batch of session data", "一括ラベリング用の batch_label.py が第 3 バッチのセッションデータを処理できるようになった"), age: 0.12,
                  [try activity("t-orbit"), block(labelling, 2)]),
            imported("work", orbit, ("\(decided)标注结果用 JSONL 存储，每行一条，方便增量合并", "\(decided)Labels are stored as JSONL, one record per line, so batches can be merged incrementally", "\(decided)ラベル結果は 1 行 1 件の JSONL で保存し、差分でまとめやすくする"), .shareable, age: 17.8),
            // 未分类的一条：模型没有声明等级，也没有关键证据。
            agent("work", orbit, ("\(open)两位标注者意见不一致时的仲裁规则", "\(open)The arbitration rule for when two annotators disagree", "\(open)2 人のアノテーターの判断が食い違ったときの裁定ルール"), nil, age: 2.9, key: "unclassified-work"),
            agent("work", orbit, ("项目原名 Atlas，11 月初改名为 Orbit", "The project was called Atlas until it was renamed Orbit in early November", "プロジェクトは当初 Atlas という名前で、11 月初めに Orbit に改名した"), age: 18.9, key: "orbit-name"),
            agent("work", orbit, ("第 3 批里需要复核的 23 条由田中和健二分别独立标注", "The 23 sessions in batch 3 that need review are being labelled independently by Tanaka and Kenji", "第 3 バッチの要確認 23 件は、田中さんと健二さんがそれぞれ独立にラベルを付けている"), age: 1.4, key: "orbit-review",
                  [try activity("d2-chat", .coverage)]),
        ]

        // Goals
        list += [
            mine("goals", longTerm, ("把 Lumen 做成能覆盖自己生活开支的独立产品", "Grow Lumen into an independent product that covers living costs", "Lumen を生活費をまかなえる個人プロダクトに育てる"), age: 19.6),
            agent("goals", longTerm, ("在毕业前以第一作者发表一篇顶会论文", "Publish one first-author paper at a top venue before graduating", "修了までに筆頭著者でトップ会議に論文を 1 本通す"), age: 13.2),
            agent("goals", plans, ("论文改投明年 4 月截稿的 UIST，不再赶 CHI", "Resubmit the paper to UIST, due next April, instead of rushing for CHI", "論文は CHI を見送り、来年 4 月締切の UIST に投稿し直す"), age: 0.88, key: "uist-plan",
                  [try activity("y-mail"), block(mail, 5)]),
            agent("goals", plans, ("12 月前完成 Lumen 同步功能并开始内测", "Finish Lumen's sync feature and start beta testing by December", "12 月までに Lumen の同期機能を仕上げてベータテストを始める"), age: 11.4, [try activity("y-sync", .coverage)]),
            agent("goals", plans, ("每天早上跑步 5 公里", "Run 5 km every morning", "毎朝 5 km 走る"), age: 18.2, key: "retired-goal"),
            agent("goals", done, ("完成了 Orbit 第一批 200 条会话数据的标注", "Finished labelling the first batch of 200 sessions in Orbit", "Orbit で第 1 バッチ 200 件のセッションデータのラベリングを終えた"), .shareable, age: 12.7),
            imported("goals", done, ("通过了硕士中期答辩", "Passed the master's mid-term review", "修士の中間発表を終えた"), age: 20.1),
            agent("goals", decisions, ("决定不读博士", "Decided against a PhD", "博士課程には進まないことにした"), age: 15.8, key: "no-phd"),
            agent("goals", decisions, ("把每周五下午固定留给 Lumen，不安排实验室的事", "Friday afternoons are reserved for Lumen, with no lab work scheduled", "毎週金曜の午後は Lumen に充て、研究室の用事は入れない"), age: 4.4),
        ]

        // Social：出现在关系、重要交流与约定里的几个人。多数条目在 `writePeople` 里关联到人物；
        // 提到学妹早纪、房东来信的几条，以及健二的那条提醒，特意没有关联（"尚未关联人物"）。
        list += [
            agent("social", people, ("米娅是 Lumen 的合作者，负责 Android 客户端，平时在 Slack 上沟通", "Mia is the collaborator on Lumen; she owns the Android client and they talk mostly on Slack", "ミアさんは Lumen の共同開発者で Android クライアントを担当。普段は Slack でやりとりしている"), age: 6.9, key: "mia-relation", [block(chat, 0)]),
            agent("social", people, ("佐藤教授是导师，邮件回复通常在当天", "Prof. Sato is the advisor and usually answers email the same day", "佐藤先生は指導教員で、メールにはたいていその日のうちに返信がある"), age: 10.6, key: "sato-relation", [try activity("y-mail", .coverage)]),
            agent("social", people, ("健二是同实验室的博士生，Orbit 的标注方案主要和他讨论", "Kenji is a PhD student in the same lab and the main person to discuss Orbit's labelling scheme with", "健二さんは同じ研究室の博士課程の学生で、Orbit のラベリング方針は主に彼と相談している"), age: 8.2, key: "kenji-relation", [try activity("d2-chat")]),
            mine("social", people, ("小林是大学时的朋友，现在在大阪工作", "Lin is a friend from undergraduate days who now works in Osaka", "林さんは学部時代の友人で、今は大阪で働いている"), age: 16.5, key: "lin-relation"),
            agent("social", people, ("学妹早纪在准备明年的交换申请，偶尔来问选校的事", "Saki, a junior in the lab, is preparing an exchange application for next year and sometimes asks about choosing schools", "後輩の早紀さんは来年の交換留学の出願を準備していて、ときどき学校選びの相談に来る"), age: 4.6),
            agent("social", talks, ("佐藤教授在邮件里建议把论文的评估部分扩展为两个实验", "Prof. Sato suggested by email that the paper's evaluation be expanded into two studies", "佐藤先生からメールで、論文の評価パートを 2 つの実験に広げるよう提案があった"), age: 0.86, key: "sato-talk",
                  [try activity("y-mail"), block(mail, 3)]),
            agent("social", talks, ("Mia Chen 在邮件里发来了 Android 测试包的下载链接，说周末前可以试用", "Mia Chen emailed a download link for the Android test build and said it can be tried before the weekend", "Mia Chen さんからメールで Android 版テストビルドのリンクが届いた。週末までに試せるとのこと"), age: 0.5, key: "mia-mail"),
            agent("social", talks, ("房东来信说 12 月中旬要检修楼里的热水器，当天上午需要有人在家", "The landlord wrote that the building's water heaters will be serviced in mid-December and someone has to be home that morning", "大家さんから、12 月中旬に建物の給湯器を点検するので当日の午前は在宅してほしいと連絡があった"), age: 2.6),
            agent("social", talks, ("健二提醒第 3 批数据里有重复的会话，需要先去重", "Kenji pointed out duplicate sessions in the third batch that need removing first", "健二さんから、第 3 バッチに重複したセッションがあるので先に取り除くよう指摘があった"), age: 1.95,
                  [try activity("d2-chat"), block(lab, 0)]),
            agent("social", promises, ("周五晚上和小林、健二他们吃饭", "Dinner with Lin, Kenji and others on Friday evening", "金曜の夜に林さん、健二さんたちと食事"), age: 1.9, key: "dinner",
                  [try activity("d2-dinner"), observation("preview-dinner")]),
            agent("social", promises, ("答应米娅周日前把同步协议文档发给她", "Promised Mia the sync protocol document by Sunday", "日曜までに同期プロトコルの文書をミアさんに送ると約束した"), age: 0.93, key: "mia-promise", [block(chat, 4), block(chat, 5, .coverage)]),
            agent("social", promises, ("答应帮早纪看一遍研究计划书，下周三前给意见", "Promised to read Saki's research plan and send comments by next Wednesday", "早紀さんの研究計画書に目を通し、来週水曜までにコメントを返すと約束した"), age: 1.1),
        ]

        // Health
        list += [
            imported("health", metrics, ("身高 172 厘米，体重约 64 公斤（10 月体检）", "172 cm tall, about 64 kg (October check-up)", "身長 172 cm、体重は約 64 kg（10 月の健康診断）"), .sensitive, age: 20.3),
            agent("health", metrics, ("静息心率大约 58 次/分", "Resting heart rate is around 58 bpm", "安静時心拍数は 58 拍/分前後"), .sensitive, age: 0.82, [block(running, 4)]),
            agent("health", concerns, ("最近睡得比较晚", "Has been going to bed late recently", "最近は寝るのが遅い"), .sensitive, age: 5.9, key: "sleep", [block(running, 6)]),
            mine("health", concerns, ("长时间写代码后右手腕会酸", "The right wrist aches after long coding sessions", "長時間コードを書くと右手首がだるくなる"), .sensitive, age: 7.4),
            agent("health", exercise, ("每周二、四、六晚上沿隅田川跑步，每次 5 公里左右", "Runs about 5 km along the Sumida River on Tuesday, Thursday and Saturday evenings", "火・木・土の夜に隅田川沿いを 5 km ほど走っている"), .sensitive, age: 0.83,
                  [observation("preview-running-log"), try activity("y-wrap", .coverage)]),
            agent("health", exercise, ("工作日午饭多在学校食堂解决，晚饭自己做", "Eats lunch at the campus canteen on weekdays and cooks dinner at home", "平日の昼は学食で済ませ、夜は自炊している"), age: 11.8),
            agent("health", exercise, ("每天早上喝一杯蛋白粉", "Drinks a protein shake every morning", "毎朝プロテインを 1 杯飲んでいる"), age: 17.1, key: "retired-health"),
            agent("health", changes, ("11 月起把跑步从每天改成每周三次，膝盖不适明显减轻", "Switched from daily runs to three a week in November; the knee discomfort eased noticeably", "11 月からランニングを毎日から週 3 回に減らし、膝の違和感がかなり軽くなった"), .sensitive, age: 6.4),
            // 用户自己写、并设为 L4 的一条：只有用户本人可见，不发给任何模型。
            mine("health", diagnoses, ("10 月体检结论：轻度近视加深，其余指标正常", "October check-up: mild myopia has progressed slightly; everything else was normal", "10 月の健康診断：軽い近視がやや進行、それ以外は異常なし"), .cloudProhibited, age: 14.2, key: "l4"),
        ]

        // Finance：提到金额的条目带金额、币种与日期（交易日 txn 或截至日 asof），与正式的写入一致。
        func money(_ amount: Int, _ kind: String, _ date: String) -> [String: String] { ["amount": String(amount), "cur": "JPY", kind: date] }
        list += [
            imported("finance", income, ("\(day(9)) 收到当月奖学金 144,000 日元〔144000 JPY〕", "Received the monthly scholarship of 144,000 yen on \(day(9)) 〔144000 JPY〕", "\(day(9)) に今月分の奨学金 144,000 円を受け取った〔144000 JPY〕"), .sensitive, age: 8.9, attributes: money(144_000, "txn", day(9))),
            agent("finance", income, ("\(day(4)) 收到助研津贴 62,000 日元〔62000 JPY〕", "Received the research assistant stipend of 62,000 yen on \(day(4)) 〔62000 JPY〕", "\(day(4)) に RA の手当 62,000 円を受け取った〔62000 JPY〕"), .sensitive, age: 3.8, attributes: money(62_000, "txn", day(4))),
            agent("finance", expenses, ("\(day(10)) 支付下月房租 78,000 日元〔78000 JPY〕", "Paid next month's rent of 78,000 yen on \(day(10)) 〔78000 JPY〕", "\(day(10)) に翌月分の家賃 78,000 円を支払った〔78000 JPY〕"), .sensitive, age: 9.9, key: "rent", attributes: money(78_000, "txn", day(10))),
            agent("finance", expenses, ("\(day(6)) 替实验室垫付学会注册费 45,000 日元，下月报销〔45000 JPY〕", "Paid a 45,000 yen conference registration fee for the lab on \(day(6)), to be reimbursed next month 〔45000 JPY〕", "\(day(6)) に研究室の学会参加登録費 45,000 円を立て替えた。来月精算の予定〔45000 JPY〕"), .sensitive, age: 0.78, attributes: money(45_000, "txn", day(6)),
                  [try activity("y-finance"), block(statement, 4)]),
            agent("finance", assets, ("普通存款余额约 412,000 日元（截至 \(day(1))）〔412000 JPY〕", "Savings balance was about 412,000 yen as of \(day(1)) 〔412000 JPY〕", "普通預金の残高は約 412,000 円（\(day(1)) 時点）〔412000 JPY〕"), .restricted, age: 0.77, attributes: money(412_000, "asof", day(1)),
                  [block(statement, 6)]),
            agent("finance", investments, ("证券账户总额约 1,204,300 日元（截至 \(day(1))）〔1204300 JPY〕", "Brokerage account was about 1,204,300 yen as of \(day(1)) 〔1204300 JPY〕", "証券口座の合計は約 1,204,300 円（\(day(1)) 時点）〔1204300 JPY〕"), .sensitive, age: 0.76, attributes: money(1_204_300, "asof", day(1)),
                  [observation("preview-brokerage"), try activity("y-finance", .coverage)]),
            agent("finance", investments, ("\(day(12)) 定投全球指数基金 30,000 日元〔30000 JPY〕", "Put 30,000 yen into the global index fund on \(day(12)) as the monthly plan 〔30000 JPY〕", "\(day(12)) に全世界株式インデックスファンドへ 30,000 円を積み立てた〔30000 JPY〕"), .sensitive, age: 11.6, attributes: money(30_000, "txn", day(12))),
            mine("finance", moneyDecisions, ("房租以外的固定支出控制在收入的三成以内", "Keep fixed costs other than rent under a third of income", "家賃以外の固定費は収入の 3 割以内に抑える"), .sensitive, age: 18.4),
            agent("finance", moneyDecisions, ("Lumen 上架前不买新设备", "No new hardware until Lumen ships", "Lumen を公開するまで新しい機材は買わない"), nil, age: 5.2, key: "unclassified-finance"),
        ]
        return list
    }
}

// MARK: - 示意图

/// 画一张示意用的"截图"（1440×900）：标题栏、侧栏、与内容块一一对应的文字行，以及让不同应用一眼能分开的几块图形。
/// 只是示意，不追求像；返回的坐标就是文字画在图上的位置，所以内容块的框与图像对得上。
private enum SeedScreen {
    static let width = 1440.0, height = 900.0

    static func render(_ app: SeedApp, title: String?, lines: [String], language: PreviewDatabaseSeed.Language) -> (image: CGImage?, boxes: [OCRBox]) {
        guard app.look != .none, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil, width: Int(width), height: Int(height), bitsPerComponent: 8, bytesPerRow: 0, space: space,
                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
              )
        else { return (nil, []) }
        // 之后的坐标都按"原点在左上"来写，与内容块的坐标一致。
        ctx.translateBy(x: 0, y: height)
        ctx.scaleBy(x: 1, y: -1)
        ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)

        func color(_ hex: UInt32, _ alpha: Double = 1) -> CGColor {
            CGColor(srgbRed: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255, alpha: alpha)
        }
        func fill(_ hex: UInt32, _ x: Double, _ y: Double, _ w: Double, _ h: Double, radius: Double = 0, alpha: Double = 1) {
            ctx.setFillColor(color(hex, alpha))
            let rect = CGRect(x: x, y: y, width: w, height: h)
            if radius > 0 {
                ctx.addPath(CGPath(roundedRect: rect, cornerWidth: min(radius, w / 2, h / 2), cornerHeight: min(radius, w / 2, h / 2), transform: nil))
                ctx.fillPath()
            } else {
                ctx.fill(rect)
            }
        }
        func font(_ size: Double, mono: Bool = false) -> CTFont {
            CTFontCreateUIFontForLanguage(mono ? .userFixedPitch : .system, size, language.rawValue as CFString)
                ?? CTFontCreateWithName("Helvetica" as CFString, size, nil)
        }
        /// 画一行文字（超出 `right` 的部分裁掉），返回它在图上占的范围。
        @discardableResult
        func draw(_ string: String, x: Double, top: Double, font: CTFont, hex: UInt32, right: Double) -> CGRect {
            let attributed = NSAttributedString(string: string, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): color(hex),
            ])
            let line = CTLineCreateWithAttributedString(attributed)
            var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
            let textWidth = CTLineGetTypographicBounds(line, &ascent, &descent, &leading)
            let rect = CGRect(x: x, y: top, width: max(1, min(textWidth, right - x)), height: ascent + descent)
            ctx.saveGState()
            ctx.clip(to: rect.insetBy(dx: 0, dy: -2))
            ctx.textPosition = CGPoint(x: x, y: top + ascent)
            CTLineDraw(line, ctx)
            ctx.restoreGState()
            return rect
        }

        let dark = app.dark
        let background: UInt32 = app.look == .terminal ? 0x101214 : dark ? 0x1E1F24 : 0xFFFFFF
        let chrome: UInt32 = dark ? 0x2B2D33 : 0xECECEE
        let panel: UInt32 = dark ? 0x25262B : 0xF5F5F7
        let ink: UInt32 = app.look == .terminal ? 0xC8F5D4 : dark ? 0xE4E6EB : 0x1D1D1F
        let faint: UInt32 = dark ? 0x5A5E69 : 0xC4C6CC
        fill(background, 0, 0, width, height)

        // 每种版式：侧栏宽度、标题栏下面工具条的高度、文字起点、行距、字号、文字的右边界。
        let side: Double, toolbar: Double, lineX: Double, pitch: Double, size: Double
        var right = width - 48
        switch app.look {
        case .code: (side, toolbar, lineX, pitch, size) = (250, 34, 250 + 64, 30, 15); right = width - 140
        case .browser: (side, toolbar, lineX, pitch, size) = (0, 52, 150, 46, 18); right = 1290
        case .chat: (side, toolbar, lineX, pitch, size) = (260, 52, 260 + 84, 54, 17)
        case .mail: (side, toolbar, lineX, pitch, size) = (330, 0, 330 + 44, 46, 17)
        case .terminal: (side, toolbar, lineX, pitch, size) = (0, 0, 24, 30, 15)
        case .notes: (side, toolbar, lineX, pitch, size) = (240, 0, 240 + 48, 44, 18)
        case .canvas: (side, toolbar, lineX, pitch, size) = (0, 40, 28, 40, 14); right = 312
        case .document: (side, toolbar, lineX, pitch, size) = (190, 0, 420, 44, 16); right = 1180
        case .none: (side, toolbar, lineX, pitch, size) = (0, 0, 24, 30, 15)
        }
        let top = 44 + toolbar

        // 各个应用自己的底图。
        switch app.look {
        case .code:
            fill(panel, 0, 44, side, height - 44)
            for row in 0..<16 { fill(faint, 22 + Double(row % 3) * 14, 64 + Double(row) * 28, 110 + Double((row * 37) % 90), 10, radius: 5) }
            fill(chrome, side, 44, width - side, toolbar)
            fill(background, side, 44, 230, toolbar)
            fill(app.accent, side, 44, 230, 2)
            for row in 0..<44 { fill(faint, width - 112, top + 16 + Double(row) * 9, 26 + Double((row * 53) % 62), 3, alpha: 0.7) }
            if dark { fill(app.accent, 0, height - 24, width, 24) }
        case .browser:
            fill(chrome, 0, 44, width, toolbar)
            fill(background, 300, 55, 840, 30, radius: 8)
            fill(app.accent, 126, top + 26, 6, Double(max(lines.count, 1)) * pitch - 10, radius: 3, alpha: 0.35)
            let below = min(top + 44 + Double(lines.count) * pitch, height - 150)
            for tile in 0..<3 { fill(tile == 1 ? app.accent : faint, 172 + Double(tile) * 300, below, 270, 120, radius: 12, alpha: tile == 1 ? 0.3 : 0.45) }
        case .chat:
            fill(app.accent, 0, 44, side, height - 44)
            for row in 0..<12 { fill(0xFFFFFF, 24, 80 + Double(row) * 34, 120 + Double((row * 29) % 80), 10, radius: 5, alpha: row == 3 ? 0.9 : 0.35) }
            fill(chrome, side, 44, width - side, toolbar, alpha: 0.6)
            let avatars: [UInt32] = [0x2EB67D, 0xE01E5A, 0x36C5F0, 0xECB22E]
            for row in lines.indices { fill(avatars[row % avatars.count], side + 28, top + 30 + Double(row) * pitch, 38, 38, radius: 9) }
            fill(panel, side + 28, height - 86, width - side - 56, 58, radius: 10)
        case .mail:
            fill(panel, 0, 44, side, height - 44)
            for row in 0..<9 {
                if row == 1 { fill(app.accent, 10, 54 + Double(row) * 84, side - 20, 78, radius: 8, alpha: 0.2) }
                fill(dark ? 0xE4E6EB : 0x55585F, 24, 68 + Double(row) * 84, 150 + Double((row * 41) % 90), 11, radius: 5, alpha: 0.7)
                fill(faint, 24, 90 + Double(row) * 84, 250, 8, radius: 4)
                fill(faint, 24, 106 + Double(row) * 84, 200, 8, radius: 4)
            }
        case .terminal:
            fill(app.accent, lineX, top + 30 + Double(lines.count) * pitch, 10, 18)
        case .notes:
            fill(panel, 0, 44, side, height - 44)
            fill(app.accent, 0, 44, side, 6)
            for row in 0..<8 {
                fill(dark ? 0xE4E6EB : 0x55585F, 22, 76 + Double(row) * 62, 130 + Double((row * 31) % 60), 11, radius: 5, alpha: 0.6)
                fill(faint, 22, 96 + Double(row) * 62, 180, 8, radius: 4)
            }
        case .canvas:
            fill(chrome, 0, 44, width, toolbar)
            fill(panel, 0, top, 330, height - top)
            fill(panel, width - 260, top, 260, height - top)
            for row in 0..<9 { fill(faint, width - 236, top + 30 + Double(row) * 44, 90 + Double((row * 47) % 110), 12, radius: 6) }
            // 画布上的一块"画板"：工具栏、侧栏、列表与一个同步状态的小圆点。
            fill(0xFFFFFF, 420, top + 70, 680, 620, radius: 18)
            fill(0x1F2430, 420, top + 70, 680, 56, radius: 18)
            fill(0xEEF0F4, 444, top + 150, 170, 510, radius: 10)
            for row in 0..<6 { fill(0xD5D8DF, 640, top + 160 + Double(row) * 60, 420 - Double((row * 61) % 150), 18, radius: 9) }
            ctx.setFillColor(color(app.accent))
            ctx.fillEllipse(in: CGRect(x: 1050, y: top + 88, width: 20, height: 20))
        case .document:
            fill(0x8E9097, 0, 44, width, height - 44)
            fill(0x7B7D84, 0, 44, side, height - 44)
            for page in 0..<4 { fill(0xFFFFFF, 44, 74 + Double(page) * 150, 100, 130, radius: 2, alpha: page == 2 ? 1 : 0.75) }
            fill(0x000000, 356, 70, 900, height - 70, alpha: 0.18)
            fill(0xFFFFFF, 350, 64, 900, height - 64)
        case .none:
            break
        }

        // 标题栏：红黄绿三个圆点与窗口标题（太长时只画开头）。
        fill(chrome, 0, 0, width, 44)
        for (index, dot) in [UInt32(0xFF5F57), 0xFEBC2E, 0x28C840].enumerated() {
            ctx.setFillColor(color(dot))
            ctx.fillEllipse(in: CGRect(x: 18 + Double(index) * 22, y: 15, width: 13, height: 13))
        }
        if let title {
            let shown = title.count > 90 ? String(title.prefix(90)) + "…" : title
            draw(shown, x: 110, top: 13, font: font(14), hex: dark ? 0xC9CCD3 : 0x55585F, right: width - 40)
        }

        // 文字行：从上到下排，位置就是内容块的坐标。
        let textFont = font(size, mono: app.look == .code || app.look == .terminal)
        let textColor: UInt32 = app.look == .document ? 0x1D1D1F : ink
        var boxes: [OCRBox] = []
        for (index, text) in lines.enumerated() {
            let y = top + 30 + Double(index) * pitch
            if app.look == .code { draw(String(index + 1), x: side + 22, top: y, font: textFont, hex: faint, right: lineX - 8) }
            let rect = draw(text, x: lineX, top: y, font: textFont, hex: textColor, right: right)
            boxes.append(OCRBox(x: rect.minX / width, y: rect.minY / height, width: rect.width / width, height: rect.height / height))
        }
        return (ctx.makeImage(), boxes)
    }
}
