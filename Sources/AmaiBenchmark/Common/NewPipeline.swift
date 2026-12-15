import AmaiAgent
import AmaiBridge
import AmaiCloud
import AmaiCore
import AmaiPrivacy
import AmaiMemoryAgent
import AmaiMemoryMigration
import AmaiStore
import Darwin
import Foundation

/// 新管线在 Benchmark 里的一次装配：一个临时目录里的主数据库，以及在它上面驱动记忆生成的工具。
/// 数据全部是 Benchmark 自己生成的合成数据：目录在系统临时目录下，运行结束删除。
struct NewPipelineStore {
    let directory: URL
    let database: AmaiDatabase

    /// 合成数据库的标记（与 `amai-agent synth` 相同）：它不含任何真实数据。
    static let marker = "SYNTHETIC"

    /// - Parameter cloud: 引擎会把内容发出本机（Claude Code）。存储层要求"用户选定了这个云端引擎"的授权才让它读；
    ///   这里的数据库只含 Benchmark 生成的合成数据，直接写下授权。
    static func create(at directory: URL, cloud: Bool, principalName: String = "claude-code") async throws -> NewPipelineStore {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let database = try AmaiDatabase(directory: directory)
        try Data("synthetic data written by amai-bench\n".utf8).write(to: directory.appendingPathComponent(marker))
        if cloud { try await database.authorizeCloudEngine(principalName) }
        return NewPipelineStore(directory: directory, database: database)
    }

    /// 导出为 Markdown（`MemoryExporter`），供沿用旧的 Markdown 评分、检索与问答。
    func export(to root: URL, language: MemoryLanguage = .zhHans, timeZone: TimeZone) async throws -> ExportReport {
        let ledger = MemoryMigrationLedger(database: database)
        return try await MemoryExporter(database: database, root: root, language: language, ledger: ledger, timeZone: timeZone).run()
    }

    /// 主数据库里全部感知数据的可见文字（用户本人的视角），按感知数据一条一段。
    func allObservationText() async throws -> [(id: String, time: Date, app: String?, text: String)] {
        var out: [(String, Date, String?, String)] = []
        var query = ObservationQuery()
        query.limit = 200
        var seen = Set<String>()
        while true {
            let hits = try await database.searchObservations(query, as: .owner)
            if hits.isEmpty { break }
            for hit in hits where seen.insert(hit.id).inserted {
                guard let detail = try await database.observation(id: hit.id, as: .owner) else { continue }
                let text = (detail.blocks + detail.axBlocks).map(\.text).joined(separator: "\n")
                out.append((hit.id, hit.firstSeen, detail.appName, [detail.windowTitle ?? "", text].joined(separator: "\n")))
            }
            query.offset += hits.count
        }
        return out
    }

    /// 数据库目录里所有文件的字节（口令检查用：任何一个文件里都不应出现密钥原文）。
    func rawBytes() -> Data {
        var data = Data()
        if let e = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil) {
            for case let url as URL in e where !url.hasDirectoryPath {
                data.append((try? Data(contentsOf: url)) ?? Data())
            }
        }
        return data
    }

    func activities(from: Date? = nil, to: Date? = nil) async throws -> [ActivityRecord] {
        var query = ActivityQuery()
        query.from = from
        query.to = to
        query.limit = 2000
        return try await database.searchActivities(query, as: .owner).sorted { $0.start < $1.start }
    }

    func activeMemories() async throws -> [MemoryRecord] {
        var all: [MemoryRecord] = []
        var query = MemoryQuery()
        query.limit = 500
        while true {
            let page = try await database.searchMemories(query, as: .owner)
            all += page
            if page.count < query.limit { break }
            query.offset += page.count
        }
        return all
    }
}

// MARK: - 驱动记忆生成

/// 一次 Agent 运行的结构记录（只有数量）。
public struct AgentRunStat: Codable, Sendable {
    public var label: String
    public var mode: String
    public var status: String
    public var failure: String?
    public var steps: Int
    public var toolCalls: Int
    public var invalidToolCalls: Int
    public var inputTokens: Int
    public var cachedInputTokens: Int
    public var outputTokens: Int
    public var seconds: Double
    public var writesAccepted: Int
    public var writesRejected: Int
    public var rejectReasons: [String: Int]
    public var error: String?
    /// 这是同一段的第几次尝试（从 1 起）。评测在一段没有正常结束时重试一次；旧版评测不填。
    public var attempt: Int? = nil
    /// 被测系统在这次运行内部重试过模型调用时，连同被丢弃的那几次在内的实际消耗；没有（或不上报）时为 nil。
    public var allAttempts: SUTTokenUsage? = nil
}

/// 按正式的 `GenerationPlanner` 安排运行（增量 + 日终），在数据全部入库之后"追积压"：
/// `now` 设在最后一条数据之后足够晚，planner 依次给出各段增量与各天的日终，与 App 积压时的行为相同。
///
/// 运行没有正常结束（超限、失败）时，正式代码不推进游标、下次重试同一段；这里同样不推进，
/// 但同一段最多重试 `retries` 次，之后跳过并计入失败——避免评测卡在一段上。
struct GenerationDriver {
    let store: NewPipelineStore
    /// 每次运行新建一个执行器（Claude Code 每次运行是一个新的子进程）。测试里给脚本化的假执行器。
    let makeExecutor: @Sendable () throws -> any AgentExecutor
    let timeZone: TimeZone
    var language: MemoryLanguage = .zhHans
    var planner: GenerationPlanner.Configuration = .init()
    /// 读到的未分类感知数据交给谁分类（`ReadClassificationBench`）；nil 与评测的默认相同：不自动分类。
    var readClassification: ReadClassification?
    var retries = 1
    var log: @Sendable (String) -> Void = { _ in }

    /// 两条游标（与 App 相同的语义）。分天喂数据时在多次 `run` 之间保留。
    struct Cursors: Sendable {
        var incremental: Date?
        var dayClose: Date?
    }

    /// 处理到 `now` 为止 planner 给出的全部运行。
    /// - Parameters:
    ///   - captureTimes: 已入库的感知数据的时间（planner 用来跳过空档）。
    ///   - now: 模拟的当前时刻。要让某一天的日终也跑完，给那天结束之后足够晚的时刻（`dayCloseGrace` 之后）。
    func run(captureTimes: [Date], now: Date, cursors: inout Cursors, label: String) async -> [AgentRunStat] {
        let times = captureTimes.sorted()
        guard !times.isEmpty else { return [] }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let planner = GenerationPlanner(configuration: self.planner, calendar: calendar)
        var stats: [AgentRunStat] = []
        var attempts: [String: Int] = [:]
        for _ in 0..<500 {
            let nextAfterIncremental = times.first { cursors.incremental == nil || $0 >= cursors.incremental! }
            let nextAfterDayClose = times.first { cursors.dayClose == nil || $0 >= cursors.dayClose! }
            guard let run = planner.nextRun(
                now: now, incrementalCursor: cursors.incremental, dayCloseCursor: cursors.dayClose, ingestedUntil: now,
                nextAfterIncremental: nextAfterIncremental, nextAfterDayClose: nextAfterDayClose
            ) else { break }
            let stat = await runOnce(run, label: label)
            stats.append(stat)
            let key = "\(run.mode.rawValue)|\(run.start.timeIntervalSince1970)|\(run.end.timeIntervalSince1970)"
            attempts[key, default: 0] += 1
            if stat.status == AmaiAgent.AgentRunStatus.completed.rawValue || attempts[key]! > retries {
                switch run.mode {
                case .incremental: cursors.incremental = run.end
                case .dayClose: cursors.dayClose = run.end
                case .people: break
                }
            }
        }
        return stats
    }

    /// 某一天的日终可以运行的最早时刻之后一点。
    func afterDayClose(of day: Date) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let end = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: day))!
        return end.addingTimeInterval(planner.dayCloseGrace + 60)
    }

    func runOnce(_ run: GenerationRun, label: String) async -> AgentRunStat {
        let started = Date()
        var stat = AgentRunStat(
            label: label, mode: run.mode.rawValue, status: AmaiAgent.AgentRunStatus.failed.rawValue, failure: nil, steps: 0, toolCalls: 0,
            invalidToolCalls: 0, inputTokens: 0, cachedInputTokens: 0, outputTokens: 0, seconds: 0, writesAccepted: 0,
            writesRejected: 0, rejectReasons: [:], error: nil
        )
        do {
            let executor = try makeExecutor()
            var configuration = MemoryGenerationTask.Configuration()
            configuration.readClassification = readClassification
            let task = MemoryGenerationTask(
                database: store.database, executor: executor, language: language, timeZone: timeZone, configuration: configuration
            )
            let outcome = try await task.run(run)
            let record = outcome.result.record
            stat.status = record.status.rawValue
            stat.failure = record.failure?.rawValue ?? record.errorType
            stat.steps = record.steps
            stat.toolCalls = record.toolCalls
            stat.invalidToolCalls = record.invalidToolCalls
            stat.inputTokens = record.usage.inputTokens
            stat.cachedInputTokens = record.usage.cachedInputTokens
            stat.outputTokens = record.usage.outputTokens
            stat.writesAccepted = outcome.writesAccepted
            stat.writesRejected = outcome.writesRejected
            for write in (try? await store.database.runWrites(runId: outcome.runID, as: .owner)) ?? [] where !write.accepted {
                stat.rejectReasons[write.rejectReason ?? "rejected", default: 0] += 1
            }
        } catch {
            stat.error = String(describing: type(of: error)) + ": \(error)"
        }
        stat.seconds = Date().timeIntervalSince(started)
        let f = DateFormatter()
        f.timeZone = timeZone
        f.dateFormat = "MM-dd HH:mm"
        log("  \(label) \(run.mode.rawValue) \(f.string(from: run.start))–\(f.string(from: run.end))：\(stat.status)，\(stat.steps) 步，输入 \(stat.inputTokens) token，写入 \(stat.writesAccepted)/\(stat.writesAccepted + stat.writesRejected)，\(Int(stat.seconds)) 秒")
        return stat
    }
}

/// 记忆生成时"读到才分类"（ADR-0015，2026-11-28）：与 App 相同的分类服务与分类器（Memory 层的模型、p4.1 按顺序输出）。
/// 合成数据库里直接写下分类器的引擎授权（同 `NewPipelineStore.create`）。
enum ReadClassificationBench {
    static func make(engine: GenerationEngine, store: NewPipelineStore) async throws -> ReadClassification? {
        guard case .claudeCode(let model) = engine else { return nil }
        var config = ConsolidationModelConfiguration()
        config.mode = .claudeCode
        config.claudeCodeModel = model
        guard case .available(let resolved) = MemoryEngineClassifierFactory.make(config, context: .init(keychain: KeychainStore())) else {
            return nil
        }
        if let name = resolved.principalName { try await store.database.authorizeCloudEngine(name) }
        let service = PrivacyClassificationService(store: store.database) { .available(resolved) }
        return ReadClassification(
            observations: { await service.classify(observations: $0, trigger: "memory-agent:read", principal: nil) },
            blocks: { await service.classify(blocks: $0, trigger: "memory-agent:overview") }
        )
    }

    /// 分类的消耗与结果（按触发来源合计）。
    static func metrics(_ store: NewPipelineStore, prefix: String) async throws -> [Metric] {
        let stats = try await store.database.privacyClassificationStats(since: .distantPast)
        let p = "\(prefix).classification"
        func sum(_ k: KeyPath<PrivacyClassificationStats.Group, Int>) -> Int { stats.groups.reduce(0) { $0 + $1[keyPath: k] } }
        let input = sum(\.inputTokens), cached = sum(\.cachedInputTokens)
        let unclassified = try await store.database.statistics().unclassifiedBlocks
        return [
            Metric(id: "\(p).requests", name: "分类请求次数", value: Double(sum(\.events)), unit: .count, direction: .info, groundTruth: .measured,
                   note: stats.groups.map { "\($0.trigger) \($0.events)" }.joined(separator: "，")),
            .ratio("\(p).failureRate", "分类请求失败或不完整的比例", sum(\.failed) + sum(\.partial), sum(\.events), direction: .lowerIsBetter, gt: .measured),
            Metric(id: "\(p).requested", name: "请求分类的条目（块与应用、标题）", value: Double(sum(\.requested)), unit: .count, direction: .info, groundTruth: .measured),
            Metric(id: "\(p).classified", name: "分好的条目", value: Double(sum(\.classified)), unit: .count, direction: .info, groundTruth: .measured),
            Metric(id: "\(p).unclassifiedBlocks", name: "结束时仍未分类的内容块（从未被读到的）", value: Double(unclassified), unit: .count, direction: .info, groundTruth: .measured),
            Metric(id: "\(p).inputTokens", name: "分类输入 token", value: Double(input), unit: .count, direction: .lowerIsBetter, groundTruth: .measured),
            .ratio("\(p).cacheHit", "分类输入 token 的缓存命中比例", cached, input, direction: .info, gt: .measured),
            Metric(id: "\(p).outputTokens", name: "分类输出 token", value: Double(sum(\.outputTokens)), unit: .count, direction: .info, groundTruth: .measured),
            Metric(id: "\(p).latency.p50", name: "单次分类请求延迟中位数（最大的一组）", value: Double(stats.groups.map(\.latencyP50).max() ?? 0) / 1000,
                   unit: .seconds, direction: .lowerIsBetter, groundTruth: .measured),
        ]
    }
}

/// Agent 运行的资源与稳定性指标（新管线）。`prefix` 如 `memory`、`e2e`。
enum AgentRunMetrics {
    static func metrics(_ runs: [AgentRunStat], prefix: String, engine: GenerationEngine) -> [Metric] {
        let p = "\(prefix).agent"
        func sum(_ k: KeyPath<AgentRunStat, Int>) -> Int { runs.reduce(0) { $0 + $1[keyPath: k] } }
        let completed = runs.filter { $0.status == AmaiAgent.AgentRunStatus.completed.rawValue }.count
        let seconds = runs.map(\.seconds)
        let input = sum(\.inputTokens), cached = sum(\.cachedInputTokens)
        var reasons: [String: Int] = [:]
        for r in runs { reasons.merge(r.rejectReasons, uniquingKeysWith: +) }
        let note = "引擎 \(engine.label)"
        return [
            Metric(id: "\(p).runs", name: "Agent 运行次数", value: Double(runs.count), unit: .count, direction: .info, groundTruth: .measured, note: note),
            .ratio("\(p).failureRate", "Agent 运行未正常结束的比例", runs.count - completed, runs.count, direction: .lowerIsBetter, gt: .measured,
                   note: "超限、超时、失败、执行器出错都算；" + note),
            Metric(id: "\(p).steps", name: "Agent 步数合计", value: Double(sum(\.steps)), unit: .count, direction: .info, groundTruth: .measured),
            Metric(id: "\(p).toolCalls", name: "工具调用合计", value: Double(sum(\.toolCalls)), unit: .count, direction: .info, groundTruth: .measured),
            .ratio("\(p).invalidToolCalls", "无效工具调用比例（参数不合格、未知工具）", sum(\.invalidToolCalls), sum(\.toolCalls), direction: .lowerIsBetter, gt: .measured),
            Metric(id: "\(p).inputTokens", name: "输入 token 合计", value: Double(input), unit: .count, direction: .lowerIsBetter, groundTruth: .measured,
                   note: "每步重发全部上下文，累计值；" + note),
            .ratio("\(p).cacheHit", "输入 token 的缓存命中比例", cached, input, direction: .info, gt: .measured,
                   note: "本机原生循环不报告缓存命中时为 0"),
            Metric(id: "\(p).outputTokens", name: "输出 token 合计", value: Double(sum(\.outputTokens)), unit: .count, direction: .info, groundTruth: .measured,
                   note: "Claude Code 的逐条消息 output_tokens 不可靠，只作参考"),
            Metric(id: "\(p).seconds", name: "Agent 运行耗时合计", value: seconds.reduce(0, +), unit: .seconds, direction: .lowerIsBetter, groundTruth: .measured, note: note),
            Metric(id: "\(p).seconds.p50", name: "单次运行耗时中位数", value: median(seconds), unit: .seconds, direction: .lowerIsBetter, groundTruth: .measured),
            .ratio("\(p).writeRejection", "写入被校验拒绝的比例", sum(\.writesRejected), sum(\.writesAccepted) + sum(\.writesRejected), direction: .info, gt: .measured,
                   note: reasons.isEmpty ? nil : "原因：" + reasons.sorted { $0.value > $1.value }.map { "\($0.key) \($0.value)" }.joined(separator: "，")),
        ]
    }
}

// MARK: - 资源

/// 进程内存（phys_footprint，含 Metal 的统一内存分配）的峰值采样。每 0.25 秒采一次。
/// Claude Code 执行器的模型不在本机：它的子进程不计入，峰值只是宿主进程的。
final class FootprintSampler: @unchecked Sendable {
    private let lock = NSLock()
    private var peak: UInt64 = 0
    private var task: Task<Void, Never>?

    static func current() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : 0
    }

    func start() {
        record()
        task = Task.detached { [weak self] in
            while !Task.isCancelled {
                self?.record()
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    private func record() {
        let now = Self.current()
        lock.withLock { peak = max(peak, now) }
    }

    /// 停止采样，返回峰值（MB）。
    func stop() -> Double {
        task?.cancel()
        record()
        return Double(lock.withLock { peak }) / 1_048_576
    }
}

// MARK: - 语料往返

/// 把一个 Markdown 记忆目录导入主数据库（`MemoryImporter`），再导出成 Markdown（`MemoryExporter`）。
/// 检索与问答在新管线下读导出的目录：切换之后主数据库是真相，助手读到的是它的导出。
enum NewPipelineCorpus {
    static func roundTrip(_ written: URL, work: URL, timeZone: TimeZone) async throws -> URL {
        let store = try await NewPipelineStore.create(at: work.appendingPathComponent("store", isDirectory: true), cloud: false)
        _ = try await MemoryImporter(
            root: written, extracted: nil, database: store.database, ledger: MemoryMigrationLedger(database: store.database), timeZone: timeZone
        ).run()
        let exported = work.appendingPathComponent("memory", isDirectory: true)
        _ = try await store.export(to: exported, timeZone: timeZone)
        return exported
    }
}
