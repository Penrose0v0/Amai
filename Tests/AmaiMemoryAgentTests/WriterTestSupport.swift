import AmaiAgent
import AmaiCore
import AmaiStore
import Foundation
import Testing
@testable import AmaiMemoryAgent

// 写入侧测试的公共部分。数据都是合成的，写进内存数据库；工具调用走完整路径
// （`ScriptedExecutor` → `AgentRunHost` 的参数校验与结果封装 → 工具 → `MemoryWriter` → 存储层）。

enum Fixture {
    /// 2026-10-19T03:00:00Z
    static let base = Date(timeIntervalSince1970: 1_792_378_800)
    static let utc = TimeZone(identifier: "UTC")!

    static func at(_ minutes: Double) -> Date { base.addingTimeInterval(minutes * 60) }

    /// 工具参数里的时间写法（UTC）。
    static func time(_ minutes: Double) -> String { ObservationTools.format(at(minutes), timeZone: utc) }

    static func verdict(_ level: PrivacyLevel?) -> PrivacyVerdict? {
        level.map { PrivacyVerdict(level: $0, basis: .auto(version: "test")) }
    }

    /// 写一条合成的感知数据。等级为 nil 的内容块是"未分类"（入库时的常态）。
    static func observe(
        _ store: AmaiDatabase, minute: Double, id: String, lines: [(String, PrivacyLevel?)],
        app: String = "Xcode", bundle: String = "com.apple.dt.Xcode", title: String? = nil,
        appLevel: PrivacyLevel? = .personal, titleLevel: PrivacyLevel? = .personal
    ) async throws {
        _ = try await store.write(CaptureWrite(
            id: "c-\(id)", wallTime: at(minute), monoTime: UInt64(minute * 60 * 1e9) + 1, triggerKind: "click", origin: "test",
            observations: [ObservationWrite(
                id: id, scope: "window", displayId: 1,
                context: ContextWrite(
                    appName: app, bundleId: bundle, windowTitle: title, appPrivacy: verdict(appLevel), titlePrivacy: verdict(titleLevel), cloudCheck: "test"
                ),
                isFocused: true,
                blocks: lines.enumerated().map { index, line in
                    BlockWrite(text: line.0, box: OCRBox(x: 0.1, y: 0.05 * Double(index), width: 0.5, height: 0.03), confidence: 0.9, privacy: verdict(line.1), cloudCheck: "test")
                },
                ocrState: "fresh", redactionVersion: 1
            )]
        ))
    }

    /// 一条感知数据的内容块标识，按阅读顺序（用户本人的视角：全部可见）。
    static func blocks(_ store: AmaiDatabase, _ observation: String) async throws -> [Int64] {
        try #require(try await store.observation(id: observation, as: .owner)).blocks.map(\.id)
    }

    /// 工具参数的 JSON。用序列化而不是手写拼接：测试里的"恶意输入"要原样到达工具。
    static func json(_ object: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }
}

/// 一次"运行"：一个运行记录、一个 `MemoryWriter`、一套工具目录。可以分多次发出工具调用，
/// 后面的调用可以用前面结果里的标识——每次调用由一个新的脚本化执行器与宿主执行，但读取记录、证据索引与写入状态是同一份。
final class Session: Sendable {
    let store: AmaiDatabase
    let runID = UUID().uuidString
    let ledger = RunReadLedger()
    let evidence = RunEvidenceIndex()
    let writer: MemoryWriter
    let catalog: ToolCatalog
    /// 以用户选定的云端模型为引擎运行（`.cloudEngine`）；否则是本机引擎（`.onDevice`）。两者读得到的范围相同，
    /// 区别是云端引擎要有用户选定它时写下的授权。
    let cloud: Bool

    /// - Parameter authorized: 云端引擎是否已经被用户选定。
    init(
        _ store: AmaiDatabase, cloud: Bool = false, authorized: Bool = true, mode: GenerationMode = .incremental,
        start: Date = Fixture.base, end: Date = Fixture.at(120), language: MemoryLanguage = .zhHans,
        policy: MemoryPolicy = MemoryPolicy()
    ) async throws {
        self.store = store
        self.cloud = cloud
        if cloud, authorized { try await store.authorizeCloudEngine("tester") }
        try await store.beginRun(AgentRunStart(id: runID, mode: mode.rawValue, rangeStart: start, rangeEnd: end, executor: "scripted"))
        writer = MemoryWriter(
            database: store, run: RunScope(id: runID, mode: mode, start: start, end: end, model: "scripted"),
            evidence: evidence, language: language, timeZone: Fixture.utc, policy: policy
        )
        catalog = try GenerationTools.catalog(GenerationToolEnvironment(
            database: store, ledger: ledger, evidence: evidence, writer: writer,
            timeZone: Fixture.utc, language: language, policy: policy
        ))
    }

    var principal: AccessPrincipal { cloud ? .cloudEngine("tester") : .onDevice("tester") }

    func calls(_ calls: [ScriptedExecutor.Call], resultBudget: Int = 12_000) async -> [ToolInvocation] {
        final class Collected: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [ToolInvocation] = []
            func set(_ value: [ToolInvocation]) { lock.withLock { items = value } }
            var value: [ToolInvocation] { lock.withLock { items } }
        }
        let collected = Collected()
        let executor = ScriptedExecutor(principalName: "tester", sendsDataOffDevice: cloud) { round, previous in
            if round == 0 { return .calls(calls) }
            collected.set(previous)
            return .finish("done")
        }
        var budgets = AgentBudgets(maxSteps: 4, maxTokens: 100_000, maxWallClock: .seconds(30), maxToolCalls: 200)
        budgets.maxToolResultCharacters = resultBudget
        budgets.maxConsecutiveInvalidToolCalls = 100
        let result = await executor.run(AgentRunRequest(systemPrompt: "", task: "", tools: catalog, budgets: budgets))
        #expect(result.status == .completed)
        return collected.value
    }

    @discardableResult
    func call(_ name: String, _ arguments: [String: Any] = [:]) async -> ToolInvocation {
        await calls([.init(name, argumentsJSON: Fixture.json(arguments))])[0]
    }

    /// 这次运行在审计表里的记录，按写入的先后。
    func audit() async throws -> [AgentRunWrite] {
        try await store.runWrites(runId: runID, as: .owner)
    }

    /// 断言一次写入被拒绝：模型得到失败说明，审计表的最后一条是这个原因代码（并且只是代码）。
    func expectRejected(_ invocation: ToolInvocation, _ code: String, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        #expect(invocation.outcome == .toolError, "\(invocation.text)", sourceLocation: sourceLocation)
        #expect(invocation.text.contains("没有写入"), sourceLocation: sourceLocation)
        let last = try #require(try await audit().last, sourceLocation: sourceLocation)
        #expect(!last.accepted, sourceLocation: sourceLocation)
        #expect(last.rejectReason == code, "\(invocation.text)", sourceLocation: sourceLocation)
        #expect(last.rejectReason?.wholeMatch(of: /[a-z0-9_]{1,48}/) != nil, sourceLocation: sourceLocation)
    }

    func expectAccepted(_ invocation: ToolInvocation, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        #expect(invocation.outcome == .ok, "\(invocation.text)", sourceLocation: sourceLocation)
        let last = try #require(try await audit().last, sourceLocation: sourceLocation)
        #expect(last.accepted, sourceLocation: sourceLocation)
        #expect(last.rejectReason == nil, sourceLocation: sourceLocation)
    }
}

/// 从工具结果里取出记忆的标识（`[m-1a2b3c4d]`）。
func memoryID(in invocation: ToolInvocation, sourceLocation: SourceLocation = #_sourceLocation) throws -> String {
    let match = try #require(invocation.text.firstMatch(of: /\[(m-[0-9a-f]{8})\]/), "\(invocation.text)", sourceLocation: sourceLocation)
    return String(match.output.1)
}

/// 从工具结果里取出活动的标识（`[a:UUID]`）。
func activityID(in invocation: ToolInvocation, sourceLocation: SourceLocation = #_sourceLocation) throws -> String {
    let match = try #require(invocation.text.firstMatch(of: /\[a:([0-9A-F\-]{36})\]/), "\(invocation.text)", sourceLocation: sourceLocation)
    return String(match.output.1)
}

/// 派生数据的行数：断言"被拒绝的写入没有留下任何改动"用。
struct DerivedCounts: Equatable {
    var activities: Int
    var memories: Int
    var links: Int

    init(_ store: AmaiDatabase) async throws {
        let statistics = try await store.derivedStatistics()
        activities = statistics.activities
        memories = statistics.memories
        links = statistics.links
    }
}
