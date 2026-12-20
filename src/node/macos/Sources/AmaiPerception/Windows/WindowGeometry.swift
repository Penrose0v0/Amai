import CoreGraphics

/// 窗口几何的纯计算：矩形集合的减法、面积与命中。
///
/// 坐标系统一为 **Quartz 全局坐标**：主显示器左上角为原点，y 向下，单位是点。`CGWindowListCopyWindowInfo` 的窗口范围、
/// `CGDisplayBounds`、辅助功能的 `AXPosition` 与 `CGEvent` 的位置都在这个坐标系里（`NSEvent.mouseLocation` 不是，它的原点在左下角）。
///
/// "区域"用互不重叠的矩形数组表示：窗口数量是几十个的量级，用不着扫描线之类的结构。
enum WindowGeometry {
    /// 边长小于此值（点）的碎片直接丢弃：浮点误差切出来的细条没有内容。
    static let minimumSide: CGFloat = 0.5

    static func area(_ rect: CGRect) -> CGFloat {
        rect.isNull || rect.isEmpty ? 0 : rect.width * rect.height
    }

    /// 区域面积。前提是各矩形互不重叠（本文件产出的区域都满足）。
    static func area(_ region: [CGRect]) -> CGFloat {
        region.reduce(0) { $0 + area($1) }
    }

    /// 从 `rect` 里挖掉 `hole`，返回至多四块互不重叠的矩形：上下两条通栏，加上洞左右两侧。
    static func subtract(_ hole: CGRect, from rect: CGRect) -> [CGRect] {
        let cut = rect.intersection(hole)
        guard !cut.isNull, cut.width >= minimumSide, cut.height >= minimumSide else { return [rect] }
        let pieces = [
            CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: cut.minY - rect.minY),
            CGRect(x: rect.minX, y: cut.maxY, width: rect.width, height: rect.maxY - cut.maxY),
            CGRect(x: rect.minX, y: cut.minY, width: cut.minX - rect.minX, height: cut.height),
            CGRect(x: cut.maxX, y: cut.minY, width: rect.maxX - cut.maxX, height: cut.height),
        ]
        return pieces.filter { $0.width >= minimumSide && $0.height >= minimumSide }
    }

    static func subtract(_ hole: CGRect, from region: [CGRect]) -> [CGRect] {
        guard !region.isEmpty else { return [] }
        return region.flatMap { subtract(hole, from: $0) }
    }

    static func intersection(_ region: [CGRect], with rect: CGRect) -> [CGRect] {
        region.compactMap { piece in
            let cut = piece.intersection(rect)
            return cut.isNull || cut.width < minimumSide || cut.height < minimumSide ? nil : cut
        }
    }

    static func contains(_ region: [CGRect], _ point: CGPoint) -> Bool {
        region.contains { $0.contains(point) }
    }

    static func intersects(_ region: [CGRect], _ rect: CGRect) -> Bool {
        region.contains { area($0.intersection(rect)) > 0 }
    }

    static func boundingBox(_ region: [CGRect]) -> CGRect? {
        guard var box = region.first else { return nil }
        for piece in region.dropFirst() { box = box.union(piece) }
        return box
    }

    /// `rect` 落在各显示器范围内的部分。显示器之间正常不重叠；镜像等情况下重叠的部分只算一次。
    static func clip(_ rect: CGRect, to displays: [CGRect]) -> [CGRect] {
        var region: [CGRect] = []
        for display in displays {
            var pieces = intersection([rect], with: display)
            for existing in region { pieces = subtract(existing, from: pieces) }
            region += pieces
        }
        return region
    }
}
