import AmaiCore
import AmaiStore
import CoreGraphics
import Foundation
import Testing
@testable import AmaiBridge

/// 助手截图交给云端模型之前的遮挡。识别器是假的（给定文字与坐标），图像是合成的灰底。
@Suite("Egress image screening")
struct EgressImageScreeningTests {
    struct FixedRecognizer: TextRecognizer {
        var lines: [OCRLine]
        var fails = false
        struct Broken: Error {}
        func recognize(jpeg: Data) async throws -> OCRResult {
            if fails { throw Broken() }
            return OCRResult(lines: lines)
        }
    }

    static func gray() -> Data {
        let context = CGContext(data: nil, width: 400, height: 300, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(CGColor(gray: 0.5, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 400, height: 300))
        return ImageCodec.jpeg(context.makeImage()!, quality: 0.95)!
    }

    static func pixel(_ jpeg: Data, _ x: Int, _ y: Int) -> Int {
        let image = ImageCodec.decode(jpeg)!
        let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let data = context.data!.assumingMemoryBound(to: UInt8.self)
        // 原点在左上：CGContext 的内存第 0 行是图像的最上面一行。
        return Int(data[(y * image.width + x) * 4])
    }

    static func line(_ text: String, row: Int, box: Bool = true) -> OCRLine {
        OCRLine(text: text, confidence: 0.9, box: box ? OCRBox(x: 0.1, y: 0.1 + Double(row) * 0.2, width: 0.6, height: 0.08) : nil)
    }

    let notes = PrivacyContext(appName: "Notes", bundleId: "com.apple.Notes")

    @Test func credentialAndL4LinesAreBlackedOutTheRestIsKept() async throws {
        let recognizer = FixedRecognizer(lines: [
            Self.line("周五的会议改到三点", row: 0), Self.line("密码：hunter2", row: 1),
            Self.line("export KEY=sk-ant-api03-abcdefghijklmnopqrstuv", row: 2), Self.line("记得带电脑", row: 3),
        ])
        let out = try #require(await EgressImageScreening.screen(jpeg: Self.gray(), recognizer: recognizer, context: notes))
        // 灰底解码后的值取决于颜色管理，以原图为准。
        let background = Self.pixel(Self.gray(), 200, 54)
        // 第 2、3 行（y ≈ 0.34、0.54）涂黑；第 1、4 行与空白处保持灰色。
        #expect(Self.pixel(out, 200, 114) < 8 && Self.pixel(out, 200, 174) < 8)
        #expect(abs(Self.pixel(out, 200, 54) - background) < 8 && abs(Self.pixel(out, 200, 234) - background) < 8)
        #expect(abs(Self.pixel(out, 380, 290) - background) < 8)
    }

    @Test func aCleanScreenshotIsSentAsIs() async throws {
        let input = Self.gray()
        let out = await EgressImageScreening.screen(jpeg: input, recognizer: FixedRecognizer(lines: [Self.line("周五的会议", row: 0)]), context: notes)
        #expect(out == input)
    }

    @Test func anythingThatCannotBeCheckedIsNotSent() async throws {
        // 密码管理器的窗口：整张不发，不管上面有什么。
        let vault = PrivacyContext(appName: "1Password", bundleId: "com.1password.1password")
        #expect(await EgressImageScreening.screen(jpeg: Self.gray(), recognizer: FixedRecognizer(lines: []), context: vault) == nil)
        // 识别失败。
        #expect(await EgressImageScreening.screen(jpeg: Self.gray(), recognizer: FixedRecognizer(lines: [], fails: true), context: notes) == nil)
        // 要遮的行没有坐标。
        let unlocated = FixedRecognizer(lines: [Self.line("密码：hunter2", row: 1, box: false)])
        #expect(await EgressImageScreening.screen(jpeg: Self.gray(), recognizer: unlocated, context: notes) == nil)
        // 识别超过时限。
        struct Slow: TextRecognizer {
            func recognize(jpeg: Data) async throws -> OCRResult {
                try await Task.sleep(for: .seconds(300))
                return OCRResult(lines: [])
            }
        }
        let started = ContinuousClock.now
        #expect(await EgressImageScreening.screen(jpeg: Self.gray(), recognizer: Slow(), context: notes, recognitionTimeout: .milliseconds(200)) == nil)
        // 远早于识别结束（300 秒）就返回；上限放宽到 60 秒：整套测试并行运行、机器又忙时，协作线程池的调度延迟实测可达 15 秒。
        #expect(ContinuousClock.now - started < .seconds(60))
        // 不是图像。
        #expect(await EgressImageScreening.screen(jpeg: Data("not a jpeg".utf8), recognizer: FixedRecognizer(lines: []), context: notes) == nil)
    }
}
