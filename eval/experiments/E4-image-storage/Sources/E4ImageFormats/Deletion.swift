import AmaiCore
import AmaiPerception
import AVFoundation
import CoreGraphics
import Foundation

/// 精确删除的代价。在原分段的**副本**上操作（副本在临时目录），不触碰数据来源。
enum Deletion {
    struct Output: Codable {
        var segments: Int
        var framesPerSegment: Summary
        var originalBytesPerSegment: Summary

        // (1) 整段删除：现状。
        var wholeSegmentUnlinkMs: Summary
        /// 为删 1 帧而连带删掉的其他帧数。
        var collateralFramesWhenDeletingOneFrame: Summary
        /// 为删 1 分钟（6 帧）而连带删掉的其他帧数。
        var collateralFramesWhenDeletingOneMinute: Summary

        // (2) 重新编码整个分段、去掉若干帧（解码全部 → 经 FrameStore 重写）。
        var reencodeDropOneFrameMs: Summary
        var reencodeDropOneFrameCPUms: Summary
        var reencodeBytesWritten: Summary
        var reencodeBytesRatioToOriginal: Summary
        var reencodeDropOneMinuteMs: Summary

        // (2b) 6 帧的短分段：解码 → 去掉 1 帧 → 重写。
        var shortSegmentReencodeDropOneFrameMs: Summary
        var shortSegmentBytes: Summary

        // (3) 不重新编码，只重新封装：丢掉整个第二个 GOP（第 30 帧起）。
        var remuxDropGOPMs: Summary
        var remuxDropGOPBytesWritten: Summary
        var remuxDropGOPSegmentsTested: Int
        /// 保留下来的帧解码后是否与原分段逐像素一致。
        var remuxDropGOPSurvivorsPixelIdentical: Double

        // (4) 不重新编码，丢掉 GOP 中间的一帧（第 10 帧）：验证为什么不可行。
        var remuxDropMidFrameSegmentsTested: Int
        /// 同一 GOP 里排在被删帧之后的帧，解码结果与原来不同的比例。
        var remuxDropMidFrameLaterFramesChanged: Double
        /// 这些帧里，变化的像素占全部像素的比例（均值）。
        var remuxDropMidFrameChangedPixelShare: Summary
        /// 不受影响的后续 GOP 里的帧与原来不同的比例（预期为 0）。
        var remuxDropMidFrameNextGOPChanged: Double
        /// 解码器报错的分段数。
        var remuxDropMidFrameDecodeFailures: Int
        /// 实际解出的帧数与应有帧数（原帧数 − 1）。
        var remuxDropMidFrameDecodedFrames: Summary
        var remuxDropMidFrameExpectedFrames: Summary
        /// 被删帧之前的帧与原来不同的比例（预期为 0）。
        var remuxDropMidFrameEarlierFramesChanged: Double

        // (4b) 对照：丢掉 GOP 的最后一帧（没有帧引用它）。
        var remuxDropGOPTailFrameSegmentsTested: Int
        var remuxDropGOPTailFrameDecodeFailures: Int
        var remuxDropGOPTailFrameSurvivorsPixelIdentical: Double

        // (5) 单张文件。
        var singleFileUnlinkMs: Summary
        var singleFileBytes: Summary
        /// 回扫补遮挡一张：解码 → 画矩形 → 重新编码 → 原子替换。
        var singleFileRewriteMaskedMs: Summary
        var note: String
    }

    static let variant = HEVCVariant(name: "default", maxFrames: 600, keyFrameInterval: 30, quality: 0.55, skipDuplicates: false)

    static func run(raw: URL, tmp: URL, out: URL) async throws {
        let work = tmp.appendingPathComponent("deletion", isDirectory: true)
        try? FileManager.default.removeItem(at: work)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)

        let events = try Spool.frameEvents(root: raw)
        let grouped = Dictionary(grouping: events, by: \.segment)
        let names = grouped.keys.sorted().enumerated().filter { $0.offset % 14 == 7 }.map(\.element)
        var frameCounts: [Double] = [], originalBytes: [Double] = []
        var unlinkMs: [Double] = [], collateral1: [Double] = [], collateral6: [Double] = []
        var reMs: [Double] = [], reCPU: [Double] = [], reBytes: [Double] = [], reRatio: [Double] = [], re6Ms: [Double] = []
        var remuxMs: [Double] = [], remuxBytes: [Double] = []
        var remuxTested = 0, survivorsChecked = 0, survivorsSame = 0
        var midTested = 0, laterTotal = 0, laterChanged = 0, nextTotal = 0, nextChanged = 0, midFailures = 0
        var changedShare: [Double] = []
        var midDecodedCounts: [Double] = [], midExpectedCounts: [Double] = []
        var earlierTotal = 0, earlierChanged = 0
        var shortMs: [Double] = [], shortBytes: [Double] = []
        var tailTested = 0, tailFailures = 0, tailTotal = 0, tailSame = 0
        let base = Date(timeIntervalSince1970: 1_800_000_000)

        for (s, name) in names.enumerated() {
            let source = raw.appendingPathComponent(name)
            let copy = work.appendingPathComponent("seg\(s).mp4")
            try FileManager.default.copyItem(at: source, to: copy)
            let size = Double(fileSize(copy))
            originalBytes.append(size)

            // 基准：原分段的解码结果。
            let decoded = try await Spool.decodeAll(segmentURL: copy)
            let n = decoded.count
            frameCounts.append(Double(n))
            collateral1.append(Double(n - 1))
            collateral6.append(Double(max(0, n - 6)))
            let hashes = decoded.map { Codec.pixelHash($0)! }

            // (2) 重新编码，去掉中间一帧 / 中间 6 帧。包含解码的时间。
            for (drop, sink) in [(1, 0), (6, 1)] {
                let dir = work.appendingPathComponent("re\(s)-\(drop)", isDirectory: true)
                let cpu0 = processCPUms(), t0 = nowNs()
                let again = try await Spool.decodeAll(segmentURL: copy)
                let from = max(0, n / 2 - drop / 2)
                let kept = again.enumerated().filter { !($0.offset >= from && $0.offset < from + drop) }
                let written = try await Segments.write(
                    frames: kept.enumerated().map { ($0.element.element, base.addingTimeInterval(Double($0.offset) * 10)) },
                    displayId: 1, variant: variant, root: dir
                )
                let elapsed = ms(since: t0)
                if sink == 0 {
                    reMs.append(elapsed)
                    reCPU.append(processCPUms() - cpu0)
                    reBytes.append(Double(written.bytes))
                    reRatio.append(Double(written.bytes) / size)
                } else {
                    re6Ms.append(elapsed)
                }
                try? FileManager.default.removeItem(at: dir)
            }

            // (2b) 短分段（6 帧一段、一段一个 GOP）：先把前 6 帧写成一个短分段，再测"解码 → 去掉 1 帧 → 重写"。
            if n >= 6 {
                let shortVariant = HEVCVariant(name: "seg6", maxFrames: 6, keyFrameInterval: 6, quality: 0.55, skipDuplicates: false)
                let srcDir = work.appendingPathComponent("short\(s)", isDirectory: true)
                let src = try await Segments.write(
                    frames: decoded.prefix(6).enumerated().map { ($0.element, base.addingTimeInterval(Double($0.offset) * 10)) },
                    displayId: 1, variant: shortVariant, root: srcDir
                )
                shortBytes.append(Double(src.bytes))
                let srcURL = srcDir.appendingPathComponent(src.refs[0].segment)
                let dstDir = work.appendingPathComponent("short\(s)-re", isDirectory: true)
                let t0 = nowNs()
                let again = try await Spool.decodeAll(segmentURL: srcURL)
                let kept = again.enumerated().filter { $0.offset != 2 }
                _ = try await Segments.write(
                    frames: kept.enumerated().map { ($0.element.element, base.addingTimeInterval(Double($0.offset) * 10)) },
                    displayId: 1, variant: shortVariant, root: dstDir
                )
                shortMs.append(ms(since: t0))
                try? FileManager.default.removeItem(at: srcDir)
                try? FileManager.default.removeItem(at: dstDir)
            }

            // (3) 重新封装，丢掉第二个 GOP。
            if n > 31 {
                let dest = work.appendingPathComponent("remux\(s).mp4")
                let t0 = nowNs()
                try await remux(source: copy, dest: dest) { $0 < 30 }
                remuxMs.append(ms(since: t0))
                remuxBytes.append(Double(fileSize(dest)))
                remuxTested += 1
                let survivors = try await Spool.decodeAll(segmentURL: dest)
                for (i, image) in survivors.enumerated() where i < 30 {
                    survivorsChecked += 1
                    if Codec.pixelHash(image) == hashes[i] { survivorsSame += 1 }
                }
                if survivors.count != 30 { survivorsChecked += abs(30 - survivors.count) }
                try? FileManager.default.removeItem(at: dest)
            }

            // (4) 重新封装，丢掉第 10 帧（GOP 中间的预测帧）。
            if n > 12 {
                let dest = work.appendingPathComponent("mid\(s).mp4")
                try await remux(source: copy, dest: dest) { $0 != 10 }
                midTested += 1
                let (after, error) = try await Spool.decodeAvailable(segmentURL: dest)
                if error != nil { midFailures += 1 }
                midDecodedCounts.append(Double(after.count))
                midExpectedCounts.append(Double(n - 1))
                // 被删帧之前的帧应当不受影响。
                for j in 0..<min(10, after.count) {
                    earlierTotal += 1
                    if Codec.pixelHash(after[j]) != hashes[j] { earlierChanged += 1 }
                }
                // 解码器若把剩余的帧都解了出来（数量对得上），逐帧与原来的解码结果比较。
                if after.count == n - 1 {
                    for j in 10..<after.count {
                        let originalIndex = j + 1
                        let same = Codec.pixelHash(after[j]) == hashes[originalIndex]
                        if originalIndex < 30 {
                            laterTotal += 1
                            if !same {
                                laterChanged += 1
                                changedShare.append(changedPixelShare(after[j], decoded[originalIndex]))
                            }
                        } else {
                            nextTotal += 1
                            if !same { nextChanged += 1 }
                        }
                    }
                }
                try? FileManager.default.removeItem(at: dest)
            }

            // (4b) 对照：丢掉第一个 GOP 的最后一帧（第 29 帧，没有别的帧引用它）。时间戳同样出现空缺，
            // 用来区分"解码失败是因为缺了参考帧"还是"因为时间戳不连续"。
            if n > 31 {
                let dest = work.appendingPathComponent("tail\(s).mp4")
                try await remux(source: copy, dest: dest) { $0 != 29 }
                tailTested += 1
                let (after, error) = try await Spool.decodeAvailable(segmentURL: dest)
                if error != nil || after.count != n - 1 {
                    tailFailures += 1
                } else {
                    for j in 0..<after.count {
                        tailTotal += 1
                        if Codec.pixelHash(after[j]) == hashes[j < 29 ? j : j + 1] { tailSame += 1 }
                    }
                }
                try? FileManager.default.removeItem(at: dest)
            }

            // (1) 整段删除。
            let t0 = nowNs()
            try FileManager.default.removeItem(at: copy)
            unlinkMs.append(ms(since: t0))
            if s % 5 == 0 { print("  segment \(s + 1)/\(names.count)") }
        }

        // (5) 单张文件：用其中一个分段的帧写成 HEIC，再逐个删除 / 改写。
        var singleUnlink: [Double] = [], singleBytes: [Double] = [], rewrite: [Double] = []
        if let name = names.first {
            let images = try await Spool.decodeAll(segmentURL: raw.appendingPathComponent(name))
            var urls: [URL] = []
            for (i, image) in images.enumerated() {
                let url = work.appendingPathComponent("single\(i).heic")
                let data = Codec.heic(image, quality: 0.5)!
                try data.write(to: url, options: .atomic)
                singleBytes.append(Double(data.count))
                urls.append(url)
            }
            let rects = [CGRect(x: 300, y: 400, width: 360, height: 24)]
            for url in urls {
                let t = nowNs()
                let image = Codec.decode(url: url)!
                let masked = Codec.cover(image, rects: rects)!
                try Codec.heic(masked, quality: 0.5)!.write(to: url, options: .atomic)
                rewrite.append(ms(since: t))
            }
            for url in urls {
                let t = nowNs()
                try FileManager.default.removeItem(at: url)
                singleUnlink.append(ms(since: t))
            }
        }
        try? FileManager.default.removeItem(at: work)

        let output = Output(
            segments: names.count, framesPerSegment: Summary(frameCounts), originalBytesPerSegment: Summary(originalBytes),
            wholeSegmentUnlinkMs: Summary(unlinkMs),
            collateralFramesWhenDeletingOneFrame: Summary(collateral1), collateralFramesWhenDeletingOneMinute: Summary(collateral6),
            reencodeDropOneFrameMs: Summary(reMs), reencodeDropOneFrameCPUms: Summary(reCPU),
            reencodeBytesWritten: Summary(reBytes), reencodeBytesRatioToOriginal: Summary(reRatio), reencodeDropOneMinuteMs: Summary(re6Ms),
            shortSegmentReencodeDropOneFrameMs: Summary(shortMs), shortSegmentBytes: Summary(shortBytes),
            remuxDropGOPMs: Summary(remuxMs), remuxDropGOPBytesWritten: Summary(remuxBytes), remuxDropGOPSegmentsTested: remuxTested,
            remuxDropGOPSurvivorsPixelIdentical: survivorsChecked == 0 ? 0 : Double(survivorsSame) / Double(survivorsChecked),
            remuxDropMidFrameSegmentsTested: midTested,
            remuxDropMidFrameLaterFramesChanged: laterTotal == 0 ? 0 : Double(laterChanged) / Double(laterTotal),
            remuxDropMidFrameChangedPixelShare: Summary(changedShare),
            remuxDropMidFrameNextGOPChanged: nextTotal == 0 ? 0 : Double(nextChanged) / Double(nextTotal),
            remuxDropMidFrameDecodeFailures: midFailures,
            remuxDropMidFrameDecodedFrames: Summary(midDecodedCounts), remuxDropMidFrameExpectedFrames: Summary(midExpectedCounts),
            remuxDropMidFrameEarlierFramesChanged: earlierTotal == 0 ? 0 : Double(earlierChanged) / Double(earlierTotal),
            remuxDropGOPTailFrameSegmentsTested: tailTested, remuxDropGOPTailFrameDecodeFailures: tailFailures,
            remuxDropGOPTailFrameSurvivorsPixelIdentical: tailTotal == 0 ? 0 : Double(tailSame) / Double(tailTotal),
            singleFileUnlinkMs: Summary(singleUnlink), singleFileBytes: Summary(singleBytes), singleFileRewriteMaskedMs: Summary(rewrite),
            note: "重新编码的耗时包含解码原分段；文件删除只是 unlink，不是安全擦除（各格式相同）。"
        )
        try writeJSON(output, to: out.appendingPathComponent("deletion.json"))
    }

    /// 不重新编码：把压缩样本原样拷到新文件，只保留 `keep` 选中的帧（时间戳不变）。
    static func remux(source: URL, dest: URL, keep: (Int) -> Bool) async throws {
        let asset = AVURLAsset(url: source)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw CocoaError(.fileReadCorruptFile) }
        let formats = try await track.load(.formatDescriptions)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? CocoaError(.fileReadCorruptFile) }
        let writer = try AVAssetWriter(outputURL: dest, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: formats.first)
        input.expectsMediaDataInRealTime = false
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)
        var index = 0
        while let sample = output.copyNextSampleBuffer() {
            // 分片文件的读取器可能返回不含样本的缓冲。
            guard CMSampleBufferGetNumSamples(sample) > 0 else { continue }
            defer { index += 1 }
            guard keep(index) else { continue }
            var waited = 0
            while !input.isReadyForMoreMediaData, waited < 500 {
                try await Task.sleep(for: .milliseconds(2))
                waited += 1
            }
            guard input.append(sample) else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        }
        input.markAsFinished()
        await writer.finishWriting()
        if writer.status == .failed { throw writer.error ?? CocoaError(.fileWriteUnknown) }
    }

    /// 两幅同尺寸图像里，任一通道相差超过 8 的像素占比。
    static func changedPixelShare(_ a: CGImage, _ b: CGImage) -> Double {
        guard let x = Codec.bgraPixels(a), let y = Codec.bgraPixels(b), x.count == y.count else { return 1 }
        var changed = 0
        var i = 0
        while i < x.count {
            if abs(Int(x[i]) - Int(y[i])) > 8 || abs(Int(x[i + 1]) - Int(y[i + 1])) > 8 || abs(Int(x[i + 2]) - Int(y[i + 2])) > 8 { changed += 1 }
            i += 4
        }
        return Double(changed) / Double(x.count / 4)
    }
}
