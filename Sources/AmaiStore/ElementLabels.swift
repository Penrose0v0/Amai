import AmaiCore
import Foundation

/// 识别出的一行文字，对应到它所在的界面元素的辅助功能文字（"标签"）。只用通用的结构信息（几何、文字的包含关系），不针对任何应用。
///
/// 许多应用把屏幕上看不到的上下文写在元素的辅助功能文字里：聊天消息的发言人（"某某说:……"）、
/// 列表项的状态、按钮的完整名称。屏幕上识别出的只是其中那一行字。概览的摘录用标签代替这一行，
/// 模型就能直接看到这行字是谁说的、属于什么——不需要知道是哪个应用，也不解析标签的格式。
///
/// 一个辅助功能元素算这一行的标签，要同时满足：
/// - 这一行的中心落在元素的范围里，而元素不比这一行高出太多（整个列表、网页、窗口不算）；
/// - 元素的文字包含这一行的文字（忽略空白、大小写与全半角），并且只多出不多的几个字——
///   它说的还是这一行，只是带了上下文，不是另一段更长的内容。多出的部分既有绝对上限，也不超过这一行本身长度的若干倍：
///   很短的一行（日历格里的"29"）碰巧出现在一段长得多的文字里，不算；
/// - 元素不可编辑：输入框里的文字是草稿，由 `DraftGeometry` 处理。
///
/// 满足条件的有多个时取范围最小的（并列取文字最短的，再并列取标识最小的），结果确定。
public enum ElementLabels {
    /// 标签比这一行最多多出多少个字符（比较的是去掉空白之后的文字）。**初值，来自 2026-12-13 在真实数据上的一次统计。**
    public static let maxExtraScalars = 24
    /// 标签多出的部分最多是这一行长度的多少倍。**初值，同上。**
    public static let maxExtraRatio = 2.0
    /// 元素的高度最多是这一行的多少倍。单行消息所在的那一格通常是文字的 3 倍高。**初值，同上。**
    public static let maxHeightMultiple = 6.0

    /// 识别出的行（`lines`）→ 它的标签（`elements` 里的一个辅助功能块）。传入的都应当是访问主体可见的块。
    public static func labels(
        for lines: [ObservationBlock], among elements: [ObservationBlock],
        maxExtraScalars: Int = maxExtraScalars, maxHeightMultiple: Double = maxHeightMultiple
    ) -> [Int64: ObservationBlock] {
        guard maxExtraScalars > 0 else { return [:] }
        let candidates = elements.filter { $0.role != nil && !$0.isEditable && $0.box != nil && !$0.text.isEmpty }
        guard !candidates.isEmpty else { return [:] }
        // 规范化只在几何上对得上时才做，每个元素至多一次。
        var normalized = [String?](repeating: nil, count: candidates.count)
        var result: [Int64: ObservationBlock] = [:]
        for line in lines where line.role == nil {
            guard let box = line.box, box.height > 0 else { continue }
            let x = box.x + box.width / 2, y = box.y + box.height / 2
            var needle: String?
            var best: (area: Double, length: Int, index: Int)?
            for (index, element) in candidates.enumerated() {
                let frame = element.box!
                guard x >= frame.x, x <= frame.x + frame.width, y >= frame.y, y <= frame.y + frame.height,
                      frame.height <= box.height * maxHeightMultiple
                else { continue }
                if needle == nil { needle = normalize(line.text) }
                guard let needle, !needle.isEmpty else { break }
                if normalized[index] == nil { normalized[index] = normalize(element.text) }
                let text = normalized[index]!
                let extra = text.unicodeScalars.count - needle.unicodeScalars.count
                guard extra > 0, extra <= maxExtraScalars, Double(extra) <= Double(needle.unicodeScalars.count) * maxExtraRatio,
                      text.contains(needle)
                else { continue }
                let entry = (frame.width * frame.height, text.unicodeScalars.count, index)
                if let current = best {
                    if (entry.0, entry.1, candidates[index].id) < (current.area, current.length, candidates[current.index].id) { best = entry }
                } else {
                    best = entry
                }
            }
            if let best { result[line.id] = candidates[best.index] }
        }
        return result
    }

    /// 比较用的文字：兼容等价归一（全角与半角、连字）、小写、去掉空白。
    static func normalize(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.precomposedStringWithCompatibilityMapping.lowercased().unicodeScalars where !scalar.properties.isWhitespace {
            scalars.append(scalar)
        }
        return String(scalars)
    }
}
