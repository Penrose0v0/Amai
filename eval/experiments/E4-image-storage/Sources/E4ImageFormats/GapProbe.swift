import AmaiPerception
import CoreGraphics
import Foundation

/// 分段里有一帧被拿掉（重新封装、时间戳留空）之后，现有的 `FrameStore.image` 读这个帧号会得到什么。
/// 拿掉的是第一个 GOP 的最后一帧（第 29 帧）——这是不重新编码就能安全删掉的位置。
enum GapProbe {
    struct Output: Codable {
        var segmentsTested: Int
        /// 读被删的帧号：抛错的次数。
        var deletedIndexThrows: Int
        /// 读被删的帧号：返回了图像，且与原来的**前一帧**（第 28 帧）逐像素相同的次数。
        var deletedIndexReturnsPreviousFrame: Int
        /// 返回了图像，且与原来的**后一帧**（第 30 帧）逐像素相同的次数。
        var deletedIndexReturnsNextFrame: Int
        /// 返回了图像，但与前后两帧都不同的次数。
        var deletedIndexReturnsOther: Int
        /// 读相邻的帧号（28、30）仍然得到正确画面的比例。
        var neighboursCorrect: Double
    }

    static func run(raw: URL, tmp: URL, out: URL) async throws {
        let work = tmp.appendingPathComponent("gap-probe", isDirectory: true)
        try? FileManager.default.removeItem(at: work)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let events = try Spool.frameEvents(root: raw)
        let grouped = Dictionary(grouping: events, by: \.segment)
        let names = grouped.keys.sorted().enumerated().filter { $0.offset % 14 == 3 }.map(\.element)
        var tested = 0, throwsCount = 0, previous = 0, next = 0, other = 0, neighbourTotal = 0, neighbourOK = 0
        for (i, name) in names.enumerated() {
            let source = raw.appendingPathComponent(name)
            guard ((grouped[name]!.map(\.frameIndex).max() ?? 0) + 1) > 31 else { continue }
            // 基准：用同一个读取接口读原分段。
            var original: [Int: String] = [:]
            for index in [28, 29, 30] {
                original[index] = Codec.pixelHash(try await FrameStore.image(segmentURL: source, frameIndex: index))
            }
            let dest = work.appendingPathComponent("gap\(i).mp4")
            try await Deletion.remux(source: source, dest: dest) { $0 != 29 }
            tested += 1
            do {
                let hash = Codec.pixelHash(try await FrameStore.image(segmentURL: dest, frameIndex: 29))
                if hash == original[28] { previous += 1 } else if hash == original[30] { next += 1 } else { other += 1 }
            } catch {
                throwsCount += 1
            }
            for index in [28, 30] {
                neighbourTotal += 1
                if let image = try? await FrameStore.image(segmentURL: dest, frameIndex: index), Codec.pixelHash(image) == original[index] {
                    neighbourOK += 1
                }
            }
            try? FileManager.default.removeItem(at: dest)
        }
        try? FileManager.default.removeItem(at: work)
        try writeJSON(Output(
            segmentsTested: tested, deletedIndexThrows: throwsCount, deletedIndexReturnsPreviousFrame: previous,
            deletedIndexReturnsNextFrame: next, deletedIndexReturnsOther: other,
            neighboursCorrect: neighbourTotal == 0 ? 0 : Double(neighbourOK) / Double(neighbourTotal)
        ), to: out.appendingPathComponent("gap-probe.json"))
    }
}
