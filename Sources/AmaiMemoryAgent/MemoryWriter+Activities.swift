import AmaiAgent
import AmaiCore
import AmaiStore
import Foundation

// 活动记录的写入：新建或更新。

extension MemoryWriter {
    /// 新建或更新一条活动。
    public func upsertActivity(_ draft: ActivityDraft, as principal: AccessPrincipal) async throws -> MemoryWriteOutcome {
        let target = WriteTarget(kind: "activity", id: nil, operation: draft.id == nil ? "create" : "update")
        return try await perform(target) {
            guard let start = draft.start, let end = draft.end else {
                throw WriteRejection("invalid_time", "start 或 end 不是可识别的时间。\(ToolText.timeFormatHint)")
            }
            let level = try declaredLevel(draft.privacyLevel)
            let title = try checkedText(draft.title, field: "title", limit: policy.maxActivityTitleLength)
            let summary = try checkedText(draft.summary, field: "summary", limit: policy.maxActivitySummaryLength, allowEmpty: true)
            if let category = draft.category, ActivityCategory(rawValue: category) == nil {
                let allowed = ActivityCategory.allCases.map(\.rawValue).joined(separator: "、")
                throw WriteRejection("unknown_activity_category", "category 必须是以下之一：\(allowed)。")
            }

            var existing: ActivityRecord?
            if let raw = draft.id {
                let id = raw.hasPrefix("a:") ? String(raw.dropFirst(2)) : raw
                guard let record = try await database.activity(id: id, as: principal) else {
                    throw WriteRejection("not_found", "没有这条活动，或者你无权读取它。要新建活动时不要给 id；要更新时使用 search_activities 结果里的标识。")
                }
                existing = record
            }
            try checkActivityRange(start: start, end: end, existing: existing)

            let cited = try await resolveEvidence(draft.evidence, as: principal, citingActivities: false)
            if existing == nil, cited.isEmpty {
                throw WriteRejection("missing_evidence", "新建活动必须给出至少一条证据：在 evidence 里列出支持它的内容块（b:…）或感知数据（o:…）。")
            }
            try checkNotCopied(summary, field: "summary", from: cited.sourceTexts)
            try await checkActivityOverlap(start: start, end: end, excluding: existing?.id, as: principal)

            var apps = existing?.apps ?? []
            for bundle in cited.bundleIds where !apps.contains(bundle) { apps.append(bundle) }
            let write = ActivityWrite(
                id: existing?.id, day: Self.day(of: start, in: timeZone), start: start, end: end,
                title: title, summary: summary,
                category: draft.category ?? existing?.category ?? ActivityCategory.other.rawValue, apps: apps, confidence: existing?.confidence,
                status: draft.status ?? existing?.status ?? .closed, privacy: .inherited(floor: Self.floor(level))
            )
            let database = database
            let author = author
            let hint = classificationHint(cited.unclassifiedBlocks)
            return Plan {
                let outcome = try await Self.translating { try await database.upsertActivity(write, links: cited.links, by: author) }
                guard let id = outcome.id else {
                    throw WriteRejection(
                        "tombstoned",
                        "这段时间的数据已被用户删除，不能再为它写活动记录。不要重试，也不要换一个时间范围写入同样的内容。"
                    )
                }
                let stored = (try? await database.activity(id: id, as: principal)).map(\.privacyLevel)
                let note = Self.levelNote(declared: level, stored: stored)
                switch outcome {
                case .created:
                    return Committed(target: WriteTarget(kind: "activity", id: id, operation: "create"), message: "已新建活动 [a:\(id)]。\(note)\(hint)")
                case .updated:
                    return Committed(target: WriteTarget(kind: "activity", id: id, operation: "update"), message: "已更新活动 [a:\(id)]。\(note)\(hint)")
                case .unchanged:
                    return Committed(target: WriteTarget(kind: "activity", id: id, operation: "update"), message: "活动 [a:\(id)] 与已有的内容相同，没有改动。\(note)\(hint)")
                case .userEditKept:
                    return Committed(
                        target: WriteTarget(kind: "activity", id: id, operation: "update"),
                        message: "活动 [a:\(id)] 被用户修改过：标题、摘要与分类保持用户的版本，只接受了时间范围的延长与新的证据。不要再尝试改写它。\(note)\(hint)"
                    )
                case .tombstoned:
                    throw WriteRejection("tombstoned", "这段时间的数据已被用户删除。")
                }
            }
        }
    }

    /// 时间范围：起止有效，并且落在这次运行可以写的范围内。
    ///
    /// 可写的范围是 [运行开始 − `activityLookback`，运行结束]，并且活动必须与运行的时间范围有交集：
    /// - 不能写到运行结束之后——那段时间的数据还没有稳定，或者还没有发生；
    /// - 可以早于运行开始一段：之前开始、现在还在继续的活动要能延续；
    /// - 不能再早：增量运行不应改写很久以前的活动。更新已有的活动时，它原来的范围也要在这个范围内。
    static let minimumActivityDuration: TimeInterval = 60

    func checkActivityRange(start: Date, end: Date, existing: ActivityRecord?) throws {
        guard end > start else {
            throw WriteRejection("invalid_time_range", "end 必须晚于 start。")
        }
        // 不到一分钟的活动在时间线上只是一道噪声（2026-11-28 出现过起止相同的"空闲"）。
        guard end.timeIntervalSince(start) >= Self.minimumActivityDuration else {
            throw WriteRejection("too_short", "活动至少要一分钟。这么短的事并入相邻的活动，或者不记。")
        }
        let earliest = run.start.addingTimeInterval(-policy.activityLookback)
        let window = "\(ObservationTools.format(earliest, timeZone: timeZone)) 到 \(ObservationTools.format(run.end, timeZone: timeZone))"
        guard start >= earliest, end <= run.end, end > run.start else {
            throw WriteRejection(
                "outside_run_range",
                "活动的时间范围超出了这次运行可以写入的范围（\(window)，并且要与本次运行的时间段有交集）。只记录这段时间里的活动；还在继续的活动先记到本次运行结束为止。"
            )
        }
        if let existing, existing.start < earliest || existing.end > run.end {
            throw WriteRejection(
                "outside_run_range",
                "活动 [a:\(existing.id)] 原来的时间范围不在这次运行可以修改的范围内（\(window)）。不要修改它；这段时间里的事另记一条。"
            )
        }
    }

    /// 不得与已有活动大段重叠：那种情况应当更新已有的那条。
    func checkActivityOverlap(start: Date, end: Date, excluding: String?, as principal: AccessPrincipal) async throws {
        var query = ActivityQuery()
        query.from = start
        query.to = end
        query.limit = 50
        let neighbours = try await database.searchActivities(query, as: principal)
        var clashes: [ActivityRecord] = []
        // 兜底时间线的占位活动不算：正式的活动会取代它们（运行完成后由 `MemoryGenerationTask` 清掉）。
        for other in neighbours where other.id != excluding && !FallbackTimeline.isPlaceholder(other) {
            let overlap = min(end, other.end).timeIntervalSince(max(start, other.start))
            let shorter = max(1, min(end.timeIntervalSince(start), other.end.timeIntervalSince(other.start)))
            if overlap > 0, overlap / shorter >= policy.activityOverlapFraction { clashes.append(other) }
        }
        guard !clashes.isEmpty else { return }
        let listed = clashes.prefix(3).map {
            "[a:\($0.id)]（\(ObservationTools.format($0.start, timeZone: timeZone)) – \(ObservationTools.format($0.end, timeZone: timeZone))）"
        }.joined(separator: "、")
        throw WriteRejection(
            "overlaps_existing",
            "这段时间已经有活动记录：\(listed)。同一件事就更新那一条（在 id 里给出它的标识）；确实是另一件事，就把时间范围改成不与它大段重叠。"
        )
    }

    /// 活动所属的日期：开始时刻在本地时区的那一天。由代码决定，不由模型给出。
    static func day(of date: Date, in timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }
}
