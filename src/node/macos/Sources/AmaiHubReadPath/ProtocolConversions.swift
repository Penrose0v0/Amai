import AmaiCore
import AmaiHubClient
import AmaiProtocol
import AmaiModels
import Foundation
import SwiftProtobuf

// 契约（src/proto/amai/v1）的记录与 Swift 存储层类型之间的转换。界面代码只认存储层的类型，读路径在这里把 Hub 的回复还原成它们。
// 转换只搬字段，不做任何业务判断；契约里没有的字段（显示器、窗口编号、原始缓冲的位置）还原为 nil，差异列在
// docs/host-client-architecture.md §8.7。

enum Convert {
    // MARK: 等级、时间

    static func level(_ level: Amai_V1_PrivacyLevel) -> PrivacyLevel? {
        switch level {
        case .l0: .shareable
        case .l1: .personal
        case .l2: .sensitive
        case .l3: .restricted
        case .l4: .cloudProhibited
        default: nil
        }
    }

    static func level(_ level: PrivacyLevel) -> Amai_V1_PrivacyLevel {
        switch level {
        case .shareable: .l0
        case .personal: .l1
        case .sensitive: .l2
        case .restricted: .l3
        case .cloudProhibited: .l4
        }
    }

    static func basis(_ value: String) -> PrivacyBasis? { value.isEmpty ? nil : PrivacyBasis(storageValue: value) }

    static func date(_ timestamp: Google_Protobuf_Timestamp) -> Date { timestamp.date }

    static func date(_ timestamp: Google_Protobuf_Timestamp, present: Bool) -> Date? { present ? timestamp.date : nil }

    static func timestamp(_ date: Date) -> Google_Protobuf_Timestamp { Google_Protobuf_Timestamp(date: date) }

    static func match(_ match: ObservationQuery.Match) -> Amai_V1_MatchMode { match == .any ? .any : .all }

    static func disclosure(_ d: Amai_V1_Disclosure) -> Disclosure {
        Disclosure(maxLevel: level(d.maxLevel), includesUnclassified: d.includesUnclassified)
    }

    // MARK: 感知数据

    static func hit(_ h: Amai_V1_ObservationHit) -> ObservationHit {
        .restored(
            id: h.id, firstSeen: date(h.firstSeen), lastSeen: date(h.lastSeen), count: Int(h.count), scope: h.scope,
            appName: h.hasAppName ? h.appName : nil, bundleId: h.hasBundleID ? h.bundleID : nil,
            windowTitle: h.hasWindowTitle ? h.windowTitle : nil, excerpt: h.excerpt, visibleBytes: Int(h.visibleBytes),
            isPartial: h.partial, disclosure: disclosure(h.disclosure)
        )
    }

    static func block(_ b: Amai_V1_ObservationBlock) -> ObservationBlock {
        .restored(
            id: b.id, kind: b.kind, text: b.text,
            box: b.hasBox ? OCRBox(x: b.box.x, y: b.box.y, width: b.box.width, height: b.box.height) : nil,
            confidence: b.hasConfidence ? b.confidence : nil, privacyLevel: level(b.privacyLevel), privacyBasis: basis(b.privacyBasis),
            role: b.hasRole ? b.role : nil
        )
    }

    /// 契约里没有显示器与窗口编号（平台相关的本机标识）、原始缓冲的位置（留在设备上，ADR-0020）：还原为 nil。
    static func detail(_ d: Amai_V1_ObservationDetail) -> ObservationDetail {
        .restored(
            id: d.id, captureId: d.captureID, wallTime: date(d.wallTime), triggerKind: d.triggerKind,
            idleSeconds: d.hasIdleSeconds ? d.idleSeconds : nil, keyIdleSeconds: d.hasKeyIdleSeconds ? d.keyIdleSeconds : nil,
            axFocus: d.hasAxFocus
                ? ObservationFocus(role: d.axFocus.role, blockId: d.axFocus.hasBlockID ? d.axFocus.blockID : nil, isEmpty: d.axFocus.empty)
                : nil,
            scope: d.scope, displayId: nil, windowId: nil, appName: d.hasAppName ? d.appName : nil,
            bundleId: d.hasBundleID ? d.bundleID : nil, windowTitle: d.hasWindowTitle ? d.windowTitle : nil,
            appPrivacyLevel: level(d.appPrivacyLevel), titlePrivacyLevel: level(d.titlePrivacyLevel), isFocused: d.focused,
            ocrState: d.ocrState, blocks: d.blocks.map(block), axState: d.axState, axBlocks: d.axBlocks.map(block),
            axTruncated: d.axTruncated,
            frame: d.hasFrame ? CGRect(x: d.frame.x, y: d.frame.y, width: d.frame.width, height: d.frame.height) : nil,
            zOrder: d.hasZOrder ? Int(d.zOrder) : nil, layer: d.hasLayer ? Int(d.layer) : nil,
            visibleFraction: d.hasVisibleFraction ? d.visibleFraction : nil, isPartial: d.partial, redactionCount: Int(d.redactionCount),
            truncated: d.truncated, rawRef: nil, redactionVersion: Int(d.redactionVersion), disclosure: disclosure(d.disclosure)
        )
    }

    static func frame(_ f: Amai_V1_ObservationFrame) -> ObservationFrame {
        ObservationFrame(
            id: f.id, time: date(f.time), appName: f.hasAppName ? f.appName : nil, windowTitle: f.hasWindowTitle ? f.windowTitle : nil,
            isFocused: f.focused
        )
    }

    static func observationQuery(_ q: ObservationQuery) -> Amai_V1_SearchObservationsRequest {
        var r = Amai_V1_SearchObservationsRequest()
        if let from = q.from { r.fromTime = timestamp(from) }
        if let to = q.to { r.toTime = timestamp(to) }
        r.bundleIds = q.bundleIds
        r.appName = q.appName ?? ""
        r.windowTitle = q.windowTitle ?? ""
        r.keywords = q.keywords ?? ""
        r.match = match(q.match)
        r.triggerKind = q.triggerKind ?? ""
        return r
    }

    static func counts(_ c: Amai_V1_EraseCounts) -> EraseReport {
        var report = EraseReport()
        report.captures = Int(c.captures)
        report.observations = Int(c.observations)
        report.blocks = Int(c.blocks)
        return report
    }

    // MARK: 活动、记忆、笔记

    static func activity(_ a: Amai_V1_ActivityRecord) -> ActivityRecord {
        .restored(
            id: a.id, day: a.day, start: date(a.startTime), end: date(a.endTime), title: a.title, summary: a.summary, category: a.category,
            apps: a.apps, confidence: a.hasConfidence ? a.confidence : nil, origin: a.origin,
            status: ActivityStatus(rawValue: a.status) ?? .closed, userEditedAt: date(a.userEditedAt, present: a.hasUserEditedAt),
            privacyLevel: level(a.privacyLevel), privacyBasis: basis(a.privacyBasis), createdAt: date(a.createTime),
            updatedAt: date(a.updateTime),
            topics: a.hasTopics ? ActivityTopics(categories: a.topics.categories, byUser: a.topics.byUser) : nil
        )
    }

    static func memoryStatus(_ s: Amai_V1_MemoryStatus) -> MemoryStatus {
        switch s {
        case .retired: .retired
        case .merged: .merged
        default: .active
        }
    }

    static func memoryStatus(_ s: MemoryStatus) -> Amai_V1_MemoryStatus {
        switch s {
        case .active: .active
        case .retired: .retired
        case .merged: .merged
        }
    }

    static func memory(_ m: Amai_V1_MemoryRecord) -> MemoryRecord {
        .restored(
            id: m.id, category: m.category, section: m.hasSection ? m.section : nil, text: m.text, attributes: m.attributes,
            sourceDays: m.sourceDays, position: Int(m.position), status: memoryStatus(m.status),
            mergedInto: m.hasMergedInto ? m.mergedInto : nil, origin: m.origin, confirmedAt: date(m.confirmTime, present: m.hasConfirmTime),
            userEditedAt: date(m.userEditedAt, present: m.hasUserEditedAt), privacyLevel: level(m.privacyLevel),
            privacyBasis: basis(m.privacyBasis), createdAt: date(m.createTime), updatedAt: date(m.updateTime)
        )
    }

    static func revision(_ r: Amai_V1_MemoryRevision) -> MemoryRevision {
        .restored(
            memoryId: r.memoryID, text: r.text, attributes: r.attributes, section: r.hasSection ? r.section : nil,
            status: memoryStatus(r.status), changedBy: r.changedBy, changedAt: date(r.changeTime)
        )
    }

    static func noteScope(_ scope: NoteScope) -> Amai_V1_NoteScope {
        var s = Amai_V1_NoteScope()
        switch scope {
        case .category(let name): s.category = name
        case .day(let day): s.day = day
        }
        return s
    }

    static func noteScope(_ s: Amai_V1_NoteScope) -> NoteScope? {
        switch s.scope {
        case .category(let name)?: .category(name)
        case .day(let day)?: .day(day)
        case nil: nil
        }
    }

    static func note(_ n: Amai_V1_NoteRecord, fallbackScope: NoteScope) -> NoteRecord {
        .restored(
            id: n.id, scope: noteScope(n.scope) ?? fallbackScope, body: n.body, position: Int(n.position), origin: n.origin,
            privacyLevel: level(n.privacyLevel), privacyBasis: basis(n.privacyBasis), createdAt: date(n.createTime),
            updatedAt: date(n.updateTime)
        )
    }

    // MARK: 证据

    static func target(_ t: EvidenceTarget) -> Amai_V1_EvidenceTarget {
        var out = Amai_V1_EvidenceTarget()
        switch t {
        case .activity(let id): out.activityID = id
        case .observation(let id): out.observationID = id
        case .block(let id): out.blockID = id
        }
        return out
    }

    static func target(_ t: Amai_V1_EvidenceTarget) -> EvidenceTarget? {
        switch t.target {
        case .activityID(let id)?: .activity(id)
        case .observationID(let id)?: .observation(id)
        case .blockID(let id)?: .block(id)
        case nil: nil
        }
    }

    static func derived(_ ref: DerivedRef) -> Amai_V1_DerivedRef {
        var out = Amai_V1_DerivedRef()
        switch ref {
        case .activity(let id): out.activityID = id
        case .memory(let id): out.memoryID = id
        }
        return out
    }

    static func link(_ l: Amai_V1_EvidenceLink) -> EvidenceLink? {
        guard let target = target(l.target) else { return nil }
        let role: LinkRole = l.role == .coverage ? .coverage : .key
        let state: LinkState = switch l.state {
        case .sourceDeleted: .sourceDeleted
        case .sourceExpired: .sourceExpired
        default: .valid
        }
        return .restored(target: target, role: role, state: state, createdBy: l.createdBy, createdAt: date(l.createTime))
    }

    // MARK: 人物

    static func person(_ p: Amai_V1_PersonRecord) -> PersonRecord {
        .restored(
            id: p.id, displayName: p.displayName, aliases: p.aliases, attributes: p.attributes,
            status: p.status == .merged ? .merged : .active, mergedInto: p.hasMergedInto ? p.mergedInto : nil, mergedIds: p.mergedIds,
            origin: p.origin, userEditedAt: date(p.userEditedAt, present: p.hasUserEditedAt), privacyLevel: level(p.privacyLevel),
            privacyBasis: basis(p.privacyBasis), createdAt: date(p.createTime), updatedAt: date(p.updateTime)
        )
    }

    static func personRevision(_ r: Amai_V1_PersonRevision) -> PersonRevision {
        .restored(
            personId: r.personID, displayName: r.displayName, aliases: r.aliases, attributes: r.attributes, changedBy: r.changedBy,
            changedAt: date(r.changeTime)
        )
    }

    static func mergeStatus(_ s: Amai_V1_PersonMergeStatus) -> PersonMergeStatus {
        switch s {
        case .merged: .merged
        case .rejected: .rejected
        case .undone: .undone
        default: .proposed
        }
    }

    static func mergeStatus(_ s: PersonMergeStatus) -> Amai_V1_PersonMergeStatus {
        switch s {
        case .proposed: .proposed
        case .merged: .merged
        case .rejected: .rejected
        case .undone: .undone
        }
    }

    static func merge(_ m: Amai_V1_PersonMergeRecord) -> PersonMergeRecord {
        .restored(
            id: m.id, keptId: m.keptID, mergedId: m.mergedID, status: mergeStatus(m.status), proposedBy: m.proposedBy,
            reason: m.hasReason ? m.reason : nil, createdAt: date(m.createTime), resolvedAt: date(m.resolveTime, present: m.hasResolveTime)
        )
    }

    // MARK: 统计

    /// 契约的统计里没有去重前的引用行数与辅助功能内容块的分项（界面不显示它们）：保持 0。
    static func statistics(_ s: Amai_V1_GetStatisticsResponse) -> StoreStatistics {
        var out = StoreStatistics()
        out.captures = Int(s.captures)
        out.skippedCaptures = Int(s.skippedCaptures)
        out.observations = Int(s.observations)
        out.observationsWithText = Int(s.observationsWithText)
        out.observationsWithAX = Int(s.observationsWithAx)
        out.contexts = Int(s.contexts)
        out.contents = Int(s.contents)
        out.axContents = Int(s.axContents)
        out.blocks = Int(s.blocks)
        out.blockBytes = s.blockBytes
        out.unclassifiedBlocks = Int(s.unclassifiedBlocks)
        if !s.blocksByLevel.isEmpty {
            out.blocksByLevel = (0..<5).map { $0 < s.blocksByLevel.count ? Int(s.blocksByLevel[$0]) : 0 }
        }
        out.images = Int(s.images)
        out.imageBytes = s.imageBytes
        out.observationsWithImage = Int(s.observationsWithImage)
        out.withheldImages = Int(s.withheldImages)
        out.expiredImages = Int(s.expiredImages)
        out.deferredObservations = Int(s.deferredObservations)
        out.deferredRecognitions = Int(s.deferredRecognitions)
        out.indexBytes = s.hasIndexBytes ? s.indexBytes : nil
        out.fileBytes = s.fileBytes
        out.earliest = s.hasEarliest ? s.earliest.date : nil
        out.latest = s.hasLatest ? s.latest.date : nil
        return out
    }

    static func grant(_ g: Amai_V1_AccessGrant) -> AccessGrant? {
        guard let maxLevel = level(g.maxLevel) else { return nil }
        return AccessGrant(
            principal: g.principal, scope: g.scope, maxLevel: maxLevel, sensitiveConfirmed: g.sensitiveConfirmed, allowsImages: g.allowsImages
        )
    }
}
