import AmaiCore
import CoreGraphics
import CryptoKit
import Foundation

/// 合成的采集批次：由（设备代号，序号）完全决定，所以核对的一方可以独立算出应有的内容。全部虚构。
///
/// - 每批一个只属于这台设备的窗口；每 7 批带一条假凭据，应在封装时涂掉。
/// - 每 4 批另有一个"共享"窗口：两台设备上应用、标题、文字、时间、显示器与窗口编号、画面都一样。
///   内容块应当只存一份，而感知数据各归各的设备，图像也各自附上。
struct SyntheticCapture {
    static let secret = "sk-ant-api03-ProbeProbeProbeProbe0123456789abcdefghij"

    let tag: String
    let base: TimeInterval
    /// 每几批带画面；0 表示不带。
    let imagesEvery: Int

    struct Surface {
        var id: UUID
        var title: String
        var lines: [String]
        var window: UInt32
        var imageSeed: Int?
        var shared: Bool
    }

    func batchId(_ n: Int) -> UUID { Self.uuid("\(tag):\(n):batch") }

    func surfaces(_ n: Int) -> [Surface] {
        let picture = imagesEvery > 0 && n % imagesEvery == 0
        let seed = tag.utf8.reduce(0) { $0 &+ Int($1) } * 1000 + n
        var lines = ["node \(tag) batch \(n)", "only on node \(tag): walrus \(n)"]
        if n % 7 == 0 { lines.append("export ANTHROPIC_API_KEY=\(Self.secret)") }
        var out = [Surface(
            id: Self.uuid("\(tag):\(n):own"), title: "Probe \(tag) \(n / 10)", lines: lines, window: 7, imageSeed: picture ? seed : nil, shared: false
        )]
        if n % 4 == 0 {
            out.append(Surface(
                id: Self.uuid("\(tag):\(n):shared"), title: "Shared document", lines: ["the same text on both nodes", "shared page \(n)"],
                window: 9, imageSeed: imagesEvery > 0 ? n : nil, shared: true
            ))
        }
        return out
    }

    func batch(_ n: Int) -> CaptureBatch {
        let frame = CGRect(x: 100, y: 100, width: 400, height: 300)
        let surfaces = surfaces(n).enumerated().map { order, surface in
            CapturedSurface(
                id: surface.id, scope: .window, displayId: 1, windowId: surface.window, appName: "Notes", bundleId: "com.apple.Notes",
                windowTitle: surface.title, isFocused: order == 0,
                text: .fresh(OCRResult(lines: surface.lines.enumerated().map {
                    OCRLine(text: $1, confidence: 0.9, box: OCRBox(x: 0.1, y: 0.06 * Double($0) + 0.05, width: 0.6, height: 0.05))
                })),
                rawRef: nil,
                window: WindowSurface(
                    pid: 42, frame: frame, layer: 0, zOrder: order, visibleRegion: [frame], visibleFraction: 1, imageState: .changed, imageCoverage: frame
                ),
                accessibility: .skipped("budget"),
                image: surface.imageSeed.map { CapturedImage(jpeg: Self.picture(seed: $0), displayPixelHeight: 800) }
            )
        }
        return CaptureBatch(
            id: batchId(n), wallTime: Date(timeIntervalSince1970: base + Double(n)), monoTime: UInt64(n) * 1_000_000_000, trigger: CaptureTrigger(.click),
            idleSeconds: 1, skipReason: nil, surfaces: surfaces,
            displays: [CapturedDisplay(displayId: 1, bounds: CGRect(x: 0, y: 0, width: 1280, height: 800), pixelWidth: 2560, pixelHeight: 1600)],
            excludedWindowCount: 0, keyIdleSeconds: 1
        )
    }

    /// 由名字得出的标识（UUIDv7 的版本与变体位）。
    static func uuid(_ name: String) -> UUID {
        var b = Array(SHA256.hash(data: Data(name.utf8)).prefix(16))
        b[6] = b[6] & 0x0F | 0x70
        b[8] = b[8] & 0x3F | 0x80
        return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
    }

    static func picture(seed: Int) -> Data {
        let (width, height) = (800, 600)
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        for row in 0..<24 {
            context.setFillColor(
                red: CGFloat((row * 37 + seed * 11) % 255) / 255, green: CGFloat((row * 91 + seed * 7) % 255) / 255,
                blue: CGFloat(seed / 255 % 255) / 255, alpha: 1
            )
            context.fill(CGRect(x: 0, y: row * height / 24, width: width, height: height / 24 + 1))
        }
        return ImageCodec.jpeg(context.makeImage()!, quality: 0.9)!
    }
}
