import AmaiPerception
import CoreGraphics
import Foundation

/// 探测：数据规模、帧尺寸、单帧编码耗时的量级。用来决定后续实验的抽样规模。
enum Probe {
    static func run(raw: URL) async throws {
        let events = try Spool.frameEvents(root: raw)
        let bySegment = Dictionary(grouping: events, by: \.segment)
        print("frame events: \(events.count), segments referenced: \(bySegment.count)")
        var dims: [String: Int] = [:]
        var mismatches = 0
        var decodeMs: [Double] = []
        var heicMs: [Double] = [], jpegMs: [Double] = []
        let sample = bySegment.keys.sorted().enumerated().filter { $0.offset % 40 == 0 }.map(\.element)
        for seg in sample {
            let url = raw.appendingPathComponent(seg)
            let t = nowNs()
            let frames = try await Spool.decodeAll(segmentURL: url)
            decodeMs.append(ms(since: t) / Double(max(1, frames.count)))
            let expected = (bySegment[seg]!.map(\.frameIndex).max() ?? -1) + 1
            if frames.count != expected { mismatches += 1 }
            if let f = frames.first {
                dims["\(f.width)x\(f.height)", default: 0] += 1
                var t1 = nowNs(); _ = Codec.heic(f, quality: 0.5); heicMs.append(ms(since: t1))
                t1 = nowNs(); _ = Codec.jpeg(f, quality: 0.7); jpegMs.append(ms(since: t1))
            }
        }
        print("sampled segments: \(sample.count), frame-count mismatches: \(mismatches)")
        print("dims: \(dims)")
        print("decode ms/frame: \(Summary(decodeMs))")
        print("heic ms: \(Summary(heicMs))")
        print("jpeg ms: \(Summary(jpegMs))")
    }
}
