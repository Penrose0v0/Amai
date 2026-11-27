import AmaiCore
import CoreGraphics
import Foundation

/// 一次整树读取的上限。默认值取自 Screenpipe 的现行做法（5000 节点、250 ms、单元素 200 ms），
/// 需要按 E3 的测量在本机重新标定（eval/experiments/E3-accessibility）。
public struct AccessibilitySnapshotLimits: Sendable, Equatable {
    /// 整次读取的时限。到时就停，已读到的部分照常返回并标记 `truncated`。
    public var totalBudget: Duration
    /// 快照里最多保留的节点数。
    public var maxNodes: Int
    /// 最多访问的元素数（含被可见区域过滤掉的）：屏幕外有几万行的列表时，过滤本身也要逐个询问位置。
    public var maxVisited: Int
    public var maxDepth: Int
    /// 单段文字的字符上限，超出截短。
    public var maxTextLength: Int
    /// 整个快照的文字总量上限，到达后停止读取。
    public var maxTotalTextLength: Int
    /// 只保留与窗口可见区域相交的节点。辅助功能读得到屏幕上看不见的内容（滚动区域之外的整篇文档、被别的窗口盖住的部分），
    /// 不过滤的话保存下来的会超出"用户看到了什么"。
    public var visibleOnly: Bool
    /// 过滤时是否把滚动区域当作裁剪边界：滚动区域里滚出去的内容，位置可能仍落在窗口范围之内（被工具栏、别的面板盖着），
    /// 只按窗口的可见区域判断会把它们留下。只在 `visibleOnly` 时有意义。
    public var clipsToScrollAreas: Bool

    public init(
        totalBudget: Duration = .milliseconds(250), maxNodes: Int = 5000, maxVisited: Int = 15000, maxDepth: Int = 64,
        maxTextLength: Int = 10_000, maxTotalTextLength: Int = 300_000, visibleOnly: Bool = true,
        clipsToScrollAreas: Bool = true
    ) {
        self.totalBudget = totalBudget
        self.maxNodes = maxNodes
        self.maxVisited = maxVisited
        self.maxDepth = maxDepth
        self.maxTextLength = maxTextLength
        self.maxTotalTextLength = maxTotalTextLength
        self.visibleOnly = visibleOnly
        self.clipsToScrollAreas = clipsToScrollAreas
    }
}

/// 读取一个窗口的整棵辅助功能树。只读，没有副作用（见 `SystemAccessibilityTree`）。
///
/// 每个元素分两步读：先读结构（角色、位置、子元素），据此决定要不要读文字。
/// - **密码框**（`AXSecureTextField`）：不读它的任何文字，不进入它的子元素，只记下位置——下游用这个位置在图像上强制遮挡。
/// - **可见区域过滤**（默认开）：报告了位置、却与窗口可见区域不相交的元素，连同它的整棵子树一起跳过；
///   没有报告位置或大小为零的元素本身不保留（无从判断用户是否看得到），但继续看它的子元素。
///   滚动区域（`AXScrollArea`、`AXWebArea`）还会把自己的范围作为子元素的裁剪边界。
///   这仍然只是几何上的近似：被同一窗口里别的元素盖住的、透明的、只有描述没有画出来的文字照样会留下（E3 的数据）。
/// - 超过节点数、时限、深度或文字量上限时停下，返回已读到的部分并如实标记 `truncated`。
/// - 窗口对不上、应用不回应时返回 `.unavailable`，不重试，也不去改变应用的状态。
///
/// 没有处理"系统安全输入已开启"的情况：那时整次采集已经被 `PrivacyPolicy` 跳过，不会走到这里。
public struct AccessibilitySnapshotter<Source: AccessibilityTreeSource>: Sendable {
    public let source: Source
    public let limits: AccessibilitySnapshotLimits
    private let clock: any AmaiClock

    public init(
        source: Source, limits: AccessibilitySnapshotLimits = AccessibilitySnapshotLimits(),
        clock: any AmaiClock = SystemClock()
    ) {
        self.source = source
        self.limits = limits
        self.clock = clock
    }

    /// 在后台快照的专用队列上读取（不与交互式的选区读取排同一条队）；整次读取另有一层兜底的时限
    /// （应用一直在回答、却每条都很慢时，内部的时限检查来不及生效）。
    public func snapshot(of window: WindowInfo) async -> AXCapture {
        await BlockingCall.value(
            within: limits.totalBudget + .milliseconds(250), fallback: .unavailable(.timedOut), on: BlockingCall.snapshotQueue
        ) {
            read(window)
        }
    }

    /// 阻塞读取。须在主线程以外调用。
    public func read(_ window: WindowInfo) -> AXCapture {
        guard source.isTrusted else { return .unavailable(.notTrusted) }
        let started = clock.monotonicNanoseconds()
        let budget = limits.totalBudget.components
        let deadline = started + UInt64(budget.seconds) * 1_000_000_000 + UInt64(budget.attoseconds / 1_000_000_000)

        let root: Source.Element
        switch source.windows(pid: window.pid) {
        case .unresponsive: return .unavailable(.unresponsive)
        case .failed: return .unavailable(.windowNotFound)
        case .value(let candidates):
            let index = AXWindowMatcher.match(
                title: window.title, frame: window.frame, candidates: candidates.map { ($0.title, $0.frame) }
            )
            guard let index else { return .unavailable(.windowNotFound) }
            root = candidates[index].element
        }

        var nodes: [AXNode] = []
        var secureFrames: [CGRect] = []
        var hasUnlocatedSecureField = false
        var truncations: [AXSnapshot.Truncation] = []
        var visited = 0
        var textLength = 0
        func mark(_ reason: AXSnapshot.Truncation) {
            if !truncations.contains(reason) { truncations.append(reason) }
        }
        func clipped(_ text: String?) -> String? {
            guard let text, !text.isEmpty else { return nil }
            guard text.count > limits.maxTextLength else { return text }
            mark(.textLimit)
            return String(text.prefix(limits.maxTextLength))
        }

        // 先序遍历（文档顺序），用显式的栈：树的深度由目标应用决定，不能拿来递归。
        // 每个元素带着它能露出来的范围：窗口的可见区域，再被祖先里的滚动区域逐层裁小。
        var stack: [(element: Source.Element, depth: Int, clip: [CGRect])] = [(root, 0, window.visibleRegion)]
        traversal: while let (element, depth, clip) = stack.popLast() {
            guard nodes.count < limits.maxNodes, visited < limits.maxVisited else {
                mark(.nodeLimit)
                break
            }
            guard clock.monotonicNanoseconds() < deadline else {
                mark(.timeLimit)
                break
            }
            guard textLength < limits.maxTotalTextLength else {
                mark(.textLimit)
                break
            }
            visited += 1

            let structure: AXElementStructure<Source.Element>
            switch source.structure(of: element) {
            case .unresponsive:
                mark(.unresponsive)
                break traversal
            case .failed: continue
            case .value(let value): structure = value
            }

            let frame = structure.frame.flatMap { $0.width > 0 && $0.height > 0 ? $0 : nil }
            let isVisible = frame.map { WindowGeometry.intersects(clip, $0) }

            if Self.isSecure(role: structure.role, subrole: structure.subrole) {
                if let frame {
                    if isVisible == true || !limits.visibleOnly {
                        secureFrames.append(frame)
                        nodes.append(AXNode(
                            role: structure.role ?? "", subrole: structure.subrole, frame: frame, depth: depth
                        ))
                    }
                } else {
                    hasUnlocatedSecureField = true
                }
                continue
            }

            // 窗口本身（深度 0）总是保留。
            if limits.visibleOnly, depth > 0, isVisible == false { continue }
            if !limits.visibleOnly || depth == 0 || isVisible == true {
                let content: AXElementContent
                switch source.content(of: element, role: structure.role, visibleTextOnly: limits.visibleOnly) {
                case .unresponsive:
                    mark(.unresponsive)
                    break traversal
                case .failed: content = AXElementContent()
                case .value(let value): content = value
                }
                let node = AXNode(
                    role: structure.role ?? "", subrole: structure.subrole,
                    title: clipped(content.title), value: clipped(content.value),
                    description: clipped(content.description),
                    frame: structure.frame, depth: depth, childCount: structure.children.count,
                    isFocused: structure.focused
                )
                textLength += node.texts.reduce(0) { $0 + $1.count }
                nodes.append(node)
            }

            // 表格与大纲：只看当前可见的行，不逐个询问屏幕外成千上万行的位置。
            let visibleRows = limits.visibleOnly ? structure.visibleRows.flatMap { $0.isEmpty ? nil : $0 } : nil
            let children = visibleRows ?? structure.children
            guard !children.isEmpty else { continue }
            guard depth < limits.maxDepth else {
                mark(.depthLimit)
                continue
            }
            var childClip = clip
            if limits.visibleOnly, limits.clipsToScrollAreas, let frame, let role = structure.role,
               axClippingRoles.contains(role) {
                childClip = WindowGeometry.intersection(clip, with: frame)
            }
            for child in children.reversed() { stack.append((child, depth + 1, childClip)) }
        }

        let elapsed = clock.monotonicNanoseconds() &- started
        if nodes.isEmpty, truncations.contains(.unresponsive) { return .unavailable(.unresponsive) }
        return .snapshot(AXSnapshot(
            nodes: nodes, secureFieldFrames: secureFrames, hasUnlocatedSecureField: hasUnlocatedSecureField,
            visibleOnly: limits.visibleOnly, truncations: truncations, visitedCount: visited,
            elapsedMs: Int(elapsed / 1_000_000)
        ))
    }

    /// 密码框：系统用子角色 `AXSecureTextField` 表示；个别工具包把它放在角色上。
    static func isSecure(role: String?, subrole: String?) -> Bool {
        subrole == "AXSecureTextField" || role == "AXSecureTextField"
    }
}

/// 会裁掉自己范围之外的子元素的容器。
let axClippingRoles: Set<String> = ["AXScrollArea", "AXWebArea"]

/// 把辅助功能里的窗口与窗口清单里的窗口对上。
///
/// 不使用未公开的 `_AXUIElementGetWindow`，只靠位置尺寸与标题：
/// - 位置尺寸一致的只有一个，就是它；
/// - 有几个叠在同一位置（系统标签页的每个标签是一个窗口），再看标题，仍分不清就放弃；
/// - 位置对不上（个别应用的窗口带看不见的边框，两边报告的范围不同）时，要求标题相同且范围大体重合。
/// 对不上就返回 nil：窗口在两次读取之间动过，或者应用没有暴露它，这时配上去的树多半不属于截到的画面。
enum AXWindowMatcher {
    static let frameTolerance: CGFloat = 2
    static let minimumOverlap: CGFloat = 0.8

    static func match(title: String?, frame: CGRect, candidates: [(title: String?, frame: CGRect?)]) -> Int? {
        let sameFrame = candidates.indices.filter { index in
            guard let other = candidates[index].frame else { return false }
            return abs(other.minX - frame.minX) <= frameTolerance && abs(other.minY - frame.minY) <= frameTolerance
                && abs(other.width - frame.width) <= frameTolerance && abs(other.height - frame.height) <= frameTolerance
        }
        if sameFrame.count == 1 { return sameFrame[0] }

        guard let title, !title.isEmpty else { return nil }
        let pool = sameFrame.isEmpty
            ? candidates.indices.filter { index in
                guard let other = candidates[index].frame else { return false }
                let shared = WindowGeometry.area(other.intersection(frame))
                let union = WindowGeometry.area(other) + WindowGeometry.area(frame) - shared
                return union > 0 && shared / union >= minimumOverlap
            }
            : sameFrame
        let sameTitle = pool.filter { candidates[$0].title == title }
        return sameTitle.count == 1 ? sameTitle[0] : nil
    }
}
