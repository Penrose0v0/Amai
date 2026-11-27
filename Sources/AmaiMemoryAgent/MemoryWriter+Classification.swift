import AmaiAgent
import AmaiCore
import AmaiStore
import Foundation

// 把模型的分级结果回写到感知数据（2026-11-27 确认的分工：本地规则只负责检出绝不外发的内容，
// L0–L3 的语义分级由记忆生成的模型来做；内容块入库时没有 L0–L3 等级是常态）。

extension MemoryWriter {
    /// 给内容块（`b:…`）与感知数据的窗口元数据（`o:…`：应用与窗口标题）定级。
    ///
    /// - 只能给这次运行的访问主体**读得到**的内容定级：内容块要先被确认过在哪条感知数据里（与引用证据相同的规则），
    ///   窗口元数据只改这个主体看得到的字段。存储层的定级接口不带访问主体，所以这一步在这里核对。
    /// - 用户设定过的等级不覆盖（存储层的 `preservingUserChoice`）；被保留的数量会告诉模型。
    /// - 依据写成 `auto:llm:<模型标识>`，之后可以按模型重新分级。
    /// - 格式不对（等级不在 0–3、标识写错）整次调用拒绝；个别条目读不到时，其余的照常生效，并逐条说明。
    public func classify(_ items: [ClassificationItem], as principal: AccessPrincipal) async throws -> MemoryWriteOutcome {
        try await perform(WriteTarget(kind: "classification", id: nil, operation: "classify")) {
            guard !items.isEmpty else {
                throw WriteRejection("classification_empty", "items 不能为空。")
            }
            guard items.count <= policy.maxClassificationsPerCall else {
                throw WriteRejection("too_many_items", "一次最多给 \(policy.maxClassificationsPerCall) 项定级；其余的分几次调用。")
            }
            var parsed: [(ref: EvidenceRef, level: PrivacyLevel)] = []
            for (position, item) in items.enumerated() {
                let level = try declaredLevel(item.level)
                guard let ref = EvidenceRef(parsing: item.ref) else {
                    throw WriteRejection(
                        "invalid_evidence_ref",
                        "items 的第 \(position + 1) 项的 ref 不是合法的标识。写成 b:数字（内容块）或 o:标识（一条感知数据的应用与窗口标题）。"
                    )
                }
                if case .activity = ref {
                    throw WriteRejection(
                        "evidence_kind_not_allowed",
                        "classify_content 只给感知数据定级。活动与记忆的等级在写入它们时用 privacy_level 给出。"
                    )
                }
                parsed.append((ref, level))
            }

            var details: [String: ObservationDetail] = [:]

            // 同一项出现多次时取较高的等级。
            var blockLevels: [Int64: PrivacyLevel] = [:]
            struct ContextChange: Sendable {
                var observationID: String
                var level: PrivacyLevel
                var app: Bool
                var title: Bool
            }
            var contexts: [String: ContextChange] = [:]
            var problems: [String] = []
            var firstFailure: WriteRejection?

            func fail(_ ref: EvidenceRef, code: String, _ reason: String) {
                problems.append("\(ref.label)：\(reason)")
                if firstFailure == nil { firstFailure = WriteRejection(code, "\(ref.label)：\(reason)") }
            }

            // 先处理感知数据：读取它们的同时也确认了其中内容块的位置。
            for (ref, level) in parsed {
                guard case .observation(let id) = ref else { continue }
                guard let detail = try await loadObservation(id, as: principal, into: &details) else {
                    fail(ref, code: "evidence_not_found", "不存在，或者你无权读取")
                    continue
                }
                let app = detail.appName != nil || detail.bundleId != nil
                let title = detail.windowTitle != nil
                guard app || title else {
                    fail(ref, code: "evidence_not_found", "它的应用与窗口标题你都读不到，不能定级")
                    continue
                }
                let previous = contexts[detail.id]?.level ?? level
                contexts[detail.id] = ContextChange(observationID: detail.id, level: max(previous, level), app: app, title: title)
            }
            for (ref, level) in parsed {
                guard case .block(let id) = ref else { continue }
                guard let observationID = await evidence.observation(containing: id) else {
                    fail(ref, code: "evidence_unverified", "无法确认它在哪条感知数据里。先在同一次调用里给出那条感知数据（o:…），或在写入时把它作为证据引用过")
                    continue
                }
                guard let detail = try await loadObservation(observationID, as: principal, into: &details),
                      (detail.blocks + detail.axBlocks).contains(where: { $0.id == id })
                else {
                    fail(ref, code: "evidence_not_found", "不存在，或者你无权读取")
                    continue
                }
                blockLevels[id] = max(blockLevels[id] ?? level, level)
            }

            guard !blockLevels.isEmpty || !contexts.isEmpty else {
                throw firstFailure ?? WriteRejection("classification_empty", "没有可以定级的内容。")
            }

            let database = database
            let basis = PrivacyBasis.auto(version: "llm:\(run.model)")
            let blockGroups = Dictionary(grouping: blockLevels.keys.sorted(), by: { blockLevels[$0]! })
            let contextChanges = contexts.values.sorted { $0.observationID < $1.observationID }
            let unresolved = problems
            return Plan {
                var changedBlocks = 0
                var changedContexts = 0
                var kept = 0
                for level in blockGroups.keys.sorted() {
                    let ids = blockGroups[level] ?? []
                    let changed = try await Self.translating {
                        try await database.setBlockPrivacy(ids: ids, level: level, basis: basis, preservingUserChoice: true)
                    }
                    changedBlocks += changed
                    kept += ids.count - changed
                }
                for change in contextChanges {
                    var touched = false
                    var skipped = false
                    for field in [AmaiDatabase.ContextField.app, .title] where field == .app ? change.app : change.title {
                        let changed = try await Self.translating {
                            try await database.setContextPrivacy(
                                observationId: change.observationID, field: field, level: change.level, basis: basis, preservingUserChoice: true
                            )
                        }
                        if changed { touched = true } else { skipped = true }
                    }
                    if touched { changedContexts += 1 }
                    if skipped { kept += 1 }
                }
                var message = "已定级：\(changedBlocks) 个内容块，\(changedContexts) 条感知数据的应用与窗口标题。"
                if kept > 0 { message += " \(kept) 项保持原样：已有的等级不低于你给的、或由用户设定（只能首次定级或调高，调低由用户操作）。" }
                if !unresolved.isEmpty {
                    message += " 没有处理的：" + unresolved.prefix(10).joined(separator: "；") + (unresolved.count > 10 ? " 等 \(unresolved.count) 项。" : "。")
                }
                return Committed(target: WriteTarget(kind: "classification", id: nil, operation: "classify"), message: message)
            }
        }
    }
}
