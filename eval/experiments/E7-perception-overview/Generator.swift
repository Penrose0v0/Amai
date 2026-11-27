import AmaiCore
import AmaiStore
import Foundation

// E7 的合成数据。全部由脚本生成，不读取任何真实数据；同一个种子永远生成同样的内容。
//
// 画面的结构模仿真实的 OCR 结果：顶部与侧边是不随内容变化的界面文字（很短），中间是若干行正文；
// 每一行是一个内容块，带位置。聊天追加新行、文档滚动时，旧的行会移到别的位置——
// 主数据库里位置进入内容块的哈希，所以它们会变成新的内容块（与真实数据一致）。

/// 固定种子的随机数（SplitMix64）。
struct SeededGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func int(_ range: ClosedRange<Int>) -> Int {
        range.lowerBound + Int(next() % UInt64(range.count))
    }

    mutating func pick<T>(_ items: [T]) -> T {
        items[int(0...items.count - 1)]
    }

    mutating func uuid() -> String {
        let a = next(), b = next()
        let bytes = (0..<8).map { UInt8(truncatingIfNeeded: a >> ($0 * 8)) } + (0..<8).map { UInt8(truncatingIfNeeded: b >> ($0 * 8)) }
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
        )).uuidString
    }
}

/// 一个锚点：只在某个内容段里出现的一行文字，以其中的唯一标记识别。
struct Anchor {
    let token: String
    let scenario: String
    /// 它所属的那件事（同一情形里先后做的几件事各有一个名字）。
    let task: String
    /// 画面里出现过它的感知数据。
    var observationIds: Set<String> = []
}

struct Topic: Sendable {
    let nouns: [String]
    let verbs: [String]
    let english: [String]
}

let topics: [Topic] = [
    Topic(nouns: ["季度预算", "采购申请", "报销单", "供应商合同", "付款计划", "成本中心", "发票", "审批流"],
          verbs: ["提交", "复核", "驳回", "归档", "对账"], english: ["invoice", "ledger", "approval", "vendor"]),
    Topic(nouns: ["登录接口", "缓存层", "数据库迁移", "单元测试", "构建脚本", "依赖版本", "日志格式", "重试策略"],
          verbs: ["重构", "合并", "回滚", "发布", "排查"], english: ["commit", "branch", "pipeline", "timeout"]),
    Topic(nouns: ["东京行程", "酒店预订", "航班", "签证材料", "接送机", "旅行保险", "行李额", "换汇"],
          verbs: ["确认", "改签", "取消", "预订", "比较"], english: ["itinerary", "check-in", "layover", "fare"]),
    Topic(nouns: ["用户访谈", "问卷结果", "留存曲线", "转化漏斗", "竞品功能", "定价方案", "需求列表", "原型稿"],
          verbs: ["整理", "评审", "排序", "验证", "汇总"], english: ["cohort", "survey", "persona", "roadmap"]),
    Topic(nouns: ["招聘计划", "面试安排", "候选人", "入职材料", "绩效目标", "培训课程", "团建活动", "考勤记录"],
          verbs: ["安排", "反馈", "跟进", "通知", "评估"], english: ["offer", "onboarding", "headcount", "review"]),
    Topic(nouns: ["论文初稿", "实验数据", "参考文献", "审稿意见", "图表", "附录", "摘要", "基线模型"],
          verbs: ["修改", "补充", "引用", "重跑", "对比"], english: ["ablation", "baseline", "dataset", "appendix"]),
    Topic(nouns: ["装修报价", "水电改造", "橱柜尺寸", "瓷砖样品", "施工进度", "验收清单", "物业手续", "家电清单"],
          verbs: ["测量", "下单", "更换", "验收", "协调"], english: ["layout", "sample", "quote", "delivery"]),
    Topic(nouns: ["服务器告警", "磁盘用量", "证书续期", "备份任务", "访问日志", "限流规则", "扩容方案", "值班表"],
          verbs: ["处理", "升级", "监控", "迁移", "恢复"], english: ["latency", "replica", "cron", "failover"]),
    Topic(nouns: ["读书笔记", "播客选题", "写作计划", "周报", "灵感清单", "摘抄", "书评", "目录结构"],
          verbs: ["记录", "润色", "发布", "重排", "删减"], english: ["outline", "draft", "chapter", "footnote"]),
    Topic(nouns: ["体检预约", "牙科复诊", "健身计划", "睡眠记录", "饮食日志", "药品说明", "保险理赔", "挂号信息"],
          verbs: ["预约", "记录", "调整", "续保", "咨询"], english: ["checkup", "dosage", "claim", "reminder"]),
]

/// 一次采集里的画面：固定的界面文字加正文，或者没有文字。
struct Screen {
    var app: String
    var bundle: String
    var title: String?
    var chrome: [String]
    var body: [String]
}

final class Script {
    let scenario: String
    var generator: SeededGenerator
    /// 距起点的秒数。
    var clock: Double
    private(set) var captures: [CaptureWrite] = []
    private(set) var anchors: [Anchor] = []
    /// 加在锚点所属"那件事"名字前面：一整天的数据里同一种情形出现多次，各算各的。
    var taskPrefix = ""
    var jitter = 0.0
    private var anchorCounter = 0
    private var lineCounter = 0
    private let tokenPrefix: String
    /// 锚点所在的那一行文字 → `anchors` 的下标。
    private var anchorLines: [String: Int] = [:]

    init(scenario: String, seed: UInt64, start: Double = 0, tokenPrefix: String = "ZK") {
        self.scenario = scenario
        generator = SeededGenerator(state: seed)
        clock = start
        self.tokenPrefix = tokenPrefix
    }

    // MARK: 文字

    /// 一行正文：从主题词里拼出来，带一个编号，所以几乎不会重复。长度从十来个字到五十多个字不等。
    func line(_ topic: Topic) -> String {
        lineCounter += 1
        let n1 = generator.pick(topic.nouns), n2 = generator.pick(topic.nouns), v = generator.pick(topic.verbs)
        let e = generator.pick(topic.english), k = generator.int(2...97)
        switch generator.int(0...6) {
        case 0: return "\(n1)的\(n2)需要在 \(generator.int(1...12)) 月 \(generator.int(1...28)) 日前\(v)，编号 \(lineCounter)"
        case 1: return "\(v)\(n1)，并同步更新\(n2)（第 \(k) 版，记录 \(lineCounter)）"
        case 2: return "\(n1) \(lineCounter)：\(n2)已\(v)，耗时 \(k) 分钟"
        case 3: return "\(e) #\(lineCounter) \(generator.pick(topic.english)) returned \(k) rows in \(generator.int(3...900)) ms"
        case 4: return "\(n1) \(lineCounter)"
        case 5: return "关于\(n1)：上次\(v)之后\(n2)仍有 \(k) 项未处理，负责人待定，下周例会再确认（\(lineCounter)）"
        default: return "\(e)-\(lineCounter): \(n2)\(v)"
        }
    }

    func lines(_ topic: Topic, _ count: Int) -> [String] {
        (0..<count).map { _ in line(topic) }
    }

    /// 一行带唯一标记的"事实"。长短不一：短的不比普通正文显眼。
    func anchorLine(_ topic: Topic, task: String) -> String {
        anchorCounter += 1
        let token = "\(tokenPrefix)\(10_000 + anchorCounter * 37 + generator.int(0...30))"
        anchors.append(Anchor(token: token, scenario: scenario, task: taskPrefix + task))
        let n = generator.pick(topic.nouns), v = generator.pick(topic.verbs)
        let text = switch anchorCounter % 4 {
        case 0: "\(n)编号 \(token)"
        case 1: "\(n)已\(v)，单号 \(token)，金额 \(generator.int(100...9000)) 元"
        case 2: "\(token) \(generator.pick(topic.english)) failed"
        default: "提醒：\(n)的截止时间改为周四 15:30，联系人与会议室见 \(token)，请在此之前\(v)并回复确认"
        }
        anchorLines[text] = anchors.count - 1
        return text
    }

    /// 在正文的随机位置放一行锚点。
    func plant(_ topic: Topic, task: String, in body: inout [String]) {
        body[generator.int(0...body.count - 1)] = anchorLine(topic, task: task)
    }

    // MARK: 采集

    /// 写一次采集，然后把时钟向前拨 8–12 秒（或指定的秒数）。
    func capture(_ screen: Screen, idle: Double? = nil, trigger: String = "timer", advance: Double? = nil) {
        var blocks: [BlockWrite] = []
        let l1 = PrivacyVerdict(level: .personal, basis: .rule("e7"))
        for (index, text) in screen.chrome.enumerated() {
            // 顶栏一排、侧栏一列，位置固定。
            let box = index < 6
                ? OCRBox(x: 0.02 + 0.08 * Double(index), y: 0.01, width: 0.07, height: 0.015)
                : OCRBox(x: 0.01, y: 0.08 + 0.025 * Double(index - 6), width: 0.12, height: 0.015)
            blocks.append(BlockWrite(text: text, box: box, confidence: 0.95, privacy: l1))
        }
        for (index, text) in screen.body.enumerated() {
            blocks.append(BlockWrite(
                text: text, box: OCRBox(x: 0.2, y: 0.08 + 0.02 * Double(index), width: 0.7, height: 0.016), confidence: 0.9, privacy: l1
            ))
        }
        let observationId = generator.uuid()
        for text in screen.body {
            if let index = anchorLines[text] { anchors[index].observationIds.insert(observationId) }
        }
        captures.append(CaptureWrite(
            id: generator.uuid(), wallTime: experimentBase.addingTimeInterval(clock), monoTime: UInt64(clock * 1e9) + 1,
            triggerKind: trigger, idleSeconds: idle ?? Double(generator.int(0...8)), origin: "e7",
            observations: [ObservationWrite(
                id: observationId, scope: "display", displayId: 1,
                context: ContextWrite(appName: screen.app, bundleId: screen.bundle, windowTitle: screen.title, appPrivacy: l1, titlePrivacy: l1),
                isFocused: true, blocks: blocks, ocrState: blocks.isEmpty ? "empty" : "fresh", redactionVersion: 1
            )]
        ))
        clock += advance ?? Double(generator.int(8...12))
    }

    func skip(reason: String) {
        captures.append(CaptureWrite(
            id: generator.uuid(), wallTime: experimentBase.addingTimeInterval(clock), monoTime: UInt64(clock * 1e9) + 1,
            triggerKind: "timer", skipReason: reason, origin: "e7"
        ))
        clock += Double(generator.int(8...12))
    }

    /// 停在一个画面上若干秒。`jitter` 大于 0 时，每次采集有这么大的概率向下滚动一两行（正文末尾补上新的行）：
    /// 用来生成一整天规模的压力数据——真实屏幕很少完全静止，而一行文字换了位置就是一个新的内容块。
    func hold(_ screen: Screen, seconds: Double, idleFrom: Double? = nil) {
        var screen = screen
        let end = clock + seconds
        let started = clock
        while clock < end {
            if jitter > 0, !screen.body.isEmpty, Double(generator.int(0...999)) < jitter * 1000 {
                let count = min(generator.int(1...2), screen.body.count)
                screen.body.removeFirst(count)
                screen.body += lines(topics[lineCounter % topics.count], count)
            }
            capture(screen, idle: idleFrom.map { $0 + clock - started })
        }
    }
}

/// 2026-10-19 01:00:00 UTC（北京时间 09:00）。
let experimentBase = Date(timeIntervalSince1970: 1_792_371_600)

func chrome(_ app: String) -> [String] {
    switch app {
    case "Safari": ["Safari", "文件", "编辑", "显示", "历史记录", "书签", "收藏夹", "阅读列表", "标签页概览", "下载"]
    case "Xcode": ["Xcode", "File", "Edit", "View", "Navigate", "Product", "Sources", "Tests", "Package.swift", "Build Succeeded"]
    case "微信": ["微信", "文件", "编辑", "显示", "窗口", "帮助", "聊天", "通讯录", "收藏", "朋友圈"]
    case "预览": ["预览", "文件", "编辑", "显示", "前往", "工具", "缩略图", "目录", "高亮与笔记", "书签"]
    case "终端": ["终端", "Shell", "编辑", "显示", "窗口", "帮助"]
    case "邮件": ["邮件", "文件", "编辑", "显示", "邮箱", "信息", "收件箱", "草稿", "已发送", "归档"]
    default: [app, "文件", "编辑", "显示", "窗口", "帮助", "边栏", "最近使用", "已共享", "标签"]
    }
}

func screen(_ app: String, title: String?, body: [String]) -> Screen {
    Screen(app: app, bundle: "com.example.\(app)", title: title, chrome: chrome(app), body: body)
}

// MARK: - 情形

/// 1. 同一个浏览器窗口，标题始终不变，先后做三件不相关的事；每件事翻五个页面。
func sameWindowThreeTasks(_ s: Script, topicOffset: Int = 0) {
    for task in 0..<3 {
        let topic = topics[(task * 3 + topicOffset) % topics.count]
        let anchorPages = [0, 2, 4]
        for page in 0..<5 {
            var body = s.lines(topic, 38)
            if anchorPages.contains(page) { s.plant(topic, task: "同窗-第\(task + 1)件事", in: &body) }
            s.hold(screen("Safari", title: "工作台 — 内部门户", body: body), seconds: Double(s.generator.int(70...120)))
        }
    }
}

/// 2. 标题频繁变化：编辑器在六个文件之间来回切，每次停一两次采集；前后各有一段较长的、标题稳定的活动。
func frequentTitleChanges(_ s: Script, topicOffset: Int = 0) {
    let notes = topics[(8 + topicOffset) % topics.count]
    var draft = s.lines(notes, 30)
    s.plant(notes, task: "切文件-之前写笔记", in: &draft)
    for step in 0..<70 {
        if step % 6 == 5 { draft.append(s.line(notes)) }
        if step == 40 { draft.append(s.anchorLine(notes, task: "切文件-之前写笔记")) }
        s.capture(screen("备忘录", title: "写作计划", body: draft))
    }

    let code = topics[(1 + topicOffset) % topics.count]
    var files = (0..<6).map { _ in s.lines(code, 36) }
    for index in [0, 2, 3, 5] { s.plant(code, task: "切文件-文件\(index)", in: &files[index]) }
    for visit in 0..<45 {
        let index = (visit * 5 + visit / 7) % 6
        if visit % 9 == 8 { files[index][s.generator.int(0...35)] = s.line(code) }
        for _ in 0..<s.generator.int(1...2) {
            s.capture(screen("Xcode", title: "Module\(index).swift", body: files[index]))
        }
    }

    let mail = topics[(4 + topicOffset) % topics.count]
    for message in 0..<4 {
        var body = s.lines(mail, 34)
        s.plant(mail, task: "切文件-之后读邮件\(message)", in: &body)
        s.hold(screen("邮件", title: "收件箱 — 第 \(message + 1) 封", body: body), seconds: 170)
    }
}

/// 3. 长时间停在同一个画面：半小时内容完全不变；前后各有几分钟别的活动。
func longStaticScreen(_ s: Script, topicOffset: Int = 0) {
    let ops = topics[(7 + topicOffset) % topics.count]
    var terminal = s.lines(ops, 20)
    for step in 0..<30 {
        terminal.append(step == 12 || step == 25 ? s.anchorLine(ops, task: "静止-之前终端") : s.line(ops))
        s.capture(Screen(app: "终端", bundle: "com.example.终端", title: "zsh", chrome: chrome("终端"), body: Array(terminal.suffix(36))))
    }
    let product = topics[(3 + topicOffset) % topics.count]
    var dashboard = s.lines(product, 40)
    s.plant(product, task: "静止-看板", in: &dashboard)
    s.plant(product, task: "静止-看板", in: &dashboard)
    s.hold(screen("Safari", title: "数据看板", body: dashboard), seconds: 1800)
    let paper = topics[(5 + topicOffset) % topics.count]
    for slide in 0..<4 {
        var body = s.lines(paper, 18)
        if slide % 2 == 0 { s.plant(paper, task: "静止-之后幻灯片", in: &body) }
        s.hold(screen("Keynote", title: "组会报告", body: body), seconds: 75)
    }
}

/// 4. 聊天窗口不断追加：每次采集多出零到两行；窗口放满之后旧的行向上移。三个话题先后出现。
func chatAppending(_ s: Script, topicOffset: Int = 0) {
    var messages: [String] = []
    for phase in 0..<3 {
        let topic = topics[(2 + phase * 4 + topicOffset) % topics.count]
        for step in 0..<50 {
            for _ in 0..<s.generator.int(0...2) { messages.append(s.line(topic)) }
            if step == 14 || step == 37 { messages.append(s.anchorLine(topic, task: "聊天-话题\(phase + 1)")) }
            s.capture(screen("微信", title: "微信", body: Array(messages.suffix(32))))
        }
    }
}

/// 5. 滚动阅读长文档：六百行，每次向下滚十几行，偶尔停留；三个章节各有两个锚点。
func scrollingDocument(_ s: Script, topicOffset: Int = 0) {
    var document: [String] = []
    for section in 0..<3 {
        let topic = topics[(5 + section + topicOffset) % topics.count]
        var part = s.lines(topic, 200)
        part[s.generator.int(10...90)] = s.anchorLine(topic, task: "滚动-第\(section + 1)章")
        part[s.generator.int(110...190)] = s.anchorLine(topic, task: "滚动-第\(section + 1)章")
        document += part
    }
    var top = 0
    while top + 40 <= document.count {
        let view = Screen(
            app: "预览", bundle: "com.example.预览", title: "综述.pdf", chrome: chrome("预览"),
            body: Array(document[top..<top + 40])
        )
        for _ in 0..<s.generator.int(1...3) { s.capture(view) }
        top += s.generator.int(12...24)
    }
}

/// 6. 两个应用来回切换：编辑器（内容慢慢变化）与浏览器里的文档（先后四个页面，标题随页面变）。
func twoAppsAlternating(_ s: Script, topicOffset: Int = 0) {
    let code = topics[(1 + topicOffset) % topics.count]
    let docs = topics[(7 + topicOffset) % topics.count]
    var source = s.lines(code, 36)
    var pages: [[String]] = (0..<4).map { _ in s.lines(docs, 38) }
    for index in pages.indices { s.plant(docs, task: "来回切-文档页\(index + 1)", in: &pages[index]) }
    for round in 0..<28 {
        if round % 3 == 1 { source[s.generator.int(0...35)] = s.line(code) }
        if round == 4 || round == 13 || round == 22 {
            source[s.generator.int(0...35)] = s.anchorLine(code, task: "来回切-编辑器第\(round / 9 + 1)段")
        }
        for _ in 0..<s.generator.int(2...4) { s.capture(screen("Xcode", title: "Parser.swift", body: source), trigger: "appSwitch") }
        let page = round / 7
        for _ in 0..<s.generator.int(1...3) { s.capture(screen("Safari", title: "接口文档 — 第 \(page + 1) 节", body: pages[page])) }
    }
}

/// 7. 中间有空闲、被隐私策略跳过的时段与没有采集的空档。
func idleSkipsAndGaps(_ s: Script, topicOffset: Int = 0) {
    let finance = topics[(0 + topicOffset) % topics.count]
    var sheet = s.lines(finance, 36)
    s.plant(finance, task: "间断-表格", in: &sheet)
    s.plant(finance, task: "间断-表格", in: &sheet)
    s.hold(screen("Numbers", title: "预算.numbers", body: sheet), seconds: 360)
    // 离开十二分钟：画面不变，无输入时间持续增长。
    s.hold(screen("Numbers", title: "预算.numbers", body: sheet), seconds: 720, idleFrom: 20)

    let mail = topics[(4 + topicOffset) % topics.count]
    var message = s.lines(mail, 30)
    s.plant(mail, task: "间断-邮件", in: &message)
    s.plant(mail, task: "间断-邮件", in: &message)
    s.hold(screen("邮件", title: "回复：入职安排", body: message), seconds: 300)
    // 四分钟被隐私策略跳过。
    for _ in 0..<24 { s.skip(reason: "secureInput") }

    let ops = topics[(7 + topicOffset) % topics.count]
    var terminal = s.lines(ops, 30)
    s.plant(ops, task: "间断-终端", in: &terminal)
    s.plant(ops, task: "间断-终端", in: &terminal)
    s.hold(Screen(app: "终端", bundle: "com.example.终端", title: "ssh prod", chrome: chrome("终端"), body: terminal), seconds: 300)
    // 三十五分钟没有采集。
    s.clock += 2100

    let hr = topics[(9 + topicOffset) % topics.count]
    var calendar = s.lines(hr, 24)
    s.plant(hr, task: "间断-日历", in: &calendar)
    s.plant(hr, task: "间断-日历", in: &calendar)
    s.hold(screen("日历", title: "本周", body: calendar), seconds: 240)
}

struct Scenario: Sendable {
    let name: String
    let build: @Sendable (Script, Int) -> Void
}

let scenarios: [Scenario] = [
    Scenario(name: "同一窗口三件事", build: sameWindowThreeTasks),
    Scenario(name: "标题频繁变化", build: frequentTitleChanges),
    Scenario(name: "长时间静止", build: longStaticScreen),
    Scenario(name: "聊天追加", build: chatAppending),
    Scenario(name: "滚动阅读", build: scrollingDocument),
    Scenario(name: "两个应用来回切", build: twoAppsAlternating),
    Scenario(name: "空闲、跳过与空档", build: idleSkipsAndGaps),
]

/// 8. 一整天（压力数据）：把上面的情形换着种子与主题接起来，从 09:00 起持续 `hours` 小时，中间留午休的空档；
/// 停留的画面大多在缓慢滚动（`jitter`），所以大部分采集都有新的内容块。
func fullDay(seed: UInt64, hours: Double = 12.5, jitter: Double = 0.8) -> Script {
    let day = Script(scenario: "一整天", seed: seed, tokenPrefix: "DY")
    day.jitter = jitter
    var round = 0
    while day.clock < hours * 3600 {
        for (index, scenario) in scenarios.enumerated() {
            day.taskPrefix = "第\(round + 1)轮-\(index)-"
            scenario.build(day, round * 3 + 1)
            day.clock += Double(day.generator.int(20...200))
            if day.clock > 3.4 * 3600, day.clock < 3.6 * 3600 { day.clock += 3600 }
            if day.clock >= hours * 3600 { break }
        }
        round += 1
    }
    return day
}
