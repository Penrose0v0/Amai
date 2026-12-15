import AmaiCore
import AmaiStore
import CoreGraphics
import Foundation
import Testing
@testable import AmaiBridge
@testable import AmaiSealing

// 永久脱敏的结果怎样交给存储：只有脱敏过的图像能变成 `RedactedImage`，脱敏失败的变成"不保存"与原因。

/// 白底、每行文字的位置上一条灰色的合成画面（200×100）。
private func page(lines: [OCRBox]) -> CGImage {
    let width = 200, height = 100
    let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    )!
    context.setFillColor(CGColor(gray: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context.setFillColor(CGColor(srgbRed: 0.5, green: 0.5, blue: 0.5, alpha: 1))
    for box in lines {
        context.fill(CGRect(
            x: box.x * Double(width), y: (1 - box.y - box.height) * Double(height),
            width: box.width * Double(width), height: box.height * Double(height)
        ))
    }
    return context.makeImage()!
}

/// (x, y) 处的亮度，y 从上往下数。
private func level(_ image: CGImage, _ x: Int, _ y: Int) -> Int {
    let context = CGContext(
        data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    )!
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    return Int(context.data!.assumingMemoryBound(to: UInt8.self)[(y * image.width + x) * 4])
}

private let boxes = [
    OCRBox(x: 0.1, y: 0.1, width: 0.6, height: 0.1),
    OCRBox(x: 0.1, y: 0.3, width: 0.6, height: 0.1),
    OCRBox(x: 0.1, y: 0.5, width: 0.6, height: 0.1),
]

private func recognized(_ texts: [String], located: Bool = true) -> OCRResult {
    OCRResult(lines: texts.enumerated().map { OCRLine(text: $1, confidence: 0.9, box: located ? boxes[$0] : nil) })
}

private let secret = "KEY=sk-ant-api03-AbCdEfGhIjKlMnOpQrStUvWx"

@Suite struct ImageStorageRedactionTests {
    @Test func cleanImagesAreStoredAsTheyAre() throws {
        let image = page(lines: boxes)
        guard case .store(let redacted) = PermanentRedaction.prepareForStorage(image, text: recognized(["第一行", "第二行", "第三行"])) else {
            Issue.record("expected an image to store")
            return
        }
        #expect(redacted.state == .noneNeeded)
        #expect(redacted.maskedRegions == 0)
        #expect(redacted.redactionVersion == PermanentRedaction.version)
        #expect(redacted.image === image)
    }

    @Test func maskedImagesCarryTheMaskedPixelsAndTheCount() throws {
        let image = page(lines: boxes)
        guard case .store(let redacted) = PermanentRedaction.prepareForStorage(image, text: recognized(["第一行", secret, "第三行"])) else {
            Issue.record("expected an image to store")
            return
        }
        #expect(redacted.state == .masked)
        #expect(redacted.maskedRegions == 1)
        #expect(redacted.redactionVersion == PermanentRedaction.version)
        // 交给存储的是涂黑之后的那一张，不是原图。
        #expect(redacted.image !== image)
        #expect(level(redacted.image, 80, 35) == 0)
        #expect(level(redacted.image, 80, 15) > 100)
        #expect(level(image, 80, 35) > 100)
    }

    /// 可检测的失败没有可以保存的图像：只有原因。
    @Test func failedRedactionYieldsNoImage() {
        let image = page(lines: boxes)
        guard case .withhold(.unlocatedSecret) = PermanentRedaction.prepareForStorage(image, text: recognized([secret], located: false)) else {
            Issue.record("expected the image to be withheld")
            return
        }
        #expect(PermanentRedaction.Outcome.withheld(.unlocatedSecret).redactedImage(original: image) == nil)
        #expect(PermanentRedaction.Outcome.withheld(.maskingFailed).redactedImage(original: image) == nil)
        #expect(PermanentRedaction.Reason.unlocatedSecret.storageReason == .unlocatedSecret)
        #expect(PermanentRedaction.Reason.maskingFailed.storageReason == .maskingFailed)
        // 遮挡区域落在图像之外（坐标系弄错）：涂黑失败，同样不保存。
        let outside = OCRBox(x: 2, y: 2, width: 0.1, height: 0.1)
        guard case .withhold(.maskingFailed) = PermanentRedaction.prepareForStorage(image, text: recognized(["第一行"]), secureFields: [outside]) else {
            Issue.record("expected the image to be withheld")
            return
        }
    }

    /// 端到端：凭据所在的行在落盘的文件里就是黑的——用户本人读回来也看不到；脱敏失败的不产生文件。
    @Test func secretsAreGoneFromTheStoredFile() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("amai-bridge-image-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try AmaiDatabase(directory: dir)
        func observation(_ id: String, _ t: TimeInterval) -> CaptureWrite {
            CaptureWrite(
                id: "c-\(id)", wallTime: at(t), monoTime: 1, triggerKind: "timer", origin: "test",
                observations: [ObservationWrite(id: id, scope: "display", displayId: 1, ocrState: "fresh", redactionVersion: 1)]
            )
        }
        let image = page(lines: boxes)
        for (id, t, text) in [("masked", 0.0, recognized(["第一行", secret, "第三行"])), ("withheld", 10.0, recognized([secret], located: false))] {
            _ = try await store.write(observation(id, t))
            switch PermanentRedaction.prepareForStorage(image, text: text) {
            case .store(let redacted): try await store.attachImage(redacted, to: id)
            case .withhold(let reason): try await store.markImageWithheld(observationId: id, reason: reason)
            }
        }
        guard case .image(let stored, masked: 0, _) = try await store.observationImage(id: "masked", as: .owner) else {
            Issue.record("expected the stored image")
            return
        }
        // 第二行（y 30–40）是黑的；第一、三行还在。
        #expect(level(stored, 80, 35) < 8)
        #expect(level(stored, 80, 15) > 100)
        #expect(level(stored, 80, 55) > 100)
        guard case .unavailable(.withheld) = try await store.observationImage(id: "withheld", as: .owner) else {
            Issue.record("expected the image to be withheld")
            return
        }
        let stats = try await store.statistics()
        #expect(stats.images == 1)
        #expect(stats.withheldImages == 1)
        let files = try FileManager.default.subpathsOfDirectory(atPath: dir.appendingPathComponent("blobs").path).filter { $0.hasSuffix(".heic") }
        #expect(files.count == 1)
    }
}
