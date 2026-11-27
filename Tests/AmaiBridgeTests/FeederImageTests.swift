import AmaiCore
import AmaiStore
import CoreGraphics
import Foundation
import Testing
@testable import AmaiBridge

/// 旧缓冲供数保存画面：落盘之前永久脱敏；做不到就不保存。
@Suite struct FeederImageTests {
    static let secret = "sk-ant-api03-AbCdEfGhIjKlMnOpQrStUvWxYz0123456789abcd"

    /// 灰底 JPEG；识别器（FakeOCR）读不出它的"内容"，返回 defaultText。
    static func screen() -> Data {
        let context = CGContext(data: nil, width: 400, height: 300, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(CGColor(gray: 0.6, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 400, height: 300))
        return ImageCodec.jpeg(context.makeImage()!, quality: 0.95)!
    }

    static func gray(_ image: CGImage, _ x: Int, _ y: Int) -> Int {
        let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return Int(context.data!.assumingMemoryBound(to: UInt8.self)[(y * image.width + x) * 4])
    }

    @Test func framesAreStoredRedactedAndSecretsNeverReachTheFiles() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try AmaiDatabase(directory: dir)
        let first = frame(0, index: 0)
        let harness = try Harness(events: [first, frame(60, index: 1)], store: store) { $0.storesImages = true }
        harness.reader.setAvailability(.available(Self.screen()), segment: "2026-10-19/seg_d1.mp4")
        // 第 2 行（y 0.05–0.08）是密钥。
        harness.ocr.defaultText = "ScreenFrameSource.swift\nexport ANTHROPIC_API_KEY=\(Self.secret)\nfunc captureFrame"
        let report = try await harness.feeder.runOnce()
        #expect(report.imagesStored == 2 && report.imagesWithheld == 0)
        let stats = try await store.statistics()
        // 两帧画面相同：同屏去重只存一个文件。
        #expect(stats.images == 1 && stats.observationsWithImage == 2)
        guard case .image(let image, _, _) = try await store.observationImage(id: first.id.uuidString, as: .owner) else {
            Issue.record("no image")
            return
        }
        // 密钥那一行涂黑，其余保持原样（灰底）。
        #expect(Self.gray(image, 100, Int(0.065 * 300)) < 10)
        #expect(Self.gray(image, 100, 250) > 100)
        // 数据库与图像文件的字节里都没有密钥。
        for file in FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil)!.compactMap({ $0 as? URL }) {
            guard let data = try? Data(contentsOf: file) else { continue }
            #expect(data.range(of: Data(Self.secret.utf8)) == nil, "\(file.lastPathComponent)")
        }
    }

    @Test func aFrameWhoseSecretCannotBeLocatedIsWithheld() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try AmaiDatabase(directory: dir)
        let only = frame(0, index: 0)
        let harness = try Harness(events: [only], store: store) { $0.storesImages = true }
        harness.reader.setAvailability(.available(Self.screen()), segment: "2026-10-19/seg_d1.mp4")
        harness.ocr.defaultText = "export ANTHROPIC_API_KEY=\(Self.secret)"
        harness.ocr.boxes = false
        let report = try await harness.feeder.runOnce()
        #expect(report.imagesStored == 0 && report.imagesWithheld == 1)
        #expect(try await store.statistics().images == 0)
        // 文字照常入库（已脱敏）。
        #expect(try await store.observation(id: only.id.uuidString, as: .owner)?.text?.contains(SecretRedactor.placeholder) == true)
    }

    @Test func imagesAreNotStoredUnlessEnabled() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try AmaiDatabase(directory: dir)
        let harness = try Harness(events: [frame(0, index: 0)], store: store)
        harness.reader.setAvailability(.available(Self.screen()), segment: "2026-10-19/seg_d1.mp4")
        _ = try await harness.feeder.runOnce()
        #expect(try await store.statistics().images == 0)
    }

    @Test func imageRetentionDefaultsTo30DaysAndNullMeansForever() throws {
        #expect(ObservationConfiguration.default.storesImages && ObservationConfiguration.default.imageRetentionDays == 30)
        let decoder = JSONDecoder()
        #expect(try decoder.decode(ObservationConfiguration.self, from: Data("{}".utf8)).imageRetentionDays == 30)
        var forever = ObservationConfiguration.default
        forever.imageRetentionDays = nil
        let round = try decoder.decode(ObservationConfiguration.self, from: JSONEncoder().encode(forever))
        #expect(round.imageRetentionDays == nil)
    }
}
