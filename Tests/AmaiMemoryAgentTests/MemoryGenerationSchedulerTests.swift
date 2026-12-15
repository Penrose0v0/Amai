import AmaiAgent
import AmaiCore
import AmaiStore
import Foundation
import Testing
@testable import AmaiMemoryAgent

/// 记忆生成的定时运行：规划、游标、兜底时间线、失败退避、云端引擎授权的条件。全部是合成数据，不调用任何模型。
@Suite struct MemoryGenerationSchedulerTests {
    final class Clock: AmaiClock, @unchecked Sendable {
        private let lock = NSLock()
        private var date: Date
        init(_ date: Date) { self.date = date }
        func now() -> Date { lock.withLock { date } }
        func monotonicNanoseconds() -> UInt64 { 1 }
        func set(_ d: Date) { lock.withLock { date = d } }
    }

    final class Box<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: T
        init(_ value: T) { stored = value }
        var value: T {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
    }

    /// 10:00–10:40 每分钟一次采集。
    static func seeded() async throws -> AmaiDatabase {
        let store = try AmaiDatabase.inMemory()
        for minute in stride(from: 0.0, through: 40, by: 1) {
            try await Fixture.observe(store, minute: minute, id: "obs-\(Int(minute))", lines: [("第 \(Int(minute)) 行 迁移方案", .personal)], title: "Plan.md")
        }
        return store
    }

    static func scheduler(
        _ store: AmaiDatabase, clock: Clock, engine: @escaping @Sendable () async -> MemoryGenerationScheduler.Engine,
        shouldRun: @escaping @Sendable () -> Bool = { true }, ingested: Box<Date>? = nil,
        systemSleepTime: @escaping @Sendable () -> TimeInterval = { 0 }
    ) -> MemoryGenerationScheduler {
        var options = MemoryGenerationScheduler.Options()
        options.initialBackfill = 3600
        return MemoryGenerationScheduler(
            dependencies: .init(
                database: store, language: { .zhHans }, timeZone: Fixture.utc, engine: engine, shouldRun: shouldRun,
                ingestedUntil: { ingested?.value ?? clock.now() }, clock: clock, systemSleepTime: systemSleepTime
            ),
            options: options
        )
    }

    /// 读一遍这段时间的概览就结束，什么都不写：合理的"没有值得记的"。（不读输入就结束的运行不算完成，见 `GenerationCompletion`。）
    static func finishing(_ runs: Box<Int>) -> ScriptedExecutor {
        ScriptedExecutor(principalName: "tester") { round, _ in
            guard round == 0 else { return .finish("done") }
            runs.value += 1
            return .calls([.init("get_perception_overview", argumentsJSON: Fixture.json(["from": Fixture.time(0), "to": Fixture.time(120)]))])
        }
    }

    /// 模型自己结束了，但没读输入、或者想写没写成：不算完成，游标不动，运行记录是失败（`GenerationCompletion`）。
    @Test func aRunThatEndsWithoutDoingTheTaskDoesNotAdvanceTheCursor() async throws {
        let clock = Clock(Fixture.at(41))
        func scheduler(_ store: AmaiDatabase, _ executor: ScriptedExecutor) -> MemoryGenerationScheduler {
            MemoryGenerationScheduler(dependencies: .init(
                database: store, language: { .zhHans }, timeZone: Fixture.utc, engine: { .agent(executor) },
                ingestedUntil: { clock.now() }, clock: clock
            ))
        }
        let overview = ScriptedExecutor.Call("get_perception_overview", argumentsJSON: Fixture.json(["from": Fixture.time(0), "to": Fixture.time(120)]))

        // 1. 一个工具都没调用，说了一句"我接下来打算……"就结束。
        var store = try await Self.seeded()
        var result = await scheduler(store, ScriptedExecutor(principalName: "tester") { _, _ in .finish("我将根据概览构建活动记录。") }).runOnce()
        #expect(result == .agentRun(mode: .incremental, status: "incomplete", advanced: false))
        var run = try #require(try await store.recentAgentRuns(limit: 1, as: .owner).first)
        #expect(run.status == .failed && run.error == "task_incomplete:input_not_read")
        let untouched = try await store.cursor(MemoryGenerationScheduler.incrementalCursor)

        // 2. 只查了已有的记忆，没有读这段时间的感知数据。
        store = try await Self.seeded()
        result = await scheduler(store, ScriptedExecutor(principalName: "tester") { round, _ in
            round == 0 ? .calls([.init("search_memories", argumentsJSON: Fixture.json(["keywords": "评审"]))]) : .finish("没有新的内容。")
        }).runOnce()
        #expect(result == .agentRun(mode: .incremental, status: "incomplete", advanced: false))

        // 3. 读了输入，写入的证据引用写错（没写成），然后就结束了。
        store = try await Self.seeded()
        result = await scheduler(store, ScriptedExecutor(principalName: "tester") { round, _ in
            switch round {
            case 0: .calls([overview])
            case 1: .calls([.init("upsert_activity", argumentsJSON: Fixture.json([
                "start": Fixture.time(5), "end": Fixture.time(30), "title": "写方案", "privacy_level": 1, "evidence": ["obs??"],
            ]))])
            default: .finish("我会换一种引用方式再试。")
            }
        }).runOnce()
        #expect(result == .agentRun(mode: .incremental, status: "incomplete", advanced: false))
        run = try #require(try await store.recentAgentRuns(limit: 1, as: .owner).first)
        #expect(run.status == .failed && run.error == "task_incomplete:unresolved_write")
        #expect(try await store.cursor(MemoryGenerationScheduler.incrementalCursor) == untouched)
        #expect(try await store.searchActivities(ActivityQuery(), as: .owner).filter { $0.origin.hasPrefix("agent:") }.isEmpty)

        // 4. 写错之后改对了：完成。
        store = try await Self.seeded()
        result = await scheduler(store, ScriptedExecutor(principalName: "tester") { round, _ in
            switch round {
            case 0: .calls([overview])
            case 1: .calls([.init("upsert_activity", argumentsJSON: Fixture.json([
                "start": Fixture.time(5), "end": Fixture.time(30), "title": "写方案", "privacy_level": 1, "evidence": ["obs??"],
            ]))])
            case 2: .calls([.init("upsert_activity", argumentsJSON: Fixture.json([
                "start": Fixture.time(5), "end": Fixture.time(30), "title": "写方案", "privacy_level": 1, "evidence": ["o:obs-5"],
            ]))])
            default: .finish("写了一条活动。")
            }
        }).runOnce()
        #expect(result == .agentRun(mode: .incremental, status: "completed", advanced: true))

        // 5. 读了输入，一次写入都没有：合理的"没有值得记的"，算完成。
        store = try await Self.seeded()
        result = await scheduler(store, Self.finishing(Box(0))).runOnce()
        #expect(result == .agentRun(mode: .incremental, status: "completed", advanced: true))

        // 6. 写入因为"这条不该写"被拒绝（与已有的活动重叠），然后结束：也算完成。
        store = try await Self.seeded()
        let write = ScriptedExecutor.Call("upsert_activity", argumentsJSON: Fixture.json([
            "start": Fixture.time(5), "end": Fixture.time(30), "title": "写方案", "privacy_level": 1, "evidence": ["o:obs-5"],
        ]))
        result = await scheduler(store, ScriptedExecutor(principalName: "tester") { round, previous in
            switch round {
            case 0: .calls([overview])
            case 1: .calls([write])
            case 2: .calls([write])
            default: .finish("已有记录覆盖了这段时间。")
            }
        }).runOnce()
        #expect(result == .agentRun(mode: .incremental, status: "completed", advanced: true))
        let audit = try await store.runWrites(runId: try #require(try await store.recentAgentRuns(limit: 1, as: .owner).first).id, as: .owner)
        #expect(audit.last?.accepted == false && audit.last?.rejectReason == "overlaps_existing")
    }

    @Test func runsAnIncrementalSliceOnceEnoughSettledDataIsInAndAdvancesTheCursorOnlyOnCompletion() async throws {
        let store = try await Self.seeded()
        let clock = Clock(Fixture.at(41))
        let runs = Box(0)
        let executor = Self.finishing(runs)
        let scheduler = Self.scheduler(store, clock: clock, engine: { .agent(executor) })

        // 10:41：稳定窗口（3 分钟）之前只有 38 分钟的数据，够一个 20 分钟的间隔。
        let first = await scheduler.runOnce()
        #expect(first == .agentRun(mode: .incremental, status: "completed", advanced: true))
        #expect(runs.value == 1)
        let cursor = try #require(try await store.cursor(MemoryGenerationScheduler.incrementalCursor))
        #expect(cursor == Fixture.at(38))
        // 初始化：游标从回填起点开始（1 小时前），那一天之前视为已做过日终。
        #expect(try await store.cursor(MemoryGenerationScheduler.dayCloseCursor) == Fixture.base.addingTimeInterval(-3 * 3600))
        #expect(await scheduler.status.agentRuns == 1)

        // 剩下的不够一个间隔：不跑。
        #expect(await scheduler.runOnce() == .idle)
        #expect(runs.value == 1)
    }

    /// 只分类运行中实际读到的感知数据（ADR-0015，2026-11-28），不预先分类整段时间；没有读取就不分类，兜底时间线也不分类。
    @Test func onlyWhatTheAgentReadsIsClassified() async throws {
        let store = try await Self.seeded()
        let clock = Clock(Fixture.at(41))
        let observations = Box<[String]>([])
        let blocks = Box<[Int64]>([])
        let classification = ReadClassification(
            observations: { observations.value += $0 }, blocks: { blocks.value += $0 }
        )
        var options = MemoryGenerationScheduler.Options()
        options.initialBackfill = 3600
        let reader = ScriptedExecutor(principalName: "tester") { round, _ in
            switch round {
            case 0: return .calls([.init("get_observation", argumentsJSON: #"{"id":"obs-5"}"#)])
            case 1: return .calls([.init("search_observations", argumentsJSON: #"{"keywords":"第 7 行","limit":1}"#)])
            default: return .finish("done")
            }
        }
        let scheduler = MemoryGenerationScheduler(
            dependencies: .init(
                database: store, language: { .zhHans }, timeZone: Fixture.utc, engine: { .agent(reader) },
                ingestedUntil: { clock.now() }, clock: clock, readClassification: { classification }
            ),
            options: options
        )
        _ = await scheduler.runOnce()
        // 读了一条、检索列出一条：只有这两条，而不是这段时间的 38 条。
        #expect(Set(observations.value).count == 2)
        #expect(observations.value.contains("obs-5"))
        #expect(blocks.value.isEmpty)

        // 不读任何东西的运行：什么都不分类。
        let idle = Box<[String]>([])
        let quiet = MemoryGenerationScheduler(
            dependencies: .init(
                database: try await Self.seeded(), language: { .zhHans }, timeZone: Fixture.utc,
                engine: { .agent(ScriptedExecutor(principalName: "tester") { _, _ in .finish("done") }) },
                ingestedUntil: { clock.now() }, clock: clock,
                readClassification: { ReadClassification(observations: { idle.value += $0 }, blocks: { _ in idle.value.append("block") }) }
            ),
            options: options
        )
        _ = await quiet.runOnce()
        #expect(idle.value.isEmpty)

        let fallbackCalls = Box(0)
        let fallback = MemoryGenerationScheduler(
            dependencies: .init(
                database: try await Self.seeded(), language: { .zhHans }, timeZone: Fixture.utc, engine: { .fallback(reason: "test") },
                ingestedUntil: { clock.now() }, clock: clock,
                readClassification: {
                    fallbackCalls.value += 1
                    return nil
                }
            ),
            options: options
        )
        _ = await fallback.runOnce()
        #expect(fallbackCalls.value == 0)
    }

    /// 概览只把给出的摘录交去分类。
    @Test func theOverviewClassifiesOnlyTheExcerptsItShows() async throws {
        let store = try await Self.seeded()
        let clock = Clock(Fixture.at(41))
        let blocks = Box<[Int64]>([])
        var options = MemoryGenerationScheduler.Options()
        options.initialBackfill = 3600
        let reader = ScriptedExecutor(principalName: "tester") { round, _ in
            round == 0
                ? .calls([.init("get_perception_overview", argumentsJSON: #"{"from":"2026-10-19 03:00:00","to":"2026-10-19 03:05:00","max_characters":800}"#)])
                : .finish("done")
        }
        let scheduler = MemoryGenerationScheduler(
            dependencies: .init(
                database: store, language: { .zhHans }, timeZone: Fixture.utc, engine: { .agent(reader) },
                ingestedUntil: { clock.now() }, clock: clock,
                readClassification: { ReadClassification(observations: { _ in }, blocks: { blocks.value += $0 }) }
            ),
            options: options
        )
        _ = await scheduler.runOnce()
        #expect(!blocks.value.isEmpty)
        #expect(blocks.value.count < 41)
    }

    /// 暂停期间只有不含内容的占位采集：不调用模型，由规则写下"已暂停记录"，游标照常推进（2026-11-30 的空跑）。
    @Test func aPausedSliceDoesNotCallTheModel() async throws {
        let store = try AmaiDatabase.inMemory()
        for minute in stride(from: 0.0, through: 40, by: 1) {
            _ = try await store.write(CaptureWrite(
                id: "pause-\(minute)", wallTime: Fixture.at(minute), monoTime: UInt64(minute * 60 * 1e9) + 1,
                triggerKind: "timer", skipReason: "userPaused", origin: "test"
            ))
        }
        let clock = Clock(Fixture.at(41))
        let runs = Box(0)
        let executor = Self.finishing(runs)
        let scheduler = Self.scheduler(store, clock: clock, engine: { .agent(executor) }, shouldRun: { false })

        // 不调用模型，所以不受"现在能不能做重活"的限制。
        #expect(await scheduler.runOnce() == .nothingToDescribe(mode: .incremental))
        #expect(runs.value == 0)
        #expect(try await store.cursor(MemoryGenerationScheduler.incrementalCursor) == Fixture.at(38))
        var query = ActivityQuery()
        query.limit = 10
        let written = try await store.searchActivities(query, as: .owner)
        #expect(written.count == 1)
        #expect(written.first?.title == "已暂停记录")
        #expect(written.first?.origin == FallbackTimeline.privacyOrigin)
    }

    @Test func aFailedRunLeavesTheCursorAndBacksOff() async throws {
        let store = try await Self.seeded()
        let clock = Clock(Fixture.at(41))
        let failing = ScriptedExecutor(principalName: "tester", actions: [
            .calls((0..<3).map { _ in .init("delete_everything") }),
        ])
        let scheduler = Self.scheduler(store, clock: clock, engine: { .agent(failing) })
        let tick = await scheduler.runOnce()
        #expect(tick == .agentRun(mode: .incremental, status: "failed", advanced: false))
        let start = try #require(try await store.cursor(MemoryGenerationScheduler.incrementalCursor))
        #expect(start < Fixture.at(0))
        guard case .backingOff = await scheduler.runOnce() else {
            Issue.record("expected back-off")
            return
        }
        #expect(try await store.cursor(MemoryGenerationScheduler.incrementalCursor) == start)
        #expect(await scheduler.status.consecutiveFailures == 1)
        // 不是模型调用失败（模型一直在调用不存在的工具）。
        #expect(await scheduler.status.lastFailureKind == .incomplete)
    }

    /// 每次调用都以同一个错误失败的模型（流式路径）。
    struct AlwaysFailing: ChatModel {
        struct Failure: TransientFailure {
            let isTransient: Bool
            var failureCategory: String { isTransient ? "server_503" : "unauthorized" }
        }

        let identifier = "test:always-failing"
        let sendsDataOffDevice = false
        let supportsImages = false
        let supportsTools = true
        let transient: Bool
        let calls: Box<Int>

        func stream(_ request: ChatRequest) -> AsyncThrowingStream<ChatEvent, Error> {
            calls.value += 1
            return AsyncThrowingStream { $0.finish(throwing: Failure(isTransient: transient)) }
        }
    }

    /// 重试用尽的瞬时失败与不可重试的失败进入同样的退避（时长不变），但诊断里分得开。
    @Test(arguments: [true, false])
    func transientAndPermanentModelFailuresBackOffTheSameButAreToldApart(transient: Bool) async throws {
        let store = try await Self.seeded()
        let clock = Clock(Fixture.at(41))
        let calls = Box(0)
        // 默认的重试判定与次数；只是不真的等。
        let executor = NativeLoopExecutor(
            model: AlwaysFailing(transient: transient, calls: calls), principalName: "tester",
            configuration: .init(sleep: { _ in })
        )
        let scheduler = Self.scheduler(store, clock: clock, engine: { .agent(executor) })

        #expect(await scheduler.runOnce() == .agentRun(mode: .incremental, status: "failed", advanced: false))
        // 瞬时失败重试了两次才放弃；不可重试的失败只调用一次。
        #expect(calls.value == (transient ? 3 : 1))
        #expect(await scheduler.status.lastFailureKind == (transient ? .retriesExhausted : .notRetryable))
        #expect(await scheduler.status.consecutiveFailures == 1)
        // 两种失败的退避完全相同：现有的 30 分钟。
        #expect(await scheduler.runOnce() == .backingOff(until: Fixture.at(41).addingTimeInterval(30 * 60)))
        #expect(calls.value == (transient ? 3 : 1))

        // 运行记录里也看得出来：重试次数与失败类别（只有类别）。
        let run = try #require(try await store.recentAgentRuns(limit: 1, as: .owner).first)
        let diagnostics = try #require(run.diagnostics)
        #expect(diagnostics.contains(#""modelRetries":\#(transient ? 2 : 0)"#))
        #expect(diagnostics.contains(#""modelFailureTransient":\#(transient)"#))
        #expect(diagnostics.contains(#""modelFailureCategory":"\#(transient ? "server_503" : "unauthorized")""#))
    }

    /// 合盖期间系统短暂的后台唤醒里，定时器到期：上一次查看之后系统睡过，这一次不启动运行；一直醒着之后才跑。
    @Test func doesNotStartARunWhenTheSystemSleptSinceTheLastLook() async throws {
        let store = try await Self.seeded()
        let clock = Clock(Fixture.at(41))
        let runs = Box(0)
        let asleep = Box<TimeInterval>(3600)
        let allowed = Box(false)
        let executor = Self.finishing(runs)
        let scheduler = Self.scheduler(
            store, clock: clock, engine: { .agent(executor) }, shouldRun: { allowed.value }, systemSleepTime: { asleep.value }
        )
        // 第一次查看只记下读数（开机以来睡过多久与现在无关）。
        #expect(await scheduler.runOnce() == .deferred)
        allowed.value = true
        // 两次查看之间系统睡了 15 分钟：现在可能只醒几秒。
        asleep.value += 900
        #expect(await scheduler.runOnce() == .deferred)
        #expect(runs.value == 0)
        // 再看时系统一直醒着：照常运行。
        #expect(await scheduler.runOnce() == .agentRun(mode: .incremental, status: "completed", advanced: true))
        #expect(runs.value == 1)
        #expect(await scheduler.status.consecutiveFailures == 0)
    }

    /// 运行期间系统睡了（合盖）：没做完不算引擎的失败——不计数、不退避，醒着之后重跑同一段时间。
    @Test func aRunInterruptedBySystemSleepIsNotAFailure() async throws {
        let store = try await Self.seeded()
        let clock = Clock(Fixture.at(41))
        let asleep = Box<TimeInterval>(0)
        let attempts = Box(0)
        let interrupted = ScriptedExecutor(principalName: "tester") { round, _ in
            guard round == 0 else { return .finish("") }
            attempts.value += 1
            asleep.value += 900
            return .calls((0..<3).map { _ in .init("delete_everything") })
        }
        let scheduler = Self.scheduler(store, clock: clock, engine: { .agent(interrupted) }, systemSleepTime: { asleep.value })
        #expect(await scheduler.runOnce() == .agentRun(mode: .incremental, status: "failed", advanced: false))
        let start = try #require(try await store.cursor(MemoryGenerationScheduler.incrementalCursor))
        #expect(await scheduler.status.consecutiveFailures == 0)
        // 没有退避：刚醒的这一次先不跑，下一次重跑同一段。
        #expect(await scheduler.runOnce() == .deferred)
        #expect(attempts.value == 1)
        #expect(await scheduler.runOnce() == .agentRun(mode: .incremental, status: "failed", advanced: false))
        #expect(attempts.value == 2)
        #expect(try await store.cursor(MemoryGenerationScheduler.incrementalCursor) == start)
        #expect(await scheduler.status.consecutiveFailures == 0)

        // 对照：系统没有睡过的失败照旧计数并退避。
        let failing = ScriptedExecutor(principalName: "tester", actions: [.calls((0..<3).map { _ in .init("delete_everything") })])
        let plain = Self.scheduler(try await Self.seeded(), clock: clock, engine: { .agent(failing) }, systemSleepTime: { 3600 })
        #expect(await plain.runOnce() == .agentRun(mode: .incremental, status: "failed", advanced: false))
        #expect(await plain.status.consecutiveFailures == 1)
        guard case .backingOff = await plain.runOnce() else {
            Issue.record("expected back-off")
            return
        }
    }

    @Test func heavyWorkGateDefersAgentRunsButNotTheFallbackTimeline() async throws {
        let store = try await Self.seeded()
        let clock = Clock(Fixture.at(41))
        let runs = Box(0)
        let executor = Self.finishing(runs)
        let deferred = Self.scheduler(store, clock: clock, engine: { .agent(executor) }, shouldRun: { false })
        #expect(await deferred.runOnce() == .deferred)
        #expect(runs.value == 0)

        let fallback = Self.scheduler(store, clock: clock, engine: { .fallback(reason: "no model") }, shouldRun: { false })
        #expect(await fallback.runOnce() == .fallback(mode: .incremental))
        var query = ActivityQuery()
        query.limit = 100
        let written = try await store.searchActivities(query, as: .owner)
        #expect(written.contains { $0.origin == FallbackTimeline.overviewOrigin })
        // 兜底时间线的游标与 Agent 的分开：之后有了模型，同一段仍会交给 Agent。
        #expect(try await store.cursor(MemoryGenerationScheduler.fallbackIncrementalCursor) == Fixture.at(38))
        #expect(try #require(try await store.cursor(MemoryGenerationScheduler.incrementalCursor)) < Fixture.at(0))
    }

    @Test func doesNotRunPastTheIngestionWatermark() async throws {
        let store = try await Self.seeded()
        let clock = Clock(Fixture.at(41))
        let runs = Box(0)
        let executor = Self.finishing(runs)
        // 供数只写到 09:59：第一条采集（10:00）还没有入库，不跑。
        let ingested = Box(Fixture.at(-1))
        let scheduler = Self.scheduler(store, clock: clock, engine: { .agent(executor) }, ingested: ingested)
        #expect(await scheduler.runOnce() == .idle)
        ingested.value = Fixture.at(41)
        #expect(await scheduler.runOnce() == .agentRun(mode: .incremental, status: "completed", advanced: true))
    }

    @Test func dayCloseRunsAfterTheDayEndedAndIncrementalCaughtUp() async throws {
        let store = try await Self.seeded()
        let clock = Clock(Fixture.at(41))
        let runs = Box(0)
        let executor = Self.finishing(runs)
        let scheduler = Self.scheduler(store, clock: clock, engine: { .agent(executor) })
        _ = await scheduler.runOnce()
        // 第二天 01:00：先把当天剩下的增量做完，再做日终。
        clock.set(Fixture.base.addingTimeInterval(22 * 3600))
        #expect(await scheduler.runOnce() == .agentRun(mode: .incremental, status: "completed", advanced: true))
        #expect(await scheduler.runOnce() == .agentRun(mode: .dayClose, status: "completed", advanced: true))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = Fixture.utc
        let dayEnd = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: Fixture.base))!
        #expect(try await store.cursor(MemoryGenerationScheduler.dayCloseCursor) == dayEnd)
        #expect(await scheduler.runOnce() == .idle)
    }

    @Test func stoppingCancelsTheRunningRunWithoutAdvancingTheCursor() async throws {
        let store = try await Self.seeded()
        let clock = Clock(Fixture.at(41))
        let started = AsyncStream<Void>.makeStream()
        let slow = ScriptedExecutor(principalName: "tester") { _, _ in
            started.continuation.yield()
            try? await Task.sleep(for: .seconds(30))
            // 下一轮开始时宿主发现已被取消。
            return .calls([])
        }
        let scheduler = Self.scheduler(store, clock: clock, engine: { .agent(slow) })
        await scheduler.start()
        var iterator = started.stream.makeAsyncIterator()
        _ = await iterator.next()
        await scheduler.stop()
        let cursor = try #require(try await store.cursor(MemoryGenerationScheduler.incrementalCursor))
        #expect(cursor < Fixture.at(0))
        let tick = await scheduler.status.lastTick
        #expect(tick == .agentRun(mode: .incremental, status: "cancelled", advanced: false))
    }

    // MARK: - 云端引擎的授权

    @Test func theCloudEngineIsAuthorizedOnlyWhenEnabledChosenAndConfirmed() {
        #expect(CloudEngineGrant.desiredPrincipal(generationEnabled: true, engineSendsDataOffDevice: true, principalName: "claude-code:opus", confirmedPrincipal: "claude-code:opus") == "claude-code:opus")
        #expect(CloudEngineGrant.desiredPrincipal(generationEnabled: false, engineSendsDataOffDevice: true, principalName: "claude-code:opus", confirmedPrincipal: "claude-code:opus") == nil)
        // 确认的是另一个模型：要重新确认。
        #expect(CloudEngineGrant.desiredPrincipal(generationEnabled: true, engineSendsDataOffDevice: true, principalName: "claude-code:sonnet", confirmedPrincipal: "claude-code:opus") == nil)
        #expect(CloudEngineGrant.desiredPrincipal(generationEnabled: true, engineSendsDataOffDevice: true, principalName: "anthropic:x", confirmedPrincipal: nil) == nil)
        // 本机引擎不需要授权记录。
        #expect(CloudEngineGrant.desiredPrincipal(generationEnabled: true, engineSendsDataOffDevice: false, principalName: "mlx:gemma", confirmedPrincipal: "mlx:gemma") == nil)
    }

    @Test func syncWritesTheChosenGrantAndRevokesOthers() async throws {
        let store = try await Self.seeded()
        try await CloudEngineGrant.sync(store, desired: "claude-code:opus", allowsImages: false)
        #expect(try await store.grants().map(\.principal) == ["engine:claude-code:opus"])
        // 云端引擎因此能读（L4 之外）。
        #expect(try await store.observation(id: "obs-1", as: .cloudEngine("claude-code:opus")) != nil)
        let revoked = try await CloudEngineGrant.sync(store, desired: "anthropic:model", allowsImages: true)
        #expect(revoked == ["claude-code:opus"])
        #expect(try await store.grants().map(\.principal) == ["engine:anthropic:model"])
        #expect(try await store.grants().first?.allowsImages == true)
        try await CloudEngineGrant.sync(store, desired: nil, allowsImages: false)
        #expect(try await store.grants().isEmpty)
        await #expect(throws: (any Error).self) { try await store.observation(id: "obs-1", as: .cloudEngine("anthropic:model")) }
    }

    /// 助手不借用引擎授权（2026-12-07 起是下游主体 `assistant`）：旧版为云端助手写下的引擎授权在同步时撤销，
    /// 助手自己的授权不受引擎同步影响。
    @Test func engineSyncRevokesTheOldAssistantEngineGrantAndKeepsAssistantGrants() async throws {
        let store = try await Self.seeded()
        try await store.authorizeCloudEngine("chatgpt:gpt")
        try await store.syncAssistantGrants(AssistantAccess([.observation: .personal]))
        let revoked = try await CloudEngineGrant.sync(store, desired: "claude-code:sonnet", allowsImages: false)
        #expect(revoked == ["chatgpt:gpt"])
        #expect(Set(try await store.grants().map(\.principal)) == ["engine:claude-code:sonnet", "assistant"])
        try await CloudEngineGrant.sync(store, desired: nil, allowsImages: false)
        #expect(try await store.grants().map(\.principal) == ["assistant"])
    }
}
