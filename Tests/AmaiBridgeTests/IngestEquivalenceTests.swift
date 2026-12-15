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
/// 经正式的入库路径写进一个新库，逐表导出所有行（含自增主键：插入顺序是确定的），图像文件按字节的 SHA-256 比较
/// （字节不同时按解码后的像素与遮挡区域比较，见 `storeContentsMatchTheRecording` 里的说明），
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
        // 图像文件的字节不是确定的：ImageIO 的 HEIC 编码走 VideoToolbox，硬件编码器（AVE）建不起会话时退回软件编码器
        // （VCPHEVC），两者各自确定、但输出不同（机器负载高、媒体引擎被占用时发生）。所以文件字节不同时，改为比较解码后的像素：
        // `blob.hash`（脱敏之后、编码之前的像素摘要）仍然逐字节比较，它证明送进编码器的像素与录制时完全相同；
        // 文件本身与录制时的那份（`Fixtures/ingest-equivalence-images/<录制的 SHA-256>.heic`）解码后必须尺寸相同、
        // 像素在有损编码的误差之内，并且录制图里涂黑的区域在这份里仍是黑的（`DecodedImageComparison`）。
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
                var imageChecked = false
                for (column, (u, v)) in zip(columns, zip(x, y)) {
                    let s = DatabaseDump.describe(u), t = DatabaseDump.describe(v)
                    if s == t { continue }
                    if name == "blob", ["bytes", "path"].contains(column) {
                        // 文件不同：按解码后的像素比较一次（路径与大小两列共用这一次的结论）。
                        if !imageChecked, let problem = Self.imageProblem(recordedRow: x, currentRow: y, columns: columns, directory: dir) {
                            differences.append("blob[\(index)]: \(problem)")
                        }
                        imageChecked = true
                        continue
                    }
                    differences.append("\(name)[\(index)].\(column): recorded \(s), now \(t)")
                }
            }
        }
        #expect(differences.isEmpty, "\(differences.prefix(20).joined(separator: "\n"))")
        // 防止比较本身失效：这份批次流应当写下相当数量的行与图像。
        #expect(comparedRows > 200)
        #expect((recordedTables["blob"]?["rows"] as? [[Any]])?.count ?? 0 >= 3)
    }

    static let referenceImages = fixture.deletingLastPathComponent().appendingPathComponent("ingest-equivalence-images")

    /// 一行图像的文件与录制时不同：录制时的那份文件（按录制的字节摘要找）与这次写下的文件解码后比较。nil 表示等价。
    static func imageProblem(recordedRow: [Any], currentRow: [Any], columns: [String], directory: URL) -> String? {
        guard let pathIndex = columns.firstIndex(of: "path"), let idIndex = columns.firstIndex(of: "id"),
              let recordedPath = recordedRow[pathIndex] as? String, recordedPath.hasPrefix("file:"),
              let id = currentRow[idIndex] as? Int64
        else { return "unexpected blob row shape" }
        let digest = recordedPath.split(separator: ":")[1]
        guard let reference = try? Data(contentsOf: referenceImages.appendingPathComponent("\(digest).heic")) else {
            return "no reference image for recorded file \(digest)"
        }
        guard let db = try? DatabaseDump.open(directory),
              let path = (try? DatabaseDump.query(db, "SELECT path FROM blob WHERE id = \(id)"))?.first?.first as? String
        else { return "blob \(id) has no path" }
        defer { sqlite3_close(db) }
        guard let current = try? Data(contentsOf: directory.appendingPathComponent("blobs").appendingPathComponent(path)) else {
            return "image file of blob \(id) is missing"
        }
        return DecodedImageComparison.problem(reference: reference, candidate: current).map { "image file differs from the recording: \($0)" }
    }

    @Test("the reference images are the recorded files byte for byte")
    func referenceImagesAreTheRecording() throws {
        let recorded = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: Self.fixture)) as? [String: Any])
        let rows = try #require(((recorded["tables"] as? [String: Any])?["blob"] as? [String: Any])?["rows"] as? [[String]])
        #expect(rows.count == 4)
        for row in rows {
            let digest = row[2].split(separator: ":")[1]
            let data = try Data(contentsOf: Self.referenceImages.appendingPathComponent("\(digest).heic"))
            #expect(SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() == String(digest))
            // 录制的四张图都有涂黑的区域（`redaction_state` 为 masked）：遮挡检查确实有东西可查。
            #expect(row[7] == "t:masked")
            let pixels = try #require(DecodedImageComparison.pixels(data))
            #expect(!DecodedImageComparison.maskInterior(of: pixels).isEmpty)
        }
    }

    /// 比较本身的检验强度：软件编码器写出的真实变体被接受；涂黑区域露出内容、画面被改动、尺寸不同都被拒绝。
    @Test("decoded comparison accepts the other encoder's output and rejects unmasked or altered images")
    func decodedComparisonStrength() throws {
        let variants = Self.referenceImages.appendingPathComponent("variants")
        let names = try FileManager.default.contentsOfDirectory(atPath: variants.path).filter { $0.hasSuffix("-software.heic") }
        #expect(names.count >= 2)
        for name in names {
            let reference = try Data(contentsOf: Self.referenceImages.appendingPathComponent(name.replacingOccurrences(of: "-software", with: "")))
            let variant = try Data(contentsOf: variants.appendingPathComponent(name))
            #expect(reference != variant, "the variant must really be a different encoding")
            #expect(DecodedImageComparison.problem(reference: reference, candidate: variant) == nil)

            let image = try #require(ImageCodec.decode(variant))
            let referencePixels = try #require(DecodedImageComparison.pixels(reference))
            let mask = try #require(DecodedImageComparison.maskBounds(of: referencePixels))
            // 涂黑区域中间露出一小块内容（一行文字的大小）。
            let leaked = try #require(Self.painted(image, rect: CGRect(x: mask.midX - 10, y: mask.midY - 3, width: 20, height: 6), gray: 0.6))
            #expect(DecodedImageComparison.problem(reference: reference, candidate: leaked)?.contains("masked") == true)
            // 画面的上半部分被换掉（遮挡区域不受影响）。
            let altered = try #require(Self.painted(image, rect: CGRect(x: 0, y: 0, width: image.width, height: image.height / 3), gray: 0.5, avoiding: mask))
            #expect(DecodedImageComparison.problem(reference: reference, candidate: altered) != nil)
            // 尺寸不同。
            let half = try #require(ImageCodec.downscaled(image, maxHeight: image.height / 2))
            let resized = try #require(ImageCodec.png(half))
            #expect(DecodedImageComparison.problem(reference: reference, candidate: resized)?.contains("size") == true)
        }
    }

    /// 在图像上画一块灰色（坐标以左上角为原点），编成 PNG（无损，不再引入编码误差）。
    static func painted(_ image: CGImage, rect: CGRect, gray: CGFloat, avoiding: CGRect? = nil) -> Data? {
        guard let context = CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        context.setFillColor(gray: gray, alpha: 1)
        let flip = { (r: CGRect) in CGRect(x: r.minX, y: CGFloat(image.height) - r.maxY, width: r.width, height: r.height) }
        context.fill(flip(rect))
        if let avoiding {
            context.saveGState()
            context.clip(to: flip(avoiding))
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            context.restoreGState()
        }
        return context.makeImage().flatMap { ImageCodec.png($0) }
    }
}

/// 两份图像解码后的比较：同一幅已脱敏的画面经不同的 HEIC 编码器编码，解码后应当只差有损编码的误差，
/// 而且录制图里涂黑的区域（凭据行、密码框、可见范围之外的画布）在另一份里也必须是黑的。
///
/// 阈值的依据：同一张图经硬件（AVE）与软件（VCPHEVC）编码器各编一次，解码后逐通道最大差 41、平均差 1.4；
/// 涂黑区域内部（离边缘至少 2 像素）在另一份里的最大亮度 12。露出内容的区域亮度在 128 以上（合成画面的蓝色通道恒为 0.5）。
enum DecodedImageComparison {
    static let maxChannelDelta = 64
    static let maxMeanDelta = 3.0
    /// 录制图里"黑"的上限，与另一份在这些位置允许的最大亮度。
    static let blackLevel = 8
    static let maskLeakLimit = 24
    /// 只检查涂黑区域的内部：边缘几个像素受块效应影响。
    static let maskMargin = 2

    struct Pixels {
        let width: Int, height: Int
        let rgba: [UInt8]
        func level(_ index: Int) -> Int { Int(max(rgba[index * 4], rgba[index * 4 + 1], rgba[index * 4 + 2])) }
    }

    static func pixels(_ data: Data) -> Pixels? {
        guard let image = ImageCodec.decode(data), let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let width = image.width, height = image.height
        var buffer = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(
                data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.setBlendMode(.copy)
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? Pixels(width: width, height: height, rgba: buffer) : nil
    }

    /// 录制图里涂黑区域的内部（离非黑像素至少 `maskMargin`）。
    static func maskInterior(of reference: Pixels) -> [Int] {
        // 可分离的腐蚀：先按行、再按列，各用前缀和数窗口里非黑像素的个数。
        let w = reference.width, h = reference.height, m = maskMargin
        guard w > 2 * m, h > 2 * m else { return [] }
        var rowEroded = [Bool](repeating: false, count: w * h)
        var prefix = [Int](repeating: 0, count: max(w, h) + 1)
        for y in 0..<h {
            for x in 0..<w { prefix[x + 1] = prefix[x] + (reference.level(y * w + x) > blackLevel ? 1 : 0) }
            for x in m..<(w - m) where prefix[x + m + 1] == prefix[x - m] { rowEroded[y * w + x] = true }
        }
        var interior: [Int] = []
        for x in m..<(w - m) {
            for y in 0..<h { prefix[y + 1] = prefix[y] + (rowEroded[y * w + x] ? 0 : 1) }
            for y in m..<(h - m) where prefix[y + m + 1] == prefix[y - m] { interior.append(y * w + x) }
        }
        return interior.sorted()
    }

    /// 涂黑区域内部的外接矩形（左上角为原点；测试用来在遮挡区域里制造"露出"）。
    static func maskBounds(of reference: Pixels) -> CGRect? {
        let interior = maskInterior(of: reference)
        guard !interior.isEmpty else { return nil }
        // 取第一段连续的行：遮挡区域是矩形，找包含第一个内部像素的那一块。
        let first = interior[0], w = reference.width
        let set = Set(interior)
        var x1 = first % w, y1 = first / w
        while set.contains(y1 * w + x1 + 1) { x1 += 1 }
        while set.contains((y1 + 1) * w + first % w) { y1 += 1 }
        return CGRect(x: first % w, y: first / w, width: x1 - first % w + 1, height: y1 - first / w + 1)
    }

    /// nil 表示等价；否则是第一条不符的原因。
    static func problem(reference: Data, candidate: Data) -> String? {
        guard let a = pixels(reference) else { return "reference does not decode" }
        guard let b = pixels(candidate) else { return "image does not decode" }
        guard a.width == b.width, a.height == b.height else { return "size \(b.width)x\(b.height), recorded \(a.width)x\(a.height)" }
        var maxDelta = 0, total = 0
        for index in a.rgba.indices where index % 4 != 3 {
            let delta = abs(Int(a.rgba[index]) - Int(b.rgba[index]))
            maxDelta = max(maxDelta, delta)
            total += delta
        }
        let mean = Double(total) / Double(a.width * a.height * 3)
        let interior = maskInterior(of: a)
        let leak = interior.map(b.level).max() ?? 0
        if leak > maskLeakLimit { return "masked area shows content (level \(leak) in \(interior.count) masked pixels)" }
        if maxDelta > maxChannelDelta || mean > maxMeanDelta {
            return "pixels differ beyond lossy-coding error (max \(maxDelta), mean \(String(format: "%.2f", mean)))"
        }
        return nil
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

    /// 只读打开目录里的主数据库。调用方负责 `sqlite3_close`。
    static func open(_ directory: URL) throws -> OpaquePointer {
        let file = try #require(try FileManager.default.contentsOfDirectory(atPath: directory.path).first { $0.hasSuffix(".sqlite") })
        var handle: OpaquePointer?
        guard sqlite3_open_v2(directory.appendingPathComponent(file).path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db = handle else {
            sqlite3_close(handle)
            throw CocoaError(.fileReadUnknown)
        }
        return db
    }

    static func read(directory: URL) throws -> [String: Any] {
        let fm = FileManager.default
        let db = try open(directory)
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
