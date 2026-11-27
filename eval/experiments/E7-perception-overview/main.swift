import AmaiCore
@testable import AmaiStore
import Foundation

// E7：感知概览算法的对照实验。用法见同目录的 README.md 与 run.sh。
//
//   E7Overview [--work <目录>] [--seeds <N>] [--first-seed <K>] [--quick]
//                                                   运行全部情形，输出 Markdown 结果表（--quick 不跑一整天的数据）
//   E7Overview --show <情形序号|day> <A|B|C|C+|D> <token 预算>   打印一份概览
//   E7Overview --emit <文件>                        把所有输出写到一个文件（用来比较两次运行是否逐字一致）
//   E7Overview --stress-build <目录>                生成更重的一份压力数据（16 小时，画面每次采集都在滚动）
//   E7Overview --stress-run <目录>                  在另一个进程里只打开它并计算概览：耗时与内存不含数据生成

struct Dataset {
    let name: String
    let store: AmaiDatabase
    let from: Date
    let to: Date
    let anchors: [Anchor]
    let captures: Int
}

func load(_ script: Script, into store: AmaiDatabase) async throws -> Dataset {
    for capture in script.captures {
        _ = try await store.write(capture)
    }
    // 范围取整到分钟，前后各留一点，像真实调用那样不贴着第一条与最后一条。
    let first = script.captures.first!.wallTime.timeIntervalSince1970, last = script.captures.last!.wallTime.timeIntervalSince1970
    return Dataset(
        name: script.scenario, store: store,
        from: Date(timeIntervalSince1970: (first / 60).rounded(.down) * 60),
        to: Date(timeIntervalSince1970: (last / 60).rounded(.up) * 60 + 60),
        anchors: script.anchors, captures: script.captures.count
    )
}

func scenarioDataset(_ index: Int, seed: Int = 0) async throws -> Dataset {
    let script = Script(scenario: scenarios[index].name, seed: UInt64(1000 + index + seed * 100))
    scenarios[index].build(script, seed)
    return try await load(script, into: try AmaiDatabase.inMemory())
}

struct Score {
    var anchors = 0
    var inText = 0
    var reachable = 0
    var tasks = 0
    var tasksInText = 0
    var tasksReachable = 0
    var lineScalars = 0
    var repeatedScalars = 0
    var used = 0
    var deterministic = true
    var overBudget = false
    var milliseconds = 0.0
    var queries = 0

    static func + (a: Score, b: Score) -> Score {
        Score(
            anchors: a.anchors + b.anchors, inText: a.inText + b.inText, reachable: a.reachable + b.reachable,
            tasks: a.tasks + b.tasks, tasksInText: a.tasksInText + b.tasksInText, tasksReachable: a.tasksReachable + b.tasksReachable,
            lineScalars: a.lineScalars + b.lineScalars, repeatedScalars: a.repeatedScalars + b.repeatedScalars,
            used: a.used + b.used, deterministic: a.deterministic && b.deterministic, overBudget: a.overBudget || b.overBudget,
            milliseconds: a.milliseconds + b.milliseconds, queries: a.queries + b.queries
        )
    }
}

func percent(_ part: Int, _ whole: Int) -> String {
    whole == 0 ? "–" : "\(Int((Double(part) / Double(whole) * 100).rounded()))%"
}

func evaluate(_ candidate: Candidate, _ data: Dataset, _ budget: OverviewBudget, timingRuns: Int = 3) async throws -> (Score, String) {
    let output = try await candidate.run(data.store, data.from, data.to, budget)
    var score = Score()
    score.deterministic = try await candidate.run(data.store, data.from, data.to, budget).text == output.text
    var times: [Double] = []
    for _ in 0..<timingRuns {
        let started = DispatchTime.now().uptimeNanoseconds
        _ = try await candidate.run(data.store, data.from, data.to, budget)
        times.append(Double(DispatchTime.now().uptimeNanoseconds - started) / 1e6)
    }
    score.milliseconds = times.isEmpty ? 0 : times.sorted()[times.count / 2]
    score.queries = output.queries
    score.used = budget.cost(of: output.text)
    score.overBudget = score.used > budget.limit
    let listed = Set(output.observationIds)
    var tasks: [String: (inText: Bool, reachable: Bool)] = [:]
    for anchor in data.anchors {
        let inText = output.text.contains(anchor.token)
        let reachable = inText || !anchor.observationIds.isDisjoint(with: listed)
        score.anchors += 1
        score.inText += inText ? 1 : 0
        score.reachable += reachable ? 1 : 0
        let before = tasks[anchor.task] ?? (false, false)
        tasks[anchor.task] = (before.inText || inText, before.reachable || reachable)
    }
    score.tasks = tasks.count
    score.tasksInText = tasks.values.count { $0.inText }
    score.tasksReachable = tasks.values.count { $0.reachable }
    var seen = Set<String>()
    for line in output.lines {
        score.lineScalars += line.unicodeScalars.count
        if !seen.insert(line).inserted { score.repeatedScalars += line.unicodeScalars.count }
    }
    return (score, output.text)
}

setvbuf(stdout, nil, _IOLBF, 0)
setvbuf(stdout, nil, _IOLBF, 0)
let arguments = CommandLine.arguments
func option(_ name: String) -> String? {
    arguments.firstIndex(of: name).flatMap { $0 + 1 < arguments.count ? arguments[$0 + 1] : nil }
}

let candidates = [candidateA, candidateB, candidateC(byText: false), candidateC(byText: true), candidateD()]
let budgets = [1000, 2000, 4000]
let seedCount = option("--seeds").flatMap { Int($0) } ?? 8
/// 第一个种子的编号。调整参数时用的是 0–7；换一个起点可以在没有用过的数据上复核。
let firstSeed = option("--first-seed").flatMap { Int($0) } ?? 0
let workDirectory = URL(fileURLWithPath: option("--work") ?? NSTemporaryDirectory()).appendingPathComponent("e7-day-\(ProcessInfo.processInfo.processIdentifier)")

func dayDataset(seed: UInt64 = 77) async throws -> (Dataset, seconds: Double) {
    let directory = workDirectory.appendingPathComponent("seed-\(seed)")
    try? FileManager.default.removeItem(at: directory)
    let started = Date()
    let data = try await load(fullDay(seed: seed), into: try AmaiDatabase(directory: directory))
    return (data, Date().timeIntervalSince(started))
}

if let index = arguments.firstIndex(of: "--show"), index + 3 < arguments.count {
    let data = arguments[index + 1] == "day" ? try await dayDataset().0 : try await scenarioDataset(Int(arguments[index + 1])! - 1)
    let letter = arguments[index + 2]
    let candidate = candidates.first { $0.name.split(separator: " ")[0] == letter }!
    let (score, text) = try await evaluate(candidate, data, .tokens(Int(arguments[index + 3])!), timingRuns: 1)
    print(text)
    print("—— \(data.name)｜\(candidate.name)｜用量 \(score.used)｜锚点 \(score.anchors)，文字 \(score.inText)，一跳可达 \(score.reachable)")
    try? FileManager.default.removeItem(at: workDirectory)
    exit(0)
}

if let path = option("--stress-build") {
    let directory = URL(fileURLWithPath: path)
    try? FileManager.default.removeItem(at: directory)
    let data = try await load(fullDay(seed: 91, hours: 16, jitter: 1), into: try AmaiDatabase(directory: directory))
    try "\(data.from.timeIntervalSince1970) \(data.to.timeIntervalSince1970)".write(to: directory.appendingPathComponent("range.txt"), atomically: true, encoding: .utf8)
    exit(0)
}

if let path = option("--stress-run") {
    let directory = URL(fileURLWithPath: path)
    let bounds = try String(contentsOf: directory.appendingPathComponent("range.txt"), encoding: .utf8).split(separator: " ").map { Date(timeIntervalSince1970: Double($0)!) }
    let store = try AmaiDatabase(directory: directory)
    let stats = try await store.statistics()
    print("重压数据：\(stats.captures) 次采集，\(stats.contents) 份内容，\(stats.blocks) 个内容块，\(stats.blockReferences) 条内容到块的引用，"
        + "数据库文件 \((stats.fileBytes ?? 0) / 1_000_000) MB；时间范围 \(OverviewText.duration(bounds[1].timeIntervalSince(bounds[0])))。\n")
    try await store.setGrant(principal: .external("e7"), scope: .observation, maxLevel: .personal)
    print("| 预算 | 身份 | 第一次 | 之后的中位数（7 次） | 读取 | 计算 | 查询 | 可见内容块 | 段 | 摘录 | 是否在预算内 |\n|---|---|---|---|---|---|---|---|---|---|---|")
    for budget in budgets {
        for (label, principal) in [("用户本人", AccessPrincipal.owner), ("外部主体（L1）", .external("e7"))] {
            var runs: [(Double, OverviewDiagnostics, PerceptionOverview)] = []
            for _ in 0..<8 {
                let started = DispatchTime.now().uptimeNanoseconds
                let result = try await store.perceptionOverview(from: bounds[0], to: bounds[1], budget: .tokens(budget), as: principal, parameters: OverviewParameters())
                runs.append((Double(DispatchTime.now().uptimeNanoseconds - started) / 1e6, result.diagnostics, result.overview))
            }
            let median = runs.dropFirst().sorted { $0.0 < $1.0 }[3]
            let d = median.1
            let cost = OverviewBudget.tokens(budget).cost(of: median.2.rendered(timeZone: TimeZone(secondsFromGMT: 0)!))
            print("| \(budget) | \(label) | \(String(format: "%.0f", runs[0].0)) ms | \(String(format: "%.0f", median.0)) ms | \(String(format: "%.0f", d.loadSeconds * 1000)) ms "
                + "| \(String(format: "%.0f", d.buildSeconds * 1000)) ms | \(d.queries) | \(d.blocks) | \(median.2.segments.count) | \(median.2.statistics.excerptCount) | \(cost <= budget ? "是" : "**否**")（\(cost)） |")
        }
    }
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    print("\n这个进程的最大常驻内存：\(usage.ru_maxrss / 1_000_000) MB（只打开数据库并计算概览，不含数据生成）")
    exit(0)
}

if let path = option("--emit") {
    var all = ""
    for index in scenarios.indices {
        let data = try await scenarioDataset(index)
        for budget in budgets {
            for candidate in candidates {
                all += "=== \(data.name)｜\(candidate.name)｜\(budget)\n" + (try await candidate.run(data.store, data.from, data.to, .tokens(budget))).text
            }
        }
    }
    try all.write(toFile: path, atomically: true, encoding: .utf8)
    exit(0)
}

// 每种情形用若干个种子各生成一份数据：锚点的位置、长短与正文都随种子变化，结果按锚点合计。
var datasets: [[Dataset]] = []
for index in scenarios.indices {
    var group: [Dataset] = []
    for seed in firstSeed..<firstSeed + seedCount { group.append(try await scenarioDataset(index, seed: seed)) }
    datasets.append(group)
}
print("## 数据\n")
print("每种情形 \(seedCount) 个种子。下表的采集数与时间范围是第一个种子的，锚点与事项是全部种子合计。\n")
print("| 情形 | 采集 | 时间范围 | 锚点 | 事项 |\n|---|---|---|---|---|")
for group in datasets {
    print("| \(group[0].name) | \(group[0].captures) | \(OverviewText.duration(group[0].to.timeIntervalSince(group[0].from))) "
        + "| \(group.reduce(0) { $0 + $1.anchors.count }) | \(group.reduce(0) { $0 + Set($1.anchors.map(\.task)).count }) |")
}

var days: [Dataset] = []
if !arguments.contains("--quick") {
    for seed in [77, 78] as [UInt64] {
        let (data, seconds) = try await dayDataset(seed: seed)
        days.append(data)
        let stats = try await data.store.statistics()
        if seed == 77 {
            print("| 一整天（2 个种子） | \(data.captures) | \(OverviewText.duration(data.to.timeIntervalSince(data.from))) | – | – |")
            print("\n一整天的数据（第一个种子）：\(stats.captures) 次采集（其中 \(stats.skippedCaptures) 次被跳过），\(stats.contents) 份内容，\(stats.blocks) 个内容块，"
                + "\(stats.blockReferences) 条内容到块的引用，数据库文件 \((stats.fileBytes ?? 0) / 1_000_000) MB；生成并写入用了 \(Int(seconds)) 秒。")
        }
    }
    datasets.append(days)
}

var totals: [String: [Int: Score]] = [:]
var dayScores: [String: [Int: Score]] = [:]
for budget in budgets {
    print("\n## 预算 \(budget) token：锚点覆盖（文字里出现 / 一跳可达）\n")
    print("| 情形 | " + candidates.map(\.name).joined(separator: " | ") + " |\n|---|" + candidates.map { _ in "---|" }.joined())
    for group in datasets {
        var cells: [String] = []
        for candidate in candidates {
            var score = Score()
            for data in group {
                score = score + (try await evaluate(candidate, data, .tokens(budget), timingRuns: group[0].name == "一整天" ? 3 : 1)).0
            }
            cells.append("\(percent(score.inText, score.anchors)) / \(percent(score.reachable, score.anchors))")
            if group[0].name == "一整天" {
                dayScores[candidate.name, default: [:]][budget] = score
            } else {
                totals[candidate.name, default: [:]][budget] = (totals[candidate.name]?[budget] ?? Score()) + score
            }
        }
        print("| \(group[0].name) | " + cells.joined(separator: " | ") + " |")
    }
}

func summary(_ title: String, _ scores: [String: [Int: Score]], count: Int) {
    print("\n## \(title)\n")
    print("| 算法 | 预算 | 锚点：文字 | 锚点：一跳可达 | 事项：文字 | 事项：一跳可达 | 重复内容 | 实际用量 | 确定 | 超预算 | 耗时 | 查询 |\n|---|---|---|---|---|---|---|---|---|---|---|---|")
    for candidate in candidates {
        for budget in budgets {
            guard let s = scores[candidate.name]?[budget] else { continue }
            print("| \(candidate.name) | \(budget) | \(percent(s.inText, s.anchors)) | \(percent(s.reachable, s.anchors)) "
                + "| \(percent(s.tasksInText, s.tasks)) | \(percent(s.tasksReachable, s.tasks)) "
                + "| \(percent(s.repeatedScalars, s.lineScalars)) | \(s.used / count) | \(s.deterministic ? "是" : "**否**") | \(s.overBudget ? "**是**" : "否") "
                + "| \(String(format: "%.1f", s.milliseconds / Double(count))) ms | \(s.queries / count) |")
        }
    }
}
let scenarioAnchors = totals[candidates[0].name]?[budgets[0]]?.anchors ?? 0
summary("总表：七种情形 × \(seedCount) 个种子合计（锚点 \(scenarioAnchors) 个；用量、耗时、查询为每份数据的平均）", totals, count: scenarios.count * seedCount)
if !days.isEmpty {
    summary("总表：一整天 × \(days.count) 个种子（锚点 \(dayScores[candidates[0].name]?[budgets[0]]?.anchors ?? 0) 个；用量、耗时、查询为每份数据的平均）", dayScores, count: days.count)
}

// 参数的敏感性：只在合成数据上，用来看结论是不是靠某一个取值撑着。
print("\n## D 的参数敏感性（文字 / 一跳可达；每格先是七种情形合计" + (days.isEmpty ? "" : "，分号后是一整天") + "）\n")
var variants: [(String, OverviewParameters)] = [("默认", OverviewParameters())]
for value in [0.25, 0.75] { var p = OverviewParameters(); p.weightExponent = value; variants.append(("权重指数 \(value)", p)) }
for value in [0.0, 30.0, 120.0] { var p = OverviewParameters(); p.mergeFloor = value; variants.append(("合并下限 \(Int(value))", p)) }
for value in [0.25, 0.55] { var p = OverviewParameters(); p.headerShare = value; variants.append(("段头份额 \(value)", p)) }
for value in [0.1, 0.5] { var p = OverviewParameters(); p.similarityCut = value; variants.append(("相似度阈值 \(value)", p)) }
for (every, most) in [(2, 1), (2, 3), (2, 6), (4, 12), (1, 12)] {
    var p = OverviewParameters()
    p.referenceEvery = every
    p.maxObservationRefs = most
    variants.append(("每 \(every) 次分配给一个标识，每段至多 \(most) 个", p))
}
for value in [0, 16] { var p = OverviewParameters(); p.scoreCap = value; variants.append((value == 0 ? "每层取第一行（不看长度）" : "长度得分上限 \(value)", p)) }
print("| 取值 | " + budgets.map { "\($0)" }.joined(separator: " | ") + " |\n|---|" + budgets.map { _ in "---|" }.joined())
for (name, parameters) in variants {
    var cells: [String] = []
    for budget in budgets {
        var cell: [String] = []
        for groups in [Array(datasets.prefix(scenarios.count)), days.isEmpty ? [] : [days]] where !groups.isEmpty {
            var total = Score()
            for data in groups.joined() {
                total = total + (try await evaluate(candidateD(name, parameters), data, .tokens(budget), timingRuns: 0)).0
            }
            cell.append("\(percent(total.inText, total.anchors)) / \(percent(total.reachable, total.anchors))")
        }
        cells.append(cell.joined(separator: "；"))
    }
    print("| \(name) | " + cells.joined(separator: " | ") + " |")
}

if let day = days.first {
    print("\n## 一整天数据上 D 的耗时（磁盘上的数据库，release 构建）\n")
    print("| 预算 | 身份 | 总耗时（中位数，7 次） | 读取 | 计算 | 查询 | 采集 | 可见内容块 | 内容到块的引用 | 段 | 摘录 |\n|---|---|---|---|---|---|---|---|---|---|---|")
    try await day.store.setGrant(principal: .external("e7"), scope: .observation, maxLevel: .personal)
    for budget in budgets {
        for (label, principal) in [("用户本人", AccessPrincipal.owner), ("外部主体（L1）", .external("e7"))] {
            var runs: [(Double, OverviewDiagnostics, PerceptionOverview)] = []
            for _ in 0..<7 {
                let started = DispatchTime.now().uptimeNanoseconds
                let result = try await day.store.perceptionOverview(from: day.from, to: day.to, budget: .tokens(budget), as: principal, parameters: OverviewParameters())
                runs.append((Double(DispatchTime.now().uptimeNanoseconds - started) / 1e6, result.diagnostics, result.overview))
            }
            let median = runs.sorted { $0.0 < $1.0 }[3]
            let d = median.1
            print("| \(budget) | \(label) | \(String(format: "%.0f", median.0)) ms | \(String(format: "%.0f", d.loadSeconds * 1000)) ms | \(String(format: "%.0f", d.buildSeconds * 1000)) ms "
                + "| \(d.queries) | \(d.captures) | \(d.blocks) | \(d.blockReferences) | \(median.2.segments.count) | \(median.2.statistics.excerptCount) |")
        }
    }
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    print("\n进程的最大常驻内存（含数据生成与全部算法）：\(usage.ru_maxrss / 1_000_000) MB")
}
try? FileManager.default.removeItem(at: workDirectory)
