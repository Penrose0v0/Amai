import CoreGraphics
import Foundation

// 感知批次里用到的几何：显示器的范围，以及"全局坐标 ↔ 某个面内的归一化坐标"的换算。
//
// 全局坐标指 Quartz 全局坐标：主显示器左上角为原点，y 向下，单位是点。
// 窗口范围、显示器范围、辅助功能节点的位置都在这个坐标系里。

/// 一块显示器在全局坐标里的范围（点）。
public struct DisplayGeometry: Sendable, Equatable {
    public let displayId: UInt32
    public let bounds: CGRect

    public init(displayId: UInt32, bounds: CGRect) {
        self.displayId = displayId
        self.bounds = bounds
    }
}

extension OCRBox {
    /// 全局坐标里的矩形 `rect`，相对于 `space`（同在全局坐标里的一块范围：显示器、窗口，或一张裁剪图覆盖的范围）的归一化位置。
    public init(_ rect: CGRect, in space: CGRect) {
        self.init(
            x: Double((rect.minX - space.minX) / space.width),
            y: Double((rect.minY - space.minY) / space.height),
            width: Double(rect.width / space.width),
            height: Double(rect.height / space.height)
        )
    }

    /// 还原成全局坐标里的矩形。
    public func rect(in space: CGRect) -> CGRect {
        CGRect(
            x: space.minX + CGFloat(x) * space.width,
            y: space.minY + CGFloat(y) * space.height,
            width: CGFloat(width) * space.width,
            height: CGFloat(height) * space.height
        )
    }

    /// 换一个参照范围。整屏识别出的行换成窗口内坐标：`box.converted(from: display.bounds, to: window.frame)`；反过来交换两个参数。
    /// 截图是显示器范围的等比缩放，所以"整屏图像的归一化坐标"与"显示器范围内的归一化坐标"是同一个东西，换算与图像的像素尺寸无关。
    public func converted(from source: CGRect, to target: CGRect) -> OCRBox {
        OCRBox(rect(in: source), in: target)
    }

    /// 裁到 0–1 之内（跨出参照范围的行与节点）。
    public var clampedToUnit: OCRBox {
        let minX = Swift.max(0, Swift.min(1, x)), minY = Swift.max(0, Swift.min(1, y))
        let maxX = Swift.max(0, Swift.min(1, x + width)), maxY = Swift.max(0, Swift.min(1, y + height))
        return OCRBox(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }
}
