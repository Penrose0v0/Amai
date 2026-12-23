import AmaiCore
import Foundation

// 读取结果的逐字段构造（`restored`，`package`：只给本仓库的其他 target 用，不是公开接口）。
//
// 这些类型平时只由存储层自己构造（合成的逐字段构造器是 internal）。阶段 4 的读路径（host-client-architecture §8.7）要把 Hub 经协议返回的记录还原成
// 同一批类型，交给不变的界面代码；构造器只赋值，不做任何校验或换算。

extension ObservationHit {
    package static func restored(
        id: String, firstSeen: Date, lastSeen: Date, count: Int, scope: String, appName: String?, bundleId: String?, windowTitle: String?,
        excerpt: String, visibleBytes: Int, isPartial: Bool, disclosure: Disclosure
    ) -> Self {
        Self(id: id, firstSeen: firstSeen, lastSeen: lastSeen, count: count, scope: scope, appName: appName, bundleId: bundleId, windowTitle: windowTitle, excerpt: excerpt, visibleBytes: visibleBytes, isPartial: isPartial, disclosure: disclosure)
    }
}

extension ObservationBlock {
    package static func restored(
        id: Int64, kind: String, text: String, box: OCRBox?, confidence: Float?, privacyLevel: PrivacyLevel?, privacyBasis: PrivacyBasis?,
        role: String?
    ) -> Self {
        Self(id: id, kind: kind, text: text, box: box, confidence: confidence, privacyLevel: privacyLevel, privacyBasis: privacyBasis, role: role)
    }
}

extension ObservationDetail {
    package static func restored(
        id: String, captureId: String, wallTime: Date, triggerKind: String, idleSeconds: Double?, keyIdleSeconds: Double?,
        axFocus: ObservationFocus?, scope: String, displayId: UInt32?, windowId: UInt32?, appName: String?, bundleId: String?,
        windowTitle: String?, appPrivacyLevel: PrivacyLevel?, titlePrivacyLevel: PrivacyLevel?, isFocused: Bool, ocrState: String,
        blocks: [ObservationBlock], axState: String, axBlocks: [ObservationBlock], axTruncated: Bool, frame: CGRect?, zOrder: Int?,
        layer: Int?, visibleFraction: Double?, isPartial: Bool, redactionCount: Int, truncated: Bool, rawRef: String?,
        redactionVersion: Int, disclosure: Disclosure
    ) -> Self {
        Self(id: id, captureId: captureId, wallTime: wallTime, triggerKind: triggerKind, idleSeconds: idleSeconds, keyIdleSeconds: keyIdleSeconds, axFocus: axFocus, scope: scope, displayId: displayId, windowId: windowId, appName: appName, bundleId: bundleId, windowTitle: windowTitle, appPrivacyLevel: appPrivacyLevel, titlePrivacyLevel: titlePrivacyLevel, isFocused: isFocused, ocrState: ocrState, blocks: blocks, axState: axState, axBlocks: axBlocks, axTruncated: axTruncated, frame: frame, zOrder: zOrder, layer: layer, visibleFraction: visibleFraction, isPartial: isPartial, redactionCount: redactionCount, truncated: truncated, rawRef: rawRef, redactionVersion: redactionVersion, disclosure: disclosure)
    }
}

extension ActivityRecord {
    package static func restored(
        id: String, day: String, start: Date, end: Date, title: String, summary: String, category: String, apps: [String],
        confidence: Double?, origin: String, status: ActivityStatus, userEditedAt: Date?, privacyLevel: PrivacyLevel?,
        privacyBasis: PrivacyBasis?, createdAt: Date, updatedAt: Date, topics: ActivityTopics? = nil
    ) -> Self {
        Self(id: id, day: day, start: start, end: end, title: title, summary: summary, category: category, apps: apps, confidence: confidence, origin: origin, status: status, userEditedAt: userEditedAt, privacyLevel: privacyLevel, privacyBasis: privacyBasis, createdAt: createdAt, updatedAt: updatedAt, topics: topics)
    }
}

extension MemoryCreation {
    package static func restored(id: String, alreadyExisted: Bool) -> Self {
        Self(id: id, alreadyExisted: alreadyExisted)
    }
}

extension MemoryRecord {
    package static func restored(
        id: String, category: String, section: String?, text: String, attributes: [String: String], sourceDays: [String], position: Int,
        status: MemoryStatus, mergedInto: String?, origin: String, confirmedAt: Date?, userEditedAt: Date?, privacyLevel: PrivacyLevel?,
        privacyBasis: PrivacyBasis?, createdAt: Date, updatedAt: Date
    ) -> Self {
        Self(id: id, category: category, section: section, text: text, attributes: attributes, sourceDays: sourceDays, position: position, status: status, mergedInto: mergedInto, origin: origin, confirmedAt: confirmedAt, userEditedAt: userEditedAt, privacyLevel: privacyLevel, privacyBasis: privacyBasis, createdAt: createdAt, updatedAt: updatedAt)
    }
}

extension MemoryRevision {
    package static func restored(
        memoryId: String, text: String, attributes: [String: String], section: String?, status: MemoryStatus, changedBy: String, changedAt: Date
    ) -> Self {
        Self(memoryId: memoryId, text: text, attributes: attributes, section: section, status: status, changedBy: changedBy, changedAt: changedAt)
    }
}

extension NoteRecord {
    package static func restored(
        id: String, scope: NoteScope, body: String, position: Int, origin: String, privacyLevel: PrivacyLevel?, privacyBasis: PrivacyBasis?,
        createdAt: Date, updatedAt: Date
    ) -> Self {
        Self(id: id, scope: scope, body: body, position: position, origin: origin, privacyLevel: privacyLevel, privacyBasis: privacyBasis, createdAt: createdAt, updatedAt: updatedAt)
    }
}

extension EvidenceLink {
    package static func restored(target: EvidenceTarget, role: LinkRole, state: LinkState, createdBy: String, createdAt: Date) -> Self {
        Self(target: target, role: role, state: state, createdBy: createdBy, createdAt: createdAt)
    }
}

extension EvidenceList {
    package static func restored(links: [EvidenceLink], hiddenCount: Int?) -> Self {
        Self(links: links, hiddenCount: hiddenCount)
    }
}

extension BlockEvidence {
    package static func restored(
        blockId: Int64, text: String, privacyLevel: PrivacyLevel?, observationId: String?, wallTime: Date?, appName: String?, windowTitle: String?
    ) -> Self {
        Self(blockId: blockId, text: text, privacyLevel: privacyLevel, observationId: observationId, wallTime: wallTime, appName: appName, windowTitle: windowTitle)
    }
}

extension PersonRecord {
    package static func restored(
        id: String, displayName: String, aliases: [String], attributes: [String: String], status: PersonStatus, mergedInto: String?,
        mergedIds: [String], origin: String, userEditedAt: Date?, privacyLevel: PrivacyLevel?, privacyBasis: PrivacyBasis?,
        createdAt: Date, updatedAt: Date
    ) -> Self {
        Self(id: id, displayName: displayName, aliases: aliases, attributes: attributes, status: status, mergedInto: mergedInto, mergedIds: mergedIds, origin: origin, userEditedAt: userEditedAt, privacyLevel: privacyLevel, privacyBasis: privacyBasis, createdAt: createdAt, updatedAt: updatedAt)
    }
}

extension PersonRevision {
    package static func restored(personId: String, displayName: String, aliases: [String], attributes: [String: String], changedBy: String, changedAt: Date) -> Self {
        Self(personId: personId, displayName: displayName, aliases: aliases, attributes: attributes, changedBy: changedBy, changedAt: changedAt)
    }
}

extension PersonMergeRecord {
    package static func restored(
        id: Int64, keptId: String, mergedId: String, status: PersonMergeStatus, proposedBy: String, reason: String?, createdAt: Date,
        resolvedAt: Date?
    ) -> Self {
        Self(id: id, keptId: keptId, mergedId: mergedId, status: status, proposedBy: proposedBy, reason: reason, createdAt: createdAt, resolvedAt: resolvedAt)
    }
}
