import AmaiCore
import Foundation

// 入库（host-client-architecture §8.3 阶段 1 的 1.5）：存储接收的是**已封装**的批次（`SealedBatch`）、
// 已封装的图像（`SealedImage`）与已封装的补写（`RecognitionCompletion`）。脱敏、L4 判定、图像的永久脱敏都在上游
//（采集设备上的 AmaiSealing）做完了；这里把它们换成存储的写入结构，走原来的事务。
//
// 存储层的复检照旧：批次没有声明经过 L4 判定（`l4RulesVersion == nil`）时，标题与内容块一律按 L4 保存——
// 没检查过的内容不给任何模型（见 `BlockWrite.cloudCheck`）。规则版本更旧的内容由启动时的重新检测覆盖
//（`ObservationBridge.recheckCloudProhibition`）。

extension AmaiDatabase {
    /// 写入一个已封装的批次。整个批次在一个事务里；按批次标识幂等；落在已删除时间段内的批次被丢弃。
    /// - Parameter origin: 数据从哪条路径进来（`batch`、`legacy-spool` 等），写进 `capture.origin`。
    public func write(_ batch: SealedBatch, origin: String) async throws -> WriteOutcome {
        try await write(CaptureWrite(sealed: batch, origin: origin))
    }

    /// 已封装的事后识别补写。只写还在等待中的（见 `completeDeferredRecognition`）。
    @discardableResult
    public func complete(_ completions: [RecognitionCompletion]) async throws -> DeferredCompletionOutcome {
        try await completeDeferredRecognition(completions.map(DeferredTextWrite.init(sealed:)))
    }

    /// 给一条已经写入的感知数据附上它的已封装图像：已编码的图像经同屏去重后落盘；不保存的记下原因。
    @discardableResult
    public func ingestImage(_ image: SealedImage, for observationId: String) async throws -> ImageIngestOutcome {
        switch image {
        case .withheld(let reason):
            _ = try await markImageWithheld(observationId: observationId, reason: reason)
            return .withheld(reason)
        case .encoded(let encoded):
            switch try await attachImage(encoded, to: observationId) {
            case .stored: return .stored
            case .reused: return .reused
            case .tombstoned, .observationMissing, .alreadyResolved, .noBlobStore: return .skipped
            }
        }
    }
}

extension AmaiDatabase {
    /// 本地 L4 判定的结论 → 存储的等级。没有规则版本（没有做判定）时不给结论：写入时由 `uncheckedVerdict` 兜底。
    static func cloudVerdict(_ l4: Bool, version: String?) -> PrivacyVerdict? {
        guard l4, let version else { return nil }
        return PrivacyVerdict(level: .cloudProhibited, basis: .cloudCheck(version: version))
    }

    /// 已封装的识别文字 → `ocr_state` 的取值（与封装之前 Bridge 写下的完全相同）。
    static func storedState(_ text: SealedText) -> String {
        switch text.state {
        case .fresh, .reused, .empty, .deferred: text.state.rawValue
        case .skipped: "skipped:\(text.reason)"
        case .failed: text.reason.isEmpty ? "failed" : "failed:\(text.reason)"
        }
    }

    /// 已封装的辅助功能 → `ax_state` 的取值。不读辅助功能的面（`skipped` + `none`）记为 `none`。
    static func storedState(_ accessibility: SealedAccessibility) -> String {
        switch accessibility.state {
        case .fresh, .reused, .empty, .failed: accessibility.state.rawValue
        case .skipped: accessibility.reason == "none" ? "none" : "skipped:\(accessibility.reason)"
        case .unavailable: "unavailable:\(accessibility.reason)"
        }
    }

    static func blockWrites(_ text: SealedText, version: String?) -> [BlockWrite]? {
        guard [.fresh, .reused].contains(text.state) else { return nil }
        return text.blocks.map {
            BlockWrite(
                kind: "ocr_line", text: $0.text, box: $0.box,
                // 封装时已按主数据库的精度（百分数）取整；写入时再乘回 100 取整得到同一个整数。
                confidence: $0.confidence.map { Float($0) / 100 },
                privacy: cloudVerdict($0.l4, version: version), cloudCheck: version
            )
        }
    }
}

extension CaptureWrite {
    /// 已封装批次 → 存储的写入结构。只是换个形状：每个值都来自封装的结果，这里不做任何判定。
    package init(sealed batch: SealedBatch, origin: String) {
        let version = batch.l4RulesVersion
        self.init(
            id: batch.id.uuidString, wallTime: batch.wallTime, monoTime: batch.monoTime,
            triggerKind: batch.trigger.kind.rawValue, triggerDetail: batch.trigger.detail,
            idleSeconds: batch.idleSeconds, skipReason: batch.skipReason, origin: origin,
            observations: batch.surfaces.map { surface in
                let ax = surface.accessibility
                let axBlocks: [BlockWrite]? = [.fresh, .reused].contains(ax.state)
                    ? ax.blocks.map {
                        BlockWrite(
                            kind: "ax_node", text: $0.text, box: $0.box,
                            privacy: AmaiDatabase.cloudVerdict($0.l4, version: version), cloudCheck: version, role: $0.role
                        )
                    }
                    : nil
                let deferral = surface.text.state == .deferred ? surface.local.deferral : nil
                return ObservationWrite(
                    id: surface.id.uuidString, scope: surface.scope.rawValue, displayId: surface.displayId, windowId: surface.windowId,
                    context: ContextWrite(
                        appName: surface.appName, bundleId: surface.bundleId, windowTitle: surface.windowTitle,
                        titlePrivacy: surface.windowTitle == nil ? nil : AmaiDatabase.cloudVerdict(surface.titleL4, version: version),
                        cloudCheck: version
                    ),
                    isFocused: surface.isFocused, blocks: AmaiDatabase.blockWrites(surface.text, version: version),
                    redactionCount: surface.text.redactionCount, truncated: surface.text.truncated,
                    ocrState: AmaiDatabase.storedState(surface.text), rawRef: surface.local.rawRef,
                    redactionVersion: batch.redactionVersion,
                    frame: surface.window?.frame, zOrder: surface.window?.zOrder, layer: surface.window?.layer,
                    visibleFraction: surface.window?.visibleFraction,
                    axBlocks: axBlocks, axRedactionCount: ax.redactionCount, axTruncated: ax.truncated,
                    axState: AmaiDatabase.storedState(ax),
                    deferred: deferral.map {
                        DeferredOCRWrite(
                            reason: $0.reason, rawRef: $0.rawRef, region: $0.region, visibleParts: $0.visibleParts,
                            coverage: $0.coverage, sameAs: $0.sameAs?.uuidString
                        )
                    },
                    axFocus: ax.focusRole.map { AXFocusWrite(role: $0, blockOrdinal: ax.focusOrdinal) }
                )
            },
            keyIdleSeconds: batch.keyIdleSeconds
        )
    }
}

extension DeferredTextWrite {
    package init(sealed completion: RecognitionCompletion) {
        self.init(
            observationId: completion.surfaceId, ocrState: AmaiDatabase.storedState(completion.text),
            blocks: AmaiDatabase.blockWrites(completion.text, version: completion.l4RulesVersion),
            redactionCount: completion.text.redactionCount, truncated: completion.text.truncated
        )
    }
}
