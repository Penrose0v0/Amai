import AmaiCore
import AmaiHubClient
import AmaiHubReadPath
import AmaiImageTesting
import AmaiSealing
import CoreGraphics
import Foundation
import SQLite3
import Testing
@testable import AmaiHubIngest

// 对照（docs/host-client-architecture.md §8.3 阶段 5）：一份合成采集流经 Hub 入库
//   OutboxBatchIngest + 发件箱 + 上传器 + DeferredRecognizer（补写交给发件箱）→ IngestService → Go Hub 的主数据库，
// 结束后停掉 Hub，主数据库按表投影成与自增主键无关的行（内容块按上下文与块哈希、内容按种类与哈希、图像按像素摘要），
// 与冻结的进程内参照（`Fixtures/host-ingest-equivalence/`）逐行比较。
//
// 参照是删除 Swift 后端之前，同一份流走进程内路径（ObservationBridge + WindowBatchIngest + DeferredRecognizer，补写交给 Bridge
// → 本机主数据库）写下的投影与图像文件；录制时核对过经 Hub 的结果与它逐行相同（原来的测试就是这两条路径的对照）。
//
// 采集流沿用阶段 1 等价性夹具（Tests/AmaiBridgeTests/IngestEquivalenceTests.swift）的组成：带画面与密码框的窗口、整屏的 PEM、只有应用、
// 跳过与失败的识别、同屏去重、待事后识别（含同一幅画面的两条、帧已过期、按规则已排除）、密码框没有位置、缩小存储、
// 沿用上一次的结果、跨节点的 PEM、只有焦点的空输入框、超长内容、重复的批次、落在删除过的时间段里的批次、只有跳过原因的批次、
// 没有 L4 检测器、脱敏失败。旧原始缓冲供数的整屏画面（LegacySpoolFeeder）不在经 Hub 的路径上，不比较。
//
// 允许的差异（断言里逐条处理）：
// - capture.origin：进程内是入库路径的名字（batch / unchecked / failing），Hub 统一记 Hub 侧的来源；
// - observation.raw_ref：原始缓冲的位置留在设备上（契约里没有），Hub 为 NULL；
// - 时间取到毫秒（契约的 Timestamp 与 SQLite 浮点秒的往返）。

struct FailingRedactor: TextRedacting {
    let version = 7
    var failOn: String

    func redact(_ text: String) throws -> (text: String, count: Int) {
        if text.contains(failOn) { throw CocoaError(.coderInvalidValue) }
        return SecretRedactor.redact(text)
    }
}

/// 一份合成采集流的两种去处。
protocol StreamSink {
    func windows(_ batch: CaptureBatch) async throws
    func unchecked(_ batch: CaptureBatch) async throws
    func failing(_ batch: CaptureBatch) async throws
    func waitImages() async
    func erase(from: Date, to: Date) async throws
    var recognitionSink: any RecognitionCompletionSink { get }
    var sealer: Sealer { get }
}

enum EquivalenceStream {
    static let secret = "sk-ant-api03-AbCdEfGhIjKlMnOpQrStUvWxYz0123456789abcd"
    static let github = "ghp_" + "Zq8Lm2Nx4Bv6Cr0Tw9Ye1Uf3Ig5Ho7Jp2Ka4"
    static let pem = "-----BEGIN PRIVATE KEY-----\nMIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC7\n-----END PRIVATE KEY-----"

    static let windowText = OCRResult(lines: [
        OCRLine(text: "main.swift — Deploy checklist walrus", confidence: 0.91, box: OCRBox(x: 0.1, y: 0.05, width: 0.6, height: 0.05)),
        OCRLine(text: "export ANTHROPIC_API_KEY=\(secret)", confidence: 0.876, box: OCRBox(x: 0.1, y: 0.2, width: 0.8, height: 0.05)),
        OCRLine(text: "password: hunter2", confidence: 0.5, box: OCRBox(x: 0.1, y: 0.3, width: 0.4, height: 0.05)),
        OCRLine(text: "工资条 2026-10 实发 12000", confidence: 0.333, box: OCRBox(x: 0.1, y: 0.4, width: 0.5, height: 0.05)),
        OCRLine(text: "普通的一行", confidence: 1, box: OCRBox(x: 0.1, y: 0.5, width: 0.3, height: 0.05)),
    ])

    static let windowAX = AXSnapshot(
        nodes: [
            AXNode(role: "AXWindow", title: nil, depth: 0, childCount: 4),
            AXNode(role: "AXStaticText", value: "Sidebar outline symbols", frame: CGRect(x: 110, y: 120, width: 200, height: 20), depth: 1),
            AXNode(role: "AXTextField", value: "token=\(github)", frame: CGRect(x: 110, y: 200, width: 300, height: 24), depth: 1, isFocused: true),
            AXNode(role: "AXButton", title: "Deploy", description: "Deploy", depth: 1),
            AXNode(role: "AXStaticText", value: "密码：hunter2", frame: CGRect(x: 110, y: 260, width: 200, height: 20), depth: 1),
        ],
        secureFieldFrames: [CGRect(x: 120, y: 350, width: 200, height: 20)]
    )

    static func surface(
        _ id: UUID, window: UInt32 = 7, frame: CGRect = Synth.window, coverage: CGRect? = nil, title: String? = "zsh — \(secret)",
        text: TextExtraction = .fresh(windowText), accessibility: AccessibilityExtraction = .fresh(windowAX), image: CapturedImage? = nil,
        app: String = "Terminal", bundle: String = "com.apple.Terminal", focused: Bool = true, zOrder: Int = 0
    ) -> CapturedSurface {
        Synth.windowSurface(
            id, window: window, frame: frame, coverage: coverage, title: title, text: text, accessibility: accessibility, image: image,
            app: app, bundle: bundle, focused: focused, zOrder: zOrder
        )
    }

    struct Frames: PerceptionReading {
        func events(after: Date, until: Date) async throws -> [PerceptionEvent] { [] }
        func frame(payloadRef: String, frameIndex: Int, maxHeight: Int) async -> FrameAvailability {
            payloadRef == "seg-expired.mp4" ? .expired : .available(Synth.picture(width: 1280, height: 800, seed: frameIndex))
        }
    }

    struct FixedRecognizer: TextRecognizer {
        func recognize(jpeg: Data) async throws -> OCRResult {
            OCRResult(lines: [
                OCRLine(text: "Reading list", confidence: 0.8, box: OCRBox(x: 0.05, y: 0.1, width: 0.5, height: 0.1)),
                OCRLine(text: "api_key = \(EquivalenceStream.secret)", confidence: 0.7, box: OCRBox(x: 0.05, y: 0.3, width: 0.9, height: 0.1)),
                OCRLine(text: "量子计算入门 password: hunter2", confidence: 0.6, box: OCRBox(x: 0.05, y: 0.5, width: 0.6, height: 0.1)),
            ])
        }
    }

    struct FixedClock: AmaiClock {
        func now() -> Date { Synth.at(1000) }
        func monotonicNanoseconds() -> UInt64 { 1 }
    }

    static func run(_ sink: some StreamSink) async throws {
        let uid = Synth.uid
        let display = Synth.display
        let pemScreen = OCRResult(lines: (["$ cat key.pem"] + pem.split(separator: "\n").map(String.init) + ["done"]).enumerated().map {
            OCRLine(text: $0.element, confidence: 0.9, box: OCRBox(x: 0, y: Double($0.offset) * 0.05, width: 0.5, height: 0.04))
        })
        try await sink.windows(Synth.batch(1, at: 0, trigger: CaptureTrigger(.click, detail: "pointer"), [
            surface(uid(101), image: CapturedImage(jpeg: Synth.picture(width: 400, height: 300, seed: 1), displayPixelHeight: 800)),
            CapturedSurface(id: uid(102), scope: .display, displayId: 1, appName: "Terminal", bundleId: "com.apple.Terminal", text: .fresh(pemScreen), rawRef: "seg1.mp4#0"),
            CapturedSurface(id: uid(103), scope: .app, appName: "Finder", bundleId: "com.apple.finder"),
            surface(uid(104), window: 11, title: "Budget", text: .skipped("budget"), accessibility: .unavailable("notTrusted"), focused: false, zOrder: 1),
            surface(uid(105), window: 12, title: nil, text: .failed, accessibility: .skipped("budget"), focused: false, zOrder: 2),
        ]))
        await sink.waitImages()

        let readerFrame = CGRect(x: 700, y: 100, width: 500, height: 400)
        let deferredA = DeferredRecognition.locate(
            reason: "deferred", rawRef: "seg2.mp4#4", coverage: CGRect(x: 700, y: 100, width: 500, height: 300),
            visibleRegion: [CGRect(x: 700, y: 100, width: 500, height: 150), CGRect(x: 700, y: 250, width: 200, height: 150)], display: display
        )!
        try await sink.windows(Synth.batch(2, at: 10, [
            surface(uid(201), image: CapturedImage(jpeg: Synth.picture(width: 400, height: 300, seed: 1), displayPixelHeight: 800)),
            surface(
                uid(202), window: 8, frame: readerFrame, coverage: CGRect(x: 700, y: 100, width: 500, height: 300), title: "Reading list",
                text: .deferred(deferredA),
                accessibility: .fresh(AXSnapshot(nodes: [AXNode(role: "AXStaticText", value: "Reading list", frame: CGRect(x: 710, y: 110, width: 100, height: 20), depth: 1)])),
                app: "Safari", bundle: "com.apple.Safari", focused: false, zOrder: 1
            ),
            surface(
                uid(203), window: 9, frame: CGRect(x: 0, y: 0, width: 800, height: 600), coverage: CGRect(x: 0, y: 0, width: 400, height: 600),
                title: "Login", accessibility: .fresh(AXSnapshot(nodes: [AXNode(role: "AXStaticText", value: "Sign in", depth: 1)], hasUnlocatedSecureField: true)),
                image: CapturedImage(jpeg: Synth.picture(width: 800, height: 1200, seed: 3), displayPixelHeight: 2160),
                app: "Safari", bundle: "com.apple.Safari", focused: false, zOrder: 2
            ),
            surface(
                uid(204), window: 10, title: "Notes", text: .fresh(OCRResult(lines: [OCRLine(text: "token=\(secret)", confidence: 0.9, box: nil)])),
                accessibility: .fresh(AXSnapshot(nodes: [AXNode(role: "AXStaticText", value: "Notes", depth: 1)], truncations: [.nodeLimit])),
                image: CapturedImage(jpeg: Synth.picture(width: 400, height: 300, seed: 4), displayPixelHeight: 800),
                app: "Notes", bundle: "com.apple.Notes", focused: false, zOrder: 3
            ),
            surface(
                uid(205), window: 13, frame: CGRect(x: 0, y: 0, width: 800, height: 600), coverage: CGRect(x: 0, y: 0, width: 800, height: 300),
                title: "Console", accessibility: .fresh(AXSnapshot(nodes: [], secureFieldFrames: [CGRect(x: 10, y: 100, width: 300, height: 30)])),
                image: CapturedImage(jpeg: Synth.picture(width: 1600, height: 600, seed: 5), displayPixelHeight: 2160),
                app: "Console", bundle: "com.apple.Console", focused: false, zOrder: 4
            ),
        ]))
        await sink.waitImages()

        let pemNodes = pem.split(separator: "\n").enumerated().map {
            AXNode(role: "AXStaticText", value: String($0.element), frame: CGRect(x: 110, y: 120 + $0.offset * 20, width: 300, height: 18), depth: 2)
        }
        let bigNode = String(repeating: "长文本 ", count: 60 * 1024 / 10)
        let hugeText = (0..<130).map { "line \($0) " + String(repeating: "lorem ipsum ", count: 350) }.joined(separator: "\n")
        try await sink.windows(Synth.batch(3, at: 20, trigger: CaptureTrigger(.timer), [
            surface(uid(301), text: .reused(windowText), accessibility: .reused(windowAX)),
            surface(
                uid(302), window: 14, title: "Keychain notes", text: .fresh(OCRResult(lines: [])),
                accessibility: .fresh(AXSnapshot(nodes: [AXNode(role: "AXTextArea", value: "notes", depth: 1)] + pemNodes)), focused: false, zOrder: 1
            ),
            surface(
                uid(303), window: 15, title: "Search", text: .fresh(OCRResult(lines: [OCRLine(text: "", confidence: 0.1)])),
                accessibility: .fresh(AXSnapshot(nodes: [AXNode(role: "AXSearchField", subrole: "AXSearchField", value: nil, depth: 1, isFocused: true)])),
                focused: false, zOrder: 2
            ),
            surface(
                uid(304), window: 16, title: "Log", text: .fresh(OCRResult(lines: hugeText.split(separator: "\n").map { OCRLine(text: String($0), confidence: 0.9) })),
                accessibility: .fresh(AXSnapshot(nodes: (0..<3).map { AXNode(role: "AXStaticText", value: "\($0) " + bigNode, depth: 1) })),
                focused: false, zOrder: 3
            ),
            surface(
                uid(305), window: 8, frame: readerFrame, coverage: CGRect(x: 700, y: 100, width: 500, height: 300), title: "Reading list",
                text: .deferred(DeferredRecognition(
                    reason: "deferred", rawRef: "seg2.mp4#5", region: deferredA.region, visibleParts: deferredA.visibleParts,
                    coverage: deferredA.coverage, sameAs: uid(202)
                )),
                accessibility: .skipped("budget"), app: "Safari", bundle: "com.apple.Safari", focused: false, zOrder: 4
            ),
            surface(
                uid(306), window: 17, frame: readerFrame, coverage: readerFrame, title: "Old", text: .deferred(DeferredRecognition(
                    reason: "backlog", rawRef: "seg-expired.mp4#1", region: OCRBox(x: 0.5, y: 0.1, width: 0.4, height: 0.5), coverage: readerFrame
                )),
                accessibility: .skipped("budget"), app: "Preview", bundle: "com.apple.Preview", focused: false, zOrder: 5
            ),
            surface(
                uid(307), window: 18, frame: readerFrame, coverage: readerFrame, title: "Vault", text: .deferred(DeferredRecognition(
                    reason: "deferred", rawRef: "seg2.mp4#6", region: OCRBox(x: 0.5, y: 0.1, width: 0.4, height: 0.5), coverage: readerFrame
                )),
                accessibility: .skipped("budget"), app: "Secrets", bundle: "com.example.secrets", focused: false, zOrder: 6
            ),
        ]))
        await sink.waitImages()

        // 重复的批次（同一个标识）、删除一个时间段之后落在其中的批次、只有跳过原因的批次。
        try await sink.windows(Synth.batch(1, at: 0, [surface(uid(901))]))
        await sink.waitImages()
        try await sink.erase(from: Synth.at(100), to: Synth.at(200))
        try await sink.windows(Synth.batch(4, at: 150, [surface(uid(401))]))
        try await sink.windows(Synth.batch(5, at: 30, trigger: CaptureTrigger(.timer), skip: "secureInput", []))
        // 没有 L4 检测器；脱敏失败。
        try await sink.unchecked(Synth.batch(6, at: 40, [surface(uid(601), window: 21, title: "Unchecked title")]))
        try await sink.failing(Synth.batch(7, at: 50, [
            surface(
                uid(701), window: 22, title: "POISON title",
                text: .fresh(OCRResult(lines: [OCRLine(text: "ok", confidence: 0.9), OCRLine(text: "POISON", confidence: 0.9)])),
                accessibility: .fresh(AXSnapshot(nodes: [AXNode(role: "AXStaticText", value: "POISON node", depth: 1)]))
            ),
            surface(uid(702), window: 23, title: "POISON only in the title", text: .fresh(OCRResult(lines: [OCRLine(text: "fine", confidence: 0.9)]))),
        ]))
        await sink.waitImages()

        // 事后识别：同一幅画面的两条一起补上并附上画面；帧已过期；按现在的规则已被排除。
        var options = DeferredRecognizer.Options()
        options.dutyCycle = 1
        let recognizer = DeferredRecognizer(
            dependencies: .init(
                reader: Frames(), ocr: FixedRecognizer(), sink: sink.recognitionSink, sealer: sink.sealer, clock: FixedClock(),
                isExcluded: { $0.bundleId == "com.example.secrets" }, storesImages: true
            ),
            options: options
        )
        for _ in 0..<3 { _ = await recognizer.runOnce() }
    }
}

struct HubSink: StreamSink {
    let outbox: Outbox
    let uploader: OutboxUploader
    let windowIngest: OutboxBatchIngest
    let uncheckedIngest: OutboxBatchIngest
    let failingIngest: OutboxBatchIngest
    let recognitions: OutboxRecognitionSink
    let readPath: HubReadPath

    init(directory: URL, hub: TestHub) throws {
        outbox = try Outbox(directory: directory)
        var upload = OutboxUploader.Options()
        upload.minBackoff = 0.05
        upload.maxBackoff = 0.2
        uploader = OutboxUploader(outbox: outbox, transport: HubIngestTransport(client: hub.client()), options: upload)
        windowIngest = OutboxBatchIngest(outbox: outbox)
        var textOnly = OutboxBatchIngest.Options()
        textOnly.storesImages = false
        uncheckedIngest = OutboxBatchIngest(outbox: outbox, sealer: Sealer(detector: nil), options: textOnly)
        failingIngest = OutboxBatchIngest(outbox: outbox, sealer: Sealer(redactor: FailingRedactor(failOn: "POISON")), options: textOnly)
        recognitions = OutboxRecognitionSink(outbox: outbox)
        readPath = hub.readPath()
    }

    func windows(_ batch: CaptureBatch) async throws { try await windowIngest.receive(batch) }
    func unchecked(_ batch: CaptureBatch) async throws { try await uncheckedIngest.receive(batch) }
    func failing(_ batch: CaptureBatch) async throws { try await failingIngest.receive(batch) }

    /// 进程内每一步都同步入库；经 Hub 时每一步之后把发件箱发完，两边的先后因此相同（例如重复的批次在原批次之后到）。
    func waitImages() async {
        await windowIngest.waitUntilIdle()
        _ = await uploader.drain()
    }

    func erase(from: Date, to: Date) async throws {
        let readPath = readPath
        _ = try await uploader.erase(from: from, to: to) { try await readPath.eraseRange(from: from, to: to) }
    }

    var recognitionSink: any RecognitionCompletionSink { recognitions }
    var sealer: Sealer { windowIngest.sealer }
}

/// 冻结的进程内参照：表的投影（`projection.json.gz`）与图像文件（`blobs/`，与主数据目录里的布局相同）。见 Fixtures 里的 README。
enum EquivalenceReference {
    static let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("Fixtures/host-ingest-equivalence", isDirectory: true)

    /// 表名 → 行（与 `Projection.read` 的格式相同）。`blob-files` 是 `ImageFiles.table` 的行。
    static func load() throws -> [String: [[String]]] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/gunzip")
        process.arguments = ["-c", directory.appendingPathComponent("projection.json.gz").path]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw TestHubError("cannot read the equivalence reference") }
        return withCurrentRules(shifted(try JSONDecoder().decode([String: [[String]]].self, from: data)))
    }

    /// 录制参照时 `Synth.base` 的值（2026-12-17 10:00 JST）。
    static let recordedBase: TimeInterval = 1_797_469_200

    /// 合成流的时间相对于运行那天（`Synth.base` 是三天前的上午十点），参照里的却是录制那天的：
    /// 参照里落在录制时间前后一周之内的时间值按两次 `Synth.base` 的差平移，其余的值不动。
    static func shifted(_ tables: [String: [[String]]]) -> [String: [[String]]] {
        let delta = Synth.base.timeIntervalSince1970 - recordedBase
        guard delta != 0 else { return tables }
        let window = (recordedBase - 7 * 86400)...(recordedBase + 7 * 86400)
        return tables.mapValues { rows in
            rows.map { row in
                row.map { value in
                    guard value.hasPrefix("r:"), let seconds = Double(value.dropFirst(2)), window.contains(seconds) else { return value }
                    return "r:" + String(format: "%.3f", seconds + delta)
                }
            }
        }
    }

    /// 参照里记着录制时的 L4 规则版本（`rules-2`）。之后的版本只增加了应用，合成流里没有它们：判定相同，写下的是现在的版本号。
    static func withCurrentRules(_ tables: [String: [[String]]]) -> [String: [[String]]] {
        let current = RuleCloudProhibitionDetector().version
        let renamed = ["t:rules-2": "t:\(current)", "t:auto:l4-rules-2": "t:auto:l4-\(current)"]
        return tables.mapValues { rows in rows.map { row in row.map { renamed[$0] ?? $0 } } }
    }
}

@Suite("Hub ingest: equivalence with the in-process path", .serialized, .enabled(if: GoHub.available, "needs go to build amai-hub"))
struct HubIngestEquivalenceTests {
    @Test("the synthetic capture stream writes, through the outbox to the hub, the rows the in-process path wrote")
    func sameRows() async throws {
        let dir = temporaryDirectory("equivalence")
        defer { try? FileManager.default.removeItem(at: dir) }
        let hub = try await TestHub.launch()
        defer { hub.cleanup() }
        let remote = try HubSink(directory: dir.appendingPathComponent("outbox"), hub: hub)
        try await EquivalenceStream.run(remote)
        _ = await remote.uploader.drain()
        #expect(try remote.outbox.counts().records == 0)
        #expect(try remote.outbox.counts().deadLetters == 0)
        hub.stop()

        let left = try EquivalenceReference.load()
        let right = try Projection.read(hub.dataDirectory)
        var differences: [String] = []
        var allowed: [String: Int] = [:]
        var compared = 0
        for table in Projection.tables {
            let a = left[table.name] ?? [], b = right[table.name] ?? []
            if a.count != b.count { differences.append("\(table.name): \(a.count) rows in-process, \(b.count) via the hub") }
            for (x, y) in zip(a, b) {
                compared += 1
                for (index, column) in table.columns.enumerated() where x[index] != y[index] {
                    if table.name == "capture", column == "origin" {
                        allowed["capture.origin \(x[index]) → \(y[index])", default: 0] += 1
                        continue
                    }
                    if table.name == "observation", column == "raw_ref", y[index] == "null" {
                        allowed["observation.raw_ref → null", default: 0] += 1
                        continue
                    }
                    differences.append("\(table.name)[\(x[0])].\(column): in-process \(x[index]), via the hub \(y[index])")
                }
            }
        }
        let images = try ImageFiles.compare(reference: left[ImageFiles.table.name] ?? [], in: EquivalenceReference.directory, hub: hub.dataDirectory)
        differences += images.differences
        #expect(differences.isEmpty, "\(differences.prefix(30).joined(separator: "\n"))")
        #expect(images.compared == (left["blob"] ?? []).count)
        if ProcessInfo.processInfo.environment["AMAI_PRINT_EQUIVALENCE"] == "1" {
            print("equivalence: compared \(compared) rows; allowed differences: \(allowed.sorted { $0.key < $1.key })")
            for table in Projection.tables { print("  \(table.name): \((left[table.name] ?? []).count) rows") }
        }
        // 比较本身没有失效：这份流应当写下相当数量的行，包括图像、补上的文字与墓碑。
        #expect(compared > 150)
        #expect((right["blob"] ?? []).count >= 3)
        #expect((right["tombstone"] ?? []).count == 1)
        #expect((right["observation"] ?? []).contains { $0[16] == "t:fresh" && $0[0] == "t:" + Synth.uid(202).uuidString })
        // 允许的差异确实出现了（说明它们被看到、而不是比较漏掉了）。
        #expect((left["observation"] ?? []).filter { $0[22] != "null" }.count >= 1)
        #expect(allowed["observation.raw_ref → null", default: 0] >= 1)
    }
}

/// 两边的图像文件按像素摘要（`blob.hash`）配对比较。
///
/// 两边各自编码同一幅已脱敏的画面（录制参照时进程内一次、经发件箱一次）。HEIC 编码不确定（硬件编码器建不起会话时退回软件编码器），
/// 所以字节相同时直接通过，不同时按解码后的像素比较（`DecodedImageComparison`）：尺寸相同、有损误差之内，
/// 并且任一边涂黑区域的内部在另一边也是黑的（两个方向各查一次）。每边记下的 `bytes` 必须是它自己文件的大小。
enum ImageFiles {
    static let table = Projection.Table(
        name: "blob-files", columns: ["hash", "path", "bytes"], sql: "SELECT hex(hash), path, bytes FROM blob ORDER BY hex(hash)"
    )

    /// `reference` 是参照的 `table` 行，文件在 `local/blobs/` 下。
    static func compare(reference left: [[String]], in local: URL, hub: URL) throws -> (compared: Int, differences: [String]) {
        let right = try Projection.read(hub, tables: [table])[table.name] ?? []
        guard left.count == right.count else { return (0, ["blob files: \(left.count) in-process, \(right.count) via the hub"]) }
        var differences: [String] = []
        for (x, y) in zip(left, right) {
            guard x[0] == y[0] else {
                differences.append("blob files: in-process \(x[0]), via the hub \(y[0])")
                continue
            }
            let a = try file(local, row: x, side: "in-process", differences: &differences)
            let b = try file(hub, row: y, side: "via the hub", differences: &differences)
            guard let a, let b, a != b else { continue }
            for problem in [
                DecodedImageComparison.problem(reference: a, candidate: b).map { "hub file against the in-process file: \($0)" },
                DecodedImageComparison.problem(reference: b, candidate: a).map { "in-process file against the hub file: \($0)" },
            ].compactMap({ $0 }) {
                differences.append("blob \(x[0]): \(problem)")
            }
        }
        return (left.count, differences)
    }

    /// 读出一行的图像文件，并核对记下的大小。
    static func file(_ directory: URL, row: [String], side: String, differences: inout [String]) throws -> Data? {
        let path = String(row[1].dropFirst(2))
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("blobs").appendingPathComponent(path)) else {
            differences.append("blob \(row[0]) \(side): file \(path) is missing")
            return nil
        }
        if row[2] != "i:\(data.count)" { differences.append("blob \(row[0]) \(side): bytes \(row[2]), file has \(data.count)") }
        return data
    }
}

/// 主数据库按表投影成与自增主键无关、可以逐行比较的值。只读，直接用 SQLite 的 C 接口。
enum Projection {
    struct Table {
        let name: String
        let columns: [String]
        let sql: String
    }

    static let tables: [Table] = [
        Table(
            name: "capture",
            columns: ["id", "wall_time", "mono_time", "trigger_kind", "trigger_detail", "idle_seconds", "key_idle_seconds", "skip_reason", "origin"],
            sql: "SELECT id, wall_time, mono_time, trigger_kind, trigger_detail, idle_seconds, key_idle_seconds, skip_reason, origin FROM capture ORDER BY id"
        ),
        Table(
            name: "context",
            columns: ["hash", "app_name", "bundle_id", "window_title", "app_level", "app_basis", "title_level", "title_basis", "cloud_check"],
            sql: "SELECT hex(hash), app_name, bundle_id, window_title, app_level, app_basis, title_level, title_basis, cloud_check FROM context ORDER BY hex(hash)"
        ),
        Table(
            name: "block",
            columns: ["context", "kind", "hash", "text", "x", "y", "w", "h", "confidence", "privacy_level", "privacy_basis", "cloud_check", "role"],
            sql: """
                SELECT hex(c.hash), b.kind, hex(b.hash), b.text, b.x, b.y, b.w, b.h, b.confidence, b.privacy_level, b.privacy_basis, b.cloud_check, b.role
                FROM block b JOIN context c ON c.id = b.context_id ORDER BY hex(c.hash), hex(b.hash), b.kind
                """
        ),
        Table(
            name: "content",
            columns: ["context", "kind", "hash", "block_count", "bytes", "layout_complete", "truncated", "redaction_count", "first_seen", "blocks"],
            sql: """
                SELECT hex(x.hash), c.kind, hex(c.hash), c.block_count, c.bytes, c.layout_complete, c.truncated, c.redaction_count, c.first_seen,
                       (SELECT group_concat(h, ',') FROM (SELECT hex(b.hash) AS h FROM content_block cb JOIN block b ON b.id = cb.block_id
                                                          WHERE cb.content_id = c.id ORDER BY cb.ordinal))
                FROM content c JOIN context x ON x.id = c.context_id ORDER BY hex(x.hash), c.kind, hex(c.hash)
                """
        ),
        Table(
            name: "observation",
            columns: [
                "id", "capture_id", "wall_time", "scope", "context", "display_id", "window_id", "x", "y", "w", "h", "z_order", "layer",
                "visible_fraction", "is_focused", "text_content", "ocr_state", "ax_content", "ax_state", "ax_focus_role", "ax_focus_ordinal",
                "image_state", "raw_ref", "redaction_version", "image", "image_withheld_reason",
            ],
            sql: """
                SELECT o.id, o.capture_id, o.wall_time, o.scope, hex(x.hash), o.display_id, o.window_id, o.x, o.y, o.w, o.h, o.z_order, o.layer,
                       o.visible_fraction, o.is_focused, t.kind || ':' || hex(t.hash), o.ocr_state, a.kind || ':' || hex(a.hash), o.ax_state,
                       o.ax_focus_role, o.ax_focus_ordinal, o.image_state, o.raw_ref, o.redaction_version, hex(bl.hash),
                       o.image_withheld_reason
                FROM observation o JOIN context x ON x.id = o.context_id
                LEFT JOIN content t ON t.id = o.text_content_id LEFT JOIN content a ON a.id = o.ax_content_id
                LEFT JOIN blob bl ON bl.id = o.image_blob_id
                ORDER BY o.id
                """
        ),
        Table(
            name: "blob",
            // 文件大小不在这里比较：同一幅画面两边各编码一次，字节可能不同（见 `ImageFiles`）。
            columns: ["hash", "width", "height", "format", "redaction_state", "redaction_version", "redaction_regions", "first_seen", "references"],
            sql: """
                SELECT hex(hash), width, height, format, redaction_state, redaction_version, redaction_regions, first_seen,
                       (SELECT COUNT(*) FROM observation o WHERE o.image_blob_id = blob.id)
                FROM blob ORDER BY hex(hash)
                """
        ),
        Table(name: "deferred_ocr", columns: ["observation_id", "reason"], sql: "SELECT observation_id, reason FROM deferred_ocr ORDER BY observation_id"),
        Table(name: "tombstone", columns: ["start_time", "end_time"], sql: "SELECT start_time, end_time FROM tombstone ORDER BY start_time"),
    ]

    static func read(_ directory: URL, tables: [Table] = tables) throws -> [String: [[String]]] {
        // 主数据库的文件名（Go 的 store.DatabaseFileName；进程内的存储层用的是同一个名字）。
        let file = directory.appendingPathComponent("amai.sqlite").path
        guard FileManager.default.fileExists(atPath: file) else {
            throw TestHubError("no database in \(directory.path): \((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])")
        }
        var handle: OpaquePointer?
        // 读写方式打开（只执行 SELECT）：WAL 库在只读连接下需要现成的 -shm，停掉的 Hub 不一定留下它。
        guard sqlite3_open_v2(file, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let db = handle else {
            throw TestHubError("cannot open \(file)")
        }
        defer { sqlite3_close(db) }
        var out: [String: [[String]]] = [:]
        for table in tables {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, table.sql, -1, &statement, nil) == SQLITE_OK, let statement else {
                throw TestHubError("\(String(cString: sqlite3_errmsg(db))) in \(table.name)")
            }
            defer { sqlite3_finalize(statement) }
            var rows: [[String]] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                rows.append((0..<sqlite3_column_count(statement)).map { column in
                    switch sqlite3_column_type(statement, column) {
                    case SQLITE_INTEGER: "i:\(sqlite3_column_int64(statement, column))"
                    // 时间等浮点：取到毫秒（允许的差异）。
                    case SQLITE_FLOAT: "r:" + String(format: "%.3f", sqlite3_column_double(statement, column))
                    case SQLITE_TEXT: "t:" + String(cString: sqlite3_column_text(statement, column))
                    case SQLITE_NULL: "null"
                    default: "?"
                    }
                })
            }
            out[table.name] = rows
        }
        return out
    }
}
