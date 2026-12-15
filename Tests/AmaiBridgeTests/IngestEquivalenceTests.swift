import AmaiCore
import AmaiStore
import CoreGraphics
import CryptoKit
import Foundation
import SQLite3
import Testing
@testable import AmaiBridge
import AmaiSealing

/// 入库路径的等价性（host-client-architecture §8.3 阶段 1 的 1.5、1.6）：把脱敏与 L4 判定从 Bridge 挪到入库之前、
/// 把事后识别挪到设备侧之后，写进主数据库的内容必须与挪动之前**完全相同**。
///
/// 做法：同一份合成批次流（文字、辅助功能、图像、事后识别、重复、墓碑、没有检测器、脱敏失败、旧缓冲供数的图像）
/// 经正式的入库路径写进一个新库，逐表导出所有行（含自增主键：插入顺序是确定的），图像文件按字节的 SHA-256 比较，
/// 与改动之前录下的 `Fixtures/ingest-equivalence.json` 逐项比较。各环节的统计数字也一并比较。
///
/// 录制（只在改动之前的提交上做过一次）：`AMAI_RECORD_INGEST_FIXTURE=1 swift test --build-system native --filter IngestEquivalence`。
@Suite("Ingest equivalence", .serialized)
struct IngestEquivalenceTests {
    static let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("Fixtures/ingest-equivalence.json")

    @Test("the synthetic batch stream writes exactly the recorded rows and image files")
    func storeContentsMatchTheRecording() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let statistics = try await IngestScenario.run(in: dir)
        let dump = try DatabaseDump.read(directory: dir)
        var current = dump
        current["statistics"] = statistics
        current["os"] = ProcessInfo.processInfo.operatingSystemVersionString

        if ProcessInfo.processInfo.environment["AMAI_RECORD_INGEST_FIXTURE"] == "1" {
            try FileManager.default.createDirectory(at: Self.fixture.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONSerialization.data(withJSONObject: current, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: Self.fixture)
            return
        }
        let recorded = try #require(
            try JSONSerialization.jsonObject(with: Data(contentsOf: Self.fixture)) as? [String: Any], "fixture missing"
        )
        // 图像文件的字节取决于系统的 HEIC 编码器。录制时的系统版本与现在不同时，图像的字节与大小不比较（只比较其余一切）。
        let sameOS = (recorded["os"] as? String) == (current["os"] as? String)
        var differences: [String] = []
        // 统计是值的文字描述；类型换了所在模块（如 `ImageWithheldReason` 从 AmaiStore 移到 AmaiCore）时描述里的模块名会变，比较时去掉。
        func normalized(_ text: String?) -> String? {
            text.map { $0.replacingOccurrences(of: #"\bAmai[A-Za-z]+\."#, with: "", options: .regularExpression) }
        }
        let recordedStats = recorded["statistics"] as? [String: String] ?? [:]
        for key in Set(recordedStats.keys).union(statistics.keys).sorted() where normalized(recordedStats[key]) != normalized(statistics[key]) {
            differences.append("statistics.\(key): recorded \(recordedStats[key] ?? "nil"), now \(statistics[key] ?? "nil")")
        }
        let recordedTables = recorded["tables"] as? [String: [String: Any]] ?? [:]
        let currentTables = dump["tables"] as? [String: [String: Any]] ?? [:]
        #expect(Set(recordedTables.keys) == Set(currentTables.keys))
        var comparedRows = 0
        for name in recordedTables.keys.sorted() {
            guard let a = recordedTables[name], let b = currentTables[name] else { continue }
            let columns = a["columns"] as? [String] ?? []
            if columns != (b["columns"] as? [String] ?? []) {
                differences.append("\(name): columns differ")
                continue
            }
            let left = a["rows"] as? [[Any]] ?? [], right = b["rows"] as? [[Any]] ?? []
            if left.count != right.count { differences.append("\(name): \(left.count) rows recorded, \(right.count) now") }
            for (index, (x, y)) in zip(left, right).enumerated() {
                comparedRows += 1
                for (column, (u, v)) in zip(columns, zip(x, y)) {
                    if !sameOS, name == "blob", ["bytes", "path"].contains(column) { continue }
                    let s = DatabaseDump.describe(u), t = DatabaseDump.describe(v)
                    if s != t { differences.append("\(name)[\(index)].\(column): recorded \(s), now \(t)") }
                }
            }
        }
        #expect(differences.isEmpty, "\(differences.prefix(20).joined(separator: "\n"))")
        // 防止比较本身失效：这份批次流应当写下相当数量的行与图像。
        #expect(comparedRows > 200)
        #expect((recordedTables["blob"]?["rows"] as? [[Any]])?.count ?? 0 >= 3)
    }
}

/// 合成批次流。所有标识与时间都是固定的，内容全是虚构的。
enum IngestScenario {
    static let secret = "sk-ant-api03-AbCdEfGhIjKlMnOpQrStUvWxYz0123456789abcd"
    static let github = "ghp_" + "Zq8Lm2Nx4Bv6Cr0Tw9Ye1Uf3Ig5Ho7Jp2Ka4"
    static let pem = "-----BEGIN PRIVATE KEY-----\nMIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC7\n-----END PRIVATE KEY-----"
    static let window7 = CGRect(x: 100, y: 100, width: 400, height: 300)
    static let display = CGRect(x: 0, y: 0, width: 1280, height: 800)

    static func uid(_ n: Int) -> UUID { UUID(uuidString: String(format: "00000000-0000-7000-8000-%012d", n))! }

    /// 一张有条纹的合成画面：涂黑与缩放都会改变像素。
    static func picture(width: Int, height: Int, seed: Int) -> Data {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        for row in 0..<16 {
            context.setFillColor(
                red: CGFloat((row * 37 + seed * 11) % 255) / 255, green: CGFloat((row * 91 + seed * 7) % 255) / 255, blue: 0.5, alpha: 1
            )
            context.fill(CGRect(x: 0, y: row * height / 16, width: width, height: height / 16 + 1))
        }
        return ImageCodec.jpeg(context.makeImage()!, quality: 0.9)!
    }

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

    static func windowSurface(
        _ id: UUID, window: UInt32 = 7, frame: CGRect = window7, coverage: CGRect? = nil, title: String? = "zsh — \(secret)",
        text: TextExtraction = .fresh(windowText), accessibility: AccessibilityExtraction = .fresh(windowAX),
        image: CapturedImage? = nil, app: String = "Terminal", bundle: String = "com.apple.Terminal",
        focused: Bool = true, zOrder: Int = 0, visible: Double = 1
    ) -> CapturedSurface {
        let coverage = coverage ?? frame
        return CapturedSurface(
            id: id, scope: .window, displayId: 1, windowId: window, appName: app, bundleId: bundle, windowTitle: title,
            isFocused: focused, text: text,
            window: WindowSurface(
                pid: 42, frame: frame, layer: 0, zOrder: zOrder, visibleRegion: [coverage], visibleFraction: visible,
                imageState: .changed, imageCoverage: coverage
            ),
            accessibility: accessibility, image: image
        )
    }

    static func batch(
        _ n: Int, at seconds: TimeInterval, trigger: CaptureTrigger = CaptureTrigger(.click, detail: "pointer"),
        skip: String? = nil, _ surfaces: [CapturedSurface]
    ) -> CaptureBatch {
        CaptureBatch(
            id: uid(n), wallTime: at(seconds), monoTime: UInt64(seconds * 1e9) + 7, trigger: trigger,
            idleSeconds: 2.5, skipReason: skip, surfaces: surfaces,
            displays: [CapturedDisplay(displayId: 1, bounds: display, pixelWidth: 2560, pixelHeight: 1600)],
            excludedWindowCount: 1, keyIdleSeconds: 1.25
        )
    }

    /// 事后识别用：整屏画面按 `分段#帧号` 给出；`seg-expired` 的帧已过期。
    struct Frames: PerceptionReading {
        func events(after: Date, until: Date) async throws -> [PerceptionEvent] { [] }
        func frame(payloadRef: String, frameIndex: Int, maxHeight: Int) async -> FrameAvailability {
            payloadRef == "seg-expired.mp4" ? .expired : .available(IngestScenario.picture(width: 1280, height: 800, seed: frameIndex))
        }
    }

    /// 事后识别的识别器：固定的文字（坐标相对裁出的画面），其中一行是密钥。
    struct FixedRecognizer: TextRecognizer {
        func recognize(jpeg: Data) async throws -> OCRResult {
            OCRResult(lines: [
                OCRLine(text: "Reading list", confidence: 0.8, box: OCRBox(x: 0.05, y: 0.1, width: 0.5, height: 0.1)),
                OCRLine(text: "api_key = \(IngestScenario.secret)", confidence: 0.7, box: OCRBox(x: 0.05, y: 0.3, width: 0.9, height: 0.1)),
                OCRLine(text: "量子计算入门 password: hunter2", confidence: 0.6, box: OCRBox(x: 0.05, y: 0.5, width: 0.6, height: 0.1)),
            ])
        }
    }

    struct FixedClock: AmaiClock {
        func now() -> Date { at(1000) }
        func monotonicNanoseconds() -> UInt64 { 1 }
    }

    /// 跑一遍批次流，返回各环节的统计（字符串，便于逐项比较）。
    static func run(in dir: URL) async throws -> [String: String] {
        let store = try AmaiDatabase(directory: dir)
        var stats: [String: String] = [:]
        let bridge = ObservationBridge(store: store, origin: ObservationBridge.batchOrigin)
        var options = WindowBatchIngest.Options()
        options.storesImages = true
        let windows = WindowBatchIngest(bridge: bridge, options: options)

        // 1. 一批五个面：带图像与密码框的窗口、整屏（PEM 跨行）、只有应用、跳过识别、识别失败。
        let pemScreen = OCRResult(lines: (["$ cat key.pem"] + pem.split(separator: "\n").map(String.init) + ["done"]).enumerated().map {
            OCRLine(text: $0.element, confidence: 0.9, box: OCRBox(x: 0, y: Double($0.offset) * 0.05, width: 0.5, height: 0.04))
        })
        try await windows.receive(batch(1, at: 0, [
            windowSurface(uid(101), image: CapturedImage(jpeg: picture(width: 400, height: 300, seed: 1), displayPixelHeight: 800)),
            CapturedSurface(
                id: uid(102), scope: .display, displayId: 1, appName: "Terminal", bundleId: "com.apple.Terminal",
                text: .fresh(pemScreen), rawRef: "seg1.mp4#0"
            ),
            CapturedSurface(id: uid(103), scope: .app, appName: "Finder", bundleId: "com.apple.finder"),
            windowSurface(uid(104), window: 11, title: "Budget", text: .skipped("budget"), accessibility: .unavailable("notTrusted"), focused: false, zOrder: 1, visible: 0.4),
            windowSurface(uid(105), window: 12, title: nil, text: .failed, accessibility: .skipped("budget"), focused: false, zOrder: 2, visible: 0.1),
        ]))
        await windows.waitUntilIdle()

        // 2. 同一个窗口同一幅画面（同屏去重复用）、待事后识别的窗口、缩小存储且密码框无位置、密钥行没有坐标且辅助功能没读完。
        let readerFrame = CGRect(x: 700, y: 100, width: 500, height: 400)
        let deferredA = DeferredRecognition.locate(
            reason: "deferred", rawRef: "seg2.mp4#4", coverage: CGRect(x: 700, y: 100, width: 500, height: 300),
            visibleRegion: [CGRect(x: 700, y: 100, width: 500, height: 150), CGRect(x: 700, y: 250, width: 200, height: 150)], display: display
        )!
        try await windows.receive(batch(2, at: 10, [
            windowSurface(uid(201), image: CapturedImage(jpeg: picture(width: 400, height: 300, seed: 1), displayPixelHeight: 800)),
            windowSurface(
                uid(202), window: 8, frame: readerFrame, coverage: CGRect(x: 700, y: 100, width: 500, height: 300), title: "Reading list",
                text: .deferred(deferredA),
                accessibility: .fresh(AXSnapshot(nodes: [AXNode(role: "AXStaticText", value: "Reading list", frame: CGRect(x: 710, y: 110, width: 100, height: 20), depth: 1)])),
                app: "Safari", bundle: "com.apple.Safari", focused: false, zOrder: 1
            ),
            windowSurface(
                uid(203), window: 9, frame: CGRect(x: 0, y: 0, width: 800, height: 600), coverage: CGRect(x: 0, y: 0, width: 400, height: 600),
                title: "Login", text: .fresh(windowText),
                accessibility: .fresh(AXSnapshot(nodes: [AXNode(role: "AXStaticText", value: "Sign in", depth: 1)], hasUnlocatedSecureField: true)),
                image: CapturedImage(jpeg: picture(width: 800, height: 1200, seed: 3), displayPixelHeight: 2160),
                app: "Safari", bundle: "com.apple.Safari", focused: false, zOrder: 2
            ),
            windowSurface(
                uid(204), window: 10, title: "Notes", text: .fresh(OCRResult(lines: [OCRLine(text: "token=\(secret)", confidence: 0.9, box: nil)])),
                accessibility: .fresh(AXSnapshot(nodes: [AXNode(role: "AXStaticText", value: "Notes", depth: 1)], truncations: [.nodeLimit])),
                image: CapturedImage(jpeg: picture(width: 400, height: 300, seed: 4), displayPixelHeight: 800),
                app: "Notes", bundle: "com.apple.Notes", focused: false, zOrder: 3
            ),
            // 画面缩小存储、密码框位置已知、窗口一部分在可见范围之外（画布涂黑）。
            windowSurface(
                uid(205), window: 13, frame: CGRect(x: 0, y: 0, width: 800, height: 600), coverage: CGRect(x: 0, y: 0, width: 800, height: 300),
                title: "Console", text: .fresh(windowText),
                accessibility: .fresh(AXSnapshot(nodes: [], secureFieldFrames: [CGRect(x: 10, y: 100, width: 300, height: 30)])),
                image: CapturedImage(jpeg: picture(width: 1600, height: 600, seed: 5), displayPixelHeight: 2160),
                app: "Console", bundle: "com.apple.Console", focused: false, zOrder: 4
            ),
        ]))
        await windows.waitUntilIdle()

        // 3. 沿用上一次的文字与辅助功能、跨节点的 PEM（逐节点与整段的脱敏结果不同）、只有焦点的空输入框、超长内容（截断）、
        //    同一个窗口画面没变的待识别（sameAs）、帧已过期的待识别、按现在的规则已被排除的待识别。
        let pemNodes = pem.split(separator: "\n").enumerated().map {
            AXNode(role: "AXStaticText", value: String($0.element), frame: CGRect(x: 110, y: 120 + $0.offset * 20, width: 300, height: 18), depth: 2)
        }
        let bigNode = String(repeating: "长文本 ", count: 60 * 1024 / 10)
        let hugeText = (0..<130).map { "line \($0) " + String(repeating: "lorem ipsum ", count: 350) }.joined(separator: "\n")
        try await windows.receive(batch(3, at: 20, trigger: CaptureTrigger(.timer), [
            windowSurface(uid(301), text: .reused(windowText), accessibility: .reused(windowAX)),
            windowSurface(
                uid(302), window: 14, title: "Keychain notes", text: .fresh(OCRResult(lines: [])),
                accessibility: .fresh(AXSnapshot(nodes: [AXNode(role: "AXTextArea", value: "notes", depth: 1)] + pemNodes)),
                focused: false, zOrder: 1
            ),
            windowSurface(
                uid(303), window: 15, title: "Search", text: .fresh(OCRResult(lines: [OCRLine(text: "", confidence: 0.1)])),
                accessibility: .fresh(AXSnapshot(nodes: [AXNode(role: "AXSearchField", subrole: "AXSearchField", value: nil, depth: 1, isFocused: true)])),
                focused: false, zOrder: 2
            ),
            windowSurface(
                uid(304), window: 16, title: "Log", text: .fresh(OCRResult(lines: hugeText.split(separator: "\n").map { OCRLine(text: String($0), confidence: 0.9) })),
                accessibility: .fresh(AXSnapshot(nodes: (0..<3).map { AXNode(role: "AXStaticText", value: "\($0) " + bigNode, depth: 1) })),
                focused: false, zOrder: 3
            ),
            windowSurface(
                uid(305), window: 8, frame: readerFrame, coverage: CGRect(x: 700, y: 100, width: 500, height: 300), title: "Reading list",
                text: .deferred(DeferredRecognition(
                    reason: "deferred", rawRef: "seg2.mp4#5", region: deferredA.region, visibleParts: deferredA.visibleParts,
                    coverage: deferredA.coverage, sameAs: uid(202)
                )),
                accessibility: .skipped("budget"), app: "Safari", bundle: "com.apple.Safari", focused: false, zOrder: 4
            ),
            windowSurface(
                uid(306), window: 17, frame: readerFrame, coverage: readerFrame, title: "Old", text: .deferred(DeferredRecognition(
                    reason: "backlog", rawRef: "seg-expired.mp4#1", region: OCRBox(x: 0.5, y: 0.1, width: 0.4, height: 0.5), coverage: readerFrame
                )),
                accessibility: .skipped("budget"), app: "Preview", bundle: "com.apple.Preview", focused: false, zOrder: 5
            ),
            windowSurface(
                uid(307), window: 18, frame: readerFrame, coverage: readerFrame, title: "Vault", text: .deferred(DeferredRecognition(
                    reason: "deferred", rawRef: "seg2.mp4#6", region: OCRBox(x: 0.5, y: 0.1, width: 0.4, height: 0.5), coverage: readerFrame
                )),
                accessibility: .skipped("budget"), app: "Secrets", bundle: "com.example.secrets", focused: false, zOrder: 6
            ),
        ]))
        await windows.waitUntilIdle()

        // 待事后识别的记录（事后识别完成后它们会被删掉，所以在这里记下）。
        let pending = try DatabaseDump.read(directory: dir)["tables"] as? [String: Any]
        let pendingRows = (pending?["deferred_ocr"] as? [String: Any])?["rows"] as? [[Any]] ?? []
        stats["deferred_ocr.pending"] = pendingRows.map { $0.map(DatabaseDump.describe).joined(separator: ",") }.joined(separator: " | ")

        // 4. 重复的批次（同一个标识）、落在已删除时间段内的批次、只有跳过原因的批次。
        stats["duplicate"] = "\(try await bridge.ingest(batch(1, at: 0, [windowSurface(uid(901))])))"
        _ = try await store.erase(from: at(100), to: at(200), now: at(1000))
        stats["tombstoned"] = "\(try await bridge.ingest(batch(4, at: 150, [windowSurface(uid(401))])))"
        stats["skip"] = "\(try await bridge.ingest(batch(5, at: 30, trigger: CaptureTrigger(.timer), skip: "secureInput", [])))"

        // 5. 没有 L4 检测器：全部按"没检测过"保存。
        let unchecked = ObservationBridge(store: store, detector: nil, origin: "unchecked")
        stats["unchecked"] = "\(try await unchecked.ingest(batch(6, at: 40, [windowSurface(uid(601), window: 21, title: "Unchecked title")])))"

        // 6. 脱敏失败：标题、文字、辅助功能各自不保存。
        let failing = ObservationBridge(store: store, redactor: FailingRedactor(failOn: "POISON"), origin: "failing")
        let failingOutcome = try await failing.ingest(batch(7, at: 50, [
            windowSurface(
                uid(701), window: 22, title: "POISON title",
                text: .fresh(OCRResult(lines: [OCRLine(text: "ok", confidence: 0.9), OCRLine(text: "POISON", confidence: 0.9)])),
                accessibility: .fresh(AXSnapshot(nodes: [AXNode(role: "AXStaticText", value: "POISON node", depth: 1)]))
            ),
            windowSurface(uid(702), window: 23, title: "POISON only in the title", text: .fresh(OCRResult(lines: [OCRLine(text: "fine", confidence: 0.9)]))),
        ]))
        stats["failing"] = "\(failingOutcome)"

        // 7. 旧原始缓冲供数的路径：整屏的面入库，再附上那一帧画面（按它自己的识别结果永久脱敏）；解不开的画面记为 withheld。
        let legacy = ObservationBridge(store: store, origin: LegacySpoolFeeder.origin)
        let screenText = OCRResult(lines: [
            OCRLine(text: "Dashboard", confidence: 0.9, box: OCRBox(x: 0.1, y: 0.1, width: 0.3, height: 0.05)),
            OCRLine(text: "AWS_SECRET_ACCESS_KEY=wJalrXUtnFEMIK7MDENGbPxRfiCYEXAMPLEKEYab", confidence: 0.9, box: OCRBox(x: 0.1, y: 0.3, width: 0.7, height: 0.05)),
        ])
        try await legacy.ingest(batch(8, at: 60, [
            CapturedSurface(id: uid(801), scope: .display, displayId: 1, appName: "Safari", bundleId: "com.apple.Safari", text: .fresh(screenText), rawRef: "seg8.mp4#0"),
            CapturedSurface(id: uid(802), scope: .display, displayId: 2, appName: "Safari", bundleId: "com.apple.Safari", text: .fresh(screenText), rawRef: "seg8.mp4#1"),
        ]))
        stats["legacyImage"] = "\(try await legacy.storeImage(jpeg: picture(width: 1280, height: 800, seed: 8), text: screenText, observationId: uid(801).uuidString))"
        stats["legacyImageUnreadable"] = "\(try await legacy.storeImage(jpeg: Data("not an image".utf8), text: screenText, observationId: uid(802).uuidString))"

        // 8. 事后识别：同一幅画面的两条一起补上并附上画面；帧已过期；按现在的规则已被排除。
        var deferredOptions = DeferredRecognizer.Options()
        deferredOptions.dutyCycle = 1
        let recognizer = DeferredRecognizer(
            dependencies: .init(
                reader: Frames(), ocr: FixedRecognizer(), sink: bridge, sealer: bridge.sealer, clock: FixedClock(),
                isExcluded: { $0.bundleId == "com.example.secrets" }, storesImages: true
            ),
            options: deferredOptions
        )
        var deferredReports: [String] = []
        for _ in 0..<3 {
            let report = await recognizer.runOnce()
            deferredReports.append("\(report)")
        }
        stats["deferred"] = deferredReports.joined(separator: " | ")

        stats["bridge"] = "\(await bridge.statistics)"
        stats["unchecked.bridge"] = "\(await unchecked.statistics)"
        stats["failing.bridge"] = "\(await failing.statistics)"
        stats["legacy.bridge"] = "\(await legacy.statistics)"
        stats["windows"] = "\(await windows.statistics)"
        return stats
    }
}

struct DumpError: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

/// 把主数据库逐表导出成可比较的值。只读；直接用 SQLite 的 C 接口，不经过存储层。
enum DatabaseDump {
    /// 文字超过这个长度时只记 SHA-256 与长度（超长内容的截断另有断言覆盖）。
    static let inlineLimit = 200

    static func read(directory: URL) throws -> [String: Any] {
        let fm = FileManager.default
        let file = try #require(try fm.contentsOfDirectory(atPath: directory.path).first { $0.hasSuffix(".sqlite") })
        var handle: OpaquePointer?
        guard sqlite3_open_v2(directory.appendingPathComponent(file).path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db = handle else {
            throw CocoaError(.fileReadUnknown)
        }
        defer { sqlite3_close(db) }
        let master = try query(db, "SELECT name, sql FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name")
        let virtual = master.compactMap { row -> String? in
            guard let name = row[0] as? String, let sql = row[1] as? String, sql.hasPrefix("CREATE VIRTUAL TABLE") else { return nil }
            return name
        }
        var tables: [String: Any] = [:]
        for row in master {
            guard let name = row[0] as? String else { continue }
            // 全文索引的内部表由虚表本身的内容决定。
            if virtual.contains(where: { name.hasPrefix($0 + "_") }) { continue }
            let isVirtual = virtual.contains(name)
            let columns = try query(db, "SELECT name FROM pragma_table_info('\(name)')").compactMap { $0[0] as? String }
            // WITHOUT ROWID 的表按全部列排序。
            let withoutRowid = (row[1] as? String)?.uppercased().contains("WITHOUT ROWID") == true
            let order = withoutRowid ? (1...max(1, columns.count)).map(String.init).joined(separator: ", ") : "rowid"
            let rows = try query(db, isVirtual ? "SELECT rowid, * FROM \"\(name)\" ORDER BY rowid" : "SELECT * FROM \"\(name)\" ORDER BY \(order)")
            let pathColumn = columns.firstIndex(of: "path")
            let rendered = rows.map { values -> [Any] in
                values.enumerated().map { index, value -> Any in
                    if ["blob", "blob_trash"].contains(name), index == (isVirtual ? 1 : 0) + (pathColumn ?? -100), let path = value as? String {
                        return fileDigest(directory.appendingPathComponent("blobs").appendingPathComponent(path))
                    }
                    return describe(value)
                }
            }
            tables[name] = ["columns": (isVirtual ? ["rowid"] : []) + columns, "rows": rendered]
        }
        // 图像目录里的文件个数（孤儿文件也算）。
        let blobs = directory.appendingPathComponent("blobs")
        let files = (fm.enumerator(at: blobs, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? [])
            .filter { $0.pathExtension == "heic" }
        tables["~image-files"] = ["columns": ["count"], "rows": [[describe(Int64(files.count))]]]
        return ["tables": tables]
    }

    static func fileDigest(_ url: URL) -> String {
        guard let data = try? Data(contentsOf: url) else { return "file:missing" }
        return "file:\(SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()):\(data.count)"
    }

    static func describe(_ value: Any) -> String {
        switch value {
        case let s as String:
            if s.hasPrefix("file:") || s.hasPrefix("t:") || s.hasPrefix("i:") || s.hasPrefix("r:") || s.hasPrefix("b:") || s == "null" { return s }
            if s.count > inlineLimit {
                return "t#\(SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()):\(s.utf8.count)"
            }
            return "t:" + s
        case let i as Int64: return "i:\(i)"
        case let d as Double: return "r:" + String(format: "%.17g", d)
        case let b as Data: return "b:" + b.map { String(format: "%02x", $0) }.joined()
        case is NSNull: return "null"
        default: return "?\(value)"
        }
    }

    static func query(_ db: OpaquePointer, _ sql: String) throws -> [[Any]] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw DumpError(message: "\(String(cString: sqlite3_errmsg(db))) in \(sql)")
        }
        defer { sqlite3_finalize(statement) }
        var rows: [[Any]] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            var row: [Any] = []
            for column in 0..<sqlite3_column_count(statement) {
                switch sqlite3_column_type(statement, column) {
                case SQLITE_INTEGER: row.append(sqlite3_column_int64(statement, column))
                case SQLITE_FLOAT: row.append(sqlite3_column_double(statement, column))
                case SQLITE_TEXT: row.append(String(cString: sqlite3_column_text(statement, column)))
                case SQLITE_BLOB:
                    let count = Int(sqlite3_column_bytes(statement, column))
                    row.append(count == 0 ? Data() : Data(bytes: sqlite3_column_blob(statement, column), count: count))
                default: row.append(NSNull())
                }
            }
            rows.append(row)
        }
        return rows
    }
}
