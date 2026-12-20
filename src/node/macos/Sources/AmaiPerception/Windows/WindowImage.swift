import AmaiCore
import CoreGraphics
import Foundation

// 窗口图像（方案 a）：窗口的画面从整块显示器的截图里按可见区域裁出，不单独截图。
// 被遮挡的部分因此不会进入窗口图像——用户当时也没有看到它。

// MARK: - 坐标换算

/// 一块显示器的截图与全局坐标之间的换算。截图已按目标高度缩放（`ScreenFrameSource.captureAll`），
/// 宽高各自取整到偶数，所以两个方向的比例分开算。图像像素坐标的原点在左上角。
public struct DisplayImageMapping: Sendable, Equatable {
    public let display: DisplayGeometry
    public let pixelWidth: Int
    public let pixelHeight: Int

    public init(display: DisplayGeometry, pixelWidth: Int, pixelHeight: Int) {
        self.display = display
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
    }

    public init(display: DisplayGeometry, image: CGImage) {
        self.init(display: display, pixelWidth: image.width, pixelHeight: image.height)
    }

    var scaleX: CGFloat { CGFloat(pixelWidth) / display.bounds.width }
    var scaleY: CGFloat { CGFloat(pixelHeight) / display.bounds.height }

    /// 全局坐标的矩形在图像里覆盖到的像素（向外取整，再裁到图像范围内）。完全落在这块显示器之外时返回 nil。
    public func pixelRect(for rect: CGRect) -> CGRect? {
        let scaled = CGRect(
            x: (rect.minX - display.bounds.minX) * scaleX, y: (rect.minY - display.bounds.minY) * scaleY,
            width: rect.width * scaleX, height: rect.height * scaleY
        )
        let clipped = scaled.integral.intersection(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))
        return clipped.isNull || clipped.width < 1 || clipped.height < 1 ? nil : clipped
    }

    public func globalRect(forPixelRect rect: CGRect) -> CGRect {
        CGRect(
            x: display.bounds.minX + rect.minX / scaleX, y: display.bounds.minY + rect.minY / scaleY,
            width: rect.width / scaleX, height: rect.height / scaleY
        )
    }
}

// MARK: - 窗口图像

/// 从显示器截图里裁出的一个窗口的画面。只存在于内存里（尚未脱敏）。
public struct WindowImage: @unchecked Sendable {
    public let windowId: UInt32
    public let displayId: UInt32
    public let image: CGImage
    /// 这张图在显示器截图里的像素范围。
    public let pixelRect: CGRect
    /// 这张图覆盖的范围（全局坐标）：窗口可见区域在这块显示器上的外接矩形。
    /// 在这张图上识别出的行换成窗口内坐标：`box.converted(from: coverage, to: window.frame)`。
    public let coverage: CGRect
}

public enum WindowImageCropper {
    /// 小于此边长（像素）的裁剪没有可识别的内容。
    static let minimumPixelSide: CGFloat = 16

    /// 裁出窗口在这块显示器上的可见部分：可见区域的外接矩形，其中不属于这个窗口的部分（上层窗口盖住的地方）涂黑，
    /// 这样别的窗口的内容不会混进这个窗口的图像与文字里。窗口在这块显示器上不可见、或绘制失败时返回 nil。
    public static func crop(_ window: WindowInfo, from frame: CGImage, mapping: DisplayImageMapping) -> WindowImage? {
        let pieces = window.visibleRegion.compactMap(mapping.pixelRect(for:))
        guard let box = WindowGeometry.boundingBox(pieces),
              box.width >= minimumPixelSide, box.height >= minimumPixelSide,
              let cropped = frame.cropping(to: box)
        else { return nil }

        let image: CGImage
        if pieces.count == 1 {
            image = cropped
        } else {
            guard let masked = mask(cropped, keeping: pieces.map { $0.offsetBy(dx: -box.minX, dy: -box.minY) }) else {
                return nil
            }
            image = masked
        }
        return WindowImage(
            windowId: window.windowId, displayId: mapping.display.displayId, image: image,
            pixelRect: box, coverage: mapping.globalRect(forPixelRect: box)
        )
    }

    /// 只保留 `pieces`（图像像素坐标，原点左上）里的像素，其余涂黑。
    private static func mask(_ image: CGImage, keeping pieces: [CGRect]) -> CGImage? {
        guard let context = WindowRedaction.context(width: image.width, height: image.height) else { return nil }
        let height = CGFloat(image.height)
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        // CGContext 的原点在左下角。
        context.clip(to: pieces.map { CGRect(x: $0.minX, y: height - $0.maxY, width: $0.width, height: $0.height) })
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return context.makeImage()
    }
}

// MARK: - 整屏文字按窗口分配

public struct WindowTextAssignment: Sendable, Equatable {
    /// 这块显示器上每个可见窗口分到的行（没有分到的窗口是空结果）。行坐标已换成**窗口内**归一化坐标（相对窗口的完整范围，原点左上）。
    public let byWindow: [UInt32: OCRResult]
    /// 不属于任何窗口的行：菜单栏、Dock、桌面，以及没有坐标的行。坐标仍是整屏图像的归一化坐标。
    public let unassigned: [OCRLine]
}

public enum WindowTextAssigner {
    /// 把整屏识别出的各行按几何位置分给窗口：行的中心落在哪个窗口的可见区域里就归谁。行的先后顺序保持不变。
    ///
    /// 调用前须先把被排除窗口的区域涂黑（`WindowRedaction.blackout`）；即使没有，中心落在被排除窗口上的行也不会归给任何窗口。
    public static func assign(
        _ result: OCRResult, on display: DisplayGeometry, to windows: [WindowInfo]
    ) -> WindowTextAssignment {
        let candidates = windows.filter { WindowGeometry.intersects($0.visibleRegion, display.bounds) }
        var lines: [UInt32: [OCRLine]] = Dictionary(uniqueKeysWithValues: candidates.map { ($0.windowId, []) })
        var unassigned: [OCRLine] = []
        for line in result.lines {
            guard let box = line.box else {
                unassigned.append(line)
                continue
            }
            let rect = box.rect(in: display.bounds)
            let center = CGPoint(x: rect.midX, y: rect.midY)
            guard let window = candidates.first(where: { WindowGeometry.contains($0.visibleRegion, center) }) else {
                unassigned.append(line)
                continue
            }
            let local = OCRBox(rect, in: window.frame).clampedToUnit
            lines[window.windowId, default: []].append(OCRLine(text: line.text, confidence: line.confidence, box: local))
        }
        return WindowTextAssignment(byWindow: lines.mapValues(OCRResult.init(lines:)), unassigned: unassigned)
    }
}

// MARK: - 涂黑被排除的窗口

public enum WindowRedaction {
    public enum Failure: Error, Equatable {
        /// 画不出来。调用方必须丢弃这张截图，而不是退回未涂黑的原图。
        case renderFailed
    }

    /// 把被排除窗口的可见区域（全局坐标，`WindowInventory.excludedRegions`）在显示器截图上涂成纯黑。
    /// **必须在文字识别与任何后续处理之前调用。**用纯黑而不是模糊：模糊可以被还原。
    ///
    /// 范围向外多涂一个像素，盖住缩放取整的误差。这块显示器上没有需要涂黑的区域时原样返回。
    public static func blackout(
        _ regions: [CGRect], in image: CGImage, mapping: DisplayImageMapping
    ) throws -> CGImage {
        let pixelRects = regions.compactMap { mapping.pixelRect(for: $0.insetBy(dx: -1 / mapping.scaleX, dy: -1 / mapping.scaleY)) }
        guard !pixelRects.isEmpty else { return image }
        guard let context = context(width: image.width, height: image.height) else { throw Failure.renderFailed }
        let height = CGFloat(image.height)
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        context.setFillColor(gray: 0, alpha: 1)
        // CGContext 的原点在左下角。
        context.fill(pixelRects.map { CGRect(x: $0.minX, y: height - $0.maxY, width: $0.width, height: $0.height) })
        guard let result = context.makeImage() else { throw Failure.renderFailed }
        return result
    }

    static func context(width: Int, height: Int) -> CGContext? {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )
        // 一比一搬运像素，不需要插值。
        context?.interpolationQuality = .none
        return context
    }
}
