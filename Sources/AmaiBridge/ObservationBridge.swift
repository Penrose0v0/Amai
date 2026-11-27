import AmaiCore
import AmaiStore
import CoreGraphics
import Foundation

/// 把一次感知（`CaptureBatch`）变成可持久化的感知数据：**脱敏 → 去重 → 一个事务写入**（ADR-0013）。
///
/// 这里是未脱敏数据的终点：进来的文字只在内存里，出去的（交给主数据库的）一律已经脱敏。
/// 脱敏失败时该段文字不保存，其余部分照常写入——不存在"失败后退回原文"的路径。
/// 不依赖任何模型：模型不可用、没装、出错都不影响这里。
public actor ObservationBridge {
    public struct Statistics: Sendable, Equatable {
        public var batches = 0
        public var observations = 0
        public var newBlocks = 0
        public var redactions = 0
        /// 因脱敏失败而没有保存的文字段数。
        public var withheldTexts = 0
        /// 写入的辅助功能内容里，因超出存储上限（或读取时就没读完）而标记为截短的份数。
        public var truncatedAXContents = 0
        public var duplicates = 0
        public var tombstoned = 0
        /// 入库时待事后识别的感知数据条数（`ocr_state = deferred`）。
        public var deferredObservations = 0
        /// 事后识别填上结果的感知数据条数，与其中已经不在等待中（用户删除、墓碑）而没有写的条数。
        public var deferredCompleted = 0
        public var deferredGone = 0

        public init() {}
    }

    /// 单条文字的存储上限（字节）。与模型无关，只为防止个别异常内容撑大数据库；超出时截断并如实标记。
    public static let maxTextBytes = 512 * 1024
    /// 一个窗口一次读到的辅助功能内容的存储上限：文字字节数与内容块数。超出的部分不保存，并如实标记。
    /// 辅助功能给出的文字明显多于屏幕上看得到的（E3：1.2–3.7 倍），而内容块是数据库里行数最多的表。
    public static let maxAXTextBytes = 128 * 1024
    public static let maxAXBlocks = 2000
    /// 感知层直接推送的批次（窗口级采集）在 `capture.origin` 里的取值。
    public static let batchOrigin = "batch"

    let store: AmaiDatabase
    private let redactor: any TextRedacting
    private let detector: (any CloudProhibitionDetecting)?
    private let origin: String
    public private(set) var statistics = Statistics()

    /// - Parameter detector: 本地的 L4 检测。为 nil 时写入的内容不带"检测过"的标记，存储层会把它们全部按 L4 保存
    ///   （任何模型都读不到）——没有检测就等于不放行。
    public init(
        store: AmaiDatabase, redactor: any TextRedacting = RuleTextRedactor(),
        detector: (any CloudProhibitionDetecting)? = RuleCloudProhibitionDetector(), origin: String
    ) {
        self.store = store
        self.redactor = redactor
        self.detector = detector
        self.origin = origin
    }

    @discardableResult
    public func ingest(_ batch: CaptureBatch) async throws -> WriteOutcome {
        var withheld = 0
        var redactions = 0
        var truncatedAX = 0
        var deferredCount = 0
        let observations = batch.surfaces.map { surface -> ObservationWrite in
            var title: String?
            if let raw = surface.windowTitle {
                // 标题脱敏失败：不保存标题。
                if let redacted = try? redactor.redact(raw) {
                    title = redacted.text
                    redactions += redacted.count
                } else {
                    withheld += 1
                }
            }
            // L4 检测在脱敏之后、用脱敏后的文字做：检测看到的就是将要保存的内容。
            // 这里只决定"能不能给模型看"；L0–L3 的语义等级留空，由记忆生成的模型之后给出。
            let privacyContext = PrivacyContext(
                appName: surface.appName, bundleId: surface.bundleId, windowTitle: title,
                contentBelongsToApp: surface.scope == .window
            )
            let detector = detector
            let verdict = Self.verdict(detector, in: privacyContext)
            let context = ContextWrite(
                appName: surface.appName, bundleId: surface.bundleId, windowTitle: title,
                titlePrivacy: title.flatMap(verdict), cloudCheck: detector?.version
            )
            var blocks: [BlockWrite]?
            var redactionCount = 0
            var truncated = false
            var state: String
            var deferred: DeferredOCRWrite?
            switch surface.text {
            case .fresh(let result), .reused(let result):
                let part = Self.textPart(
                    result, state: { if case .reused = surface.text { "reused" } else { "fresh" } }(),
                    redactor: redactor, detector: detector, context: privacyContext
                )
                state = part.state
                blocks = part.blocks
                redactionCount = part.redactionCount
                truncated = part.truncated
                redactions += part.redactionCount
                if part.withheld { withheld += 1 }
            case .skipped(let reason):
                state = "skipped:\(reason)"
            case .failed:
                state = "failed"
            case .deferred(let pending):
                // 现在没有文字：感知数据照常入库，记下事后识别所需的位置。文字之后由 `completeDeferred` 走同一条脱敏路径补上。
                state = "deferred"
                deferred = DeferredOCRWrite(
                    reason: pending.reason, rawRef: pending.rawRef, region: pending.region,
                    visibleParts: pending.visibleParts, coverage: pending.coverage, sameAs: pending.sameAs?.uuidString
                )
                deferredCount += 1
            }
            // 辅助功能的内容与识别出的文字一样：先脱敏，再做 L4 检测，每个内容块带上"检测过"的标记。
            var axBlocks: [BlockWrite]?
            var axRedactionCount = 0
            var axTruncated = false
            var axState: String
            var axFocus: AXFocusWrite?
            switch surface.accessibility {
            case .fresh(let snapshot), .reused(let snapshot):
                axState = if case .reused = surface.accessibility { "reused" } else { "fresh" }
                if let redacted = Self.redact(snapshot, windowFrame: surface.window?.frame, with: redactor) {
                    if redacted.blocks.isEmpty {
                        axState = "empty"
                        // 没有文字也可能有焦点（空的输入框）：只记角色。
                        axFocus = redacted.focus.map { AXFocusWrite(role: $0.role) }
                    } else {
                        axBlocks = redacted.blocks.map { block in
                            var block = block
                            block.privacy = verdict(block.text)
                            block.cloudCheck = detector?.version
                            return block
                        }
                        axFocus = redacted.focus
                        axRedactionCount = redacted.redactionCount
                        axTruncated = redacted.truncated
                        redactions += redacted.redactionCount
                        if redacted.truncated { truncatedAX += 1 }
                    }
                } else {
                    axState = "failed"
                    withheld += 1
                }
            case .skipped(let reason):
                axState = reason == "none" ? "none" : "skipped:\(reason)"
            case .unavailable(let reason):
                axState = "unavailable:\(reason)"
            }
            return ObservationWrite(
                id: surface.id.uuidString, scope: surface.scope.rawValue, displayId: surface.displayId, windowId: surface.windowId,
                context: context, isFocused: surface.isFocused, blocks: blocks, redactionCount: redactionCount,
                truncated: truncated, ocrState: state, rawRef: surface.rawRef, redactionVersion: redactor.version,
                frame: surface.window?.frame, zOrder: surface.window?.zOrder, layer: surface.window?.layer,
                visibleFraction: surface.window?.visibleFraction,
                axBlocks: axBlocks, axRedactionCount: axRedactionCount, axTruncated: axTruncated, axState: axState,
                deferred: deferred, axFocus: axFocus
            )
        }
        let outcome = try await store.write(CaptureWrite(
            id: batch.id.uuidString, wallTime: batch.wallTime, monoTime: batch.monoTime,
            triggerKind: batch.trigger.kind.rawValue, triggerDetail: batch.trigger.detail,
            idleSeconds: batch.idleSeconds, skipReason: batch.skipReason, origin: origin, observations: observations,
            keyIdleSeconds: batch.keyIdleSeconds
        ))
        switch outcome {
        case .written(let count, let newBlocks):
            statistics.batches += 1
            statistics.observations += count
            statistics.newBlocks += newBlocks
            statistics.redactions += redactions
            statistics.withheldTexts += withheld
            statistics.truncatedAXContents += truncatedAX
            statistics.deferredObservations += deferredCount
        case .duplicate:
            statistics.duplicates += 1
        case .tombstoned:
            statistics.tombstoned += 1
        }
        return outcome
    }

    /// 本地 L4 检测的规则升级后，把由旧版本检测的、以及没检测过的内容重新检测一遍。
    /// 只改写本地检测给出的结论：用户手动设定的等级与模型给出的 L0–L3 分类不动。
    /// 返回处理的条数。分批进行，可随时取消。应用启动时调用一次：规则收紧后，旧内容不应继续按旧结论对模型可见。
    @discardableResult
    public func recheckCloudProhibition(batchSize: Int = 500) async throws -> Int {
        guard let detector else { return 0 }
        var processed = 0
        var lastContext: Int64 = 0
        while true {
            try Task.checkCancellation()
            let contexts = try await store.contextsNeedingCloudCheck(version: detector.version, after: lastContext, limit: batchSize)
            guard let final = contexts.last else { break }
            for item in contexts {
                let flagged = item.context.windowTitle.map { detector.isCloudProhibited(text: $0, in: item.context) } ?? false
                try await store.applyContextCloudCheck(id: item.id, titleFlagged: flagged, version: detector.version)
            }
            processed += contexts.count
            lastContext = final.id
        }
        var last: Int64 = 0
        while true {
            try Task.checkCancellation()
            let blocks = try await store.blocksNeedingCloudCheck(version: detector.version, after: last, limit: batchSize)
            guard let final = blocks.last else { return processed }
            var flagged: [Int64] = [], cleared: [Int64] = []
            for block in blocks {
                if detector.isCloudProhibited(text: block.text, in: block.context) { flagged.append(block.id) } else { cleared.append(block.id) }
            }
            try await store.applyCloudCheck(flagged: flagged, cleared: cleared, version: detector.version)
            processed += blocks.count
            last = final.id
        }
    }

    // MARK: - 事后识别

    /// 把事后识别出的文字挂到等待中的感知数据上（`task.targets` 的每一条）。
    ///
    /// 与正常批次走**同一条路径**：整段脱敏（`redact(_:with:)`）→ 存储上限 → 按各条感知数据自己的上下文做本地 L4 检测
    /// （`textPart`）。脱敏失败时这段文字不保存，记为 `failed`，与正常入库相同。
    /// 坐标须已换成相对窗口完整范围的归一化值（与 `CapturedSurface.text` 的窗口级坐标相同）。
    /// 已经不在等待中的（用户删除、墓碑）不写，计入 `gone`。
    @discardableResult
    public func completeDeferred(_ task: DeferredRecognitionTask, result: OCRResult) async throws -> DeferredCompletionOutcome {
        var redactions = 0
        var withheld = 0
        let writes = task.targets.map { target -> DeferredTextWrite in
            let part = Self.textPart(result, state: "fresh", redactor: redactor, detector: detector, context: target.context)
            redactions += part.redactionCount
            if part.withheld { withheld += 1 }
            return DeferredTextWrite(
                observationId: target.observationId, ocrState: part.state, blocks: part.blocks,
                redactionCount: part.redactionCount, truncated: part.truncated
            )
        }
        let outcome = try await store.completeDeferredRecognition(writes)
        statistics.deferredCompleted += outcome.completed
        statistics.deferredGone += outcome.gone
        statistics.newBlocks += outcome.newBlocks
        // 只有真正写入的才计入脱敏统计（全部都已不在等待中时什么也没写）。
        if outcome.completed > 0 {
            statistics.redactions += redactions
            statistics.withheldTexts += withheld
        }
        return outcome
    }

    /// 事后识别做不成（那一帧已过期、识别一直失败、按现在的规则已被排除）：如实记下原因，结束等待。没有文字。
    /// - Parameter state: 写进 `ocr_state` 的值，如 `failed:frame-expired`、`skipped:excluded`。
    @discardableResult
    public func completeDeferred(_ task: DeferredRecognitionTask, state: String, only targets: Set<String>? = nil) async throws -> DeferredCompletionOutcome {
        let writes = task.targets.filter { targets?.contains($0.observationId) ?? true }
            .map { DeferredTextWrite(observationId: $0.observationId, ocrState: state) }
        let outcome = try await store.completeDeferredRecognition(writes)
        statistics.deferredCompleted += outcome.completed
        statistics.deferredGone += outcome.gone
        return outcome
    }

    // MARK: - 脱敏与 L4 检测

    struct RedactedSurface {
        var blocks: [BlockWrite]
        var redactionCount: Int
        var truncated: Bool
        /// 辅助功能：焦点元素（角色，与它在 `blocks` 里的位置）。
        var focus: AXFocusWrite? = nil
    }

    /// 一段识别出的文字经脱敏、存储上限、L4 检测之后的结果。正常批次与事后识别共用。
    struct TextPart {
        /// fresh | reused | empty | failed（脱敏失败）
        var state: String
        var blocks: [BlockWrite]?
        var redactionCount = 0
        var truncated = false
        /// 脱敏失败、这段文字没有保存。
        var withheld = false
    }

    /// 本地 L4 检测：在脱敏之后、用脱敏后的文字做——检测看到的就是将要保存的内容。没有检测器时不给结论（存储层按 L4 保存）。
    static func verdict(_ detector: (any CloudProhibitionDetecting)?, in context: PrivacyContext) -> (String) -> PrivacyVerdict? {
        { text in
            guard let detector, detector.isCloudProhibited(text: text, in: context) else { return nil }
            return PrivacyVerdict(level: .cloudProhibited, basis: .cloudCheck(version: detector.version))
        }
    }

    static func textPart(
        _ result: OCRResult, state: String, redactor: any TextRedacting, detector: (any CloudProhibitionDetecting)?,
        context: PrivacyContext
    ) -> TextPart {
        guard !result.lines.isEmpty else { return TextPart(state: "empty") }
        guard let redacted = redact(result, with: redactor) else { return TextPart(state: "failed", withheld: true) }
        let check = verdict(detector, in: context)
        return TextPart(
            state: state,
            blocks: redacted.blocks.map { block in
                var block = block
                block.privacy = check(block.text)
                block.cloudCheck = detector?.version
                return block
            },
            redactionCount: redacted.redactionCount, truncated: redacted.truncated
        )
    }

    /// 整段文字一起脱敏（跨行的密钥，如 PEM 私钥，只有连起来才认得出），再切回一行一个内容块。
    /// 行数没变时每个块带着它原来的位置；脱敏改变了行数，位置就对不上了，块不带位置
    ///（这样的内容之后无法生成按权限遮挡的图像，见 `content.layout_complete`）。
    static func redact(_ result: OCRResult, with redactor: any TextRedacting) -> RedactedSurface? {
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
        let blocks = lines.enumerated().compactMap { index, line -> BlockWrite? in
            guard !line.isEmpty else { return nil }
            let source = aligned ? result.lines[index] : nil
            return BlockWrite(kind: "ocr_line", text: line, box: source?.box, confidence: source?.confidence)
        }
        return RedactedSurface(blocks: blocks, redactionCount: redacted.count, truncated: truncated)
    }

    /// 辅助功能快照 → 已脱敏的内容块：每个带文字的节点一块（标题、值、描述里有内容的部分），坐标是节点范围相对窗口完整范围的归一化值，
    /// 并带上节点的角色（结构信息，不含内容）。焦点元素记下角色与它对应的块的位置（没有文字的焦点元素只有角色）。
    /// 密码框节点不带任何文字（读取时就没有读），不产生内容块。
    ///
    /// 脱敏逐节点做，再对整段做一遍：跨节点的密钥（一段令牌被页面拆成几个文字节点）只有连起来才认得出。
    /// 两遍的结果不一致时，按整段的结果保存——这时块与节点对不上，不带位置与角色，焦点也只留角色（同识别文字改变了行数时的处理）。
    /// 任何一步脱敏失败都返回 nil：这份内容不保存。
    static func redact(_ snapshot: AXSnapshot, windowFrame: CGRect?, with redactor: any TextRedacting) -> RedactedSurface? {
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
        let roleOnly = focusRole.map { AXFocusWrite(role: $0) }
        guard !entries.isEmpty else {
            return RedactedSurface(blocks: [], redactionCount: 0, truncated: snapshot.truncated, focus: roleOnly)
        }
        var perNode: [(text: String, count: Int)] = []
        for entry in entries {
            guard let redacted = try? redactor.redact(entry.text) else { return nil }
            perNode.append(redacted)
        }
        guard let whole = try? redactor.redact(entries.map(\.text).joined(separator: "\n")) else { return nil }
        var redactionCount = perNode.reduce(0) { $0 + $1.count }
        var blocks: [BlockWrite] = []
        var focus = roleOnly
        if whole.text == perNode.map(\.text).joined(separator: "\n") {
            for (redacted, entry) in zip(perNode, entries) where !redacted.text.isEmpty {
                if entry.focused, focus?.blockOrdinal == nil, focus?.role == entry.role {
                    focus = AXFocusWrite(role: entry.role, blockOrdinal: blocks.count)
                }
                blocks.append(BlockWrite(kind: "ax_node", text: redacted.text, box: entry.box, role: entry.role))
            }
        } else {
            // 两种做法的结果不同：有只在整段里才认得出的内容。以整段的结果为准，各行再各自过一遍（两种做法取并集）。
            redactionCount = max(redactionCount, whole.count)
            for line in whole.text.split(separator: "\n", omittingEmptySubsequences: true) {
                guard let redacted = try? redactor.redact(String(line)) else { return nil }
                if !redacted.text.isEmpty { blocks.append(BlockWrite(kind: "ax_node", text: redacted.text)) }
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
            if let ordinal = focus?.blockOrdinal, ordinal >= kept { focus?.blockOrdinal = nil }
        }
        return RedactedSurface(blocks: blocks, redactionCount: redactionCount, truncated: truncated, focus: focus)
    }

    /// 这个面的图像上必须强制遮挡的范围：辅助功能报告的密码框，换成相对图像的归一化坐标
    /// （图像入库时交给 `PermanentRedaction.apply(secureFields:)`；目前图像尚未入库）。
    ///
    /// nil 表示**不知道**有没有密码框——这一批没有读到辅助功能树、没读完，或者有密码框没报告位置，或者这个面没有窗口图像。
    /// 与"确认没有"（空数组）不同：为 nil 时不能把图像当作检查过密码框的，调用方不应保存它。
    public static func secureFieldBoxes(for surface: CapturedSurface) -> [OCRBox]? {
        guard let coverage = surface.window?.imageCoverage, coverage.width > 0, coverage.height > 0,
              let frames = surface.secureFieldFrames
        else { return nil }
        return frames.map { OCRBox($0, in: coverage).clampedToUnit }
    }
}

extension ObservationBridge: CaptureBatchSink {
    public func receive(_ batch: CaptureBatch) async throws {
        try await ingest(batch)
    }
}
