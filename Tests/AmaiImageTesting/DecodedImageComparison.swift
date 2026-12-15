import AmaiCore
import CoreGraphics
import Foundation

/// 两份图像解码后的比较：同一幅已脱敏的画面经不同的 HEIC 编码器编码，解码后应当只差有损编码的误差，
/// 而且参照图里涂黑的区域（凭据行、密码框、可见范围之外的画布）在另一份里也必须是黑的。
///
/// 为什么需要它：ImageIO 的 HEIC 编码走 VideoToolbox，硬件编码器（AVE）建不起会话时退回软件编码器（VCPHEVC），
/// 两者各自确定、输出不同（机器负载高、媒体引擎被占用时发生）。所以"同一幅画面编码两次得到同样的字节"不成立，
/// 比较图像文件的测试在字节不同时用这里的比较。
///
/// 阈值的依据：同一张图经硬件与软件编码器各编一次，解码后逐通道最大差 41、平均差 1.4；
/// 涂黑区域内部（离边缘至少 2 像素）在另一份里的最大亮度 12。露出内容的区域亮度在 128 以上（合成画面的蓝色通道恒为 0.5）。
///
/// 只给测试用（`Tests/` 下的普通 target，只有测试 target 依赖它）。
public enum DecodedImageComparison {
    public static let maxChannelDelta = 64
    public static let maxMeanDelta = 3.0
    /// 参照图里"黑"的上限。
    public static let blackLevel = 8
    /// 参照图涂黑区域的内部在另一份里允许的最大亮度。
    public static let maskLeakLimit = 24
    /// 只检查涂黑区域的内部：边缘几个像素受块效应影响。
    public static let maskMargin = 2

    public struct Pixels: Sendable {
        public let width: Int, height: Int
        public let rgba: [UInt8]
        public func level(_ index: Int) -> Int { Int(max(rgba[index * 4], rgba[index * 4 + 1], rgba[index * 4 + 2])) }
    }

    /// 解码并画进 sRGB、8 位、预乘 RGBA 的位图。
    public static func pixels(_ data: Data) -> Pixels? {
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

    /// 参照图里涂黑区域的内部（离非黑像素至少 `maskMargin`），按像素序号升序。
    public static func maskInterior(of reference: Pixels) -> [Int] {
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

    /// 第一块涂黑区域内部的外接矩形（左上角为原点；测试用来在遮挡区域里制造"露出"）。
    public static func maskBounds(of reference: Pixels) -> CGRect? {
        let interior = maskInterior(of: reference)
        guard !interior.isEmpty else { return nil }
        // 遮挡区域是矩形：从第一个内部像素向右、向下延伸。
        let first = interior[0], w = reference.width
        let set = Set(interior)
        var x1 = first % w, y1 = first / w
        while set.contains(y1 * w + x1 + 1) { x1 += 1 }
        while set.contains((y1 + 1) * w + first % w) { y1 += 1 }
        return CGRect(x: first % w, y: first / w, width: x1 - first % w + 1, height: y1 - first / w + 1)
    }

    /// nil 表示等价；否则是第一条不符的原因。遮挡检查以 `reference` 的涂黑区域为准。
    public static func problem(reference: Data, candidate: Data) -> String? {
        guard let a = pixels(reference) else { return "reference does not decode" }
        guard let b = pixels(candidate) else { return "image does not decode" }
        guard a.width == b.width, a.height == b.height else { return "size \(b.width)x\(b.height), reference \(a.width)x\(a.height)" }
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
