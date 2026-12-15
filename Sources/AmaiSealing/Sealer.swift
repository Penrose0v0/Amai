import AmaiCore
import CoreGraphics
import Foundation

/// 封装（ADR-0020，host-client-architecture §8.3 阶段 1 的 1.5）：把一次感知（`CaptureBatch`，未脱敏，只在内存里）
/// 变成已封装的批次（`SealedBatch`）——**凭据脱敏 → L4 判定 → 存储上限**，图像另由 `ImageSealing` 永久脱敏、编码。
///
/// 这里是未脱敏文字的终点：进来的只在内存里，出去的一律已经脱敏，可以落盘、可以离开进程。
/// 脱敏失败时该段文字不保存（标记为 `failed`），其余部分照常——不存在"失败后退回原文"的路径。
/// 不依赖任何模型，也不依赖存储：在采集设备上运行。
///
/// 逻辑原样来自原来的 `ObservationBridge.ingest`（判定、截断、双重脱敏都没有改），只是把"写入主数据库"留给了下游。
public struct Sealer: Sendable {
    /// 单条文字的存储上限（字节）。与模型无关，只为防止个别异常内容撑大数据库；超出时截断并如实标记。
    public static let maxTextBytes = 512 * 1024
    /// 一个窗口一次读到的辅助功能内容的存储上限：文字字节数与内容块数。超出的部分不保存，并如实标记。
    /// 辅助功能给出的文字明显多于屏幕上看得到的（E3：1.2–3.7 倍），而内容块是数据库里行数最多的表。
    public static let maxAXTextBytes = 128 * 1024
    public static let maxAXBlocks = 2000

    public let redactor: any TextRedacting
    /// 本地的 L4 检测。为 nil 时封装出的批次不带规则版本（`l4RulesVersion == nil`），存储层会把它的内容全部按 L4 保存
    ///（任何模型都读不到）——没有检测就等于不放行。
    public let detector: (any CloudProhibitionDetecting)?

    public init(redactor: any TextRedacting = RuleTextRedactor(), detector: (any CloudProhibitionDetecting)? = RuleCloudProhibitionDetector()) {
        self.redactor = redactor
        self.detector = detector
    }

    /// 封装过程中的计数（只有数量），供运行状态与评测使用。不属于契约：标题的脱敏次数在批次里没有位置。
    public struct Report: Sendable, Equatable {
        /// 脱敏替换的总次数（标题、识别文字、辅助功能）。
        public var redactions = 0
        /// 因脱敏失败而没有保存的文字段数。
        public var withheldTexts = 0
        /// 辅助功能内容因超出存储上限（或读取时就没读完）而标记为截短的份数。
        public var truncatedAXContents = 0
        /// 待事后识别的面数。
        public var deferredSurfaces = 0

        public init() {}
    }

    public struct Sealed: Sendable, Equatable {
        public var batch: SealedBatch
        public var report: Report
    }

    /// 封装一批的文字部分（标题、识别文字、辅助功能、几何）。面的 `image` 留空：图像的永久脱敏与编码每张几十到上百毫秒，
    /// 窗口级采集把它放进有界的后台队列（`ImageSealing`），不挡住文字。要一次连图像一起封装时用 `sealWithImages`。
    public func seal(_ batch: CaptureBatch) -> Sealed {
        var report = Report()
        let surfaces = batch.surfaces.map { surface -> SealedSurface in
            var title: String?
            if let raw = surface.windowTitle {
                // 标题脱敏失败：不保存标题。
                if let redacted = try? redactor.redact(raw) {
                    title = redacted.text
                    report.redactions += redacted.count
                } else {
                    report.withheldTexts += 1
                }
            }
            // L4 检测在脱敏之后、用脱敏后的文字做：检测看到的就是将要保存的内容。
            // 这里只决定"能不能给模型看"；L0–L3 的语义等级留空，由记忆生成的模型之后给出。
            let context = PrivacyContext(
                appName: surface.appName, bundleId: surface.bundleId, windowTitle: title,
                contentBelongsToApp: surface.scope == .window
            )
            let check = Self.check(detector, in: context)
            var text: SealedText
            var deferral: DeferredRecognition?
            switch surface.text {
            case .fresh(let result), .reused(let result):
                let state: SealedText.State = if case .reused = surface.text { .reused } else { .fresh }
                text = Self.sealText(result, state: state, redactor: redactor, check: check)
                report.redactions += text.redactionCount
                if text.withheld { report.withheldTexts += 1 }
            case .skipped(let reason):
                text = SealedText(state: .skipped, reason: reason)
            case .failed:
                text = SealedText(state: .failed)
            case .deferred(let pending):
                // 现在没有文字：感知数据照常入库，记下事后识别所需的位置（只在本机）。文字之后走同一条脱敏路径补上。
                text = SealedText(state: .deferred, reason: pending.reason)
                deferral = pending
                report.deferredSurfaces += 1
            }
            // 辅助功能的内容与识别出的文字一样：先脱敏，再做 L4 检测。
            var accessibility: SealedAccessibility
            switch surface.accessibility {
            case .fresh(let snapshot), .reused(let snapshot):
                let state: SealedAccessibility.State = if case .reused = surface.accessibility { .reused } else { .fresh }
                if let redacted = Self.redact(snapshot, windowFrame: surface.window?.frame, with: redactor) {
                    if redacted.blocks.isEmpty {
                        // 没有文字也可能有焦点（空的输入框）：只记角色。
                        accessibility = SealedAccessibility(state: .empty, focusRole: redacted.focusRole)
                    } else {
                        accessibility = SealedAccessibility(
                            state: state,
                            blocks: redacted.blocks.map { SealedAccessibilityBlock(text: $0.text, box: $0.box, role: $0.role, l4: check($0.text)) },
                            redactionCount: redacted.redactionCount, truncated: redacted.truncated,
                            focusRole: redacted.focusRole, focusOrdinal: redacted.focusOrdinal
                        )
                        report.redactions += redacted.redactionCount
                        if redacted.truncated { report.truncatedAXContents += 1 }
                    }
                } else {
                    accessibility = SealedAccessibility(state: .failed)
                    report.withheldTexts += 1
                }
            case .skipped(let reason):
                accessibility = SealedAccessibility(state: .skipped, reason: reason)
            case .unavailable(let reason):
                accessibility = SealedAccessibility(state: .unavailable, reason: reason)
            }
            return SealedSurface(
                id: surface.id, scope: surface.scope, displayId: surface.displayId, windowId: surface.windowId,
                appName: surface.appName, bundleId: surface.bundleId, windowTitle: title, titleL4: title.map(check) ?? false,
                isFocused: surface.isFocused, text: text, accessibility: accessibility,
                window: surface.window.map {
                    SealedWindowGeometry(frame: $0.frame, layer: $0.layer, zOrder: $0.zOrder, visibleFraction: $0.visibleFraction, imageState: $0.imageState)
                },
                secureFieldsChecked: Self.secureFieldBoxes(for: surface) != nil,
                local: SealedSurface.Local(rawRef: surface.rawRef, deferral: deferral)
            )
        }
        let sealed = SealedBatch(
            id: batch.id, wallTime: batch.wallTime, monoTime: batch.monoTime, trigger: batch.trigger,
            idleSeconds: batch.idleSeconds, keyIdleSeconds: batch.keyIdleSeconds, skipReason: batch.skipReason,
            surfaces: surfaces, displays: batch.displays, excludedWindowCount: batch.excludedWindowCount,
            redactionVersion: redactor.version, l4RulesVersion: detector?.version
        )
        return Sealed(batch: sealed, report: report)
    }

    /// 连图像一起封装：文字部分同 `seal`，每个能存图的窗口（`ImageSealing.source(for:)`）再永久脱敏、编码。
    /// 图像封装出错（算不出像素摘要、编码失败）时这个面没有图像（nil），与后台队列里出错时一样不保存。
    public func sealWithImages(_ batch: CaptureBatch, maxDisplayHeight: Int = ImageSealing.defaultMaxDisplayHeight) -> Sealed {
        var sealed = seal(batch)
        for (index, surface) in batch.surfaces.enumerated() {
            guard let source = ImageSealing.source(for: surface) else { continue }
            sealed.batch.surfaces[index].image = try? ImageSealing.seal(source, maxDisplayHeight: maxDisplayHeight)
        }
        return sealed
    }

    /// 事后识别的文字：与正常批次走**同一条路径**（整段脱敏 → 存储上限 → 按各条感知数据自己的上下文做 L4 检测）。
    /// 坐标须已换成相对窗口完整范围的归一化值。每个面一条补写。
    public func sealRecognition(_ result: OCRResult, for targets: [(surfaceId: String, context: PrivacyContext)]) -> [RecognitionCompletion] {
        targets.map { target in
            RecognitionCompletion(
                surfaceId: target.surfaceId,
                text: Self.sealText(result, state: .fresh, redactor: redactor, check: Self.check(detector, in: target.context)),
                l4RulesVersion: detector?.version, redactionVersion: redactor.version
            )
        }
    }

    // MARK: - 脱敏与 L4 检测

    /// 本地 L4 检测：在脱敏之后、用脱敏后的文字做——检测看到的就是将要保存的内容。没有检测器时不给结论（批次也不带规则版本）。
    static func check(_ detector: (any CloudProhibitionDetecting)?, in context: PrivacyContext) -> (String) -> Bool {
        { text in detector?.isCloudProhibited(text: text, in: context) ?? false }
    }

    /// 一段识别出的文字经脱敏、存储上限、L4 检测之后的结果。正常批次与事后识别共用。
    static func sealText(_ result: OCRResult, state: SealedText.State, redactor: any TextRedacting, check: (String) -> Bool) -> SealedText {
        guard !result.lines.isEmpty else { return SealedText(state: .empty) }
        guard let redacted = redact(result, with: redactor) else { return SealedText(state: .failed, withheld: true) }
        return SealedText(
            state: state,
            blocks: redacted.blocks.map { SealedTextBlock(text: $0.text, box: $0.box, confidence: $0.confidence, l4: check($0.text)) },
            redactionCount: redacted.redactionCount, truncated: redacted.truncated
        )
    }

    struct RedactedText {
        var blocks: [SealedTextBlock]
        var redactionCount: Int
        var truncated: Bool
    }

    /// 整段文字一起脱敏（跨行的密钥，如 PEM 私钥，只有连起来才认得出），再切回一行一个内容块。
    /// 行数没变时每个块带着它原来的位置；脱敏改变了行数，位置就对不上了，块不带位置
    ///（这样的内容之后无法生成按权限遮挡的图像，见 `content.layout_complete`）。
    static func redact(_ result: OCRResult, with redactor: any TextRedacting) -> RedactedText? {
        guard let redacted = try? redactor.redact(result.text) else { return nil }
        var text = redacted.text
        var truncated = false
        if text.utf8.count > maxTextBytes {
            // 按字符截断，避免切在一个字的中间。
            var kept = String.UnicodeScalarView()
            var bytes = 0
            for scalar in text.unicodeScalars {
                let size = String(scalar).utf8.count
                if bytes + size > maxTextBytes { break }
                kept.append(scalar)
                bytes += size
            }
            text = String(kept)
            truncated = true
        }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let aligned = !truncated && lines.count == result.lines.count
        let blocks = lines.enumerated().compactMap { index, line -> SealedTextBlock? in
            guard !line.isEmpty else { return nil }
            let source = aligned ? result.lines[index] : nil
            // 置信度按主数据库保存的精度（百分数）封装：契约里就是这个精度。
            return SealedTextBlock(text: line, box: source?.box, confidence: source.map { Int(($0.confidence * 100).rounded()) })
        }
        return RedactedText(blocks: blocks, redactionCount: redacted.count, truncated: truncated)
    }

    struct RedactedAccessibility {
        var blocks: [SealedAccessibilityBlock]
        var redactionCount: Int
        var truncated: Bool
        /// 焦点元素：角色，与它对应的块的位置。
        var focusRole: String?
        var focusOrdinal: Int?
    }

    /// 辅助功能快照 → 已脱敏的内容块：每个带文字的节点一块（标题、值、描述里有内容的部分），坐标是节点范围相对窗口完整范围的归一化值，
    /// 并带上节点的角色（结构信息，不含内容）。焦点元素记下角色与它对应的块的位置（没有文字的焦点元素只有角色）。
    /// 密码框节点不带任何文字（读取时就没有读），不产生内容块。
    ///
    /// 脱敏逐节点做，再对整段做一遍：跨节点的密钥（一段令牌被页面拆成几个文字节点）只有连起来才认得出。
    /// 两遍的结果不一致时，按整段的结果保存——这时块与节点对不上，不带位置与角色，焦点也只留角色（同识别文字改变了行数时的处理）。
    /// 任何一步脱敏失败都返回 nil：这份内容不保存。
    static func redact(_ snapshot: AXSnapshot, windowFrame: CGRect?, with redactor: any TextRedacting) -> RedactedAccessibility? {
        var entries: [(text: String, box: OCRBox?, role: String, focused: Bool)] = []
        var focusRole: String?
        for node in snapshot.nodes {
            if node.isFocused, focusRole == nil { focusRole = node.role }
            let texts = node.texts
            guard !texts.isEmpty else { continue }
            var box: OCRBox?
            if let frame = node.frame, let windowFrame, windowFrame.width > 0, windowFrame.height > 0 {
                box = OCRBox(frame, in: windowFrame).clampedToUnit
            }
            entries.append((texts.joined(separator: "\n"), box, node.role, node.isFocused))
        }
        guard !entries.isEmpty else {
            return RedactedAccessibility(blocks: [], redactionCount: 0, truncated: snapshot.truncated, focusRole: focusRole)
        }
        var perNode: [(text: String, count: Int)] = []
        for entry in entries {
            guard let redacted = try? redactor.redact(entry.text) else { return nil }
            perNode.append(redacted)
        }
        guard let whole = try? redactor.redact(entries.map(\.text).joined(separator: "\n")) else { return nil }
        var redactionCount = perNode.reduce(0) { $0 + $1.count }
        var blocks: [SealedAccessibilityBlock] = []
        var focusOrdinal: Int?
        if whole.text == perNode.map(\.text).joined(separator: "\n") {
            for (redacted, entry) in zip(perNode, entries) where !redacted.text.isEmpty {
                if entry.focused, focusOrdinal == nil, focusRole == entry.role {
                    focusOrdinal = blocks.count
                }
                blocks.append(SealedAccessibilityBlock(text: redacted.text, box: entry.box, role: entry.role))
            }
        } else {
            // 两种做法的结果不同：有只在整段里才认得出的内容。以整段的结果为准，各行再各自过一遍（两种做法取并集）。
            redactionCount = max(redactionCount, whole.count)
            for line in whole.text.split(separator: "\n", omittingEmptySubsequences: true) {
                guard let redacted = try? redactor.redact(String(line)) else { return nil }
                if !redacted.text.isEmpty { blocks.append(SealedAccessibilityBlock(text: redacted.text)) }
            }
        }
        // 存储上限：按文档顺序保留前面的，超出的不保存。读取时就没读完的快照同样标记为截短。
        var truncated = snapshot.truncated
        var bytes = 0
        var kept = 0
        for block in blocks {
            let size = block.text.utf8.count
            if kept >= maxAXBlocks || bytes + size > maxAXTextBytes { break }
            bytes += size
            kept += 1
        }
        if kept < blocks.count {
            blocks.removeSubrange(kept...)
            truncated = true
            if let ordinal = focusOrdinal, ordinal >= kept { focusOrdinal = nil }
        }
        return RedactedAccessibility(blocks: blocks, redactionCount: redactionCount, truncated: truncated, focusRole: focusRole, focusOrdinal: focusOrdinal)
    }

    /// 这个面的图像上必须强制遮挡的范围：辅助功能报告的密码框，换成相对图像覆盖范围的归一化坐标。
    ///
    /// nil 表示**不知道**有没有密码框——这一批没有读到辅助功能树、没读完，或者有密码框没报告位置，或者这个面没有窗口图像。
    /// 与"确认没有"（空数组）不同：为 nil 时不能把图像当作检查过密码框的。
    public static func secureFieldBoxes(for surface: CapturedSurface) -> [OCRBox]? {
        guard let coverage = surface.window?.imageCoverage, coverage.width > 0, coverage.height > 0,
              let frames = surface.secureFieldFrames
        else { return nil }
        return frames.map { OCRBox($0, in: coverage).clampedToUnit }
    }
}
