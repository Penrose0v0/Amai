import AmaiCore
import CoreGraphics
import Foundation

/// 合成的感知批次（全部虚构）：带图像与密码框的窗口、整屏（旧缓冲位置）、待事后识别的窗口。
enum SealingFixtures {
    static let secret = "sk-ant-api03-AbCdEfGhIjKlMnOpQrStUvWxYz0123456789abcd"
    static let frame = CGRect(x: 100, y: 100, width: 400, height: 300)

    static let windowText = OCRResult(lines: [
        OCRLine(text: "main.swift — Deploy checklist walrus", confidence: 0.91, box: OCRBox(x: 0.1, y: 0.05, width: 0.6, height: 0.05)),
        OCRLine(text: "export ANTHROPIC_API_KEY=\(secret)", confidence: 0.876, box: OCRBox(x: 0.1, y: 0.2, width: 0.8, height: 0.05)),
        OCRLine(text: "password: hunter2", confidence: 0.5, box: OCRBox(x: 0.1, y: 0.3, width: 0.4, height: 0.05)),
    ])

    static func picture(width: Int = 400, height: Int = 300) -> Data {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        for row in 0..<12 {
            context.setFillColor(red: CGFloat(row) / 12, green: 0.4, blue: 0.6, alpha: 1)
            context.fill(CGRect(x: 0, y: row * height / 12, width: width, height: height / 12 + 1))
        }
        return ImageCodec.jpeg(context.makeImage()!, quality: 0.9)!
    }

    static func window(
        _ id: UUID = UUID(), title: String? = "zsh — \(secret)", text: TextExtraction = .fresh(windowText),
        nodes: [AXNode] = [AXNode(role: "AXTextField", value: "token=\(secret)", frame: CGRect(x: 110, y: 200, width: 300, height: 24), depth: 1, isFocused: true)],
        image: Bool = true
    ) -> CapturedSurface {
        CapturedSurface(
            id: id, scope: .window, displayId: 1, windowId: 7, appName: "Terminal", bundleId: "com.apple.Terminal", windowTitle: title,
            isFocused: true, text: text,
            window: WindowSurface(pid: 42, frame: frame, layer: 0, zOrder: 0, visibleRegion: [frame], visibleFraction: 1, imageCoverage: frame),
            accessibility: .fresh(AXSnapshot(nodes: nodes, secureFieldFrames: [CGRect(x: 120, y: 350, width: 200, height: 20)])),
            image: image ? CapturedImage(jpeg: picture(), displayPixelHeight: 800) : nil
        )
    }

    static func batch(_ surfaces: [CapturedSurface]? = nil) -> CaptureBatch {
        let display = CGRect(x: 0, y: 0, width: 1280, height: 800)
        return CaptureBatch(
            id: UUID(), wallTime: Date(timeIntervalSince1970: 1_792_378_800), monoTime: 42, trigger: CaptureTrigger(.click, detail: "pointer"),
            idleSeconds: 1.5,
            surfaces: surfaces ?? [
                window(),
                CapturedSurface(
                    id: UUID(), scope: .display, displayId: 1, appName: "Terminal", bundleId: "com.apple.Terminal",
                    text: .fresh(windowText), rawRef: "seg1.mp4#3"
                ),
                CapturedSurface(
                    id: UUID(), scope: .window, displayId: 1, windowId: 8, appName: "Safari", bundleId: "com.apple.Safari", windowTitle: "Reading",
                    text: .deferred(DeferredRecognition(reason: "deferred", rawRef: "seg1.mp4#3", region: OCRBox(x: 0.5, y: 0, width: 0.5, height: 0.5), coverage: frame)),
                    window: WindowSurface(pid: 43, frame: frame, visibleRegion: [frame], visibleFraction: 1, imageCoverage: frame),
                    accessibility: .unavailable("notTrusted")
                ),
            ],
            displays: [CapturedDisplay(displayId: 1, bounds: display, pixelWidth: 2560, pixelHeight: 1600)], excludedWindowCount: 2,
            keyIdleSeconds: 0.5
        )
    }
}
