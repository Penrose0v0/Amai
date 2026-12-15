import AmaiCore
import AmaiStore
import CoreGraphics
import Foundation
import Testing
@testable import AmaiBridge
@testable import AmaiSealing

/// 纯白的测试图像；读像素用。
private func whiteImage(width: Int = 200, height: Int = 100) -> CGImage {
    let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    )!
    context.setFillColor(CGColor(gray: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return context.makeImage()!
}

/// (x, y) 处的亮度，y 从上往下数。
private func brightness(_ image: CGImage, _ x: Int, _ y: Int) -> UInt8 {
    let context = CGContext(
        data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    )!
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    let data = context.data!.assumingMemoryBound(to: UInt8.self)
    // 位图内存的第 0 行是图像的顶行。
    return data[(y * image.width + x) * 4]
}

@Suite struct ImageMaskingTests {
    @Test func masksExactlyTheRequestedRegionInSolidBlack() throws {
        let image = whiteImage()
        // 左上角起 (20, 10)，宽 100，高 20 像素。
        let masked = try #require(ImageMasking.mask(image, boxes: [OCRBox(x: 0.1, y: 0.1, width: 0.5, height: 0.2)], padding: 0))
        #expect(brightness(masked, 21, 11) == 0)
        #expect(brightness(masked, 118, 28) == 0)
        #expect(brightness(masked, 70, 20) == 0)
        // 区域之外不变。
        #expect(brightness(masked, 10, 20) == 255)
        #expect(brightness(masked, 70, 5) == 255)
        #expect(brightness(masked, 70, 40) == 255)
        #expect(brightness(masked, 130, 20) == 255)
        // 原图不变。
        #expect(brightness(image, 70, 20) == 255)
    }

    @Test func paddingExtendsTheMaskAndClampsToTheImage() throws {
        let masked = try #require(ImageMasking.mask(whiteImage(), boxes: [OCRBox(x: 0, y: 0, width: 0.1, height: 0.1)], padding: 0.05))
        #expect(brightness(masked, 0, 0) == 0)
        #expect(brightness(masked, 28, 14) == 0)
        #expect(brightness(masked, 40, 30) == 255)
    }

    @Test func invalidBoxesFailClosed() {
        #expect(ImageMasking.mask(whiteImage(), boxes: [OCRBox(x: .nan, y: 0, width: 0.1, height: 0.1)]) == nil)
        // 完全落在图像之外的框（坐标系弄错）：不返回一张没遮住任何东西的图。
        #expect(ImageMasking.mask(whiteImage(), boxes: [OCRBox(x: 1.5, y: 0.2, width: 0.1, height: 0.1)]) == nil)
        #expect(ImageMasking.mask(whiteImage(), boxes: [OCRBox(x: 0.2, y: -3, width: 0.1, height: 0.1)]) == nil)
    }
}

@Suite struct PermissionMaskTests {
    private func allows(upTo ceiling: PrivacyLevel) -> (PrivacyLevel?) -> Bool {
        { level in level.map { $0 <= ceiling } ?? false }
    }

    private let box = OCRBox(x: 0.1, y: 0.1, width: 0.2, height: 0.05)

    @Test func everythingVisibleMeansTheFullImage() {
        let blocks = [PermissionMask.Block(box: box, level: .shareable), .init(box: box, level: .personal)]
        #expect(PermissionMask.decide(blocks: blocks, baseLevel: .personal, layoutComplete: true, allows: allows(upTo: .personal)) == .full)
    }

    /// 同一张本地图像，不同权限的主体得到不同的受限版本。
    @Test func hiddenBlocksAreMaskedPerPrincipal() {
        let sensitive = OCRBox(x: 0.5, y: 0.5, width: 0.2, height: 0.05)
        let blocks = [PermissionMask.Block(box: box, level: .personal), .init(box: sensitive, level: .sensitive)]
        #expect(PermissionMask.decide(blocks: blocks, baseLevel: .personal, layoutComplete: true, allows: allows(upTo: .personal)) == .masked([sensitive]))
        #expect(PermissionMask.decide(blocks: blocks, baseLevel: .personal, layoutComplete: true, allows: allows(upTo: .sensitive)) == .full)
    }

    /// 未分类的内容块对外部主体不可见：有坐标就遮掉。
    @Test func unclassifiedBlocksAreMasked() {
        let blocks = [PermissionMask.Block(box: box, level: nil)]
        #expect(PermissionMask.decide(blocks: blocks, baseLevel: .personal, layoutComplete: true, allows: allows(upTo: .personal)) == .masked([box]))
    }

    /// 无法可靠分类或定位的区域不被假定为安全：做不出满足权限的图像时拒绝整张。
    @Test func deniesWhenASafeVersionCannotBeProduced() {
        let allowsPersonal = allows(upTo: .personal)
        // 图像整体未分类（内容块之外的像素没有依据）。
        #expect(PermissionMask.decide(blocks: [], baseLevel: nil, layoutComplete: true, allows: allowsPersonal) == .denied(.imageLevel))
        #expect(PermissionMask.decide(blocks: [], baseLevel: .sensitive, layoutComplete: true, allows: allowsPersonal) == .denied(.imageLevel))
        // 要遮的块没有坐标。
        let unlocated = [PermissionMask.Block(box: nil, level: .sensitive)]
        #expect(PermissionMask.decide(blocks: unlocated, baseLevel: .personal, layoutComplete: true, allows: allowsPersonal) == .denied(.unlocatedContent))
        // 坐标不完整的内容。
        let hidden = [PermissionMask.Block(box: box, level: .sensitive)]
        #expect(PermissionMask.decide(blocks: hidden, baseLevel: .personal, layoutComplete: false, allows: allowsPersonal) == .denied(.incompleteLayout))
        // 坐标不完整但没有需要遮的块：不受影响。
        let visible = [PermissionMask.Block(box: nil, level: .personal)]
        #expect(PermissionMask.decide(blocks: visible, baseLevel: .personal, layoutComplete: false, allows: allowsPersonal) == .full)
    }
}

@Suite struct PermanentRedactionTests {
    private func result(_ lines: [(String, Bool)]) -> OCRResult {
        OCRResult(lines: lines.enumerated().map { index, line in
            OCRLine(text: line.0, confidence: 0.9, box: line.1 ? OCRBox(x: 0.1, y: 0.1 + 0.2 * Double(index), width: 0.6, height: 0.1) : nil)
        })
    }

    @Test func cleanImagesAreLeftAlone() {
        guard case .clean = PermanentRedaction.apply(to: whiteImage(), text: result([("普通的一行", true), ("另一行", true)])) else {
            Issue.record("expected clean")
            return
        }
    }

    @Test func linesWithSecretsAreBlackedOut() throws {
        let text = result([("普通的一行", true), ("KEY=sk-ant-api03-AbCdEfGhIjKlMnOpQrStUvWx 已失效", true), ("第三行", true)])
        guard case .masked(let image, let regions) = PermanentRedaction.apply(to: whiteImage(), text: text) else {
            Issue.record("expected masked")
            return
        }
        #expect(regions == 1)
        // 第二行（y 30%–40%）被涂黑，第一行与第三行不动。
        #expect(brightness(image, 80, 35) == 0)
        #expect(brightness(image, 80, 15) == 255)
        #expect(brightness(image, 80, 55) == 255)
    }

    /// 密码框的位置来自 AX，不依赖文字识别：即使这张图上什么文字都没认出来也要遮。
    @Test func secureFieldsAreMaskedRegardlessOfRecognizedText() throws {
        let field = OCRBox(x: 0.5, y: 0.6, width: 0.3, height: 0.1)
        guard case .masked(let image, _) = PermanentRedaction.apply(to: whiteImage(), text: OCRResult(lines: []), secureFields: [field]) else {
            Issue.record("expected masked")
            return
        }
        #expect(brightness(image, 130, 65) == 0)
        #expect(brightness(image, 50, 65) == 255)
    }

    /// 可检测的失败不保存：知道这一行有密钥，却不知道它在图上的位置。
    @Test func secretsWithoutCoordinatesWithholdTheImage() {
        let text = result([("KEY=sk-ant-api03-AbCdEfGhIjKlMnOpQrStUvWx", false)])
        guard case .withheld(.unlocatedSecret) = PermanentRedaction.apply(to: whiteImage(), text: text) else {
            Issue.record("expected withheld")
            return
        }
    }

    /// 前缀被读错、规则认不出的密钥：靠"像随机串"的启发式遮住；关掉启发式则放过（规则路线的上限）。
    @Test func randomLookingTokensAreMaskedByDefault() {
        let text = result([("token 5k-ant QwErTy12AsDf34ZxCv56UiOp78", true)])
        guard case .masked = PermanentRedaction.apply(to: whiteImage(), text: text) else {
            Issue.record("expected masked")
            return
        }
        guard case .clean = PermanentRedaction.apply(to: whiteImage(), text: text, includingRandomLooking: false) else {
            Issue.record("expected clean without the heuristic")
            return
        }
    }
}
