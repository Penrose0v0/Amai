import AmaiCore
import AmaiPerception
import AVFoundation
import CoreGraphics
import Foundation

/// 写入与随机读取的耗时。全部顺序执行（不并发），计时用单调时钟，CPU 用进程累计 CPU 时间的差值。
enum Timing {
    struct WriteRow: Codable {
        var name: String
        var frames: Int
        /// 每帧调用耗时（HEVC：`FrameStore.append` 返回为止；单张：编码 + 原子写文件）。
        var perFrameMs: Summary
        /// 总墙钟时间 / 帧数（HEVC 含分段收尾）。
        var wallMsPerFrame: Double
        /// 进程 CPU 时间 / 帧数。硬件编码器（媒体引擎）里的工作不计入。
        var cpuMsPerFrame: Double
        var bytesPerFrame: Double
    }

    struct ReadRow: Codable {
        var name: String
        var reads: Int
        var ms: Summary
        var firstCallMs: Double?
    }

    struct Output: Codable {
        var source: String
        var frames: Int
        var dimension: String
        var write: [WriteRow]
        var hashing: [String: Summary]
        var read: [ReadRow]
        var hevcReadByPositionInGOP: [String: Summary]
        var masking: [String: Summary]
        var note: String
    }

    static let hevcDefault = HEVCVariant(name: "hevc default (FrameStore, gop30, q0.55)", maxFrames: 600, keyFrameInterval: 30, quality: 0.55, skipDuplicates: false)
    static let hevcSeg6 = HEVCVariant(name: "hevc seg6/gop6 (FrameStore, q0.55)", maxFrames: 6, keyFrameInterval: 6, quality: 0.55, skipDuplicates: false)

    /// `raw` 为 nil 时用合成的滚动序列。
    static func run(raw: URL?, tmp: URL, out: URL) async throws {
        let work = tmp.appendingPathComponent(raw == nil ? "timing-synthetic" : "timing-real", isDirectory: true)
        try? FileManager.default.removeItem(at: work)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)

        // 输入帧：真实数据取均匀分布的 6 个分段的全部帧（保持原有的先后顺序与时间）；合成数据取滚动序列。
        var frames: [(image: CGImage, time: Date)] = []
        var originalPicks: [(url: URL, frameIndex: Int)] = []
        var originalSegments: [(url: URL, count: Int)] = []
        if let raw {
            let events = try Spool.frameEvents(root: raw)
            let grouped = Dictionary(grouping: events, by: \.segment)
            let names = grouped.keys.sorted()
            let step = max(1, names.count / 6)
            for name in stride(from: step / 2, to: names.count, by: step).prefix(6).map({ names[$0] }) {
                let images = try await Spool.decodeAll(segmentURL: raw.appendingPathComponent(name))
                for e in grouped[name]!.sorted(by: { $0.frameIndex < $1.frameIndex }) where e.frameIndex < images.count {
                    frames.append((images[e.frameIndex], e.wallTime))
                }
            }
            // 读取测试直接用磁盘上的原分段（生产环境的真实产物）。
            var rng = SeededRNG(seed: 7)
            for name in names {
                let count = (grouped[name]!.map(\.frameIndex).max() ?? -1) + 1
                originalSegments.append((raw.appendingPathComponent(name), count))
            }
            for _ in 0..<400 {
                let s = originalSegments.randomElement(using: &rng)!
                originalPicks.append((s.url, Int.random(in: 0..<s.count, using: &rng)))
            }
        } else {
            let base = Date(timeIntervalSince1970: 1_800_000_000)
            frames = Synthetic.sequence(.scroll, frames: 120).enumerated().map { ($0.element.image, base.addingTimeInterval(Double($0.offset) * 10)) }
        }
        // 真实帧按时间排序后重新编号成连续的 10 秒节奏，避免跨分段的时间跳跃影响 FrameStore 的轮换。
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        frames = frames.enumerated().map { ($0.element.image, base.addingTimeInterval(Double($0.offset) * 10)) }
        let n = frames.count
        print("frames: \(n)")

        // 预热：各编码器首次调用有一次性的初始化开销。
        _ = Codec.heic(frames[0].image, quality: 0.5)
        _ = Codec.jpeg(frames[0].image, quality: 0.7)
        _ = try await Segments.write(frames: Array(frames.prefix(2)), displayId: 9, variant: hevcDefault, root: work.appendingPathComponent("warmup"))

        var write: [WriteRow] = []

        // HEVC：现有 FrameStore。
        var hevcRefs: [String: (dir: URL, refs: [FrameStore.FrameRef])] = [:]
        for variant in [hevcDefault, hevcSeg6] {
            let dir = work.appendingPathComponent(variant.maxFrames == 6 ? "hevc-seg6" : "hevc-default", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let store = FrameStore(root: dir, configuration: variant.configuration, timeZone: TimeZone(identifier: "UTC")!)
            var per: [Double] = []
            var refs: [FrameStore.FrameRef] = []
            let cpu0 = processCPUms(), t0 = nowNs()
            for f in frames {
                let t = nowNs()
                refs.append(try await store.append(f.image, displayId: 1, at: f.time))
                per.append(ms(since: t))
            }
            await store.finishSegment()
            let wall = ms(since: t0), cpu = processCPUms() - cpu0
            write.append(WriteRow(
                name: variant.name, frames: n, perFrameMs: Summary(per), wallMsPerFrame: wall / Double(n),
                cpuMsPerFrame: cpu / Double(n), bytesPerFrame: Double(directoryBytes(dir).bytes) / Double(n)
            ))
            hevcRefs[variant.name] = (dir, refs)
        }

        // 单张：编码 + 原子写文件（与 RawSpool.append 写 payload 的方式相同）。
        var singleFiles: [String: [URL]] = [:]
        let singles: [(String, String, (CGImage) -> Data?)] = [
            ("heic q0.5", "heic", { Codec.heic($0, quality: 0.5) }),
            ("heic q0.7", "heic", { Codec.heic($0, quality: 0.7) }),
            ("jpeg q0.7", "jpg", { Codec.jpeg($0, quality: 0.7) }),
            ("jpeg q0.9", "jpg", { Codec.jpeg($0, quality: 0.9) }),
        ]
        for (name, ext, encode) in singles {
            let dir = work.appendingPathComponent(name.replacingOccurrences(of: " ", with: "-"), isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var per: [Double] = []
            var urls: [URL] = []
            var bytes = 0
            let cpu0 = processCPUms(), t0 = nowNs()
            for (i, f) in frames.enumerated() {
                let t = nowNs()
                let data = encode(f.image)!
                let url = dir.appendingPathComponent(String(format: "%05d.%@", i, ext))
                try data.write(to: url, options: .atomic)
                per.append(ms(since: t))
                urls.append(url)
                bytes += data.count
            }
            let wall = ms(since: t0), cpu = processCPUms() - cpu0
            write.append(WriteRow(
                name: name + " (encode + atomic write)", frames: n, perFrameMs: Summary(per), wallMsPerFrame: wall / Double(n),
                cpuMsPerFrame: cpu / Double(n), bytesPerFrame: Double(bytes) / Double(n)
            ))
            singleFiles[name] = urls
        }

        // 去重所需的哈希。
        var hashing: [String: Summary] = [:]
        var sha: [Double] = [], print_: [Double] = [], shaFile: [Double] = []
        for (i, f) in frames.enumerated() where i % 4 == 0 {
            var t = nowNs(); _ = Codec.pixelHash(f.image); sha.append(ms(since: t))
            t = nowNs(); _ = ScreenFingerprint(image: f.image); print_.append(ms(since: t))
            let data = try Data(contentsOf: singleFiles["heic q0.5"]![i])
            t = nowNs(); _ = Codec.sha256(Array(data)); shaFile.append(ms(since: t))
        }
        hashing["sha256 of BGRA pixels (ms)"] = Summary(sha)
        hashing["ScreenFingerprint (dHash + 128x128 grid) (ms)"] = Summary(print_)
        hashing["sha256 of encoded HEIC file (ms)"] = Summary(shaFile)

        // 读取。
        var read: [ReadRow] = []
        var byPosition: [String: [Double]] = [:]
        var rng = SeededRNG(seed: 11)

        func timeHEVC(_ name: String, picks: [(url: URL, frameIndex: Int)], gop: Int?) async throws {
            var first: Double?
            var times: [Double] = []
            for p in picks {
                let t = nowNs()
                _ = try await FrameStore.image(segmentURL: p.url, frameIndex: p.frameIndex)
                let elapsed = ms(since: t)
                if first == nil { first = elapsed; continue }
                times.append(elapsed)
                if let gop {
                    let pos = p.frameIndex % gop
                    let bucket = pos == 0 ? "pos 0 (keyframe)" : pos < 10 ? "pos 1-9" : pos < 20 ? "pos 10-19" : "pos 20-29"
                    byPosition[bucket, default: []].append(elapsed)
                }
            }
            read.append(ReadRow(name: name, reads: times.count, ms: Summary(times), firstCallMs: first))
        }

        if !originalPicks.isEmpty {
            try await timeHEVC("hevc original segments, random frame (FrameStore.image)", picks: originalPicks, gop: 30)
            // 连续读：同一分段按帧号依次读（每次调用都重新打开分段并从关键帧解码）。
            var sequential: [(URL, Int)] = []
            for s in originalSegments.enumerated().filter({ $0.offset % 40 == 0 }).map(\.element) {
                for i in 0..<s.count { sequential.append((s.url, i)) }
            }
            try await timeHEVC("hevc original segments, sequential frames (FrameStore.image per frame)", picks: sequential.map { (url: $0.0, frameIndex: $0.1) }, gop: nil)
            // 连续读的高效做法：一次顺序解码整个分段。
            var perFrame: [Double] = []
            for s in originalSegments.enumerated().filter({ $0.offset % 10 == 0 }).map(\.element) {
                let t = nowNs()
                let images = try await Spool.decodeAll(segmentURL: s.url)
                perFrame.append(ms(since: t) / Double(max(1, images.count)))
            }
            read.append(ReadRow(name: "hevc original segments, whole-segment sequential decode (AVAssetReader), per frame", reads: perFrame.count, ms: Summary(perFrame), firstCallMs: nil))
        }
        for variant in [hevcDefault, hevcSeg6] {
            let w = hevcRefs[variant.name]!
            var picks: [(url: URL, frameIndex: Int)] = []
            for _ in 0..<300 {
                let r = w.refs.randomElement(using: &rng)!
                picks.append((w.dir.appendingPathComponent(r.segment), r.frameIndex))
            }
            try await timeHEVC("\(variant.name), random frame", picks: picks, gop: originalPicks.isEmpty && variant.maxFrames != 6 ? 30 : nil)
        }
        for (name, _, _) in singles {
            let urls = singleFiles[name]!
            var first: Double?
            var times: [Double] = []
            for _ in 0..<300 {
                let url = urls.randomElement(using: &rng)!
                let t = nowNs()
                _ = Codec.decode(url: url)
                let elapsed = ms(since: t)
                if first == nil { first = elapsed; continue }
                times.append(elapsed)
            }
            read.append(ReadRow(name: "\(name), random file", reads: times.count, ms: Summary(times), firstCallMs: first))
            times = []
            for url in urls {
                let t = nowNs()
                _ = Codec.decode(url: url)
                times.append(ms(since: t))
            }
            read.append(ReadRow(name: "\(name), sequential files", reads: times.count, ms: Summary(times), firstCallMs: nil))
        }

        // 读取时遮挡：在解码结果上画 5 个矩形；以及像 SpoolReader 那样再编码成 JPEG 返回。
        var cover: [Double] = [], jpegOut: [Double] = []
        let rects = (0..<5).map { CGRect(x: 100 + $0 * 250, y: 120 + $0 * 160, width: 320, height: 22) }
        for (i, f) in frames.enumerated() where i % 4 == 0 {
            var t = nowNs()
            let masked = Codec.cover(f.image, rects: rects)!
            cover.append(ms(since: t))
            t = nowNs()
            _ = try JPEGEncoder.encode(masked, quality: 0.85)
            jpegOut.append(ms(since: t))
        }

        let output = Output(
            source: raw == nil ? "synthetic scroll sequence" : "real frames (6 segments, decoded from HEVC)",
            frames: n, dimension: "\(frames[0].image.width)x\(frames[0].image.height)",
            write: write, hashing: hashing, read: read,
            hevcReadByPositionInGOP: byPosition.mapValues { Summary($0) },
            masking: ["draw 5 solid rects on decoded frame (ms)": Summary(cover), "JPEG q0.85 re-encode for return (ms)": Summary(jpegOut)],
            note: "读取都是文件已在系统页缓存里的情况（文件刚写入或刚复制）；没有做清空页缓存的冷读（需要管理员权限）。firstCallMs 是进程内该路径的第一次调用，含框架初始化。"
        )
        try writeJSON(output, to: out.appendingPathComponent(raw == nil ? "timing-synthetic.json" : "timing-real.json"))
        try? FileManager.default.removeItem(at: work)
    }
}
