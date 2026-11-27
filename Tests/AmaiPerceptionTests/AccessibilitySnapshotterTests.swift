import AmaiCore
import CoreGraphics
import Foundation
import Testing
@testable import AmaiPerception

// MARK: - 假的辅助功能树

/// 手动推进的单调时钟。
final class ManualClock: AmaiClock, @unchecked Sendable {
    private let lock = NSLock()
    private var nanoseconds: UInt64 = 1_000_000

    func now() -> Date { Date(timeIntervalSince1970: 1_760_000_000) }
    func monotonicNanoseconds() -> UInt64 { lock.withLock { nanoseconds } }
    func advance(milliseconds: Int) { lock.withLock { nanoseconds += UInt64(milliseconds) * 1_000_000 } }
}

/// 一棵写在测试里的树。
struct FakeAXNode {
    enum Behavior { case normal, failed, unresponsive }

    var role: String? = "AXGroup"
    var subrole: String?
    var title: String?
    var value: String?
    var description: String?
    var frame: CGRect?
    var children: [FakeAXNode] = []
    /// 报告为"可见的行"的子元素下标；nil 表示没有这个属性。
    var visibleRows: [Int]?
    var behavior: Behavior = .normal
    var focused = false

    static func text(_ value: String, _ frame: CGRect?) -> FakeAXNode {
        FakeAXNode(role: "AXStaticText", value: value, frame: frame)
    }

    static func group(_ frame: CGRect?, _ children: [FakeAXNode]) -> FakeAXNode {
        FakeAXNode(role: "AXGroup", frame: frame, children: children)
    }
}

/// 元素用下标表示。记录每一次调用：测试据此确认密码框的内容没有被读过、被跳过的子树没有被访问。
final class FakeAXTree: AccessibilityTreeSource, @unchecked Sendable {
    private struct Flat {
        var node: FakeAXNode
        var children: [Int]
    }

    private let lock = NSLock()
    private var flat: [Flat] = []
    private var windowsByPid: [pid_t: [Int]] = [:]
    private var _structureReads: [Int] = []
    private var _contentReads: [Int] = []
    private var _visibleTextOnlyFlags: Set<Bool> = []

    var trusted = true
    var windowsBehavior: FakeAXNode.Behavior = .normal
    /// 每次调用让时钟前进多少。
    var clock: ManualClock?
    var millisecondsPerCall = 0

    @discardableResult
    func addWindow(pid: pid_t, _ node: FakeAXNode) -> Int {
        let index = lock.withLock { flatten(node) }
        lock.withLock { windowsByPid[pid, default: []].append(index) }
        return index
    }

    private func flatten(_ node: FakeAXNode) -> Int {
        let index = flat.count
        flat.append(Flat(node: node, children: []))
        flat[index].children = node.children.map(flatten)
        return index
    }

    var structureReads: [Int] { lock.withLock { _structureReads } }
    var contentReads: [Int] { lock.withLock { _contentReads } }
    var visibleTextOnlyFlags: Set<Bool> { lock.withLock { _visibleTextOnlyFlags } }
    /// 被读过内容的元素的角色。
    var contentReadRoles: [String?] { lock.withLock { _contentReads.map { flat[$0].node.role } } }
    func role(of element: Int) -> String? { lock.withLock { flat[element].node.role } }

    private func tick() { clock?.advance(milliseconds: millisecondsPerCall) }

    var isTrusted: Bool { trusted }

    func windows(pid: pid_t) -> AXFetch<[AXWindowCandidate<Int>]> {
        tick()
        switch windowsBehavior {
        case .unresponsive: return .unresponsive
        case .failed: return .failed
        case .normal: break
        }
        return lock.withLock {
            .value((windowsByPid[pid] ?? []).map {
                AXWindowCandidate(element: $0, title: flat[$0].node.title, frame: flat[$0].node.frame)
            })
        }
    }

    func structure(of element: Int) -> AXFetch<AXElementStructure<Int>> {
        tick()
        return lock.withLock {
            _structureReads.append(element)
            let entry = flat[element]
            switch entry.node.behavior {
            case .unresponsive: return .unresponsive
            case .failed: return .failed
            case .normal: break
            }
            return .value(AXElementStructure(
                role: entry.node.role, subrole: entry.node.subrole, frame: entry.node.frame,
                children: entry.children, visibleRows: entry.node.visibleRows.map { $0.map { entry.children[$0] } },
                focused: entry.node.focused
            ))
        }
    }

    func content(of element: Int, role: String?, visibleTextOnly: Bool) -> AXFetch<AXElementContent> {
        tick()
        return lock.withLock {
            _contentReads.append(element)
            _visibleTextOnlyFlags.insert(visibleTextOnly)
            let node = flat[element].node
            return .value(AXElementContent(title: node.title, value: node.value, description: node.description))
        }
    }
}

// MARK: - 快照

@Suite("AccessibilitySnapshotter")
struct AccessibilitySnapshotterTests {
    static let windowFrame = CGRect(x: 100, y: 100, width: 600, height: 400)

    /// 窗口清单里的窗口。默认完全可见。
    static func window(
        title: String? = "Inbox", frame: CGRect = windowFrame, visible: [CGRect]? = nil, pid: pid_t = 42
    ) -> WindowInfo {
        WindowInfo(
            windowId: 7, pid: pid, bundleId: "com.example.mail", appName: "Mail", title: title, frame: frame,
            isFocused: true, visibleRegion: visible ?? [frame], visibleFraction: 1
        )
    }

    static func axWindow(
        title: String? = "Inbox", frame: CGRect? = windowFrame, _ children: [FakeAXNode]
    ) -> FakeAXNode {
        FakeAXNode(role: "AXWindow", subrole: "AXStandardWindow", title: title, frame: frame, children: children)
    }

    static func snapshotter(
        _ tree: FakeAXTree, limits: AccessibilitySnapshotLimits = AccessibilitySnapshotLimits(),
        clock: ManualClock = ManualClock()
    ) -> AccessibilitySnapshotter<FakeAXTree> {
        tree.clock = clock
        return AccessibilitySnapshotter(source: tree, limits: limits, clock: clock)
    }

    static func rect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat = 200, _ h: CGFloat = 20) -> CGRect {
        CGRect(x: x, y: y, width: w, height: h)
    }

    @Test("the whole tree is read in document order with depth and child count")
    func wholeTree() throws {
        let tree = FakeAXTree()
        tree.addWindow(pid: 42, Self.axWindow([
            FakeAXNode(role: "AXToolbar", frame: Self.rect(100, 100, 600, 40), children: [
                FakeAXNode(role: "AXButton", title: "Reply", description: "Reply to sender", frame: Self.rect(110, 105, 60, 30)),
            ]),
            .group(Self.rect(100, 140, 600, 360), [
                .text("Hello", Self.rect(120, 150)),
                .text("World", Self.rect(120, 180)),
            ]),
        ]))
        let snapshot = try #require(Self.snapshotter(tree).read(Self.window()).snapshot)
        #expect(snapshot.nodes.map(\.role) == ["AXWindow", "AXToolbar", "AXButton", "AXGroup", "AXStaticText", "AXStaticText"])
        #expect(snapshot.nodes.map(\.depth) == [0, 1, 2, 1, 2, 2])
        #expect(snapshot.nodes.map(\.childCount) == [2, 1, 0, 2, 0, 0])
        #expect(snapshot.nodes[0].subrole == "AXStandardWindow" && snapshot.nodes[0].title == "Inbox")
        #expect(snapshot.nodes[2].title == "Reply" && snapshot.nodes[2].description == "Reply to sender")
        #expect(snapshot.nodes[4].value == "Hello" && snapshot.nodes[4].frame == Self.rect(120, 150))
        #expect(snapshot.text == "Inbox\nReply\nReply to sender\nHello\nWorld")
        #expect(!snapshot.truncated && snapshot.truncations.isEmpty)
        #expect(snapshot.nodeCount == 6 && snapshot.visitedCount == 6)
        #expect(snapshot.secureFieldFrames.isEmpty && !snapshot.hasUnlocatedSecureField)
        #expect(snapshot.visibleOnly)
    }

    @Test("the keyboard focus is kept on the node that reports it; editable roles are recognized")
    func focusAndEditableRoles() throws {
        let tree = FakeAXTree()
        tree.addWindow(pid: 42, Self.axWindow([
            .text("Hello", Self.rect(120, 150)),
            FakeAXNode(role: "AXTextArea", value: "draft reply", frame: Self.rect(120, 450, 400, 40), focused: true),
            FakeAXNode(role: "AXButton", title: "Send", frame: Self.rect(530, 450, 60, 40)),
        ]))
        let snapshot = try #require(Self.snapshotter(tree).read(Self.window()).snapshot)
        #expect(snapshot.nodes.map(\.isFocused) == [false, false, true, false])
        #expect(snapshot.nodes.map(\.isEditable) == [false, false, true, false])
        #expect(AXNode(role: "AXTextField", subrole: "AXSearchField", depth: 1).isEditable)
    }

    @Test("password fields: the value is never read, children are not visited, only the position is kept")
    func secureField() throws {
        let tree = FakeAXTree()
        let field = Self.rect(200, 300, 240, 28)
        tree.addWindow(pid: 42, Self.axWindow([
            FakeAXNode(role: "AXTextField", title: "User", value: "alice", frame: Self.rect(200, 260, 240, 28)),
            FakeAXNode(
                role: "AXTextField", subrole: "AXSecureTextField", title: "Password", value: "hunter2",
                description: "hunter2 hint", frame: field,
                children: [.text("•••••••", field)]
            ),
            // 个别工具包把密码框写在角色上。
            FakeAXNode(role: "AXSecureTextField", value: "s3cret", frame: Self.rect(200, 340, 240, 28)),
        ]))
        let snapshot = try #require(Self.snapshotter(tree).read(Self.window()).snapshot)
        #expect(snapshot.secureFieldFrames == [field, Self.rect(200, 340, 240, 28)])
        #expect(!snapshot.hasUnlocatedSecureField)
        // 没有对任何密码框发过读内容的请求，也没有进入它的子元素。
        #expect(tree.contentReadRoles == ["AXWindow", "AXTextField"])
        #expect(tree.contentReads.count == 2)
        #expect(tree.structureReads.count == 4)
        let secure = snapshot.nodes.filter { $0.subrole == "AXSecureTextField" || $0.role == "AXSecureTextField" }
        #expect(secure.count == 2)
        #expect(secure.allSatisfy { $0.value == nil && $0.title == nil && $0.description == nil && $0.frame != nil })
        #expect(!snapshot.text.contains("hunter2") && !snapshot.text.contains("s3cret") && !snapshot.text.contains("•"))
        #expect(snapshot.text.contains("alice"))
    }

    @Test("a password field without a position is flagged so the image can be withheld")
    func secureFieldWithoutFrame() throws {
        let tree = FakeAXTree()
        tree.addWindow(pid: 42, Self.axWindow([
            FakeAXNode(role: "AXTextField", subrole: "AXSecureTextField", value: "hunter2", frame: nil),
        ]))
        let snapshot = try #require(Self.snapshotter(tree).read(Self.window()).snapshot)
        #expect(snapshot.hasUnlocatedSecureField)
        #expect(snapshot.secureFieldFrames.isEmpty)
        #expect(tree.contentReads.count == 1)
        #expect(!snapshot.text.contains("hunter2"))
    }

    @Test("a password field outside the visible region is neither read nor recorded")
    func secureFieldOffscreen() throws {
        let tree = FakeAXTree()
        tree.addWindow(pid: 42, Self.axWindow([
            FakeAXNode(role: "AXTextField", subrole: "AXSecureTextField", value: "hunter2", frame: Self.rect(200, 900, 240, 28)),
        ]))
        let snapshot = try #require(Self.snapshotter(tree).read(Self.window()).snapshot)
        #expect(snapshot.secureFieldFrames.isEmpty && !snapshot.hasUnlocatedSecureField)
        #expect(snapshot.nodes.map(\.role) == ["AXWindow"])
        #expect(tree.contentReads.count == 1)
    }

    @Test("by default only nodes intersecting the window's visible region are kept")
    func visibleOnly() throws {
        let tree = FakeAXTree()
        tree.addWindow(pid: 42, Self.axWindow([
            .group(Self.rect(100, 100, 600, 400), [
                .text("visible", Self.rect(120, 150)),
                // 滚动区域里滚到窗口下面去了的内容。
                .group(Self.rect(100, 600, 600, 2000), [
                    .text("below the fold", Self.rect(120, 700)),
                    .text("far below", Self.rect(120, 2400)),
                ]),
                // 没有位置的包装元素：自己不保留，子元素照看。
                .group(nil, [
                    .text("inside wrapper", Self.rect(120, 200)),
                    .text("wrapper child off-screen", Self.rect(120, 900)),
                ]),
                // 大小为零：同样无从判断。
                FakeAXNode(role: "AXStaticText", value: "zero size", frame: Self.rect(120, 220, 0, 0)),
                // 在窗口范围内，但被上层窗口盖住。
                .text("under another window", Self.rect(520, 420, 150, 20)),
            ]),
        ]))
        let window = Self.window(visible: [
            CGRect(x: 100, y: 100, width: 600, height: 300),
            CGRect(x: 100, y: 400, width: 400, height: 100),
        ])
        let snapshot = try #require(Self.snapshotter(tree).read(window).snapshot)
        #expect(snapshot.nodes.compactMap(\.value) == ["visible", "inside wrapper"])
        #expect(snapshot.nodes.map(\.role) == ["AXWindow", "AXGroup", "AXStaticText", "AXStaticText"])
        // 屏幕外的容器整棵跳过：它的两个子元素没有被访问。
        #expect(tree.structureReads.count == 9)
        // 只对保留下来的节点读了内容。
        #expect(tree.contentReads.count == 4)
        #expect(snapshot.visitedCount == 9 && snapshot.nodeCount == 4)
        #expect(!snapshot.truncated)
        #expect(tree.visibleTextOnlyFlags == [true])
    }

    @Test("scroll areas clip their children: content scrolled out stays out even when it is still inside the window")
    func scrollAreaClipping() throws {
        func tree() -> FakeAXTree {
            let tree = FakeAXTree()
            tree.addWindow(pid: 42, Self.axWindow([
                FakeAXNode(role: "AXToolbar", frame: Self.rect(100, 100, 600, 40), children: [
                    .text("toolbar", Self.rect(110, 110, 80, 20)),
                ]),
                FakeAXNode(role: "AXScrollArea", frame: Self.rect(100, 140, 600, 200), children: [
                    FakeAXNode(role: "AXWebArea", frame: Self.rect(100, 0, 600, 3000), children: [
                        // 滚到上面去了，位置落在工具栏底下：仍在窗口范围内。
                        .text("scrolled under the toolbar", Self.rect(120, 105)),
                        .text("in view", Self.rect(120, 200)),
                        // 滚到下面去了，位置落在窗口下半部（另一个面板的位置）。
                        .text("scrolled below the pane", Self.rect(120, 420)),
                    ]),
                ]),
                .group(Self.rect(100, 340, 600, 160), [.text("other pane", Self.rect(120, 430))]),
            ]))
            return tree
        }
        let clipped = try #require(Self.snapshotter(tree()).read(Self.window()).snapshot)
        #expect(clipped.nodes.compactMap(\.value) == ["toolbar", "in view", "other pane"])

        let limits = AccessibilitySnapshotLimits(clipsToScrollAreas: false)
        let unclipped = try #require(Self.snapshotter(tree(), limits: limits).read(Self.window()).snapshot)
        #expect(unclipped.nodes.compactMap(\.value) == [
            "toolbar", "scrolled under the toolbar", "in view", "scrolled below the pane", "other pane",
        ])
    }

    @Test("with the filter off everything is kept, including off-screen content")
    func everything() throws {
        let tree = FakeAXTree()
        tree.addWindow(pid: 42, Self.axWindow([
            .text("visible", Self.rect(120, 150)),
            .group(Self.rect(100, 600, 600, 2000), [.text("below the fold", Self.rect(120, 700))]),
            .group(nil, [.text("inside wrapper", Self.rect(120, 200))]),
            FakeAXNode(role: "AXTextField", subrole: "AXSecureTextField", value: "hunter2", frame: Self.rect(200, 900, 240, 28)),
        ]))
        let limits = AccessibilitySnapshotLimits(visibleOnly: false)
        let snapshot = try #require(Self.snapshotter(tree, limits: limits).read(Self.window()).snapshot)
        #expect(snapshot.nodes.compactMap(\.value) == ["visible", "below the fold", "inside wrapper"])
        #expect(snapshot.nodeCount == 7)
        #expect(!snapshot.visibleOnly)
        #expect(tree.visibleTextOnlyFlags == [false])
        // 不过滤时密码框仍然不读，位置照记。
        #expect(snapshot.secureFieldFrames == [Self.rect(200, 900, 240, 28)])
        #expect(!snapshot.text.contains("hunter2"))
    }

    @Test("tables are walked through their visible rows instead of every row")
    func visibleRows() throws {
        let rows = (0..<200).map { index in
            FakeAXNode(role: "AXRow", frame: Self.rect(100, 140 + CGFloat(index) * 20, 600, 20), children: [
                .text("row \(index)", Self.rect(110, 140 + CGFloat(index) * 20)),
            ])
        }
        let tree = FakeAXTree()
        tree.addWindow(pid: 42, Self.axWindow([
            FakeAXNode(role: "AXTable", frame: Self.rect(100, 140, 600, 360), children: rows, visibleRows: Array(0..<18)),
        ]))
        let snapshot = try #require(Self.snapshotter(tree).read(Self.window()).snapshot)
        #expect(snapshot.nodes.compactMap(\.value) == (0..<18).map { "row \($0)" })
        // 窗口 + 表格 + 18 行 × 2：屏幕外的 182 行一个都没问。
        #expect(tree.structureReads.count == 38)
        #expect(snapshot.nodes[1].childCount == 200)

        // 不过滤时走全部子元素。
        let all = FakeAXTree()
        all.addWindow(pid: 42, Self.axWindow([
            FakeAXNode(role: "AXTable", frame: Self.rect(100, 140, 600, 360), children: rows, visibleRows: Array(0..<18)),
        ]))
        let full = try #require(
            Self.snapshotter(all, limits: AccessibilitySnapshotLimits(visibleOnly: false)).read(Self.window()).snapshot
        )
        #expect(full.nodes.compactMap(\.value).count == 200)
    }

    // MARK: - 上限

    @Test("the node limit stops the read and is reported")
    func nodeLimit() throws {
        let tree = FakeAXTree()
        tree.addWindow(pid: 42, Self.axWindow((0..<50).map { .text("line \($0)", Self.rect(120, 150)) }))
        let limits = AccessibilitySnapshotLimits(maxNodes: 10)
        let snapshot = try #require(Self.snapshotter(tree, limits: limits).read(Self.window()).snapshot)
        #expect(snapshot.nodeCount == 10)
        #expect(snapshot.truncated && snapshot.truncations == [.nodeLimit])
        #expect(snapshot.nodes.last?.value == "line 8")
        #expect(tree.structureReads.count == 10)
    }

    @Test("the visit limit bounds the work even when the filter keeps almost nothing")
    func visitLimit() throws {
        let tree = FakeAXTree()
        // 没有"可见的行"属性的长列表：每一行都得问一次位置。
        tree.addWindow(pid: 42, Self.axWindow((0..<500).map { .text("off \($0)", Self.rect(120, 5000 + CGFloat($0) * 20)) }))
        let limits = AccessibilitySnapshotLimits(maxVisited: 100)
        let snapshot = try #require(Self.snapshotter(tree, limits: limits).read(Self.window()).snapshot)
        #expect(snapshot.nodeCount == 1 && snapshot.visitedCount == 100)
        #expect(snapshot.truncations == [.nodeLimit])
        #expect(tree.structureReads.count == 100)
    }

    @Test("the time limit stops the read, keeps what was read and is reported")
    func timeLimit() throws {
        let tree = FakeAXTree()
        tree.addWindow(pid: 42, Self.axWindow((0..<100).map { .text("line \($0)", Self.rect(120, 150)) }))
        // 每次调用 10 ms，时限 250 ms。
        tree.millisecondsPerCall = 10
        let snapshot = try #require(Self.snapshotter(tree).read(Self.window()).snapshot)
        #expect(snapshot.truncated && snapshot.truncations == [.timeLimit])
        #expect(snapshot.nodeCount > 5 && snapshot.nodeCount < 20)
        #expect(snapshot.elapsedMs >= 250 && snapshot.elapsedMs < 300)
        #expect(tree.structureReads.count < 20)
    }

    @Test("the depth limit stops descending and is reported")
    func depthLimit() throws {
        var chain = FakeAXNode.text("bottom", Self.rect(120, 150))
        for _ in 0..<10 { chain = .group(Self.rect(100, 100, 600, 400), [chain]) }
        let tree = FakeAXTree()
        tree.addWindow(pid: 42, Self.axWindow([chain]))
        let limits = AccessibilitySnapshotLimits(maxDepth: 4)
        let snapshot = try #require(Self.snapshotter(tree, limits: limits).read(Self.window()).snapshot)
        #expect(snapshot.nodes.map(\.depth) == [0, 1, 2, 3, 4])
        #expect(snapshot.truncations == [.depthLimit])
        #expect(!snapshot.text.contains("bottom"))
    }

    @Test("oversized text is cut and reported; the total text limit stops the read")
    func textLimits() throws {
        let tree = FakeAXTree()
        tree.addWindow(pid: 42, Self.axWindow([
            FakeAXNode(role: "AXTextArea", value: String(repeating: "字", count: 500), frame: Self.rect(100, 140, 600, 300)),
            .text("after", Self.rect(120, 460)),
        ]))
        let perNode = AccessibilitySnapshotLimits(maxTextLength: 100)
        let cut = try #require(Self.snapshotter(tree, limits: perNode).read(Self.window()).snapshot)
        #expect(cut.nodes[1].value?.count == 100)
        #expect(cut.truncations == [.textLimit])
        #expect(cut.nodes.last?.value == "after")

        let total = AccessibilitySnapshotLimits(maxTotalTextLength: 200)
        let stopped = try #require(Self.snapshotter(tree, limits: total).read(Self.window()).snapshot)
        #expect(stopped.nodes[1].value?.count == 500)
        #expect(stopped.truncations == [.textLimit])
        #expect(stopped.nodes.last?.role == "AXTextArea")
    }

    // MARK: - 读不到

    @Test("without Accessibility permission nothing is queried")
    func notTrusted() {
        let tree = FakeAXTree()
        tree.addWindow(pid: 42, Self.axWindow([]))
        tree.trusted = false
        #expect(Self.snapshotter(tree).read(Self.window()) == .unavailable(.notTrusted))
        #expect(tree.structureReads.isEmpty && tree.contentReads.isEmpty)
    }

    @Test("an app that does not answer, or exposes no matching window, is reported as unavailable")
    func unavailable() {
        let silent = FakeAXTree()
        silent.windowsBehavior = .unresponsive
        #expect(Self.snapshotter(silent).read(Self.window()) == .unavailable(.unresponsive))

        let noWindows = FakeAXTree()
        noWindows.windowsBehavior = .failed
        #expect(Self.snapshotter(noWindows).read(Self.window()) == .unavailable(.windowNotFound))

        let otherApp = FakeAXTree()
        otherApp.addWindow(pid: 99, Self.axWindow([]))
        #expect(Self.snapshotter(otherApp).read(Self.window()) == .unavailable(.windowNotFound))

        // 窗口元素本身不回应：什么都没读到。
        let deadWindow = FakeAXTree()
        var window = Self.axWindow([])
        window.behavior = .unresponsive
        deadWindow.addWindow(pid: 42, window)
        #expect(Self.snapshotter(deadWindow).read(Self.window()) == .unavailable(.unresponsive))
    }

    @Test("an app that stops answering midway yields what was read, marked truncated; a failing element is skipped")
    func unresponsiveMidway() throws {
        let tree = FakeAXTree()
        var broken = FakeAXNode.text("broken", Self.rect(120, 170))
        broken.behavior = .failed
        var hung = FakeAXNode.text("hung", Self.rect(120, 210))
        hung.behavior = .unresponsive
        tree.addWindow(pid: 42, Self.axWindow([
            .text("one", Self.rect(120, 150)),
            broken,
            .text("two", Self.rect(120, 190)),
            hung,
            .text("never reached", Self.rect(120, 230)),
        ]))
        let snapshot = try #require(Self.snapshotter(tree).read(Self.window()).snapshot)
        #expect(snapshot.nodes.compactMap(\.value) == ["one", "two"])
        #expect(snapshot.truncated && snapshot.truncations == [.unresponsive])
        #expect(tree.structureReads.count == 5)
    }

    @Test("the async entry point returns the same snapshot off the caller's thread")
    func asyncEntry() async throws {
        let tree = FakeAXTree()
        tree.addWindow(pid: 42, Self.axWindow([.text("Hello", Self.rect(120, 150))]))
        let snapshotter = Self.snapshotter(tree)
        // 后台快照有自己的队列：并行运行的其他测试占着交互式读取的队列时，不影响这里。
        let capture = await snapshotter.snapshot(of: Self.window())
        #expect(capture == snapshotter.read(Self.window()))
        #expect(capture.snapshot?.text == "Inbox\nHello")
    }

    // MARK: - 窗口对应

    @Test("the AX window is matched by frame; stacked tabs are told apart by title")
    func matching() throws {
        let tree = FakeAXTree()
        tree.addWindow(pid: 42, Self.axWindow(title: "Drafts", [.text("draft", Self.rect(120, 150))]))
        tree.addWindow(pid: 42, Self.axWindow(title: "Inbox", [.text("inbox", Self.rect(120, 150))]))
        tree.addWindow(pid: 42, Self.axWindow(title: "Inbox", frame: CGRect(x: 800, y: 100, width: 300, height: 300), [
            .text("elsewhere", Self.rect(820, 150)),
        ]))
        let snapshot = try #require(Self.snapshotter(tree).read(Self.window(title: "Inbox")).snapshot)
        #expect(snapshot.nodes.compactMap(\.value) == ["inbox"])
        // 叠在一起又同名：分不清就不配。
        tree.addWindow(pid: 42, Self.axWindow(title: "Inbox", [.text("twin", Self.rect(120, 150))]))
        #expect(Self.snapshotter(tree).read(Self.window(title: "Inbox")) == .unavailable(.windowNotFound))
    }

    @Test("window matching rules")
    func matcher() {
        let frame = Self.windowFrame
        func match(_ title: String?, _ candidates: [(title: String?, frame: CGRect?)]) -> Int? {
            AXWindowMatcher.match(title: title, frame: frame, candidates: candidates)
        }
        // 位置一致的只有一个：标题不同也认（两边的标题写法可能不同）。
        #expect(match("Inbox", [("Other", frame), ("Inbox", frame.offsetBy(dx: 300, dy: 0))]) == 0)
        // 允许一两个点的误差。
        #expect(match(nil, [(nil, frame.insetBy(dx: 1, dy: 1))]) == 0)
        // 位置对不上：窗口动过，或者是别的窗口。
        #expect(match("Inbox", [("Inbox", frame.offsetBy(dx: 300, dy: 0))]) == nil)
        #expect(match("Inbox", [("Inbox", nil)]) == nil)
        // 窗口带看不见的边框，两边报告的范围略有不同：标题相同且大体重合才认。
        #expect(match("Inbox", [("Inbox", frame.insetBy(dx: 8, dy: 8))]) == 0)
        #expect(match("Inbox", [("Other", frame.insetBy(dx: 8, dy: 8))]) == nil)
        #expect(match(nil, [(nil, frame.insetBy(dx: 8, dy: 8))]) == nil)
        #expect(match("", [("", frame.insetBy(dx: 8, dy: 8))]) == nil)
        #expect(match("Inbox", []) == nil)
    }
}

// MARK: - 预算

@Suite("AccessibilityBudget")
struct AccessibilityBudgetTests {
    static let second: UInt64 = 1_000_000_000

    @Test("an app that has never been read is allowed and sits in the fastest tier")
    func unknownApp() {
        let budget = AccessibilityBudget()
        #expect(budget.allows(app: "com.example.new", at: 0))
        #expect(budget.tierIndex(for: "com.example.new") == 0)
        #expect(AccessibilityBudget.key(bundleId: "com.example.app", pid: 7) == "com.example.app")
        #expect(AccessibilityBudget.key(bundleId: nil, pid: 7) == "pid:7")
    }

    @Test("slower apps wait longer between reads; the slowest tier waits a minute")
    func tiers() {
        var budget = AccessibilityBudget()
        let cases: [(app: String, elapsed: Int, tier: Int, interval: UInt64)] = [
            ("fast", 12, 0, 0), ("medium", 90, 1, 3), ("slow", 200, 2, 15), ("slowest", 400, 3, 60),
        ]
        for (app, elapsed, tier, interval) in cases {
            budget.record(app: app, elapsedMs: elapsed, hitLimit: false, at: 10 * Self.second)
            #expect(budget.tierIndex(for: app) == tier, "\(app)")
            if interval == 0 {
                #expect(budget.allows(app: app, at: 10 * Self.second))
            } else {
                #expect(!budget.allows(app: app, at: (10 + interval) * Self.second - 1), "\(app)")
                #expect(budget.allows(app: app, at: (10 + interval) * Self.second), "\(app)")
            }
        }
    }

    @Test("the tier follows the median of recent reads, so one slow read does not demote a fast app")
    func median() {
        var budget = AccessibilityBudget()
        for elapsed in [10, 12, 300, 11, 9] {
            budget.record(app: "app", elapsedMs: elapsed, hitLimit: false, at: 0)
        }
        #expect(budget.tierIndex(for: "app") == 0)
        // 只看最近 8 次：变慢之后会降档，变快之后会回来。
        for _ in 0..<8 { budget.record(app: "app", elapsedMs: 200, hitLimit: false, at: 0) }
        #expect(budget.tierIndex(for: "app") == 2)
        for _ in 0..<8 { budget.record(app: "app", elapsedMs: 10, hitLimit: false, at: 0) }
        #expect(budget.tierIndex(for: "app") == 0)
    }

    @Test("a read that hit the time limit or got no answer counts as the slowest tier")
    func hitLimit() {
        var budget = AccessibilityBudget()
        let cut = AXSnapshot(nodes: [], truncations: [.timeLimit], elapsedMs: 30)
        budget.record(app: "cut", capture: .snapshot(cut), at: 0)
        #expect(budget.tierIndex(for: "cut") == 3)
        budget.record(app: "silent", capture: .unavailable(.unresponsive), at: 0)
        #expect(budget.tierIndex(for: "silent") == 3)
        #expect(!budget.allows(app: "silent", at: 59 * Self.second))
        // 节点数到了上限不算慢；窗口没对上不算一次读取。
        let big = AXSnapshot(nodes: [], truncations: [.nodeLimit], elapsedMs: 30)
        budget.record(app: "big", capture: .snapshot(big), at: 0)
        #expect(budget.tierIndex(for: "big") == 0)
        budget.record(app: "nowindow", capture: .unavailable(.windowNotFound), at: 0)
        #expect(budget.trackedAppCount == 3)
    }

    @Test("windows of the same app share the budget")
    func sharedPerApp() {
        var budget = AccessibilityBudget()
        budget.record(app: "browser", elapsedMs: 200, hitLimit: false, at: 100 * Self.second)
        #expect(!budget.allows(app: "browser", at: 101 * Self.second))
        #expect(budget.allows(app: "other", at: 101 * Self.second))
    }

    @Test("the table of apps is bounded")
    func bounded() {
        var budget = AccessibilityBudget(configuration: .init(maxApps: 4))
        for index in 0..<100 {
            budget.record(app: "app\(index)", elapsedMs: 400, hitLimit: false, at: UInt64(index) * Self.second)
        }
        #expect(budget.trackedAppCount == 4)
        // 被挤掉的应用回到"没读过"。
        #expect(budget.tierIndex(for: "app0") == 0)
        #expect(budget.tierIndex(for: "app99") == 3)
    }

    @Test("the focused window waits at most a few seconds, unless the app is so slow that reads hit the limit")
    func focusedWindowCap() {
        var budget = AccessibilityBudget()
        // 200 ms：非焦点窗口在 15 秒一档；焦点窗口最长 3 秒。
        budget.record(app: "slow", elapsedMs: 200, hitLimit: false, at: 10 * Self.second)
        #expect(budget.minimumInterval(for: "slow") == 15 && budget.minimumInterval(for: "slow", focused: true) == 3)
        #expect(!budget.allows(app: "slow", at: 13 * Self.second - 1, focused: true))
        #expect(budget.allows(app: "slow", at: 13 * Self.second, focused: true))
        #expect(!budget.allows(app: "slow", at: 13 * Self.second))
        #expect(!budget.allows(app: "slow", at: 25 * Self.second - 1) && budget.allows(app: "slow", at: 25 * Self.second))
        // 本来就更快的档位不受影响（取两者中较短的）。
        budget.record(app: "fast", elapsedMs: 12, hitLimit: false, at: 10 * Self.second)
        #expect(budget.minimumInterval(for: "fast", focused: true) == 0)
        budget.record(app: "medium", elapsedMs: 90, hitLimit: false, at: 10 * Self.second)
        #expect(budget.minimumInterval(for: "medium", focused: true) == 3)
        // 中位数恰好在上限上仍享受；读取多半撞到时限（按最慢计）时，焦点窗口也回到所在档位。
        budget.record(app: "edge", elapsedMs: 250, hitLimit: false, at: 0)
        #expect(budget.minimumInterval(for: "edge", focused: true) == 3)
        budget.record(app: "stuck", elapsedMs: 0, hitLimit: true, at: 0)
        #expect(budget.minimumInterval(for: "stuck", focused: true) == 60)
        budget.record(app: "huge", elapsedMs: 400, hitLimit: false, at: 0)
        #expect(budget.minimumInterval(for: "huge", focused: true) == 60)
        #expect(budget.medianMs(for: "huge") == 400 && budget.medianMs(for: "never") == nil)
    }

    @Test("the focused-window cap is a configuration parameter")
    func focusedWindowCapConfigurable() {
        var budget = AccessibilityBudget(configuration: .init(focusedMaximumInterval: 8, focusedSlowAboveMs: 500))
        budget.record(app: "huge", elapsedMs: 400, hitLimit: false, at: 0)
        #expect(budget.minimumInterval(for: "huge", focused: true) == 8 && budget.minimumInterval(for: "huge") == 60)
        // 默认值：3 秒、250 ms。
        let defaults = AccessibilityBudget.Configuration()
        #expect(defaults.focusedMaximumInterval == 3 && defaults.focusedSlowAboveMs == 250)
        #expect(WindowCaptureLimits().accessibilityBudget == defaults)
    }
}
