import AmaiCore
import AmaiMemoryUI
import AmaiModels
import CoreGraphics
import Foundation

/// 隔离预览（`--memory-preview <目录>`）的数据源：一份内存里的 `PreviewData`，经闭包接到主窗口与设置页。
///
/// 不打开 SQLite，不创建 `AmaiDatabase` 或任何索引；预览目录只用来放走查的输出与（预览模式下的）其他临时文件。
/// 启动时用 `PreviewSeed` 生成合成数据，在预览里做的修改（新建、编辑、删除、调整等级、删除时间段……）
/// 只在这次启动里有效，**退出后不保留**。
public actor PreviewFixture {
    private var data: PreviewData
    /// 解码、缩小之后的图像：界面会反复要同一张缩略图，每次都从 HEIC 解码太慢。有上限。
    private var images: [String: CGImage] = [:]
    private var imageOrder: [String] = []
    private static let imageCacheLimit = 48

    public init(_ data: PreviewData = PreviewData()) {
        self.data = data
    }

    /// 换上生成好的合成数据。
    public func replace(with data: PreviewData) {
        self.data = data
        images = [:]
        imageOrder = []
    }

    public func read<T: Sendable>(_ body: @Sendable (PreviewData) throws -> T) rethrows -> T {
        try body(data)
    }

    public func write<T: Sendable>(_ body: @Sendable (inout PreviewData) throws -> T) rethrows -> T {
        try body(&data)
    }

    func image(id: String, maxHeight: Int?) throws -> ObservationImage? {
        guard let row = data.observations[id] else { return nil }
        let key = "\(id)@\(maxHeight.map(String.init) ?? "full")"
        if row.hasStoredImage, let cached = images[key], let context = data.contexts[row.contextId] {
            var disclosure = Disclosure.nothing
            if context.hasApp { disclosure.include(context.appLevel) }
            if context.windowTitle != nil { disclosure.include(context.titleLevel) }
            for block in data.blockRows(of: row.textContentId) { disclosure.include(block.level) }
            return .image(cached, masked: 0, disclosure: disclosure)
        }
        let result = try data.observationImage(id: id, maxHeight: maxHeight)
        if case .image(let image, _, _) = result {
            images[key] = image
            imageOrder.append(key)
            if imageOrder.count > Self.imageCacheLimit { images[imageOrder.removeFirst()] = nil }
        }
        return result
    }

    // MARK: - 走查用

    public func observation(id: String) -> ObservationDetail? { data.observation(id: id) }

    public func memory(id: String) -> MemoryRecord? { data.memory(id: id) }

    public func syncAssistantGrants(_ access: AssistantAccess) { data.syncAssistantGrants(access) }

    public func statistics() -> StoreStatistics { data.statistics() }
}

// MARK: - 界面的数据源

extension PreviewFixture {
    /// 主窗口的记忆、活动与人物。界面以用户本人的身份读写；"识别人物"由 App 接上（预览里是不调用模型的替身）。
    /// 导出 Markdown 与 JSON 要读主数据库，预览里没有：报"数据库不可用"。
    public nonisolated func memoryManagementEnvironment(
        reservedExportDirectories: [URL] = [], openEvidence: (@MainActor @Sendable (EvidenceDestination) -> Void)? = nil
    ) -> MemoryManagementEnvironment {
        var env = MemoryManagementEnvironment.unavailable(.unusable, isPreview: false)
        env.searchMemories = { query in await self.read { $0.searchMemories(query) } }
        env.memory = { id in await self.read { $0.memory(id: id) } }
        env.createMemory = { write in try await self.write { try $0.createMemory(write, by: .user) } }
        env.updateMemory = { id, change in try await self.write { try $0.updateMemory(id: id, change, by: .user) } }
        env.confirmMemory = { id in try await self.write { try $0.confirmMemory(id: id) } }
        env.retireMemory = { id in try await self.write { try $0.retireMemory(id: id, by: .user) } }
        env.deleteMemory = { id in try await self.write { try $0.deleteMemory(id: id, by: .user) } }
        env.setMemoryPrivacy = { id, level in try await self.write { try $0.setUserPrivacy(of: .memory(id), level: level) } }
        env.memoryRevisions = { id in await self.read { $0.memoryRevisions(id: id) } }
        env.mergedMemories = { id in await self.read { $0.memoriesMerged(into: id) } }
        env.activities = { day in
            await self.read { data in
                var query = ActivityQuery()
                query.day = day
                query.limit = .max
                return data.searchActivities(query)
            }
        }
        env.activity = { id in await self.read { $0.activity(id: id) } }
        env.saveActivity = { write in try await self.write { try $0.upsertActivity(write, by: .user) } }
        env.deleteActivity = { id in try await self.write { try $0.deleteActivity(id: id, by: .user) } }
        env.setActivityPrivacy = { id, level in
            try await self.write { data in
                guard let id = PreviewData.canonicalId(id) else { throw StoreError.notFound(kind: "activity", id: id) }
                try data.setUserPrivacy(of: .activity(id), level: level)
            }
        }
        env.setActivityTopics = { id, categories in
            try await self.write { data in
                guard let id = PreviewData.canonicalId(id) else { throw StoreError.notFound(kind: "activity", id: id) }
                try data.setActivityTopics(id: id, categories: categories)
            }
        }
        env.notes = { scope in await self.read { $0.notes(scope: scope) } }
        env.createNote = { scope, body, level in
            try await self.write { try $0.createNote(scope: scope, body: body, privacy: PrivacyVerdict(level: level, basis: .user), by: .user) }
        }
        env.updateNote = { id, body in try await self.write { try $0.updateNote(id: id, body: body) } }
        env.deleteNote = { id in await self.write { $0.deleteNote(id: id) } }
        env.setNotePrivacy = { id, level in try await self.write { try $0.setNotePrivacy(id: id, level: level) } }
        env.evidence = { source in await self.read { $0.evidence(of: source) } }
        env.describeEvidence = { target in
            await self.read { data -> EvidenceDescription? in
                switch target {
                case .activity(let id):
                    return data.activity(id: id).map(EvidenceDescription.activity)
                case .observation(let id):
                    guard let detail = data.observation(id: id) else { return nil }
                    let lines = (detail.blocks.isEmpty ? detail.axBlocks : detail.blocks).prefix(3).map(\.text)
                    return .observation(ObservationEvidence(
                        id: detail.id, wallTime: detail.wallTime, appName: detail.appName ?? detail.bundleId,
                        windowTitle: detail.windowTitle, excerpt: lines.joined(separator: " · ")
                    ))
                case .block(let id):
                    return data.blockEvidence(id: id).map(EvidenceDescription.block)
                }
            }
        }
        env.openEvidence = openEvidence
        env.reservedExportDirectories = reservedExportDirectories
        env.searchActivities = { keywords in
            await self.read { data in
                var query = ActivityQuery()
                query.keywords = keywords
                query.limit = 100
                return data.searchActivities(query)
            }
        }
        env.frames = { _, from, to, limit in await self.read { $0.observationFrames(from: from, to: to, limit: limit) } }
        env.image = { id, maxHeight in try await self.image(id: id, maxHeight: maxHeight) }
        env.latestObservation = { from, to in
            await self.read { data in
                var query = ObservationQuery()
                query.from = from
                query.to = to
                query.limit = 1
                return data.searchObservations(query).first?.lastSeen
            }
        }
        env.people = peopleEnvironment()
        return env
    }

    nonisolated func peopleEnvironment() -> PeopleEnvironment {
        PeopleEnvironment(
            overview: { await self.read { $0.peopleOverview() } },
            person: { id in await self.read { $0.personRecord(resolving: id) } },
            memories: { id in await self.read { $0.memories(ofPerson: id) } },
            linkedPeople: { ids in await self.read { $0.peopleLinked(to: ids) } },
            links: { await self.read { $0.personLinks() } },
            sources: { id in await self.read { $0.personSources(id: id) } },
            revisions: { id in await self.read { $0.personRevisions(id: id) } },
            search: { keywords in await self.read { $0.searchPeople(keywords: keywords) } },
            merges: { statuses, person in await self.read { $0.personMerges(statuses: statuses, involving: person) } },
            mergedProfiles: { id in await self.read { $0.profilesMerged(into: id) } },
            create: { person, memories in try await self.write { try $0.createPerson(person, memories: memories, by: .user) } },
            update: { id, change in try await self.write { try $0.updatePerson(id: id, change, by: .user) } },
            delete: { id in try await self.write { try $0.deletePerson(id: id, by: .user) } },
            setPrivacy: { id, level in try await self.write { try $0.setPersonPrivacy(id: id, level: level) } },
            link: { person, memory in try await self.write { try $0.linkPersonMemory(personId: person, memoryId: memory, by: .user) } },
            unlink: { person, memory in try await self.write { try $0.unlinkPersonMemory(personId: person, memoryId: memory, by: .user) } },
            merge: { keeping, merging, proposal in
                try await self.write { try $0.mergePeople(keeping: keeping, merging: merging, by: .user, proposal: proposal) }
            },
            undoMerge: { id in try await self.write { try $0.undoPersonMerge(id: id) } },
            rejectMerge: { id in try await self.write { try $0.rejectPersonMerge(id: id) } }
        )
    }

    /// 主窗口"屏幕记录"页。删除时间段只删这份内存数据（预览里没有原始缓冲与助手的检索索引）。
    public nonisolated func observationBrowserEnvironment() -> ObservationBrowserEnvironment {
        ObservationBrowserEnvironment(
            search: { query in await self.read { $0.searchObservations(query) } },
            detail: { id in await self.read { $0.observation(id: id) } },
            setBlockPrivacy: { ids, level in await self.write { $0.setBlockPrivacy(ids: ids, level: level) } },
            setContextPrivacy: { id, field, level in await self.write { $0.setContextPrivacy(observationId: id, field: field, level: level) } },
            setObservationPrivacy: { id, level in await self.write { $0.setObservationPrivacy(id: id, level: level) } },
            erase: { from, to in await self.write { $0.erase(from: from, to: to).report } },
            // 删除前的预览：在一份拷贝上删一遍，原样不动。
            derivedImpact: { from, to in
                await self.read { data in
                    var copy = data
                    let erasure = copy.erase(from: from, to: to)
                    return ObservationEraseImpact(
                        removed: erasure.deletedActivities + erasure.deletedMemories,
                        retained: erasure.retainedActivities + erasure.retainedMemories,
                        removedPeople: erasure.deletedPeople
                    )
                }
            },
            image: { id, maxHeight in try await self.image(id: id, maxHeight: maxHeight) }
        )
    }

    /// 设置窗口"隐私"页：授权与统计来自这份数据，保留期限与引擎相关的设置由 App 传入。
    public nonisolated func privacySettingsEnvironment(
        loadTextRetentionDays: @escaping @Sendable () async throws -> Int?,
        saveTextRetentionDays: @escaping @Sendable (Int?) async throws -> Void,
        memoryEngine: @escaping @Sendable () async -> MemoryEngineKind?,
        loadCloudEngineImages: @escaping @Sendable () async throws -> Bool,
        saveCloudEngineImages: @escaping @Sendable (Bool) async throws -> Void
    ) -> PrivacySettingsEnvironment {
        PrivacySettingsEnvironment(
            grants: { await self.read { $0.grants() } },
            setGrant: { principal, scope, level, sensitiveConfirmed, allowsImages in
                try await self.write {
                    try $0.setGrant(
                        principal: principal, scope: scope, maxLevel: level, sensitiveConfirmed: sensitiveConfirmed, allowsImages: allowsImages
                    )
                }
            },
            removeGrant: { principal, scope in await self.write { $0.removeGrant(principal: principal, scope: scope) } },
            statistics: { await self.read { $0.statistics() } },
            loadTextRetentionDays: loadTextRetentionDays,
            saveTextRetentionDays: saveTextRetentionDays,
            memoryEngine: memoryEngine,
            loadCloudEngineImages: loadCloudEngineImages,
            saveCloudEngineImages: saveCloudEngineImages
        )
    }
}
