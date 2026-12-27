import AmaiCore
import AmaiPerception
import AppKit
import Foundation

/// 隔离实例里"用户正在看的屏幕"（eval/experiments/E30-agent-assistant）：一个应用的一个窗口，和其中选中的文字，由脚本写在文件里；
/// 右下角总有一个橙色的圆，只有看得到截图的模型才答得出。
/// 只有屏幕是假的，从它往后都是真的：文字识别、隐私规则、外发之前的检查。真实的屏幕因此不会进到验收里，锁着屏幕也能跑。
/// **只在 `com.amai.app.verify…` 变体包里、并且它的偏好 `verifyScreen` 给出文件时生效。**
struct VerifyScreen: ScreenFrameSource, WindowFrameSource, FrontmostAppSource, SecureInputDetector, WindowListSource, FocusReading {
    private struct Content: Decodable {
        var app = "", bundle = "", title = "", text = "", selection = ""
    }

    private static let display = DisplayGeometry(displayId: 1, bounds: CGRect(x: 0, y: 0, width: 1200, height: 800))
    private static let pid: Int32 = 1

    /// 脚本写屏幕内容的文件；nil：没有合成的屏幕。
    static let file: URL? = {
        guard Bundle.main.bundleIdentifier?.hasPrefix("com.amai.app.verify") == true,
              let path = UserDefaults.standard.string(forKey: "verifyScreen"), !path.isEmpty
        else { return nil }
        return URL(fileURLWithPath: path)
    }()

    private let file: URL

    static func reader(_ exclusions: ExclusionConfiguration) -> LiveContextReader? {
        guard let file else { return nil }
        let screen = VerifyScreen(file: file)
        return LiveContextReader(dependencies: .init(
            screens: screen, windows: screen, target: screen, secureInput: screen, policy: exclusions.policy, windowList: screen,
            windowPrivacy: exclusions.windowPolicy(), ocr: VisionTextRecognizer(), focus: screen
        ))
    }

    /// 每次都重新读：脚本随时可以换一屏。
    private var content: Content {
        (try? JSONDecoder().decode(Content.self, from: Data(contentsOf: file))) ?? Content()
    }

    private func draw() throws -> CapturedFrame {
        let size = Self.display.bounds.size
        guard let image = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height), bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ) else { throw ScreenCaptureError.captureFailed("synthetic screen") }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: image)
        let area = NSRect(origin: .zero, size: size)
        NSColor.white.setFill()
        area.fill()
        let content = content
        (content.title + "\n\n" + content.text as NSString).draw(
            in: area.insetBy(dx: 50, dy: 40), withAttributes: [.font: NSFont.systemFont(ofSize: 26), .foregroundColor: NSColor.black]
        )
        NSColor.systemOrange.setFill()
        NSBezierPath(ovalIn: NSRect(x: area.maxX - 220, y: 60, width: 160, height: 160)).fill()
        guard let drawn = image.cgImage else { throw ScreenCaptureError.captureFailed("synthetic screen") }
        return CapturedFrame(image: drawn, displayId: Self.display.displayId)
    }

    func captureAll(excludingBundleIds: Set<String>, targetHeight: Int, frontmostPid: pid_t?) async throws -> ScreenCapture {
        ScreenCapture(frames: [try draw()], focusDisplayId: Self.display.displayId)
    }

    func captureWindow(id windowId: UInt32, maxHeight: Int) async throws -> CapturedFrame? { try draw() }

    func frontmostApp() async -> FrontmostApp? {
        let content = content
        return FrontmostApp(name: content.app, bundleId: content.bundle, pid: Self.pid)
    }

    func isSecureInputActive() -> Bool { false }

    func snapshot() throws -> WindowListSnapshot {
        let content = content
        return WindowListSnapshot(
            windows: [RawWindow(
                windowId: 1, pid: Self.pid, bundleId: content.bundle, appName: content.app, title: content.title, frame: Self.display.bounds
            )],
            displays: [Self.display]
        )
    }

    var isTrusted: Bool { true }

    func windowTitle(pid: pid_t) -> String? { content.title }

    func readSelection(pid: pid_t, bundleId: String?) -> SelectionRead {
        let selection = content.selection
        return selection.isEmpty ? .none(.unavailable) : .text(TextSelection(text: selection, pid: pid))
    }
}
