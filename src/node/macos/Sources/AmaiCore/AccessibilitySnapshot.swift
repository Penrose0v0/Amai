import CoreGraphics
import Foundation

// 辅助功能快照的数据类型：感知层交给 Bridge 的内容的一部分（docs/refactor-plan.md §4.1），随窗口级的 `CapturedSurface` 传递。
// 读取的实现在感知层（`AccessibilitySnapshotter`）。

/// 辅助功能树里的一个节点。文字尚未脱敏。
public struct AXNode: Sendable, Equatable, Codable {
    public let role: String
    public let subrole: String?
    public let title: String?
    /// 只保留文字类型的值。密码框永远为 nil。
    public let value: String?
    public let description: String?
    /// 全局坐标。元素没有报告位置时为 nil。
    public let frame: CGRect?
    /// 在树里的深度，窗口为 0。
    public let depth: Int
    /// 元素报告的子元素个数（不是快照里保留下来的个数）。
    public let childCount: Int
    /// 元素报告自己有键盘焦点（`AXFocused`）。键入的字符会进入它：可编辑的焦点元素里的文字是"正在输入、尚未提交"的内容。
    public let isFocused: Bool

    public init(
        role: String, subrole: String? = nil, title: String? = nil, value: String? = nil, description: String? = nil,
        frame: CGRect? = nil, depth: Int, childCount: Int = 0, isFocused: Bool = false
    ) {
        self.role = role
        self.subrole = subrole
        self.title = title
        self.value = value
        self.description = description
        self.frame = frame
        self.depth = depth
        self.childCount = childCount
        self.isFocused = isFocused
    }

    /// 可编辑的文字角色：其中的文字是可以由键盘改写的内容（输入框里的草稿、编辑中的文档、终端缓冲区）。
    /// 只按系统定义的标准角色判断，不针对任何应用。
    public static let editableRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]

    public var isEditable: Bool { Self.editableRoles.contains(role) || subrole == "AXSearchField" }

    /// 这个节点带的文字（标题、值、描述里不重复的部分）。
    public var texts: [String] {
        var seen: [String] = []
        for text in [title, value, description] {
            guard let text, !text.isEmpty, !seen.contains(text) else { continue }
            seen.append(text)
        }
        return seen
    }
}

/// 一个窗口的辅助功能快照：先序（文档顺序）排列的节点。
public struct AXSnapshot: Sendable, Equatable {
    /// 没有读完整棵树的原因。
    public enum Truncation: String, Sendable, Equatable, Codable {
        case nodeLimit
        case timeLimit
        case depthLimit
        /// 单个节点的文字超过上限，被截短。
        case textLimit
        /// 读到一半目标应用不再回应。
        case unresponsive
    }

    public let nodes: [AXNode]
    /// 密码框的位置（全局坐标）。快照里不含它们的任何文字；下游据此在图像上强制遮挡。
    public let secureFieldFrames: [CGRect]
    /// 有密码框没有报告位置：下游无法遮挡它，应当不保存这个窗口的图像。
    public let hasUnlocatedSecureField: Bool
    /// 是否只保留了与窗口可见区域相交的节点。
    public let visibleOnly: Bool
    /// 没有读完。`truncations` 给出原因。
    public let truncated: Bool
    public let truncations: [Truncation]
    /// 实际访问的元素个数（含被可见区域过滤掉的）。
    public let visitedCount: Int
    public let elapsedMs: Int

    public init(
        nodes: [AXNode], secureFieldFrames: [CGRect] = [], hasUnlocatedSecureField: Bool = false,
        visibleOnly: Bool = true, truncations: [Truncation] = [], visitedCount: Int? = nil, elapsedMs: Int = 0
    ) {
        self.nodes = nodes
        self.secureFieldFrames = secureFieldFrames
        self.hasUnlocatedSecureField = hasUnlocatedSecureField
        self.visibleOnly = visibleOnly
        self.truncated = !truncations.isEmpty
        self.truncations = truncations
        self.visitedCount = visitedCount ?? nodes.count
        self.elapsedMs = elapsedMs
    }

    public var nodeCount: Int { nodes.count }

    /// 各节点的文字，每段一行，按文档顺序。
    public var text: String {
        nodes.flatMap(\.texts).joined(separator: "\n")
    }
}

/// 一次辅助功能读取的结果。
public enum AXCapture: Sendable, Equatable {
    case snapshot(AXSnapshot)
    case unavailable(AXUnavailableReason)

    public var snapshot: AXSnapshot? {
        if case .snapshot(let snapshot) = self { snapshot } else { nil }
    }
}

public enum AXUnavailableReason: String, Sendable, Equatable {
    /// 没有辅助功能权限。
    case notTrusted
    /// 在应用的辅助功能窗口里找不到对应的窗口（应用没有暴露窗口，或标题与位置对不上）。
    case windowNotFound
    /// 目标应用在时限内没有回应。
    case unresponsive
    /// 整次读取超过总时限。
    case timedOut
}
