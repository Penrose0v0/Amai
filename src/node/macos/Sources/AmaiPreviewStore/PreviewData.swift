import AmaiCore
import AmaiModels
import CoreGraphics
import Foundation

/// 隔离预览（`--memory-preview`）的数据：只在内存里，按主数据库的规则读写，但不打开任何数据库文件。
///
/// 应用不再打开 Swift 的主数据库（`AmaiDatabase`）之后，预览与截图走查改用这份固定数据（ADR / 项目结构重构的决定 D8）：
/// 界面本来就经闭包取数（`MemoryManagementEnvironment` 等），`PreviewFixture` 的几个环境构造方法把这些闭包接到这里。
///
/// 这里只重现界面会用到的行为——检索、排序、修改历史、合并、证据、人物的关联与合并、删除时间段及其影响——
/// 规则照着原来 Swift 主数据库（`AmaiStore`，已移除，最后的版本在 171ff95）的实现写（注释里注明了对应的方法），访问控制不重现：预览里一律是用户本人。
/// 数据只在这次启动里有效，退出即丢弃；每次启动都由 `PreviewSeed` 重新生成。
///
/// 值类型：删除时间段的预览（`previewErase`）在一份拷贝上真的删一遍，原样不动。
public struct PreviewData: Sendable {
    // MARK: 感知数据

    var contexts: [Int64: ContextRow] = [:]
    var contextKeys: [String: Int64] = [:]
    var blocks: [Int64: BlockRow] = [:]
    var blockKeys: [String: Int64] = [:]
    var contents: [Int64: ContentRow] = [:]
    var contentKeys: [String: Int64] = [:]
    var captures: [String: CaptureRow] = [:]
    var observations: [String: ObservationRow] = [:]
    var tombstones: [Tombstone] = []
    var grantRows: [String: AccessGrant] = [:]

    // MARK: 派生数据（PreviewData+Derived.swift）

    var activities: [String: ActivityRow] = [:]
    var memories: [String: MemoryRow] = [:]
    var memoryRevisionRows: [String: [MemoryRevision]] = [:]
    /// 来源关联，按出发的那一端分组。
    var links: [DerivedRef: [LinkRow]] = [:]
    var noteRows: [String: NoteRow] = [:]

    // MARK: 人物（PreviewData+People.swift）

    var people: [String: PersonRow] = [:]
    var personMemories: [PersonMemoryRow] = []
    var personSourceRows: [PersonSourceRow] = []
    var personRevisionRows: [String: [PersonRevision]] = [:]
    var mergeRows: [Int64: MergeRow] = [:]
    /// 用户删除过的档案的名称（`PersonName.key`）：Amai 不再按这些名称新建档案。
    var deletedPersonNames: Set<String> = []

    /// 自增的标识与顺序号（数据库里的 rowid / seq）。
    var sequence: Int64 = 0

    public init() {}

    mutating func nextSequence() -> Int64 {
        sequence += 1
        return sequence
    }

    // MARK: - 行

    struct ContextRow: Sendable {
        let id: Int64
        let appName: String?
        let bundleId: String?
        let windowTitle: String?
        var appLevel: PrivacyLevel?
        var appBasis: PrivacyBasis?
        var titleLevel: PrivacyLevel?
        var titleBasis: PrivacyBasis?

        var hasApp: Bool { appName != nil || bundleId != nil }
    }

    struct BlockRow: Sendable {
        let id: Int64
        let contextId: Int64
        let key: String
        let kind: String
        let text: String
        let box: OCRBox?
        let confidence: Float?
        var level: PrivacyLevel?
        var basis: PrivacyBasis?
        let role: String?
        /// 全文检索的词（`SearchTerms.indexTerms`）。
        let terms: [String]
    }

    struct ContentRow: Sendable {
        let id: Int64
        let contextId: Int64
        let kind: String
        let blockIds: [Int64]
        let truncated: Bool
        let redactionCount: Int
    }

    struct CaptureRow: Sendable {
        let id: String
        let wallTime: Date
        let triggerKind: String
        let idleSeconds: Double?
        let keyIdleSeconds: Double?
        let skipReason: String?
    }

    enum ImageState: Sendable {
        case none
        /// 编码之后的图像（HEIC），与主数据库存在文件里的一样。
        case stored(Data)
        case withheld
        case expired
    }

    struct ObservationRow: Sendable {
        let id: String
        let captureId: String
        let wallTime: Date
        let scope: String
        let contextId: Int64
        let displayId: UInt32?
        let windowId: UInt32?
        let isFocused: Bool
        let ocrState: String
        let textContentId: Int64?
        let axContentId: Int64?
        let axState: String
        let axFocus: AXFocusWrite?
        let frame: CGRect?
        let zOrder: Int?
        let layer: Int?
        let visibleFraction: Double?
        let rawRef: String?
        let redactionVersion: Int
        var image: ImageState

        var contentIds: [Int64] { [textContentId, axContentId].compactMap { $0 } }
        var hasStoredImage: Bool {
            if case .stored = image { return true }
            return false
        }
    }

    struct Tombstone: Sendable {
        let start: Date
        let end: Date
    }

    enum FixtureError: Error, CustomStringConvertible {
        case observationMissing(String)
        case encodingFailed

        var description: String {
            switch self {
            case .observationMissing(let id): "observation \(id) is missing"
            case .encodingFailed: "the preview image could not be encoded"
            }
        }
    }

    // MARK: - 写入感知数据（AmaiDatabase+Observations.write）

    public mutating func write(_ capture: CaptureWrite) throws -> WriteOutcome {
        if isErased(capture.wallTime) { return .tombstoned }
        if captures[capture.id] != nil { return .duplicate }
        captures[capture.id] = CaptureRow(
            id: capture.id, wallTime: capture.wallTime, triggerKind: capture.triggerKind, idleSeconds: capture.idleSeconds,
            keyIdleSeconds: capture.keyIdleSeconds, skipReason: capture.skipReason
        )
        var newBlocks = 0
        for item in capture.observations {
            let contextId = contextId(for: item.context)
            let text = contentId(
                kind: "text", blocks: item.blocks ?? [], contextId: contextId, truncated: item.truncated,
                redactionCount: item.redactionCount, newBlocks: &newBlocks
            )
            let ax = contentId(
                kind: "ax", blocks: item.axBlocks ?? [], contextId: contextId, truncated: item.axTruncated,
                redactionCount: item.axRedactionCount, newBlocks: &newBlocks
            )
            observations[item.id] = ObservationRow(
                id: item.id, captureId: capture.id, wallTime: capture.wallTime, scope: item.scope, contextId: contextId,
                displayId: item.displayId, windowId: item.windowId, isFocused: item.isFocused, ocrState: item.ocrState,
                textContentId: text, axContentId: ax, axState: item.axState, axFocus: item.axFocus, frame: item.frame,
                zOrder: item.zOrder, layer: item.layer, visibleFraction: item.visibleFraction, rawRef: item.rawRef,
                redactionVersion: item.redactionVersion, image: .none
            )
        }
        return .written(observations: capture.observations.count, newBlocks: newBlocks)
    }

    /// 没有声明做过本地 L4 检测的内容按 L4 保存（与主数据库相同）。
    private static let unchecked = PrivacyVerdict(level: .cloudProhibited, basis: .cloudCheck(version: "unchecked"))

    private mutating func contextId(for context: ContextWrite) -> Int64 {
        let key = [context.appName, context.bundleId, context.windowTitle].map { $0 ?? "\u{0}" }.joined(separator: "\u{1F}")
        if let existing = contextKeys[key] { return existing }
        let title = context.windowTitle == nil ? nil : (context.cloudCheck == nil ? Self.unchecked : context.titlePrivacy)
        let id = nextSequence()
        contexts[id] = ContextRow(
            id: id, appName: context.appName, bundleId: context.bundleId, windowTitle: context.windowTitle,
            appLevel: context.appPrivacy?.level, appBasis: context.appPrivacy?.basis, titleLevel: title?.level, titleBasis: title?.basis
        )
        contextKeys[key] = id
        return id
    }

    /// 逐块去重：同一个上下文里同样的文字、位置与角色是同一个块；同样的一串块是同一份内容。
    private mutating func contentId(
        kind: String, blocks writes: [BlockWrite], contextId: Int64, truncated: Bool, redactionCount: Int, newBlocks: inout Int
    ) -> Int64? {
        guard !writes.isEmpty else { return nil }
        var ids: [Int64] = []
        for write in writes {
            let box = write.box.map { "\($0.x),\($0.y),\($0.width),\($0.height)" } ?? ""
            let key = [String(contextId), write.kind, write.text, box, write.role ?? ""].joined(separator: "\u{1F}")
            if let existing = blockKeys[key] {
                ids.append(existing)
                continue
            }
            let privacy = write.cloudCheck == nil ? Self.unchecked : write.privacy
            let id = nextSequence()
            blocks[id] = BlockRow(
                id: id, contextId: contextId, key: key, kind: write.kind, text: write.text, box: write.box,
                // 主数据库按百分数存置信度。
                confidence: write.confidence.map { Float(Int(($0 * 100).rounded())) / 100 },
                level: privacy?.level, basis: privacy?.basis, role: write.role, terms: Self.terms(write.text)
            )
            blockKeys[key] = id
            ids.append(id)
            newBlocks += 1
        }
        let contentKey = ([String(contextId), kind] + ids.map(String.init)).joined(separator: ",")
        if let existing = contentKeys[contentKey] { return existing }
        let id = nextSequence()
        contents[id] = ContentRow(id: id, contextId: contextId, kind: kind, blockIds: ids, truncated: truncated, redactionCount: redactionCount)
        contentKeys[contentKey] = id
        return id
    }

    public func isErased(_ time: Date) -> Bool {
        tombstones.contains { $0.start <= time && $0.end >= time }
    }

    func overlapsTombstone(from start: Date, to end: Date) -> Bool {
        tombstones.contains { $0.start <= end && $0.end >= start }
    }

    // MARK: - 图像（AmaiDatabase+Images / +ImageLifecycle）

    public mutating func attachImage(_ image: CGImage, to observationId: String) throws {
        guard observations[observationId] != nil else { throw FixtureError.observationMissing(observationId) }
        guard let data = ImageCodec.heic(image) ?? ImageCodec.jpeg(image) else { throw FixtureError.encodingFailed }
        observations[observationId]?.image = .stored(data)
    }

    public mutating func markImageWithheld(observationId: String, reason: ImageWithheldReason) throws {
        guard observations[observationId] != nil else { throw FixtureError.observationMissing(observationId) }
        observations[observationId]?.image = .withheld
    }

    /// 早于 `cutoff` 的图像过期：只删图像，文字留着。
    @discardableResult
    public mutating func purgeImages(olderThan cutoff: Date) -> Int {
        var purged = 0
        for (id, row) in observations where row.hasStoredImage && row.wallTime < cutoff {
            observations[id]?.image = .expired
            purged += 1
        }
        return purged
    }

    /// 用户本人看到的图像：不涂黑，按需缩小。
    func observationImage(id: String, maxHeight: Int?) throws -> ObservationImage? {
        guard let row = observations[id], let context = contexts[row.contextId] else { return nil }
        switch row.image {
        case .none: return .unavailable(.none)
        case .withheld: return .unavailable(.withheld)
        case .expired: return .unavailable(.expired)
        case .stored(let data):
            guard var image = ImageCodec.decode(data) else { return .unavailable(.unreadable) }
            if let maxHeight {
                guard let scaled = ImageCodec.downscaled(image, maxHeight: maxHeight) else { throw ImageStoreError.scalingFailed }
                image = scaled
            }
            var disclosure = Disclosure.nothing
            if context.hasApp { disclosure.include(context.appLevel) }
            if context.windowTitle != nil { disclosure.include(context.titleLevel) }
            for block in blockRows(of: row.textContentId) { disclosure.include(block.level) }
            return .image(image, masked: 0, disclosure: disclosure)
        }
    }

    /// 这段时间里保存了图像的感知数据：有焦点窗口的画面时只取它们，均匀抽取至多 `limit` 条。
    func observationFrames(from: Date, to: Date, limit: Int) -> [ObservationFrame] {
        guard limit > 0, to >= from else { return [] }
        let frames = observations.values
            .filter { $0.hasStoredImage && $0.wallTime >= from && $0.wallTime <= to }
            .sorted { ($0.wallTime, $0.id) < ($1.wallTime, $1.id) }
            .map { row in
                let context = contexts[row.contextId]
                return ObservationFrame(
                    id: row.id, time: row.wallTime, appName: context?.appName, windowTitle: context?.windowTitle, isFocused: row.isFocused
                )
            }
        let focused = frames.filter(\.isFocused)
        return Self.evenlySampled(focused.isEmpty ? frames : focused, limit: limit)
    }

    static func evenlySampled<T>(_ items: [T], limit: Int) -> [T] {
        guard items.count > limit else { return items }
        if limit == 1 { return [items[items.count / 2]] }
        let step = Double(items.count - 1) / Double(limit - 1)
        return (0..<limit).map { items[Int((Double($0) * step).rounded())] }
    }

    // MARK: - 读取感知数据（AmaiDatabase+Observations）

    func blockRows(of contentId: Int64?) -> [BlockRow] {
        guard let contentId, let content = contents[contentId] else { return [] }
        return content.blockIds.compactMap { blocks[$0] }
    }

    static func observationBlock(_ row: BlockRow) -> ObservationBlock {
        .restored(
            id: row.id, kind: row.kind, text: row.text, box: row.box, confidence: row.confidence,
            privacyLevel: row.level, privacyBasis: row.basis, role: row.role
        )
    }

    public func observation(id: String) -> ObservationDetail? {
        guard let row = observations[id], let context = contexts[row.contextId], let capture = captures[row.captureId] else { return nil }
        let text = blockRows(of: row.textContentId).map(Self.observationBlock)
        let ax = blockRows(of: row.axContentId).map(Self.observationBlock)
        var disclosure = Disclosure.nothing
        for block in text + ax { disclosure.include(block.privacyLevel) }
        if context.hasApp { disclosure.include(context.appLevel) }
        if context.windowTitle != nil { disclosure.include(context.titleLevel) }
        let textContent = row.textContentId.flatMap { contents[$0] }
        let axContent = row.axContentId.flatMap { contents[$0] }
        var focus: ObservationFocus?
        if let role = row.axFocus?.role {
            if let ordinal = row.axFocus?.blockOrdinal {
                focus = ObservationFocus(role: role, blockId: ax.indices.contains(ordinal) ? ax[ordinal].id : nil, isEmpty: false)
            } else {
                focus = ObservationFocus(role: role, blockId: nil, isEmpty: true)
            }
        }
        return .restored(
            id: row.id, captureId: row.captureId, wallTime: row.wallTime, triggerKind: capture.triggerKind,
            idleSeconds: capture.idleSeconds, keyIdleSeconds: capture.keyIdleSeconds, axFocus: focus, scope: row.scope,
            displayId: row.displayId, windowId: row.windowId, appName: context.appName, bundleId: context.bundleId,
            windowTitle: context.windowTitle, appPrivacyLevel: context.appLevel,
            titlePrivacyLevel: context.windowTitle == nil ? nil : context.titleLevel, isFocused: row.isFocused,
            ocrState: row.ocrState, blocks: text, axState: row.axState, axBlocks: ax, axTruncated: axContent?.truncated ?? false,
            frame: row.frame, zOrder: row.zOrder, layer: row.layer, visibleFraction: row.visibleFraction, isPartial: false,
            redactionCount: textContent?.redactionCount ?? 0, truncated: textContent?.truncated ?? false, rawRef: row.rawRef,
            redactionVersion: row.redactionVersion, disclosure: disclosure
        )
    }

    /// 同一份内容在同一个上下文里连续出现时合并成一条；相隔超过它就是两条。
    static let mergeGap: TimeInterval = 300

    public func searchObservations(_ query: ObservationQuery) -> [ObservationHit] {
        guard query.limit > 0 else { return [] }
        var phrases: [[String]] = []
        if let keywords = query.keywords?.trimmingCharacters(in: .whitespacesAndNewlines), !keywords.isEmpty {
            phrases = Self.queryPhrases(keywords)
            if phrases.isEmpty { return [] }
        }
        let needles = phrases.map { $0.count == 1 ? $0[0] : Self.joinedPhrase($0) }
        let matching = observations.values.filter { row in
            guard let context = contexts[row.contextId] else { return false }
            if let from = query.from, row.wallTime < from { return false }
            if let to = query.to, row.wallTime > to { return false }
            if !query.bundleIds.isEmpty, !(context.bundleId.map(query.bundleIds.contains) ?? false) { return false }
            if let name = query.appName, !name.isEmpty, !(context.appName?.localizedCaseInsensitiveContains(name) ?? false) { return false }
            if let title = query.windowTitle, !title.isEmpty, !(context.windowTitle?.localizedCaseInsensitiveContains(title) ?? false) {
                return false
            }
            if let trigger = query.triggerKind, !trigger.isEmpty, captures[row.captureId]?.triggerKind != trigger { return false }
            if !phrases.isEmpty {
                let terms = row.contentIds.flatMap { blockRows(of: $0) }.map(\.terms)
                let hit: ([String]) -> Bool = { phrase in terms.contains { Self.contains($0, phrase: phrase) } }
                if query.match == .all ? !phrases.allSatisfy(hit) : !phrases.contains(where: hit) { return false }
            }
            return true
        }

        struct GroupKey: Hashable {
            let content: Int64?
            let context: Int64
            let scope: String
        }
        struct Run {
            let representative: ObservationRow
            let first: Date
            let last: Date
            let count: Int
        }
        let groups = Dictionary(grouping: matching) { row in
            GroupKey(content: row.textContentId ?? row.axContentId.map { -$0 }, context: row.contextId, scope: row.scope)
        }
        var runs: [Run] = []
        for rows in groups.values {
            var current: [ObservationRow] = []
            func close() {
                guard let first = current.first, let last = current.last else { return }
                // 代表这一段的是最近的那一条（时间相同时取标识小的）。
                let representative = current.min { ($1.wallTime, $0.id) < ($0.wallTime, $1.id) } ?? last
                runs.append(Run(representative: representative, first: first.wallTime, last: last.wallTime, count: current.count))
            }
            for row in rows.sorted(by: { ($0.wallTime, $0.id) < ($1.wallTime, $1.id) }) {
                if let previous = current.last, row.wallTime.timeIntervalSince(previous.wallTime) > Self.mergeGap {
                    close()
                    current = []
                }
                current.append(row)
            }
            close()
        }
        runs.sort { ($0.last, $1.representative.id) > ($1.last, $0.representative.id) }
        return runs.dropFirst(max(0, query.offset)).prefix(query.limit).compactMap { run in
            let row = run.representative
            guard let context = contexts[row.contextId] else { return nil }
            let text = blockRows(of: row.textContentId)
            let ax = blockRows(of: row.axContentId)
            var disclosure = Disclosure.nothing
            for block in text + ax { disclosure.include(block.level) }
            if context.hasApp { disclosure.include(context.appLevel) }
            if context.windowTitle != nil { disclosure.include(context.titleLevel) }
            let visibleText = text.map(\.text), visibleAX = ax.map(\.text)
            let matchesText = needles.isEmpty || visibleText.contains { line in
                needles.contains { line.range(of: $0, options: [.caseInsensitive, .widthInsensitive]) != nil }
            }
            let excerpt = Self.excerpt(visibleText.isEmpty || !matchesText && !visibleAX.isEmpty ? visibleAX : visibleText, needles: needles)
            return .restored(
                id: row.id, firstSeen: run.first, lastSeen: run.last, count: run.count, scope: row.scope,
                appName: context.appName, bundleId: context.bundleId, windowTitle: context.windowTitle, excerpt: excerpt,
                visibleBytes: (text + ax).reduce(0) { $0 + $1.text.utf8.count }, isPartial: false, disclosure: disclosure
            )
        }
    }

    /// 内容块作为证据时显示的内容，与它最近出现的那条感知数据（AmaiDatabase+MemoryManagement.blockEvidence）。
    func blockEvidence(id: Int64) -> BlockEvidence? {
        guard let block = blocks[id] else { return nil }
        let containing = Set(contents.values.filter { $0.blockIds.contains(id) }.map(\.id))
        let latest = observations.values
            .filter { row in row.contentIds.contains { containing.contains($0) } }
            .max { $0.wallTime < $1.wallTime }
        let context = latest.flatMap { contexts[$0.contextId] }
        return .restored(
            blockId: block.id, text: block.text, privacyLevel: block.level, observationId: latest?.id, wallTime: latest?.wallTime,
            appName: context?.appName, windowTitle: context?.windowTitle
        )
    }

    // MARK: - 感知数据的隐私等级（AmaiDatabase+Lifecycle）

    mutating func setBlockPrivacy(ids: [Int64], level: PrivacyLevel?) {
        for id in ids where blocks[id] != nil {
            blocks[id]?.level = level
            blocks[id]?.basis = .user
        }
    }

    mutating func setContextPrivacy(observationId: String, field: ContextField, level: PrivacyLevel?) {
        guard let contextId = observations[observationId]?.contextId else { return }
        switch field {
        case .app:
            contexts[contextId]?.appLevel = level
            contexts[contextId]?.appBasis = .user
        case .title:
            contexts[contextId]?.titleLevel = level
            contexts[contextId]?.titleBasis = .user
        }
    }

    mutating func setObservationPrivacy(id: String, level: PrivacyLevel?) {
        guard let row = observations[id] else { return }
        setBlockPrivacy(ids: row.contentIds.flatMap { contents[$0]?.blockIds ?? [] }, level: level)
        contexts[row.contextId]?.appLevel = level
        contexts[row.contextId]?.appBasis = .user
        if contexts[row.contextId]?.windowTitle != nil {
            contexts[row.contextId]?.titleLevel = level
            contexts[row.contextId]?.titleBasis = .user
        }
    }

    // MARK: - 统计（AmaiDatabase+Lifecycle.statistics）

    public func statistics() -> StoreStatistics {
        var stats = StoreStatistics()
        stats.captures = captures.count
        stats.skippedCaptures = captures.values.filter { $0.skipReason != nil }.count
        stats.observations = observations.count
        stats.observationsWithText = observations.values.filter { $0.textContentId != nil }.count
        stats.observationsWithAX = observations.values.filter { $0.axContentId != nil }.count
        stats.contexts = contexts.count
        stats.contents = contents.count
        stats.axContents = contents.values.filter { $0.kind == "ax" }.count
        stats.blockReferences = contents.values.reduce(0) { $0 + $1.blockIds.count }
        stats.axBlockReferences = contents.values.filter { $0.kind == "ax" }.reduce(0) { $0 + $1.blockIds.count }
        let axBlocks = blocks.values.filter { $0.kind == "ax_node" }
        stats.axBlocks = axBlocks.count
        stats.axBlockBytes = Int64(axBlocks.reduce(0) { $0 + $1.text.utf8.count })
        stats.unclassifiedBlocks = blocks.values.filter { $0.level == nil }.count
        stats.blocks = blocks.count
        stats.blockBytes = Int64(blocks.values.reduce(0) { $0 + $1.text.utf8.count })
        for block in blocks.values {
            if let level = block.level, stats.blocksByLevel.indices.contains(level.rawValue) { stats.blocksByLevel[level.rawValue] += 1 }
        }
        stats.earliest = captures.values.map(\.wallTime).min()
        stats.latest = captures.values.map(\.wallTime).max()
        for row in observations.values {
            switch row.image {
            case .stored(let data):
                stats.observationsWithImage += 1
                stats.images += 1
                stats.imageBytes += Int64(data.count)
            case .withheld: stats.withheldImages += 1
            case .expired: stats.expiredImages += 1
            case .none: break
            }
        }
        // 没有数据库文件：用文字与图像的字节数代替"占用空间"，让这一行在预览里也看得到。
        stats.fileBytes = stats.blockBytes + stats.imageBytes
        return stats
    }

    // MARK: - 授权（AmaiDatabase+Access、AssistantAccess.syncAssistantGrants）

    private static func grantKey(_ principal: String, _ scope: String) -> String { principal + "\u{1F}" + scope }

    public func grants() -> [AccessGrant] {
        grantRows.values.sorted { ($0.principal, $0.scope) < ($1.principal, $1.scope) }
    }

    public mutating func setGrant(principal: AccessPrincipal, scope: AccessScope, maxLevel: PrivacyLevel, sensitiveConfirmed: Bool, allowsImages: Bool) throws {
        guard principal.isDownstream else {
            throw StoreError.invalidGrant("grants are for downstream agents; \(principal.identifier) does not take one")
        }
        if scope == .engine { throw StoreError.invalidGrant("the engine scope is reserved for Amai's own cloud engine") }
        if maxLevel > PrivacyLevel.maxDelegated {
            throw StoreError.invalidGrant("level \(maxLevel.rawValue) is never open to downstream agents")
        }
        if maxLevel > PrivacyLevel.defaultExternalCeiling, !sensitiveConfirmed {
            throw StoreError.invalidGrant("granting level \(maxLevel.rawValue) to a downstream agent needs explicit confirmation")
        }
        grantRows[Self.grantKey(principal.identifier, scope.storageValue)] = AccessGrant(
            principal: principal.identifier, scope: scope.storageValue, maxLevel: maxLevel,
            sensitiveConfirmed: sensitiveConfirmed, allowsImages: allowsImages
        )
    }

    /// 用户选了一个云端模型作为 Amai 的引擎时记下的授权（AmaiDatabase+Access.authorizeCloudEngine）。
    /// 它不属于下游 Agent：设置页把它列在"其他记录"里，不能编辑或撤销。
    public mutating func authorizeCloudEngine(_ name: String, allowsImages: Bool = false) {
        let principal = AccessPrincipal.cloudEngine(name).identifier
        grantRows[Self.grantKey(principal, AccessScope.engine.storageValue)] = AccessGrant(
            principal: principal, scope: AccessScope.engine.storageValue, maxLevel: .maxEngineReadable,
            sensitiveConfirmed: false, allowsImages: allowsImages
        )
    }

    mutating func removeGrant(principal: AccessPrincipal, scope: AccessScope) {
        grantRows[Self.grantKey(principal.identifier, scope.storageValue)] = nil
    }

    /// 让助手（主体 `assistant`）的授权与助手设置一致。
    public mutating func syncAssistantGrants(_ access: AssistantAccess) {
        let principal = AccessPrincipal.assistant.identifier
        let wanted = Set(access.ceilings.keys.map(\.storageValue))
        for (key, grant) in grantRows where grant.principal == principal && !wanted.contains(grant.scope) { grantRows[key] = nil }
        for (scope, level) in access.ceilings {
            grantRows[Self.grantKey(principal, scope.storageValue)] = AccessGrant(
                principal: principal, scope: scope.storageValue, maxLevel: level,
                sensitiveConfirmed: level > PrivacyLevel.defaultExternalCeiling, allowsImages: false
            )
        }
    }

    // MARK: - 检索词

    static func terms(_ texts: String?...) -> [String] {
        texts.compactMap { $0 }.flatMap(SearchTerms.indexTerms).map { $0.lowercased() }
    }

    static func queryPhrases(_ keywords: String) -> [[String]] {
        SearchTerms.queryPhrases(keywords).map { $0.map { $0.lowercased() } }
    }

    /// 与全文索引的短语匹配相同：短语里的词在检索词里相邻出现。单个汉字按前缀匹配（索引里汉字是两字一组）。
    static func contains(_ terms: [String], phrase: [String]) -> Bool {
        guard let head = phrase.first else { return false }
        if phrase.count == 1, head.count == 1, head.unicodeScalars.allSatisfy({ $0.value >= 0x2E80 }) {
            return terms.contains { $0.hasPrefix(head) }
        }
        guard terms.count >= phrase.count else { return false }
        for start in 0...(terms.count - phrase.count) where terms[start] == head {
            if phrase.indices.allSatisfy({ terms[start + $0] == phrase[$0] }) { return true }
        }
        return false
    }

    /// 关键词检索：是否命中（`.all` 全部短语 / `.any` 任一短语），以及粗略的相关程度（命中的词越多、文字越短越靠前）。
    /// 主数据库按 BM25 排序；这里只求顺序大致合理。
    static func relevance(_ terms: [String], phrases: [[String]], match: ObservationQuery.Match) -> Double? {
        let hits = phrases.filter { contains(terms, phrase: $0) }
        guard match == .all ? hits.count == phrases.count : !hits.isEmpty else { return nil }
        let occurrences = hits.reduce(0) { total, phrase in total + terms.filter { $0 == phrase[0] || phrase[0].count == 1 && $0.hasPrefix(phrase[0]) }.count }
        return Double(occurrences) / Double(max(1, terms.count)).squareRoot()
    }

    /// 相邻的 bigram 还原成原来的那段字，用来在原文里定位摘录。
    static func joinedPhrase(_ phrase: [String]) -> String {
        guard var result = phrase.first else { return "" }
        for term in phrase.dropFirst() { result += term.dropFirst(max(0, term.count - 1)) }
        return result
    }

    /// 由内容块拼出摘录：命中的那一块居中，前后各带相邻的块，总长有上限（AmaiDatabase.excerpt）。
    static func excerpt(_ lines: [String], needles: [String], limit: Int = 200) -> String {
        guard !lines.isEmpty else { return "" }
        var center = 0
        search: for needle in needles {
            for (index, line) in lines.enumerated() where line.range(of: needle, options: [.caseInsensitive, .widthInsensitive]) != nil {
                center = index
                break search
            }
        }
        var lower = center, upper = center
        var length = lines[center].count
        while length < limit, lower > 0 || upper < lines.count - 1 {
            if upper < lines.count - 1 {
                upper += 1
                length += lines[upper].count + 3
            }
            if length < limit, lower > 0, !needles.isEmpty {
                lower -= 1
                length += lines[lower].count + 3
            }
            if needles.isEmpty, upper == lines.count - 1 { break }
        }
        var result = lines[lower...upper].joined(separator: " ⏎ ")
        if result.count > limit {
            if let needle = needles.first(where: { result.range(of: $0, options: [.caseInsensitive, .widthInsensitive]) != nil }),
               let range = result.range(of: needle, options: [.caseInsensitive, .widthInsensitive]) {
                let start = result.index(range.lowerBound, offsetBy: -limit / 2, limitedBy: result.startIndex) ?? result.startIndex
                let end = result.index(start, offsetBy: limit, limitedBy: result.endIndex) ?? result.endIndex
                result = (start > result.startIndex ? "…" : "") + String(result[start..<end]) + (end < result.endIndex ? "…" : "")
            } else {
                result = String(result.prefix(limit)) + "…"
            }
        } else {
            if lower > 0 { result = "…" + result }
            if upper < lines.count - 1 { result += "…" }
        }
        return result
    }

    /// 新的标识：前缀加 8 位十六进制（与主数据库相同的样子）。
    static func newIdentifier(prefix: String, taken: (String) -> Bool) -> String {
        while true {
            let id = prefix + String(format: "%08x", UInt32.random(in: .min ... .max))
            if !taken(id) { return id }
        }
    }
}
