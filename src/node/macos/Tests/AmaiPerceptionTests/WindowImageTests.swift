import AmaiCore
import CoreGraphics
import Foundation
import Testing
@testable import AmaiPerception

/// 合成的显示器截图：每个矩形（图像像素坐标，原点左上）一种纯色。
enum WindowCanvas {
    struct Color: Equatable {
        var r: UInt8, g: UInt8, b: UInt8
        static let black = Color(r: 0, g: 0, b: 0)
        static let desktop = Color(r: 40, g: 80, b: 120)
        static let red = Color(r: 220, g: 30, b: 30)
        static let green = Color(r: 30, g: 200, b: 60)
        static let secret = Color(r: 250, g: 240, b: 10)
    }

    static func image(width: Int, height: Int, fills: [(CGRect, Color)]) -> CGImage {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        func fill(_ rect: CGRect, _ color: Color) {
            context.setFillColor(
                red: CGFloat(color.r) / 255, green: CGFloat(color.g) / 255, blue: CGFloat(color.b) / 255, alpha: 1
            )
            context.fill(CGRect(x: rect.minX, y: CGFloat(height) - rect.maxY, width: rect.width, height: rect.height))
        }
        fill(CGRect(x: 0, y: 0, width: width, height: height), .desktop)
        for (rect, color) in fills { fill(rect, color) }
        return context.makeImage()!
    }

    /// 整张图的像素（RGBX，原点左上）。
    static func pixels(_ image: CGImage) -> [UInt8] {
        var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
        pixels.withUnsafeMutableBytes { buffer in
            let context = CGContext(
                data: buffer.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            )!
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return pixels
    }

    /// 读一个像素（原点左上）。
    static func pixel(_ image: CGImage, _ x: Int, _ y: Int) -> Color {
        color(pixels(image), width: image.width, x, y)
    }

    static func color(_ pixels: [UInt8], width: Int, _ x: Int, _ y: Int) -> Color {
        let i = (y * width + x) * 4
        return Color(r: pixels[i], g: pixels[i + 1], b: pixels[i + 2])
    }
}

@Suite("Window images and coordinates")
struct WindowImageTests {
    typealias F = WindowFixtures
    typealias C = WindowCanvas

    /// 1000×800 点的显示器，截图缩到一半：500×400 像素。
    let mapping = DisplayImageMapping(display: WindowFixtures.main, pixelWidth: 500, pixelHeight: 400)

    @Test("global rectangles map to image pixels and back")
    func pixelMapping() {
        #expect(mapping.pixelRect(for: CGRect(x: 100, y: 200, width: 400, height: 300)) == CGRect(x: 50, y: 100, width: 200, height: 150))
        // 向外取整，并裁到图像之内。
        #expect(mapping.pixelRect(for: CGRect(x: 901, y: 701, width: 500, height: 500)) == CGRect(x: 450, y: 350, width: 50, height: 50))
        #expect(mapping.pixelRect(for: CGRect(x: 2000, y: 0, width: 100, height: 100)) == nil)
        #expect(mapping.globalRect(forPixelRect: CGRect(x: 50, y: 100, width: 200, height: 150)) == CGRect(x: 100, y: 200, width: 400, height: 300))
    }

    @Test("a display that is not at the origin, with different horizontal and vertical scale")
    func offsetDisplay() {
        // 截图的宽高各自取整到偶数，两个方向的比例不完全相同。
        let side = DisplayImageMapping(display: F.side, pixelWidth: 1440, pixelHeight: 1078)
        let rect = side.pixelRect(for: CGRect(x: 1100, y: 50, width: 200, height: 100))!
        #expect(rect.minX == 180 && rect.width == 360)
        #expect(rect.minY == 89 && rect.maxY == 270)
    }

    @Test("OCR boxes convert between full-screen and window-local coordinates and back")
    func boxConversion() {
        let window = CGRect(x: 200, y: 100, width: 400, height: 200)
        // 整屏图像上的一行：全局 (300,150) 起，宽 100 高 20。
        let onScreen = OCRBox(x: 0.3, y: 0.1875, width: 0.1, height: 0.025)
        let local = onScreen.converted(from: F.main.bounds, to: window)
        #expect(abs(local.x - 0.25) < 1e-9 && abs(local.y - 0.25) < 1e-9)
        #expect(abs(local.width - 0.25) < 1e-9 && abs(local.height - 0.1) < 1e-9)
        let back = local.converted(from: window, to: F.main.bounds)
        #expect(abs(back.x - onScreen.x) < 1e-9 && abs(back.y - onScreen.y) < 1e-9)
        #expect(abs(back.width - onScreen.width) < 1e-9 && abs(back.height - onScreen.height) < 1e-9)
        #expect(onScreen.rect(in: F.main.bounds) == CGRect(x: 300, y: 150, width: 100, height: 20))
        // 第二块屏幕不在原点：换算要带上它的偏移。
        let onSide = OCRBox(CGRect(x: 1100, y: 60, width: 80, height: 30), in: F.side.bounds)
        #expect(abs(onSide.x - 0.125) < 1e-9 && abs(onSide.y - 0.1) < 1e-9)
    }

    @Test("a fully visible window is cropped out of the display image")
    func cropVisible() throws {
        let image = C.image(width: 500, height: 400, fills: [(CGRect(x: 50, y: 100, width: 200, height: 150), .red)])
        let inventory = F.inventory([F.window(1, CGRect(x: 100, y: 200, width: 400, height: 300))])
        let crop = try #require(WindowImageCropper.crop(inventory.windows[0], from: image, mapping: mapping))
        #expect(crop.windowId == 1 && crop.displayId == 1)
        #expect(crop.image.width == 200 && crop.image.height == 150)
        #expect(crop.pixelRect == CGRect(x: 50, y: 100, width: 200, height: 150))
        #expect(crop.coverage == CGRect(x: 100, y: 200, width: 400, height: 300))
        #expect(C.pixel(crop.image, 0, 0) == .red)
        #expect(C.pixel(crop.image, 199, 149) == .red)
    }

    @Test("the part covered by another window is black in the lower window's image")
    func cropOccluded() throws {
        // 上层窗口（绿）盖住下层窗口（红）的右下角。
        let image = C.image(width: 500, height: 400, fills: [
            (CGRect(x: 50, y: 50, width: 200, height: 200), .red),
            (CGRect(x: 150, y: 150, width: 200, height: 200), .green),
        ])
        let inventory = F.inventory([
            F.window(2, CGRect(x: 300, y: 300, width: 400, height: 400)),
            F.window(1, CGRect(x: 100, y: 100, width: 400, height: 400)),
        ])
        let lower = try #require(inventory.window(id: 1))
        let crop = try #require(WindowImageCropper.crop(lower, from: image, mapping: mapping))
        #expect(crop.image.width == 200 && crop.image.height == 200)
        #expect(C.pixel(crop.image, 10, 10) == .red)
        #expect(C.pixel(crop.image, 190, 10) == .red)
        #expect(C.pixel(crop.image, 10, 190) == .red)
        // 上层窗口的像素不进入下层窗口的图像。
        #expect(C.pixel(crop.image, 150, 150) == .black)
        let upper = try #require(inventory.window(id: 2))
        let upperCrop = try #require(WindowImageCropper.crop(upper, from: image, mapping: mapping))
        #expect(C.pixel(upperCrop.image, 5, 5) == .green)
    }

    @Test("a window on another display, or too small to read, has no image")
    func cropNothing() {
        let image = C.image(width: 500, height: 400, fills: [])
        let elsewhere = F.inventory([F.window(1, CGRect(x: 1100, y: 100, width: 300, height: 300))], displays: [F.main, F.side])
        #expect(WindowImageCropper.crop(elsewhere.windows[0], from: image, mapping: mapping) == nil)
        let sliver = WindowInfo(
            windowId: 2, pid: 1, frame: CGRect(x: 0, y: 0, width: 400, height: 400),
            visibleRegion: [CGRect(x: 0, y: 0, width: 400, height: 10)], visibleFraction: 0.025
        )
        #expect(WindowImageCropper.crop(sliver, from: image, mapping: mapping) == nil)
    }

    @Test("lines of a full-screen OCR go to the window whose visible region contains their centre")
    func assignLines() throws {
        let inventory = F.inventory([
            F.window(2, CGRect(x: 300, y: 300, width: 400, height: 400)),
            F.window(1, CGRect(x: 100, y: 100, width: 400, height: 400)),
            F.window(3, CGRect(x: 1100, y: 100, width: 300, height: 300)),
        ], displays: [F.main, F.side])
        func line(_ text: String, _ rect: CGRect?) -> OCRLine {
            OCRLine(text: text, confidence: 0.9, box: rect.map { OCRBox($0, in: F.main.bounds) })
        }
        let result = OCRResult(lines: [
            line("menu bar", CGRect(x: 10, y: 2, width: 80, height: 16)),
            line("lower title", CGRect(x: 120, y: 110, width: 100, height: 20)),
            // 中心在重叠区：归上层窗口。
            line("upper text", CGRect(x: 320, y: 320, width: 120, height: 20)),
            // 跨在两个窗口的边界上：按中心归下层窗口。
            line("lower body", CGRect(x: 150, y: 290, width: 200, height: 24)),
            line("no box", nil),
        ])
        let assignment = WindowTextAssigner.assign(result, on: F.main, to: inventory.windows)
        #expect(assignment.byWindow[1]?.lines.map(\.text) == ["lower title", "lower body"])
        #expect(assignment.byWindow[2]?.lines.map(\.text) == ["upper text"])
        // 另一块屏幕上的窗口不在结果里；没有分到行的窗口是空结果。
        #expect(assignment.byWindow[3] == nil)
        #expect(assignment.unassigned.map(\.text) == ["menu bar", "no box"])

        // 行坐标换成了窗口内坐标，能换回整屏坐标。
        let title = try #require(assignment.byWindow[1]?.lines.first?.box)
        #expect(abs(title.x - 0.05) < 1e-9 && abs(title.y - 0.025) < 1e-9)
        let back = title.converted(from: CGRect(x: 100, y: 100, width: 400, height: 400), to: F.main.bounds)
        #expect(abs(back.x - 0.12) < 1e-9 && abs(back.y - 0.1375) < 1e-9)

        let onSide = WindowTextAssigner.assign(OCRResult(lines: []), on: F.side, to: inventory.windows)
        #expect(onSide.byWindow == [3: OCRResult(lines: [])])
    }

    @Test("text over an excluded window is assigned to no window")
    func assignOverExcluded() {
        let inventory = F.inventory(
            [
                F.window(1, bundle: "com.example.vault", CGRect(x: 100, y: 100, width: 300, height: 300)),
                F.window(2, CGRect(x: 0, y: 0, width: 1000, height: 800)),
            ],
            privacy: WindowPrivacyPolicy(excludedBundleIds: ["com.example.vault"])
        )
        let secret = OCRLine(text: "secret", confidence: 1, box: OCRBox(CGRect(x: 150, y: 150, width: 100, height: 20), in: F.main.bounds))
        let assignment = WindowTextAssigner.assign(OCRResult(lines: [secret]), on: F.main, to: inventory.windows)
        #expect(assignment.byWindow[2]?.lines.isEmpty == true)
        #expect(assignment.unassigned.map(\.text) == ["secret"])
    }

    @Test("excluded windows are painted pure black before anything else sees the image")
    func blackout() throws {
        // 被排除的窗口（黄）被一个普通窗口（红）盖住一角。
        let image = C.image(width: 500, height: 400, fills: [
            (CGRect(x: 100, y: 100, width: 200, height: 200), .secret),
            (CGRect(x: 50, y: 50, width: 100, height: 100), .red),
        ])
        let inventory = F.inventory(
            [
                F.window(1, CGRect(x: 100, y: 100, width: 200, height: 200)),
                F.window(2, bundle: "com.example.vault", CGRect(x: 200, y: 200, width: 400, height: 400)),
            ],
            privacy: WindowPrivacyPolicy(excludedBundleIds: ["com.example.vault"])
        )
        let masked = try WindowRedaction.blackout(inventory.excludedRegions, in: image, mapping: mapping)
        #expect(masked.width == 500 && masked.height == 400)
        // 被排除窗口露出来的每个像素都是纯黑，包括边缘。
        for (x, y) in [(151, 151), (299, 299), (100, 299), (299, 100), (200, 200), (100, 150), (150, 100)] {
            #expect(C.pixel(masked, x, y) == .black, "(\(x), \(y))")
        }
        let pixels = C.pixels(masked)
        var leaked = 0
        for y in 0..<400 {
            for x in 0..<500 where C.color(pixels, width: 500, x, y) == .secret { leaked += 1 }
        }
        #expect(leaked == 0)
        // 原图里确实有这些像素（否则上面的检查没有意义）。
        let original = C.pixels(image)
        #expect((0..<400).contains { y in (0..<500).contains { C.color(original, width: 500, $0, y) == .secret } })
        // 盖在上面的窗口与别处不受影响（边界向外多涂一个像素除外）。
        #expect(C.pixel(masked, 60, 60) == .red)
        #expect(C.pixel(masked, 140, 140) == .red)
        #expect(C.pixel(masked, 400, 50) == .desktop)
        #expect(C.pixel(masked, 310, 310) == .desktop)
        // 盖在上面的普通窗口照常裁剪。
        let crop = try #require(WindowImageCropper.crop(inventory.windows[0], from: masked, mapping: mapping))
        #expect(C.pixel(crop.image, 50, 50) == .red)
    }

    @Test("nothing to black out on this display returns the image unchanged")
    func blackoutNothing() throws {
        let image = C.image(width: 500, height: 400, fills: [])
        #expect(try WindowRedaction.blackout([], in: image, mapping: mapping) === image)
        let elsewhere = [CGRect(x: 1200, y: 0, width: 100, height: 100)]
        #expect(try WindowRedaction.blackout(elsewhere, in: image, mapping: mapping) === image)
    }
}
