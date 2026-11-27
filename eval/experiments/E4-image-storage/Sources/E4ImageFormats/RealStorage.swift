import AmaiCore
import AmaiPerception
import CoreGraphics
import Foundation

/// 真实数据上的存储量与去重率。
///
/// 对原始缓冲快照里的每个分段：顺序解码全部帧 → 逐帧算精确哈希与画面指纹、编码成各档 HEIC / JPEG（只记字节数，不落盘）
/// → 用现有 `FrameStore` 按若干配置重新写成 HEVC 分段（写到临时目录，记字节数后立即删除）。
/// 结果只有计数、字节数与比例。
enum RealStorage {
    static let heicQualities: [Double] = [0.3, 0.5, 0.7, 0.9]
    static let jpegQualities: [Double] = [0.3, 0.5, 0.7, 0.9]

    static let hevcVariants: [HEVCVariant] = [
        .init(name: "regen-default(seg<=60,gop30,q0.55)", maxFrames: 600, keyFrameInterval: 30, quality: 0.55, skipDuplicates: false),
        .init(name: "seg30/gop30", maxFrames: 30, keyFrameInterval: 30, quality: 0.55, skipDuplicates: false),
        .init(name: "seg12/gop12", maxFrames: 12, keyFrameInterval: 12, quality: 0.55, skipDuplicates: false),
        .init(name: "seg6/gop6", maxFrames: 6, keyFrameInterval: 6, quality: 0.55, skipDuplicates: false),
        .init(name: "seg1(all-intra)", maxFrames: 1, keyFrameInterval: 1, quality: 0.55, skipDuplicates: false),
        .init(name: "default+skipdup", maxFrames: 600, keyFrameInterval: 30, quality: 0.55, skipDuplicates: true),
        .init(name: "seg30/gop30+skipdup", maxFrames: 30, keyFrameInterval: 30, quality: 0.55, skipDuplicates: true),
        .init(name: "seg6/gop6+skipdup", maxFrames: 6, keyFrameInterval: 6, quality: 0.55, skipDuplicates: true),
    ]

    struct FrameRecord: Sendable {
        var displayId: UInt32
        var time: Date
        var duplicateFlag: Bool
        var pixelHash: String
        var fingerprint: ScreenFingerprint
        var heic: [Int]
        var jpeg: [Int]
    }

    struct SegmentResult: Sendable {
        var frames: [FrameRecord]
        var originalBytes: Int64
        var hevcBytes: [Int64]
        var hevcFiles: [Int]
        var hevcEncodedFrames: [Int]
        var missing: Bool
        var countMismatch: Bool
        var dimension: String = ""
    }

    struct FormatTotals: Codable {
        var format: String
        var quality: Double
        var bytesAllFrames: Int64
        var bytesPerFrameAll: Double
        /// 只保存采集时未被标为"与上一帧同屏"的帧（现有的画面指纹去重）。
        var bytesDedupCaptureFlag: Int64
        /// 只保存像素完全相同的帧中的一份（内容寻址；在 HEVC 解码结果上计算）。
        var bytesDedupPixelExact: Int64
        /// 以最近一次保存的帧为锚点重新计算画面指纹（解码结果上）。
        var bytesDedupAnchoredFingerprint: Int64
        var bytesPerHourAll: Double
        var bytesPerHourDedupCaptureFlag: Double
        var bytesPerHourDedupPixelExact: Double
        /// 单帧字节数的分布（全部帧）。
        var bytesPerFrame: Summary
        /// 编码失败的帧数（失败的帧按 0 字节计入，所以这里必须为 0 结果才可信）。
        var encodeFailures: Int
    }

    struct HEVCTotals: Codable {
        var variant: HEVCVariant
        var bytes: Int64
        var files: Int
        var encodedFrames: Int
        var bytesPerCapturedFrame: Double
        var bytesPerHour: Double
    }

    struct Output: Codable {
        var segments: Int
        var segmentsMissing: Int
        var segmentsFrameCountMismatch: Int
        var frames: Int
        var framesByDisplayCount: [Int]
        var dimensions: [String: Int]
        var framesPerSegment: Summary
        var captureIntervalSeconds: Summary
        var activeHoursWallClock: Double
        var activeDisplayHours: Double
        var framesPerActiveHour: Double
        var calendarDaysCovered: Int
        var originalHEVCBytes: Int64
        var originalBytesPerFrame: Double
        var originalBytesPerActiveHour: Double
        var originalBytesPerSegment: Summary
        var dedup: [String: Double]
        var formats: [FormatTotals]
        var hevc: [HEVCTotals]
        var note: String
    }

    static func run(raw: URL, tmp: URL, out: URL, stride: Int, concurrency: Int) async throws {
        let events = try Spool.frameEvents(root: raw)
        let grouped = Dictionary(grouping: events, by: \.segment)
        let segmentNames = grouped.keys.sorted().enumerated().filter { $0.offset % stride == 0 }.map(\.element)
        let work = tmp.appendingPathComponent("real-storage", isDirectory: true)
        try? FileManager.default.removeItem(at: work)
        print("segments: \(segmentNames.count) (stride \(stride))")

        let started = nowNs()
        let results: [SegmentResult] = try await concurrentMap(segmentNames, limit: concurrency) { index, name in
            let segEvents = grouped[name]!.sorted { $0.frameIndex < $1.frameIndex }
            let url = raw.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: url.path) else {
                return SegmentResult(frames: [], originalBytes: 0, hevcBytes: [], hevcFiles: [], hevcEncodedFrames: [], missing: true, countMismatch: false)
            }
            let images = try await Spool.decodeAll(segmentURL: url)
            let mismatch = images.count != segEvents.count
            let usable = segEvents.filter { $0.frameIndex < images.count }
            var records: [FrameRecord] = []
            var previous: (hash: String, heic: [Int], jpeg: [Int])?
            for e in usable {
                let image = images[e.frameIndex]
                let hash = Codec.pixelHash(image) ?? UUID().uuidString
                var heic: [Int], jpeg: [Int]
                if let p = previous, p.hash == hash {
                    // 像素完全相同的帧编码结果也相同，不必重复编码。
                    heic = p.heic; jpeg = p.jpeg
                } else {
                    heic = heicQualities.map { Codec.heic(image, quality: $0)?.count ?? 0 }
                    jpeg = jpegQualities.map { Codec.jpeg(image, quality: $0)?.count ?? 0 }
                }
                previous = (hash, heic, jpeg)
                records.append(FrameRecord(
                    displayId: e.displayId, time: e.wallTime, duplicateFlag: e.duplicateFlag,
                    pixelHash: hash, fingerprint: ScreenFingerprint(image: image), heic: heic, jpeg: jpeg
                ))
            }
            var hevcBytes: [Int64] = [], hevcFiles: [Int] = [], hevcFrames: [Int] = []
            for (v, variant) in hevcVariants.enumerated() {
                let dir = work.appendingPathComponent("s\(index)-v\(v)", isDirectory: true)
                var input: [(image: CGImage, time: Date)] = []
                for (i, e) in usable.enumerated() where !(variant.skipDuplicates && e.duplicateFlag && i > 0) {
                    input.append((images[e.frameIndex], e.wallTime))
                }
                let written = try await Segments.write(frames: input, displayId: usable.first?.displayId ?? 0, variant: variant, root: dir)
                hevcBytes.append(written.bytes)
                hevcFiles.append(written.files)
                hevcFrames.append(input.count)
                try? FileManager.default.removeItem(at: dir)
            }
            if index % 20 == 0 { print("  segment \(index)/\(segmentNames.count)  \(Int(ms(since: started) / 1000))s") }
            return SegmentResult(
                frames: records, originalBytes: fileSize(url), hevcBytes: hevcBytes, hevcFiles: hevcFiles,
                hevcEncodedFrames: hevcFrames, missing: false, countMismatch: mismatch,
                dimension: images.first.map { "\($0.width)x\($0.height)" } ?? ""
            )
        }
        try? FileManager.default.removeItem(at: work)

        // 汇总。按显示器、按时间排序后计算与上一帧的关系。
        let all = results.flatMap(\.frames)
        let byDisplay = Dictionary(grouping: all, by: \.displayId).mapValues { $0.sorted { $0.time < $1.time } }
        var intervals: [Double] = []
        var activeDisplaySeconds = 0.0
        var samePixelAsPrevious = 0, sameFingerprintAsPrevious = 0, sameLayoutHashAsPrevious = 0
        var anchoredDuplicate = Set<Int>()   // 用 (display, index) 的线性编号
        var linear = 0
        var anchoredKeepHEIC = [Int64](repeating: 0, count: heicQualities.count)
        var anchoredKeepJPEG = [Int64](repeating: 0, count: jpegQualities.count)
        var anchoredDupCount = 0
        for (_, frames) in byDisplay {
            var anchor: ScreenFingerprint?
            for (i, f) in frames.enumerated() {
                if i > 0 {
                    let gap = f.time.timeIntervalSince(frames[i - 1].time)
                    // 间隔超过 30 秒视为采集中断（暂停、睡眠、锁屏），这段时间不算采集时间。
                    if gap <= 30 { intervals.append(gap); activeDisplaySeconds += gap } else { activeDisplaySeconds += 10 }
                    if f.pixelHash == frames[i - 1].pixelHash { samePixelAsPrevious += 1 }
                    if f.fingerprint.isSameScreen(as: frames[i - 1].fingerprint) { sameFingerprintAsPrevious += 1 }
                    if f.fingerprint.layoutHash == frames[i - 1].fingerprint.layoutHash { sameLayoutHashAsPrevious += 1 }
                } else {
                    activeDisplaySeconds += 10
                }
                if let a = anchor, a.isSameScreen(as: f.fingerprint) {
                    anchoredDuplicate.insert(linear)
                    anchoredDupCount += 1
                } else {
                    anchor = f.fingerprint
                    for q in heicQualities.indices { anchoredKeepHEIC[q] += Int64(f.heic[q]) }
                    for q in jpegQualities.indices { anchoredKeepJPEG[q] += Int64(f.jpeg[q]) }
                }
                linear += 1
            }
        }
        // 至少有一块显示器在采集的时间。
        let times = Set(all.map { $0.time.timeIntervalSince1970 }).sorted()
        var wallSeconds = times.isEmpty ? 0.0 : 10.0
        for i in times.indices.dropFirst() {
            let gap = times[i] - times[i - 1]
            wallSeconds += gap <= 30 ? gap : 10
        }
        let wallHours = wallSeconds / 3600
        let n = all.count
        let uniquePixel = Set(all.map(\.pixelHash)).count
        let uniqueLayout = Set(all.map(\.fingerprint.layoutHash)).count
        let flagged = all.filter(\.duplicateFlag).count

        func totals(_ format: String, _ qualities: [Double], _ size: (FrameRecord, Int) -> Int, _ anchored: [Int64]) -> [FormatTotals] {
            qualities.indices.map { q in
                let allBytes = all.reduce(Int64(0)) { $0 + Int64(size($1, q)) }
                let flagBytes = all.filter { !$0.duplicateFlag }.reduce(Int64(0)) { $0 + Int64(size($1, q)) }
                var seen = Set<String>()
                var exactBytes: Int64 = 0
                for f in all where seen.insert(f.pixelHash).inserted { exactBytes += Int64(size(f, q)) }
                return FormatTotals(
                    format: format, quality: qualities[q], bytesAllFrames: allBytes,
                    bytesPerFrameAll: Double(allBytes) / Double(max(1, n)),
                    bytesDedupCaptureFlag: flagBytes, bytesDedupPixelExact: exactBytes,
                    bytesDedupAnchoredFingerprint: anchored[q],
                    bytesPerHourAll: Double(allBytes) / wallHours,
                    bytesPerHourDedupCaptureFlag: Double(flagBytes) / wallHours,
                    bytesPerHourDedupPixelExact: Double(exactBytes) / wallHours,
                    bytesPerFrame: Summary(all.map { Double(size($0, q)) }),
                    encodeFailures: all.filter { size($0, q) == 0 }.count
                )
            }
        }

        let original = results.reduce(Int64(0)) { $0 + $1.originalBytes }
        var dims: [String: Int] = [:]
        for r in results where !r.missing { dims[r.dimension, default: 0] += r.frames.count }
        let hevc = hevcVariants.indices.map { v -> HEVCTotals in
            let bytes = results.reduce(Int64(0)) { $0 + ($1.hevcBytes.indices.contains(v) ? $1.hevcBytes[v] : 0) }
            let files = results.reduce(0) { $0 + ($1.hevcFiles.indices.contains(v) ? $1.hevcFiles[v] : 0) }
            let frames = results.reduce(0) { $0 + ($1.hevcEncodedFrames.indices.contains(v) ? $1.hevcEncodedFrames[v] : 0) }
            return HEVCTotals(
                variant: hevcVariants[v], bytes: bytes, files: files, encodedFrames: frames,
                bytesPerCapturedFrame: Double(bytes) / Double(max(1, n)), bytesPerHour: Double(bytes) / wallHours
            )
        }
        let days = Set(all.map { Calendar.current.startOfDay(for: $0.time) }).count
        let output = Output(
            segments: results.count,
            segmentsMissing: results.filter(\.missing).count,
            segmentsFrameCountMismatch: results.filter(\.countMismatch).count,
            frames: n,
            framesByDisplayCount: byDisplay.values.map(\.count).sorted(by: >),
            dimensions: dims,
            framesPerSegment: Summary(results.filter { !$0.missing }.map { Double($0.frames.count) }),
            captureIntervalSeconds: Summary(intervals),
            activeHoursWallClock: wallHours,
            activeDisplayHours: activeDisplaySeconds / 3600,
            framesPerActiveHour: Double(n) / wallHours,
            calendarDaysCovered: days,
            originalHEVCBytes: original,
            originalBytesPerFrame: Double(original) / Double(max(1, n)),
            originalBytesPerActiveHour: Double(original) / wallHours,
            originalBytesPerSegment: Summary(results.filter { !$0.missing }.map { Double($0.originalBytes) }),
            dedup: [
                "captureFlagDuplicateOfPrevious": Double(flagged) / Double(max(1, n)),
                "decodedPixelExactSameAsPrevious": Double(samePixelAsPrevious) / Double(max(1, n)),
                "decodedPixelExactGlobalDuplicate": 1 - Double(uniquePixel) / Double(max(1, n)),
                "decodedFingerprintSameAsPrevious": Double(sameFingerprintAsPrevious) / Double(max(1, n)),
                "decodedFingerprintSameAsAnchor": Double(anchoredDupCount) / Double(max(1, n)),
                "decodedLayoutHashEqualPrevious": Double(sameLayoutHashAsPrevious) / Double(max(1, n)),
                "decodedLayoutHashGlobalDuplicate": 1 - Double(uniqueLayout) / Double(max(1, n)),
            ],
            formats: totals("heic", heicQualities, { $0.heic[$1] }, anchoredKeepHEIC)
                + totals("jpeg", jpegQualities, { $0.jpeg[$1] }, anchoredKeepJPEG),
            hevc: hevc,
            note: "HEIC/JPEG 与各 HEVC 变体都是从原 HEVC 分段的解码结果重新编码（二次有损）；originalHEVC* 是磁盘上原分段的真实字节数。"
        )
        try writeJSON(output, to: out.appendingPathComponent("real-storage.json"))
        print("done in \(Int(ms(since: started) / 1000))s")
    }
}
