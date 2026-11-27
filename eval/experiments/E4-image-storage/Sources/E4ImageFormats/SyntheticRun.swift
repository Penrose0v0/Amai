import AmaiCore
import AmaiPerception
import CoreGraphics
import Foundation

/// 合成序列上的存储量与 OCR 可读性。输入是无损的渲染结果，所以各格式之间是干净的一次有损比较。
enum SyntheticRun {
    static let heicQualities: [Double] = [0.3, 0.5, 0.7, 0.9]
    static let jpegQualities: [Double] = [0.3, 0.5, 0.7, 0.9]
    static let frameCount = 120
    static let ocrFrames = [0, 17, 29, 45]

    static let hevcVariants: [HEVCVariant] = [
        .init(name: "hevc q0.55 (default)", maxFrames: 600, keyFrameInterval: 30, quality: 0.55, skipDuplicates: false),
        .init(name: "hevc q0.40", maxFrames: 600, keyFrameInterval: 30, quality: 0.40, skipDuplicates: false),
        .init(name: "hevc q0.70", maxFrames: 600, keyFrameInterval: 30, quality: 0.70, skipDuplicates: false),
        .init(name: "hevc q0.55 seg6/gop6", maxFrames: 6, keyFrameInterval: 6, quality: 0.55, skipDuplicates: false),
        .init(name: "hevc q0.55 seg1 (all-intra)", maxFrames: 1, keyFrameInterval: 1, quality: 0.55, skipDuplicates: false),
        .init(name: "hevc q0.55 default+skipdup", maxFrames: 600, keyFrameInterval: 30, quality: 0.55, skipDuplicates: true),
    ]

    struct FormatRow: Codable {
        var name: String
        var bytesAllFrames: Int64
        var bytesPerFrame: Double
        var bytesDedupExact: Int64
        var bytesDedupFingerprint: Int64
    }

    struct HEVCRow: Codable {
        var name: String
        var bytes: Int64
        var files: Int
        var encodedFrames: Int
        var bytesPerCapturedFrame: Double
    }

    struct SequenceResult: Codable {
        var kind: SyntheticKind
        var frames: Int
        var uniquePixelFrames: Int
        var exactDuplicateOfPreviousRate: Double
        var fingerprintDuplicateOfPreviousRate: Double
        /// 经 HEVC（默认配置）编码再解码后，仍与上一帧像素完全相同的比例：说明"在解码结果上数精确重复"会低估多少。
        var exactDuplicateRateAfterHEVCDecode: Double
        var pngBytesAllFrames: Int64
        var formats: [FormatRow]
        var hevc: [HEVCRow]
    }

    struct OCRRow: Codable {
        var variant: String
        var frames: Int
        /// 真值行原样出现在识别结果里的比例。
        var lineRecallVsTruth: Summary
        var charDiceVsTruth: Summary
        /// 与"无损渲染结果的识别结果"相比。
        var lineAgreementVsLossless: Summary
        var charAgreementVsLossless: Summary
    }

    struct Output: Codable {
        var width: Int
        var height: Int
        var framesPerSequence: Int
        var sequences: [SequenceResult]
        var ocrFramesPerSequence: [Int]
        var ocr: [OCRRow]
        var ocrByKind: [String: [OCRRow]]
    }

    struct OCRSample {
        var kind: SyntheticKind
        var variant: String
        var truth: [String]
        var lossless: [String]
        var got: [String]
    }

    static func run(tmp: URL, out: URL) async throws {
        let work = tmp.appendingPathComponent("synthetic", isDirectory: true)
        try? FileManager.default.removeItem(at: work)
        var sequences: [SequenceResult] = []
        var samples: [OCRSample] = []
        let base = Date(timeIntervalSince1970: 1_800_000_000)

        for kind in SyntheticKind.allCases {
            let started = nowNs()
            let frames = Synthetic.sequence(kind, frames: frameCount)
            let hashes = frames.map { Codec.pixelHash($0.image)! }
            let prints = frames.map { ScreenFingerprint(image: $0.image) }
            var dupExact = [Bool](repeating: false, count: frames.count)
            var dupPrint = [Bool](repeating: false, count: frames.count)
            for i in 1..<frames.count {
                dupExact[i] = hashes[i] == hashes[i - 1]
                dupPrint[i] = prints[i].isSameScreen(as: prints[i - 1])
            }

            // 单张格式：相同像素只编码一次。
            var sizeCache: [String: (heic: [Int], jpeg: [Int], png: Int)] = [:]
            for (i, f) in frames.enumerated() where sizeCache[hashes[i]] == nil {
                sizeCache[hashes[i]] = (
                    heicQualities.map { Codec.heic(f.image, quality: $0)!.count },
                    jpegQualities.map { Codec.jpeg(f.image, quality: $0)!.count },
                    Codec.png(f.image)!.count
                )
            }
            func row(_ name: String, _ size: (String) -> Int) -> FormatRow {
                let all = hashes.reduce(Int64(0)) { $0 + Int64(size($1)) }
                let exact = Set(hashes).reduce(Int64(0)) { $0 + Int64(size($1)) }
                var byPrint: Int64 = 0
                for i in frames.indices where !dupPrint[i] { byPrint += Int64(size(hashes[i])) }
                return FormatRow(name: name, bytesAllFrames: all, bytesPerFrame: Double(all) / Double(frames.count), bytesDedupExact: exact, bytesDedupFingerprint: byPrint)
            }
            var formatRows: [FormatRow] = []
            for (q, quality) in heicQualities.enumerated() { formatRows.append(row("heic q\(quality)") { sizeCache[$0]!.heic[q] }) }
            for (q, quality) in jpegQualities.enumerated() { formatRows.append(row("jpeg q\(quality)") { sizeCache[$0]!.jpeg[q] }) }

            // HEVC：经现有 FrameStore 写入，10 秒一帧。
            var hevcRows: [HEVCRow] = []
            var written: [String: (dir: URL, refs: [FrameStore.FrameRef])] = [:]
            for variant in hevcVariants {
                let dir = work.appendingPathComponent("\(kind.rawValue)-\(hevcRows.count)", isDirectory: true)
                var input: [(image: CGImage, time: Date)] = []
                for (i, f) in frames.enumerated() where !(variant.skipDuplicates && dupPrint[i]) {
                    input.append((f.image, base.addingTimeInterval(Double(i) * 10)))
                }
                let result = try await Segments.write(frames: input, displayId: 1, variant: variant, root: dir)
                hevcRows.append(HEVCRow(
                    name: variant.name, bytes: result.bytes, files: result.files, encodedFrames: input.count,
                    bytesPerCapturedFrame: Double(result.bytes) / Double(frames.count)
                ))
                written[variant.name] = (dir, result.refs)
            }

            // 默认配置的解码结果里还剩多少"精确重复"。
            let defaultDir = written[hevcVariants[0].name]!.dir
            let decoded = try await decodeAllSegments(in: defaultDir)
            let decodedHashes = decoded.map { Codec.pixelHash($0)! }
            var decodedSame = 0
            for i in 1..<decodedHashes.count where decodedHashes[i] == decodedHashes[i - 1] { decodedSame += 1 }

            // 二次、三次编码（模拟"为了删帧而重新编码分段"的代际损失）。
            let gen2Dir = work.appendingPathComponent("\(kind.rawValue)-gen2", isDirectory: true)
            let gen2 = try await Segments.write(
                frames: decoded.enumerated().map { ($0.element, base.addingTimeInterval(Double($0.offset) * 10)) },
                displayId: 1, variant: hevcVariants[0], root: gen2Dir
            )
            let decoded2 = try await decodeAllSegments(in: gen2Dir)
            let gen3Dir = work.appendingPathComponent("\(kind.rawValue)-gen3", isDirectory: true)
            let gen3 = try await Segments.write(
                frames: decoded2.enumerated().map { ($0.element, base.addingTimeInterval(Double($0.offset) * 10)) },
                displayId: 1, variant: hevcVariants[0], root: gen3Dir
            )

            sequences.append(SequenceResult(
                kind: kind, frames: frames.count, uniquePixelFrames: Set(hashes).count,
                exactDuplicateOfPreviousRate: Double(dupExact.filter { $0 }.count) / Double(frames.count),
                fingerprintDuplicateOfPreviousRate: Double(dupPrint.filter { $0 }.count) / Double(frames.count),
                exactDuplicateRateAfterHEVCDecode: Double(decodedSame) / Double(frames.count),
                pngBytesAllFrames: hashes.reduce(Int64(0)) { $0 + Int64(sizeCache[$1]!.png) },
                formats: formatRows, hevc: hevcRows
            ))

            // OCR：每个序列取几帧，位置覆盖关键帧（0）、GOP 中段与末尾（17、29）、第二个 GOP（45）。
            var jobs: [(variant: String, frame: Int, image: CGImage)] = []
            for i in ocrFrames {
                let image = frames[i].image
                jobs.append(("lossless", i, image))
                for q in heicQualities { jobs.append(("heic q\(q)", i, Codec.decode(data: Codec.heic(image, quality: q)!)!)) }
                for q in jpegQualities { jobs.append(("jpeg q\(q)", i, Codec.decode(data: Codec.jpeg(image, quality: q)!)!)) }
                for name in [hevcVariants[0].name, hevcVariants[1].name, hevcVariants[2].name] {
                    let w = written[name]!
                    jobs.append((name, i, try await FrameStore.image(segmentURL: w.dir.appendingPathComponent(w.refs[i].segment), frameIndex: w.refs[i].frameIndex)))
                }
                jobs.append(("hevc q0.55 2nd generation", i, try await FrameStore.image(
                    segmentURL: gen2Dir.appendingPathComponent(gen2.refs[i].segment), frameIndex: gen2.refs[i].frameIndex)))
                jobs.append(("hevc q0.55 3rd generation", i, try await FrameStore.image(
                    segmentURL: gen3Dir.appendingPathComponent(gen3.refs[i].segment), frameIndex: gen3.refs[i].frameIndex)))
            }
            let snapshot = jobs
            let recognized = try await concurrentMap(Array(snapshot.indices), limit: 4) { _, j in
                try await OCRCompare.lines(snapshot[j].image)
            }
            var lossless: [Int: [String]] = [:]
            for (j, job) in jobs.enumerated() where job.variant == "lossless" { lossless[job.frame] = recognized[j] }
            for (j, job) in jobs.enumerated() {
                samples.append(OCRSample(kind: kind, variant: job.variant, truth: frames[job.frame].lines, lossless: lossless[job.frame]!, got: recognized[j]))
            }
            try? FileManager.default.removeItem(at: work)
            print("  \(kind.rawValue): \(Int(ms(since: started) / 1000))s")
        }

        func rows(_ subset: [OCRSample]) -> [OCRRow] {
            var order: [String] = []
            for s in subset where !order.contains(s.variant) { order.append(s.variant) }
            return order.map { variant in
                let group = subset.filter { $0.variant == variant }
                return OCRRow(
                    variant: variant, frames: group.count,
                    lineRecallVsTruth: Summary(group.map { OCRCompare.lineRecall(truth: $0.truth, got: $0.got) }),
                    charDiceVsTruth: Summary(group.map { OCRCompare.charDice($0.truth, $0.got) }),
                    lineAgreementVsLossless: Summary(group.map { OCRCompare.lineJaccard($0.lossless, $0.got) }),
                    charAgreementVsLossless: Summary(group.map { OCRCompare.charDice($0.lossless, $0.got) })
                )
            }
        }
        var byKind: [String: [OCRRow]] = [:]
        for kind in SyntheticKind.allCases { byKind[kind.rawValue] = rows(samples.filter { $0.kind == kind }) }
        let output = Output(
            width: Synthetic.width, height: Synthetic.height, framesPerSequence: frameCount,
            sequences: sequences, ocrFramesPerSequence: ocrFrames, ocr: rows(samples), ocrByKind: byKind
        )
        try writeJSON(output, to: out.appendingPathComponent("synthetic.json"))
    }

    /// 按文件名顺序解码目录下所有分段的全部帧。
    static func decodeAllSegments(in root: URL) async throws -> [CGImage] {
        var urls: [URL] = []
        if let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) {
            while let url = e.nextObject() as? URL {
                if url.pathExtension == "mp4" { urls.append(url) }
            }
        }
        var result: [CGImage] = []
        for url in urls.sorted(by: { $0.path < $1.path }) {
            result += try await Spool.decodeAll(segmentURL: url)
        }
        return result
    }
}
