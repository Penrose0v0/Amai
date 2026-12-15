import AmaiCore
import AmaiInference
import AmaiInferenceClient
import AmaiInferenceWire
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// amai-inference-verify：E20 的验证程序。
//
// 同一组合成请求分别走两条路：
//   --mode inprocess                         进程内的 MLXChatModel（现有行为）
//   --mode remote --socket <path> | --tcp-port <port>  --token-file <path>   推理服务 + RemoteChatModel
// 两次运行各写一份 JSON（--out），由 eval/experiments/E20-mlx-inference-service/compare.py 对照。
//
// 场景只面向 `ChatModel` 契约编写，两种方式跑的是同一份代码；提示内容全部是合成的，不读取任何用户数据。
// 需要可执行文件旁边有 mlx.metallib（进程内方式）。

// MARK: - 记录

struct CallRecord: Codable {
    var name: String
    var argumentsJSON: String
}

struct TurnRecord: Codable {
    var label: String
    var inputTokens = 0
    var cachedInputTokens = 0
    var outputTokens = 0
    /// 发出请求到第一个事件（文字增量或工具调用）。
    var firstEventMs: Double?
    var totalMs = 0.0
    var textDeltas = 0
    var firstDeltaMs: Double?
    var lastDeltaMs: Double?
    var text = ""
    var toolCalls: [CallRecord] = []
    var finished = false
    var error: String?
}

struct TimedRequest: Codable {
    var label: String
    var priority: String
    var sentMs: Double
    var firstEventMs: Double?
    var endedMs: Double
    var outcome: String
    var outputTokens: Int
}

struct Report: Codable {
    var mode: String
    var transport: String
    var model: String
    var startedAt: String
    var plain: [TurnRecord]?
    var tools: [TurnRecord]?
    var toolsCold: TurnRecord?
    var streaming: TurnRecord?
    var streamingDeltaOffsetsMs: [Double]?
    var prepare: [TurnRecord]?
    var image: [TurnRecord]?
    var concurrency: [TimedRequest]?
    var cancel: [String: Double]?
    var cancelFollowUp: TurnRecord?
    var cancelQueued: [String: Double]?
    var overhead: [TurnRecord]?
    var pingMs: [Double]?
    var embed: [String: String]?
    var embedMs: [Double]?
    var residency: [String: String]?
    var models: [InferenceWire.ModelInfo]?
}

// MARK: - 两种方式

struct Target: Sendable {
    var mode: String
    var modelTag: String
    var client: InferenceServiceClient?

    func model(_ priority: InferenceWire.Priority = .interactive) -> any ChatModel {
        if let client { return RemoteChatModel(client: client, modelTag: modelTag, priority: priority) }
        return MLXChatModel(modelTag: modelTag, priority: priority == .background ? .background : .interactive)
    }

    func gateBusy() async -> Bool {
        if let client { return (try? await client.health().gateBusy) ?? true }
        return InferenceGate.shared.isBusy
    }

    func embed(_ texts: [String], kind: TextEmbeddingKind) async throws -> [[Float]] {
        if let client { return try await client.embed(texts, kind: kind).vectors }
        return try await MLXTextEmbedder().embed(texts, kind: kind)
    }
}

func milliseconds(since start: ContinuousClock.Instant) -> Double {
    let elapsed = ContinuousClock.now - start
    return Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15
}

func run(_ model: any ChatModel, _ request: ChatRequest, label: String, onDelta: (@Sendable (Double) -> Void)? = nil) async -> TurnRecord {
    var record = TurnRecord(label: label)
    let start = ContinuousClock.now
    do {
        for try await event in model.stream(request) {
            let now = milliseconds(since: start)
            switch event {
            case .text(let delta):
                if record.firstEventMs == nil { record.firstEventMs = now }
                if record.firstDeltaMs == nil { record.firstDeltaMs = now }
                record.lastDeltaMs = now
                record.textDeltas += 1
                record.text += delta
                onDelta?(now)
            case .toolCall(let call):
                if record.firstEventMs == nil { record.firstEventMs = now }
                record.toolCalls.append(CallRecord(name: call.name, argumentsJSON: call.argumentsJSON))
            case .providerState:
                break
            case .finished(let usage):
                record.inputTokens = usage.inputTokens
                record.cachedInputTokens = usage.cachedInputTokens
                record.outputTokens = usage.outputTokens
                record.finished = true
            }
        }
    } catch {
        record.error = error is CancellationError ? "CancellationError" : String(describing: error)
    }
    record.totalMs = milliseconds(since: start)
    return record
}

func note(_ message: String) {
    FileHandle.standardError.write(Data("[verify] \(message)\n".utf8))
}

// MARK: - 合成内容

enum Synthetic {
    static let plainSystem = "You are Amai, a concise assistant. Answer in one short sentence.\n"
        + String(repeating: "The unified memory architecture shares one pool between CPU and GPU. ", count: 150)

    static let plainQuestions = [
        "What is 2 + 3?", "And times 4?", "Subtract 6 from that.", "Is the result even or odd?", "Spell the result as a word.",
    ]

    /// 记忆生成的负载形态：长的规则与工具定义，之后每一轮只新增一次调用和它的结果。
    static let toolSystem = "You are a memory writer. Work only through the tools, one call at a time. "
        + "First call search_records with keywords. Then call get_record with the id of the best match. "
        + "Then call write_activity with a title, a one-sentence summary and the ids you used as evidence. "
        + "When write_activity has succeeded, reply with the single word DONE.\n"
        + String(repeating: "Records are synthetic test data. Never invent a record that the tools did not return. Every written activity needs evidence. ", count: 110)

    static let tools = [
        ChatToolSpec(
            name: "search_records",
            description: "Search the stored records. Returns matching records with their ids.",
            parametersJSON: #"{"type":"object","properties":{"keywords":{"type":"array","items":{"type":"string"},"description":"Words to search for."}},"required":["keywords"]}"#
        ),
        ChatToolSpec(
            name: "get_record",
            description: "Read one record by id.",
            parametersJSON: #"{"type":"object","properties":{"id":{"type":"string","description":"The record id."}},"required":["id"]}"#
        ),
        ChatToolSpec(
            name: "write_activity",
            description: "Write one activity record. Evidence is the list of record ids it is based on.",
            parametersJSON: #"{"type":"object","properties":{"title":{"type":"string"},"summary":{"type":"string"},"evidence":{"type":"array","items":{"type":"string"},"description":"Record ids."}},"required":["title","summary","evidence"]}"#
        ),
    ]

    static let toolTask = "Record what the test user did about the Kyoto trip budget."

    static func toolResult(for name: String) -> String {
        switch name {
        case "search_records": #"[{"id":"r-41","title":"Kyoto trip","snippet":"budget and hotels"},{"id":"r-17","title":"Osaka lunch","snippet":"ramen"}]"#
        case "get_record": #"{"id":"r-41","text":"Kyoto trip: total budget 180,000 yen; hotel near Gion for three nights; spreadsheet updated on 2026-11-02."}"#
        case "write_activity": #"{"ok":true,"id":"a-1"}"#
        default: #"{"error":"unknown tool"}"#
        }
    }

    static let storySystem = "You are a writer. Follow the length that is asked for."
    static let longStory = "Write a story of about 400 words about a lighthouse keeper who repairs clocks. Plain prose, no headings."
    static let shortTask = "Reply with exactly: OK"

    static let overheadSystem = "You are Amai, a concise assistant. Answer in one short sentence.\n"
        + String(repeating: "Synthetic filler for a fixed-size prompt. ", count: 60)

    static let screen = (1...60).map { "Line \($0): the quarterly report lists revenue of \($0 * 13) thousand yen for store number \($0)." }
        .joined(separator: "\n")

    static let embedTexts = [
        "The Kyoto trip budget is 180,000 yen.",
        "京都旅行的预算是十八万日元。",
        "Lighthouse keepers used to wind the clockwork every evening.",
        "Synthetic sentence number four, about nothing in particular.",
    ]

    /// 448×448 的纯色 JPEG。
    static func solidJPEG(red: CGFloat, green: CGFloat, blue: CGFloat) -> Data {
        let size = 448
        let context = CGContext(
            data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        context.setFillColor(red: red, green: green, blue: blue, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: size, height: size))
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        CGImageDestinationFinalize(destination)
        return data as Data
    }
}

// MARK: - 场景

func plainScenario(_ target: Target) async -> [TurnRecord] {
    let model = target.model()
    await model.resetConversation()
    var messages: [ChatMessage] = []
    var records: [TurnRecord] = []
    for (index, question) in Synthetic.plainQuestions.enumerated() {
        messages.append(.user(question))
        let record = await run(model, ChatRequest(system: Synthetic.plainSystem, messages: messages, maxTokens: 48, temperature: 0), label: "turn \(index + 1)")
        records.append(record)
        messages.append(.assistant(record.text))
    }
    return records
}

func toolsScenario(_ target: Target) async -> (rounds: [TurnRecord], cold: TurnRecord?) {
    // 记忆生成以后台优先级运行。
    let model = target.model(.background)
    await model.resetConversation()
    func request(_ messages: [ChatMessage]) -> ChatRequest {
        ChatRequest(system: Synthetic.toolSystem, tools: Synthetic.tools, messages: messages, maxTokens: 256, temperature: 0)
    }
    var messages = [ChatMessage.user(Synthetic.toolTask)]
    var records: [TurnRecord] = []
    var lastRequest: [ChatMessage]?
    for round in 1...6 {
        lastRequest = messages
        let record = await run(model, request(messages), label: "round \(round)")
        records.append(record)
        guard record.finished, !record.toolCalls.isEmpty else { break }
        // 调用标识是运行时随机补的；换成确定的值，两种方式下送回去的历史才逐字相同。
        let calls = record.toolCalls.enumerated().map { ChatToolCall(id: "call_r\(round)_\($0.offset)", name: $0.element.name, argumentsJSON: $0.element.argumentsJSON) }
        messages.append(.assistant(record.text, toolCalls: calls))
        for call in calls { messages.append(.tool(Synthetic.toolResult(for: call.name), call: call)) }
    }
    // 最后一轮的请求从头算一遍（不带缓存）：提示词一样长，回答应当一样。
    var cold: TurnRecord?
    if let lastRequest, records.last?.finished == true {
        await model.resetConversation()
        cold = await run(model, request(lastRequest), label: "last round from scratch")
    }
    return (records, cold)
}

final class Offsets: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Double] = []
    func append(_ value: Double) { lock.withLock { values.append(value) } }
    var all: [Double] { lock.withLock { values } }
}

func streamingScenario(_ target: Target) async -> (TurnRecord, [Double]) {
    let model = target.model()
    await model.resetConversation()
    let offsets = Offsets()
    let record = await run(
        model, ChatRequest(system: Synthetic.storySystem, messages: [.user(Synthetic.longStory)], maxTokens: 200, temperature: 0),
        label: "streaming"
    ) { offsets.append($0) }
    return (record, offsets.all)
}

func prepareScenario(_ target: Target) async -> [TurnRecord] {
    let model = target.model()
    let system = "You are Amai, a concise assistant. Answer in one short sentence."
    let context = "<context>\nActive app: Numbers\nScreen text:\n\(Synthetic.screen)\n</context>"
    let question = "\n\nUser's message:\nWhat revenue does line 7 list? Reply with the number only."
    func request(_ text: String) -> ChatRequest {
        ChatRequest(system: system, messages: [.user(text)], maxTokens: 24, temperature: 0)
    }
    await model.resetConversation()
    let cold = await run(model, request(context + question), label: "without prepare")
    await model.resetConversation()
    let started = ContinuousClock.now
    await model.prepare(request(context))
    var prepared = TurnRecord(label: "prepare call")
    prepared.totalMs = milliseconds(since: started)
    let warm = await run(model, request(context + question), label: "after prepare")
    return [cold, prepared, warm]
}

func imageScenario(_ target: Target) async -> [TurnRecord] {
    let model = target.model()
    await model.resetConversation()
    let system = "You are a careful observer. Answer with one word."
    let red = ChatImage(jpeg: Synthetic.solidJPEG(red: 0.9, green: 0.05, blue: 0.05), perceptualHash: 0x0F0F_0F0F_0F0F_0F0F)
    var messages = [ChatMessage.user("What is the dominant colour of this image?", images: [red])]
    let first = await run(model, ChatRequest(system: system, messages: messages, maxTokens: 16, temperature: 0), label: "image turn")
    // 一次性请求（快速文本操作）：走会话路径，不读不写缓存。
    let ephemeral = await run(
        model, ChatRequest(system: "Translate to French.", messages: [.user("Good morning")], maxTokens: 16, temperature: 0, ephemeral: true),
        label: "ephemeral"
    )
    messages += [.assistant(first.text), .user("Name one fruit with that colour.")]
    let second = await run(model, ChatRequest(system: system, messages: messages, maxTokens: 16, temperature: 0), label: "follow-up without image")
    return [first, ephemeral, second]
}

func concurrencyScenario(_ target: Target) async -> [TimedRequest] {
    await target.model().resetConversation()
    let origin = ContinuousClock.now
    @Sendable func timed(_ label: String, _ priority: InferenceWire.Priority, delay: Duration, _ prompt: String, _ maxTokens: Int) async -> TimedRequest {
        try? await Task.sleep(for: delay)
        let sent = milliseconds(since: origin)
        let record = await run(
            target.model(priority), ChatRequest(system: Synthetic.storySystem, messages: [.user(prompt)], maxTokens: maxTokens, temperature: 0, ephemeral: false),
            label: label
        )
        return TimedRequest(
            label: label, priority: priority.rawValue, sentMs: sent, firstEventMs: record.firstEventMs.map { sent + $0 },
            endedMs: sent + record.totalMs, outcome: record.finished ? "finished" : (record.error ?? "incomplete"), outputTokens: record.outputTokens
        )
    }
    // A：后台的长生成，先到。C：另一个后台请求，稍后到。B：交互式请求，最后到。
    // InferenceGate 的语义：不抢占 A；A 结束后 B 先于 C（尽管 C 先排队）。
    return await withTaskGroup(of: TimedRequest.self) { group in
        group.addTask { await timed("A background, long", .background, delay: .zero, Synthetic.longStory, 300) }
        group.addTask { await timed("C background, short", .background, delay: .milliseconds(400), "Reply with exactly: C", 16) }
        group.addTask { await timed("B interactive, short", .interactive, delay: .milliseconds(800), "Reply with exactly: B", 16) }
        var results: [TimedRequest] = []
        for await result in group { results.append(result) }
        return results.sorted { $0.sentMs < $1.sentMs }
    }
}

/// 轮询闸门，直到它空出来；返回等了多久（毫秒）。
func waitForGate(_ target: Target, limit: Duration = .seconds(20)) async -> Double {
    let start = ContinuousClock.now
    while await target.gateBusy(), ContinuousClock.now - start < limit {
        try? await Task.sleep(for: .milliseconds(1))
    }
    return milliseconds(since: start)
}

func cancelScenario(_ target: Target) async -> ([String: Double], TurnRecord) {
    let model = target.model()
    await model.resetConversation()
    let origin = ContinuousClock.now
    let offsets = Offsets()
    let consumer = Task {
        await run(
            model, ChatRequest(system: Synthetic.storySystem, messages: [.user(Synthetic.longStory)], maxTokens: 1500, temperature: 0),
            label: "cancelled generation"
        ) { offsets.append($0) }
    }
    // 收到 20 个增量后取消消费它的任务——调用方取消一次模型调用的方式（`ChatModel`：终止对返回流的迭代）。
    while offsets.all.count < 20, milliseconds(since: origin) < 60_000 { try? await Task.sleep(for: .milliseconds(1)) }
    let busyBefore = await target.gateBusy()
    let cancelAtMs = milliseconds(since: origin)
    let cancelledAt = ContinuousClock.now
    consumer.cancel()
    let gateFreeMs = await waitForGate(target)
    let followStart = milliseconds(since: cancelledAt)
    let follow = await run(
        target.model(), ChatRequest(system: Synthetic.storySystem, messages: [.user(Synthetic.shortTask)], maxTokens: 16, temperature: 0),
        label: "request right after the cancel"
    )
    let cancelled = await consumer.value
    var result: [String: Double] = [
        "deltasBeforeCancel": Double(offsets.all.count),
        "cancelAtMs": cancelAtMs,
        "gateBusyBeforeCancel": busyBefore ? 1 : 0,
        "gateFreeAfterCancelMs": gateFreeMs,
        "followUpSentAfterCancelMs": followStart,
        "cancelledStreamReportedFinished": cancelled.finished ? 1 : 0,
        "cancelledStreamTextDeltas": Double(cancelled.textDeltas),
    ]
    if let first = follow.firstEventMs { result["followUpFirstEventMs"] = first }
    return (result, follow)
}

/// 在闸门前排队的请求被取消：它不应该运行，也不应该卡住后面的请求。
func cancelQueuedScenario(_ target: Target) async -> [String: Double] {
    await target.model().resetConversation()
    let origin = ContinuousClock.now
    let holder = Task {
        await run(
            target.model(.background), ChatRequest(system: Synthetic.storySystem, messages: [.user(Synthetic.longStory)], maxTokens: 250, temperature: 0),
            label: "holder"
        )
    }
    try? await Task.sleep(for: .milliseconds(300))
    let queued = Task {
        await run(
            target.model(.background), ChatRequest(system: Synthetic.storySystem, messages: [.user(Synthetic.longStory)], maxTokens: 250, temperature: 0),
            label: "queued"
        )
    }
    try? await Task.sleep(for: .milliseconds(300))
    queued.cancel()
    let queuedRecord = await queued.value
    let queuedEndedMs = milliseconds(since: origin)
    let holderRecord = await holder.value
    let holderEndedMs = milliseconds(since: origin)
    // 排队的那个如果还是运行了，闸门会在这里再被占用一整次生成的时间。
    let gateFreeMs = await waitForGate(target)
    return [
        "holderFinished": holderRecord.finished ? 1 : 0,
        "holderOutputTokens": Double(holderRecord.outputTokens),
        "holderEndedMs": holderEndedMs,
        "queuedEndedMs": queuedEndedMs,
        "queuedTextDeltas": Double(queuedRecord.textDeltas),
        "queuedEndedWithCancellation": queuedRecord.error == "CancellationError" ? 1 : 0,
        "gateFreeAfterHolderMs": gateFreeMs,
    ]
}

func overheadScenario(_ target: Target, repeats: Int) async -> [TurnRecord] {
    let model = target.model()
    var records: [TurnRecord] = []
    for index in 0..<repeats {
        // 每次都先清掉缓存：每次算的是同样多的 token，差别只剩服务边界。
        await model.resetConversation()
        records.append(await run(
            model, ChatRequest(system: Synthetic.overheadSystem, messages: [.user("Count from 1 to 20, digits separated by spaces.")], maxTokens: 48, temperature: 0),
            label: "repeat \(index + 1)"
        ))
    }
    return records
}

func embedScenario(_ target: Target) async -> (summary: [String: String], ms: [Double]) {
    var summary: [String: String] = [:]
    var timings: [Double] = []
    for kind in [TextEmbeddingKind.query, .passage] {
        let name = kind == .query ? "query" : "passage"
        // 第一次包含加载模型；第二次是热的。
        for attempt in 0..<2 {
            let start = ContinuousClock.now
            do {
                let vectors = try await target.embed(Synthetic.embedTexts, kind: kind)
                timings.append(milliseconds(since: start))
                guard attempt == 1 else { continue }
                summary["\(name).count"] = String(vectors.count)
                summary["\(name).dimensions"] = String(vectors.first?.count ?? 0)
                let bytes = vectors.flatMap { $0 }.withUnsafeBufferPointer { Data(buffer: $0) }
                summary["\(name).float32le.base64"] = bytes.base64EncodedString()
            } catch {
                summary["\(name).error"] = String(describing: error)
            }
        }
    }
    return (summary, timings)
}

/// 只在服务方式下：经接口设短的空闲卸载时间并预热，确认模型被加载、随后空闲卸载（沿用 `LocalModelHost` 的逻辑）。
func residencyScenario(_ target: Target, client: InferenceServiceClient) async -> [String: String] {
    var result: [String: String] = [:]
    func loaded() async -> String {
        guard let models = try? await client.models().models, let info = models.first(where: { $0.tag == target.modelTag }) else { return "unknown" }
        return info.loaded.map(String.init) ?? "null"
    }
    do {
        result["loadedBefore"] = await loaded()
        try await client.setResidency(model: target.modelTag, idleUnloadSeconds: 4, warmUp: true)
        result["loadedAfterWarmUp"] = await loaded()
        try await Task.sleep(for: .seconds(6))
        result["loadedAfter6sIdle"] = await loaded()
        // 恢复默认的 300 秒。
        try await client.setResidency(model: target.modelTag, idleUnloadSeconds: 300, warmUp: false)
    } catch {
        result["error"] = String(describing: error)
    }
    return result
}

// MARK: - 入口

var options: [String: String] = [:]
var arguments = Array(CommandLine.arguments.dropFirst())
while !arguments.isEmpty {
    let flag = arguments.removeFirst()
    guard flag.hasPrefix("--"), !arguments.isEmpty else {
        note("usage: amai-inference-verify --mode inprocess|remote [--socket <path> | --tcp-port <port>] [--token-file <path>] --model <tag> --out <file> [--only a,b]")
        exit(64)
    }
    options[String(flag.dropFirst(2))] = arguments.removeFirst()
}
let mode = options["mode"] ?? "inprocess"
let modelTag = options["model"] ?? LocalInferenceBackend.defaultModelTag
guard LocalInferenceBackend.isInstalled(tag: modelTag) else {
    note("\(modelTag) is not installed; this program never downloads models")
    exit(66)
}
var client: InferenceServiceClient?
var transport = "in-process"
if mode == "remote" {
    guard let tokenFile = options["token-file"], let token = try? String(contentsOfFile: tokenFile, encoding: .utf8) else {
        note("remote mode needs --token-file")
        exit(64)
    }
    let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
    if let path = options["socket"] {
        client = InferenceServiceClient(endpoint: .unixSocket(path: path), token: trimmed)
        transport = "unix socket"
    } else if let port = options["tcp-port"].flatMap({ UInt16($0) }) {
        client = InferenceServiceClient(endpoint: .tcp(host: "127.0.0.1", port: port), token: trimmed)
        transport = "loopback tcp"
    } else {
        note("remote mode needs --socket or --tcp-port")
        exit(64)
    }
}
let target = Target(mode: mode, modelTag: modelTag, client: client)
let all = ["plain", "tools", "streaming", "prepare", "image", "concurrency", "cancel", "cancel-queued", "overhead", "embed", "residency"]
let only = Set(options["only"]?.split(separator: ",").map(String.init) ?? all)
var report = Report(mode: mode, transport: transport, model: modelTag, startedAt: ISO8601DateFormatter().string(from: Date()))

@MainActor func selected(_ name: String) -> Bool {
    guard only.contains(name) else { return false }
    note("\(mode): \(name)")
    return true
}

if let client {
    do {
        // 纯协议往返（不经过模型）：服务边界本身的延迟。
        var pings: [Double] = []
        for _ in 0..<200 {
            let start = ContinuousClock.now
            _ = try await client.health()
            pings.append(milliseconds(since: start))
        }
        report.pingMs = pings
    } catch {
        note("cannot reach the service: \(error)")
        exit(69)
    }
}
// 先把模型加载好，后面的计时不含冷加载。
_ = await run(target.model(), ChatRequest(system: "Warm up.", messages: [.user("Say hi.")], maxTokens: 4, temperature: 0, ephemeral: true), label: "warm up")

// 目录与加载状态：此时模型已经被上面的请求加载。
if let client { report.models = try? await client.models().models }

if selected("plain") { report.plain = await plainScenario(target) }
if selected("tools") {
    let result = await toolsScenario(target)
    report.tools = result.rounds
    report.toolsCold = result.cold
}
if selected("streaming") {
    let result = await streamingScenario(target)
    report.streaming = result.0
    report.streamingDeltaOffsetsMs = result.1
}
if selected("prepare") { report.prepare = await prepareScenario(target) }
if selected("image") { report.image = await imageScenario(target) }
if selected("concurrency") { report.concurrency = await concurrencyScenario(target) }
if selected("cancel") {
    let result = await cancelScenario(target)
    report.cancel = result.0
    report.cancelFollowUp = result.1
}
if selected("cancel-queued") { report.cancelQueued = await cancelQueuedScenario(target) }
if selected("overhead") { report.overhead = await overheadScenario(target, repeats: 6) }
if selected("embed") {
    let result = await embedScenario(target)
    report.embed = result.summary
    report.embedMs = result.ms
}
if let client, selected("residency") { report.residency = await residencyScenario(target, client: client) }

let encoder = JSONEncoder()
encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
let data = try encoder.encode(report)
if let out = options["out"] {
    try data.write(to: URL(fileURLWithPath: out))
    note("wrote \(out)")
} else {
    FileHandle.standardOutput.write(data)
}
