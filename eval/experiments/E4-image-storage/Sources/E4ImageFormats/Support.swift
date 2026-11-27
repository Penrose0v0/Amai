import AmaiCore
import AmaiPerception
import AVFoundation
import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - 统计与计时

struct Summary: Codable {
    var n: Int
    var mean: Double
    var p50: Double
    var p95: Double
    var min: Double
    var max: Double

    init(_ values: [Double]) {
        let s = values.sorted()
        n = s.count
        mean = s.isEmpty ? 0 : s.reduce(0, +) / Double(s.count)
        p50 = Summary.percentile(s, 0.50)
        p95 = Summary.percentile(s, 0.95)
        min = s.first ?? 0
        max = s.last ?? 0
    }

    static func percentile(_ sorted: [Double], _ p: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let rank = p * Double(sorted.count - 1)
        let lo = Int(rank.rounded(.down)), hi = Int(rank.rounded(.up))
        return sorted[lo] + (sorted[hi] - sorted[lo]) * (rank - Double(lo))
    }
}

@inline(__always) func nowNs() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

func ms(since start: UInt64) -> Double { Double(nowNs() - start) / 1e6 }

/// 进程累计 CPU 时间（用户态 + 内核态），毫秒。硬件编码器在媒体引擎里的工作不计入。
func processCPUms() -> Double {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    let user = Double(usage.ru_utime.tv_sec) * 1000 + Double(usage.ru_utime.tv_usec) / 1000
    let sys = Double(usage.ru_stime.tv_sec) * 1000 + Double(usage.ru_stime.tv_usec) / 1000
    return user + sys
}

func writeJSON<T: Encodable>(_ value: T, to url: URL) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try encoder.encode(value).write(to: url)
    print("wrote \(url.lastPathComponent)")
}

func fileSize(_ url: URL) -> Int64 {
    (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
}

func directoryBytes(_ root: URL) -> (bytes: Int64, files: Int) {
    guard let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else { return (0, 0) }
    var total: Int64 = 0
    var files = 0
    for case let url as URL in e {
        let v = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        if v?.isRegularFile == true, let s = v?.fileSize { total += Int64(s); files += 1 }
    }
    return (total, files)
}

/// 确定性的伪随机数（SplitMix64），让抽样与合成数据可复现。
struct SeededRNG: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

// MARK: - 图像编解码

enum Codec {
    static let srgb = CGColorSpace(name: CGColorSpace.sRGB)!

    static func encode(_ image: CGImage, type: UTType, quality: Double?) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { return nil }
        var props: [CFString: Any] = [:]
        if let quality { props[kCGImageDestinationLossyCompressionQuality] = quality }
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    static func heic(_ image: CGImage, quality: Double) -> Data? { encode(image, type: .heic, quality: quality) }
    static func jpeg(_ image: CGImage, quality: Double) -> Data? { encode(image, type: .jpeg, quality: quality) }
    static func png(_ image: CGImage) -> Data? { encode(image, type: .png, quality: nil) }

    /// 解码并立刻展开像素（ImageIO 默认是惰性解码，不展开就测不到真实耗时）。
    static func decode(_ source: CGImageSource) -> CGImage? {
        let options: [CFString: Any] = [kCGImageSourceShouldCacheImmediately: true]
        return CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary)
    }

    static func decode(data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return decode(source)
    }

    static func decode(url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return decode(source)
    }

    /// 把图像画进 BGRA 位图，返回像素（用于精确哈希与像素检查）。
    static func bgraPixels(_ image: CGImage) -> [UInt8]? {
        let w = image.width, h = image.height
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        let ok = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let ctx = CGContext(
                data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: srgb,
                bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
            ) else { return false }
            ctx.interpolationQuality = .none
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        return ok ? pixels : nil
    }

    static func sha256(_ bytes: [UInt8]) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    static func pixelHash(_ image: CGImage) -> String? {
        bgraPixels(image).map(sha256)
    }

    /// 在图像上画纯色矩形（像素坐标，原点左上）。永久脱敏与读取时遮挡用的都是这个操作。
    static func cover(_ image: CGImage, rects: [CGRect], gray: CGFloat = 0) -> CGImage? {
        let w = image.width, h = image.height
        guard let ctx = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: srgb,
            bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .none
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        ctx.setFillColor(gray: gray, alpha: 1)
        for r in rects {
            // CoreGraphics 原点在左下。
            ctx.fill(CGRect(x: r.minX, y: CGFloat(h) - r.maxY, width: r.width, height: r.height))
        }
        return ctx.makeImage()
    }
}

// MARK: - 读取原始缓冲（只读）

struct FrameEvent {
    let id: UUID
    let wallTime: Date
    let segment: String
    let frameIndex: Int
    let displayId: UInt32
    let duplicateFlag: Bool
}

enum Spool {
    /// 直接解析 events.jsonl。不创建 `RawSpool`（它的初始化会建目录并触发清理），保证对数据目录没有任何写入。
    static func frameEvents(root: URL) throws -> [FrameEvent] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var result: [FrameEvent] = []
        let days = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { $0.hasDirectoryPath }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        for day in days {
            guard let data = try? Data(contentsOf: day.appendingPathComponent("events.jsonl")) else { continue }
            for line in data.split(separator: 0x0A) where !line.isEmpty {
                guard let e = try? decoder.decode(PerceptionEvent.self, from: line),
                      e.kind == .screenFrame, let ref = e.payloadRef, let index = e.metadata.frameIndex
                else { continue }
                result.append(FrameEvent(
                    id: e.id, wallTime: e.wallTime, segment: ref, frameIndex: index,
                    displayId: e.metadata.displayId ?? 0, duplicateFlag: e.metadata.duplicateOf != nil
                ))
            }
        }
        return result
    }

    /// 顺序解码一个分段的全部帧。
    static func decodeAll(segmentURL: URL) async throws -> [CGImage] {
        let (frames, error) = try await decodeAvailable(segmentURL: segmentURL)
        if let error { throw error }
        return frames
    }

    /// 顺序解码，中途失败时返回已经解出的帧与错误（用于检查损坏的分段还能读出多少）。
    static func decodeAvailable(segmentURL: URL) async throws -> (frames: [CGImage], error: (any Error)?) {
        let asset = AVURLAsset(url: segmentURL)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { return ([], nil) }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ])
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? CocoaError(.fileReadCorruptFile) }
        var frames: [CGImage] = []
        while let sample = output.copyNextSampleBuffer() {
            guard let buffer = CMSampleBufferGetImageBuffer(sample), let image = cgImage(from: buffer) else { continue }
            frames.append(image)
        }
        if reader.status == .failed { return (frames, reader.error ?? CocoaError(.fileReadCorruptFile)) }
        return (frames, nil)
    }

    static func cgImage(from buffer: CVPixelBuffer) -> CGImage? {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        // 拷贝成紧凑的 BGRA，脱离像素缓冲的生命周期。
        var data = Data(count: w * h * 4)
        data.withUnsafeMutableBytes { dst in
            for y in 0..<h {
                memcpy(dst.baseAddress! + y * w * 4, base + y * rowBytes, w * 4)
            }
        }
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(
            width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
            space: Codec.srgb,
            bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )
    }
}

// MARK: - 用现有 FrameStore 写分段

struct HEVCVariant: Codable, Hashable {
    var name: String
    var maxFrames: Int
    var keyFrameInterval: Int
    var quality: Double
    /// 跳过采集时标为"与上一帧同屏"的帧（分段内重复帧不编码）。
    var skipDuplicates: Bool

    var configuration: FrameStore.Configuration {
        var c = FrameStore.Configuration(
            maxFrames: maxFrames, maxDuration: 600, quality: quality,
            keyFrameInterval: keyFrameInterval, fallbackBitRate: 2_000_000
        )
        c.fragmentInterval = Double(min(30, keyFrameInterval))
        return c
    }
}

enum Segments {
    /// 把一组帧经现有的 `FrameStore` 写成分段，返回每帧的定位与目录总字节数。
    static let retries = Counter()

    /// 带重试的写入。多个硬件编码会话并行时 `FrameStore.append` 偶尔等不到编码器就绪（appendFailed）；
    /// 这是并发跑实验造成的，重试即可。计时类实验单独运行，重试次数应为 0（结束时打印）。
    static func write(
        frames: [(image: CGImage, time: Date)], displayId: UInt32, variant: HEVCVariant, root: URL
    ) async throws -> (refs: [FrameStore.FrameRef], bytes: Int64, files: Int) {
        var attempt = 0
        while true {
            do {
                return try await writeOnce(frames: frames, displayId: displayId, variant: variant, root: root)
            } catch {
                attempt += 1
                await retries.increment()
                try? FileManager.default.removeItem(at: root)
                if attempt >= 5 { throw error }
                try await Task.sleep(for: .milliseconds(500 * attempt))
            }
        }
    }

    private static func writeOnce(
        frames: [(image: CGImage, time: Date)], displayId: UInt32, variant: HEVCVariant, root: URL
    ) async throws -> (refs: [FrameStore.FrameRef], bytes: Int64, files: Int) {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = FrameStore(root: root, configuration: variant.configuration, timeZone: TimeZone(identifier: "UTC")!)
        var refs: [FrameStore.FrameRef] = []
        for f in frames {
            refs.append(try await store.append(f.image, displayId: displayId, at: f.time))
        }
        await store.finishSegment()
        let (bytes, files) = directoryBytes(root)
        return (refs, bytes, files)
    }
}

// MARK: - OCR 一致率

enum OCRCompare {
    static let recognizer = VisionTextRecognizer()

    /// 用现有识别器（`.accurate`）识别。传入 PNG：`VNImageRequestHandler(data:)` 不限定格式，避免多一次有损编码。
    static func lines(_ image: CGImage) async throws -> [String] {
        guard let png = Codec.png(image) else { return [] }
        return try await recognizer.recognize(jpeg: png).lines.map(\.text)
    }

    static func normalized(_ lines: [String]) -> [String] {
        lines.map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }.filter { !$0.isEmpty }
    }

    /// 行级一致率：两次识别结果的行多重集的 Jaccard（完全相同的行才算一致）。
    static func lineJaccard(_ a: [String], _ b: [String]) -> Double {
        multisetJaccard(normalized(a), normalized(b))
    }

    /// 字符级一致率：去掉空白后的字符二元组（bigram）多重集的 Dice 系数。对个别字符的误识别敏感，对行的切分不敏感。
    static func charDice(_ a: [String], _ b: [String]) -> Double {
        let x = bigrams(a), y = bigrams(b)
        if x.isEmpty && y.isEmpty { return 1 }
        var counts: [String: Int] = [:]
        for g in x { counts[g, default: 0] += 1 }
        var common = 0
        for g in y {
            if let c = counts[g], c > 0 { common += 1; counts[g] = c - 1 }
        }
        return 2 * Double(common) / Double(x.count + y.count)
    }

    /// 召回：`truth` 中的行有多少原样出现在 `got` 里。
    static func lineRecall(truth: [String], got: [String]) -> Double {
        let t = normalized(truth)
        guard !t.isEmpty else { return 1 }
        var counts: [String: Int] = [:]
        for l in normalized(got) { counts[l, default: 0] += 1 }
        var hit = 0
        for l in t {
            if let c = counts[l], c > 0 { hit += 1; counts[l] = c - 1 }
        }
        return Double(hit) / Double(t.count)
    }

    private static func bigrams(_ lines: [String]) -> [String] {
        var result: [String] = []
        for line in lines {
            let chars = Array(line.filter { !$0.isWhitespace })
            guard chars.count >= 2 else { continue }
            for i in 0..<(chars.count - 1) { result.append(String(chars[i...i + 1])) }
        }
        return result
    }

    private static func multisetJaccard(_ a: [String], _ b: [String]) -> Double {
        if a.isEmpty && b.isEmpty { return 1 }
        var counts: [String: Int] = [:]
        for l in a { counts[l, default: 0] += 1 }
        var common = 0
        for l in b {
            if let c = counts[l], c > 0 { common += 1; counts[l] = c - 1 }
        }
        let union = a.count + b.count - common
        return union == 0 ? 1 : Double(common) / Double(union)
    }
}

/// 有上限的并发 map，保持输入顺序。
func concurrentMap<T: Sendable, R: Sendable>(
    _ items: [T], limit: Int, _ body: @escaping @Sendable (Int, T) async throws -> R
) async throws -> [R] {
    var results = [R?](repeating: nil, count: items.count)
    try await withThrowingTaskGroup(of: (Int, R).self) { group in
        var next = 0
        func add() {
            guard next < items.count else { return }
            let i = next
            let item = items[i]
            next += 1
            group.addTask { (i, try await body(i, item)) }
        }
        for _ in 0..<min(limit, items.count) { add() }
        while let (i, r) = try await group.next() {
            results[i] = r
            add()
        }
    }
    return results.map { $0! }
}

actor Counter {
    private(set) var value = 0
    func increment() { value += 1 }
}
