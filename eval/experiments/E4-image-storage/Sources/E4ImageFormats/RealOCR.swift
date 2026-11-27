import AmaiCore
import AmaiPerception
import CoreGraphics
import Foundation

/// 真实帧上的 OCR 一致率。基准是原 HEVC 分段的解码结果（`FrameStore.image`，即产品的读取路径），
/// 各变体都是在这个解码结果上再编码一次（二次有损）。只输出比例与计数，不输出任何识别文字。
enum RealOCR {
    struct Row: Codable {
        var variant: String
        var frames: Int
        var meanBytes: Double?
        var lineAgreement: Summary
        var charAgreement: Summary
        var lineAgreementP5: Double
        var charAgreementP5: Double
    }

    struct Output: Codable {
        var sampledFrames: Int
        var referenceLinesPerFrame: Summary
        var referenceCharactersPerFrame: Summary
        var rows: [Row]
        var note: String
    }

    static let variant = HEVCVariant(name: "default", maxFrames: 600, keyFrameInterval: 30, quality: 0.55, skipDuplicates: false)

    static func run(raw: URL, tmp: URL, out: URL, sampleCount: Int) async throws {
        let work = tmp.appendingPathComponent("real-ocr", isDirectory: true)
        try? FileManager.default.removeItem(at: work)
        let events = try Spool.frameEvents(root: raw)
        let grouped = Dictionary(grouping: events, by: \.segment)
        let names = grouped.keys.sorted()
        let step = max(1, names.count / sampleCount)
        var rng = SeededRNG(seed: 4)
        let base = Date(timeIntervalSince1970: 1_800_000_000)

        struct Job { var sample: Int; var variant: String; var image: CGImage; var bytes: Int? }
        var jobs: [Job] = []
        var sample = 0
        for name in stride(from: step / 2, to: names.count, by: step).map({ names[$0] }) {
            // 优先取画面有变化的帧（未被标为重复），避免样本集中在静止画面。
            let candidates = grouped[name]!.filter { !$0.duplicateFlag }
            guard let pick = (candidates.isEmpty ? grouped[name]! : candidates).randomElement(using: &rng) else { continue }
            let url = raw.appendingPathComponent(name)
            guard let reference = try? await FrameStore.image(segmentURL: url, frameIndex: pick.frameIndex) else { continue }
            jobs.append(Job(sample: sample, variant: "reference", image: reference, bytes: nil))
            jobs.append(Job(sample: sample, variant: "control: png round trip", image: Codec.decode(data: Codec.png(reference)!)!, bytes: nil))
            jobs.append(Job(sample: sample, variant: "control: shifted by 1 px", image: shifted(reference), bytes: nil))
            for q in RealStorage.heicQualities {
                let data = Codec.heic(reference, quality: q)!
                jobs.append(Job(sample: sample, variant: "heic q\(q)", image: Codec.decode(data: data)!, bytes: data.count))
            }
            for q in RealStorage.jpegQualities {
                let data = Codec.jpeg(reference, quality: q)!
                jobs.append(Job(sample: sample, variant: "jpeg q\(q)", image: Codec.decode(data: data)!, bytes: data.count))
            }
            // HEVC 二次、三次编码：把整个分段解码后经 FrameStore 重写（"为删帧而重新编码分段"的代际损失）。
            var generation = try await Spool.decodeAll(segmentURL: url)
            for g in 2...3 {
                let dir = work.appendingPathComponent("s\(sample)-g\(g)", isDirectory: true)
                let written = try await Segments.write(
                    frames: generation.enumerated().map { ($0.element, base.addingTimeInterval(Double($0.offset) * 10)) },
                    displayId: 1, variant: variant, root: dir
                )
                guard pick.frameIndex < written.refs.count else { break }
                let ref = written.refs[pick.frameIndex]
                let segmentURL = dir.appendingPathComponent(ref.segment)
                let image = try await FrameStore.image(segmentURL: segmentURL, frameIndex: ref.frameIndex)
                jobs.append(Job(sample: sample, variant: "hevc q0.55 generation \(g) (segment re-encoded)", image: image, bytes: nil))
                generation = try await Spool.decodeAll(segmentURL: segmentURL)
                try? FileManager.default.removeItem(at: dir)
            }
            sample += 1
        }
        try? FileManager.default.removeItem(at: work)
        print("samples: \(sample), OCR runs: \(jobs.count)")

        let started = nowNs()
        let snapshot = jobs
        let recognized = try await concurrentMap(Array(snapshot.indices), limit: 4) { _, j in
            try await OCRCompare.lines(snapshot[j].image)
        }
        print("OCR done in \(Int(ms(since: started) / 1000))s")

        var reference: [Int: [String]] = [:]
        for (j, job) in jobs.enumerated() where job.variant == "reference" { reference[job.sample] = recognized[j] }
        var order: [String] = []
        for job in jobs where job.variant != "reference" && !order.contains(job.variant) { order.append(job.variant) }
        let rows = order.map { name -> Row in
            let indices = jobs.indices.filter { jobs[$0].variant == name }
            let line = indices.map { OCRCompare.lineJaccard(reference[jobs[$0].sample]!, recognized[$0]) }
            let char = indices.map { OCRCompare.charDice(reference[jobs[$0].sample]!, recognized[$0]) }
            let bytes = indices.compactMap { jobs[$0].bytes }
            return Row(
                variant: name, frames: indices.count,
                meanBytes: bytes.isEmpty ? nil : Double(bytes.reduce(0, +)) / Double(bytes.count),
                lineAgreement: Summary(line), charAgreement: Summary(char),
                lineAgreementP5: Summary.percentile(line.sorted(), 0.05), charAgreementP5: Summary.percentile(char.sorted(), 0.05)
            )
        }
        let output = Output(
            sampledFrames: sample,
            referenceLinesPerFrame: Summary(reference.values.map { Double($0.count) }),
            referenceCharactersPerFrame: Summary(reference.values.map { Double($0.reduce(0) { $0 + $1.count }) }),
            rows: rows,
            note: "基准帧本身是 HEVC（q0.55）的解码结果；各变体是二次有损。一致率是与基准帧识别结果的比较，不是与真值的比较。"
        )
        try writeJSON(output, to: out.appendingPathComponent("real-ocr.json"))
    }

    /// 向右下平移 1 像素（边缘复制）：给出 OCR 自身对无关扰动的敏感度，作为一致率的噪声基线。
    static func shifted(_ image: CGImage) -> CGImage {
        let w = image.width, h = image.height
        let ctx = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: Codec.srgb,
            bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        )!
        ctx.interpolationQuality = .none
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        ctx.draw(image, in: CGRect(x: 1, y: -1, width: w, height: h))
        return ctx.makeImage()!
    }
}
