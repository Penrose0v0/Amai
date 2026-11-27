import AmaiCore
import Foundation

/// 哪些内容块是输入框里尚未发送的草稿。只用通用的结构信息（标准角色、几何），不针对任何应用。
///
/// `get_observation` 的标记（`AttributionMarks`）、概览的 〔输入框〕 与写入约束 `evidence_draft` 共用这一份规则。
public enum DraftGeometry {
    /// 可编辑元素的高度占窗口的比例不小于它时算"编辑区"（文档、代码、终端缓冲区），而不是输入框。
    /// 聊天、搜索、命令面板的输入框通常只有一到几行高。**初值，待真实数据标定**。
    public static let editingAreaHeight = 0.35

    public static let editableRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]

    /// 可编辑角色的种类：输入框或编辑区；其余角色返回去掉 AX 前缀的角色名。
    public static func kind(role: String, box: OCRBox?) -> String {
        guard editableRoles.contains(role) else { return role.hasPrefix("AX") ? String(role.dropFirst(2)) : role }
        return (box?.height ?? 0) >= editingAreaHeight ? "编辑区" : "输入框"
    }

    /// 输入框的范围：可编辑、有位置、且不是大块编辑区。传入的应当是访问主体可见的辅助功能块。
    public static func inputBoxes(in axBlocks: [ObservationBlock]) -> [OCRBox] {
        axBlocks.compactMap { block in
            guard block.isEditable, let box = block.box, box.height < editingAreaHeight else { return nil }
            return box
        }
    }

    /// 行的中心落在某个范围里（两者的坐标都相对窗口的完整范围）。
    public static func contains(_ boxes: [OCRBox], centerOf box: OCRBox) -> Bool {
        let x = box.x + box.width / 2, y = box.y + box.height / 2
        return boxes.contains { x >= $0.x && x <= $0.x + $0.width && y >= $0.y && y <= $0.y + $0.height }
    }

    /// 这个内容块是草稿：辅助功能的输入框本身，或者识别出的、落在输入框里的一行。
    public static func isDraft(_ block: ObservationBlock, inputBoxes: [OCRBox]) -> Bool {
        if block.isEditable, let role = block.role { return kind(role: role, box: block.box) == "输入框" }
        guard block.role == nil, let box = block.box else { return false }
        return contains(inputBoxes, centerOf: box)
    }
}
