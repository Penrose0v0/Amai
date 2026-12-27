import enum AmaiCore.AccessPrincipal
import enum AmaiCore.PrivacyLevel
import AmaiHubClient
import AmaiModels
import AmaiMemoryUI
import Foundation

// 界面接口的协议实现：与 `.database(_:)` 一一对应，闭包换成 `HubReadPath` 的 RPC。界面代码不变。

extension ObservationBrowserEnvironment {
    /// "屏幕记录"页经 Hub 读写。`erase` 只删 Hub 一侧；设备上的原始缓冲与本机数据库由 App 接上（与进程内的 `eraseEverything` 一样）。
    public static func hub(_ hub: HubReadPath) -> ObservationBrowserEnvironment {
        ObservationBrowserEnvironment(
            search: { try await hub.searchObservations($0) },
            detail: { try await hub.observation(id: $0) },
            setBlockPrivacy: { ids, level in try await hub.setBlockPrivacy(ids: ids, level: level) },
            setContextPrivacy: { id, field, level in try await hub.setContextPrivacy(observationId: id, field: field, level: level) },
            setObservationPrivacy: { id, level in try await hub.setObservationPrivacy(id: id, level: level) },
            erase: { from, to in try await hub.eraseRange(from: from, to: to) },
            derivedImpact: { from, to in try await hub.previewErase(from: from, to: to) },
            image: { id, maxHeight in try await hub.image(observationId: id, maxHeight: maxHeight) }
        )
    }
}

extension PeopleEnvironment {
    /// 人物经 Hub 读写。`identify` 留空，由 App 接上（结论的文字在 App 里本地化）。
    public static func hub(_ hub: HubReadPath) -> PeopleEnvironment {
        PeopleEnvironment(
            overview: { try await hub.peopleOverview() },
            person: { try await hub.person(id: $0) },
            memories: { try await hub.memories(ofPerson: $0) },
            linkedPeople: { try await hub.people(linkedTo: $0) },
            links: { try await hub.personLinks() },
            sources: { try await hub.personSources(id: $0) },
            revisions: { try await hub.personRevisions(id: $0) },
            search: { keywords in
                var query = PersonQuery()
                query.keywords = keywords
                query.limit = 50
                return try await hub.searchPeople(query)
            },
            merges: { statuses, person in try await hub.personMerges(statuses: statuses, involving: person) },
            mergedProfiles: { try await hub.profilesMerged(into: $0) },
            create: { person, memories in try await hub.createPerson(person, memories: memories) },
            update: { id, change in try await hub.updatePerson(id: id, change) },
            delete: { try await hub.deletePerson(id: $0) },
            setPrivacy: { id, level in try await hub.setPersonPrivacy(id: id, level: level) },
            link: { person, memory in try await hub.linkPersonMemory(personId: person, memoryId: memory) },
            unlink: { person, memory in try await hub.unlinkPersonMemory(personId: person, memoryId: memory) },
            merge: { keeping, merging, proposal in try await hub.mergePeople(keeping: keeping, merging: merging, proposal: proposal) },
            undoMerge: { try await hub.undoPersonMerge(id: $0) },
            rejectMerge: { try await hub.rejectPersonMerge(id: $0) }
        )
    }
}

extension MemoryManagementEnvironment {
    /// 记忆页、活动页与导出经 Hub 读写。导出由 Hub 渲染、在这台设备上落盘（`HubMarkdownExport`、`HubJSONExport`）。
    /// `recordingStatus` 与 `openEvidence` 由 App 接上（采集状态是设备本机的；跳转是界面内部的）。
    public static func hub(
        _ hub: HubReadPath, isPreview: Bool, reservedExportDirectories: [URL] = [],
        openEvidence: (@MainActor @Sendable (EvidenceDestination) -> Void)? = nil
    ) -> MemoryManagementEnvironment {
        // 界面接口的逐字段构造器不是公开的：从"不可用"的实现出发，逐个换上协议实现（每个闭包都换掉）。
        var env = MemoryManagementEnvironment.unavailable(.unusable, isPreview: isPreview)
        env.searchMemories = { try await hub.searchMemories($0) }
        env.memory = { try await hub.memory(id: $0) }
        env.createMemory = { try await hub.createMemory($0) }
        env.updateMemory = { id, change in try await hub.updateMemory(id: id, change) }
        env.confirmMemory = { try await hub.confirmMemory(id: $0) }
        env.retireMemory = { try await hub.retireMemory(id: $0) }
        env.deleteMemory = { try await hub.deleteMemory(id: $0) }
        env.setMemoryPrivacy = { id, level in try await hub.setMemoryPrivacy(id: id, level: level) }
        env.memoryRevisions = { try await hub.memoryRevisions(id: $0) }
        env.mergedMemories = { try await hub.mergedMemories(into: $0) }
        env.activities = { try await hub.activities(day: $0) }
        env.activity = { try await hub.activity(id: $0) }
        env.saveActivity = { try await hub.saveActivity($0) }
        env.deleteActivity = { try await hub.deleteActivity(id: $0) }
        env.setActivityPrivacy = { id, level in try await hub.setActivityPrivacy(id: id, level: level) }
        env.setActivityTopics = { id, categories in try await hub.setActivityTopics(id: id, categories: categories) }
        env.notes = { try await hub.notes(scope: $0) }
        env.createNote = { scope, body, level in try await hub.createNote(scope: scope, body: body, level: level) }
        env.updateNote = { id, body in try await hub.updateNote(id: id, body: body) }
        env.deleteNote = { try await hub.deleteNote(id: $0) }
        env.setNotePrivacy = { id, level in try await hub.setNotePrivacy(id: id, level: level) }
        env.evidence = { try await hub.evidence(of: $0) }
        env.describeEvidence = { try await hub.describeEvidence($0) }
        env.openEvidence = openEvidence
        env.exportMarkdown = { directory, replacing in try await HubMarkdownExport(hub: hub, root: directory).run(replacing: replacing) }
        env.exportJSON = { directory in try await HubJSONExport(hub: hub).write(to: directory) }
        env.reservedExportDirectories = reservedExportDirectories
        env.now = { Date() }
        env.searchActivities = { keywords in
            var query = ActivityQuery()
            query.keywords = keywords
            query.limit = 100
            return try await hub.searchActivities(query)
        }
        env.frames = { activity, from, to, limit in try await hub.frames(activity: activity, from: from, to: to, limit: limit) }
        env.image = { id, maxHeight in try await hub.image(observationId: id, maxHeight: maxHeight) }
        env.latestObservation = { from, to in try await hub.latestObservation(from: from, to: to) }
        env.people = .hub(hub)
        return env
    }
}

extension HubReadPath {
    /// 有没有得到操控设备的授权。Hub 的版本还没有设备操控时当作没有。
    func hasDeviceGrants(_ principal: AccessPrincipal) async throws -> Bool {
        do {
            return try await client.deviceControl().grants.contains { $0.principal == principal.identifier }
        } catch let error as HubCallError where error.code == .unimplemented {
            return false
        }
    }
}

extension PrivacySettingsEnvironment {
    /// 授权、统计与保留期限（文字与画面）经 Hub；"是否允许把图像发给云端引擎"与定时备份是 Hub 的设置。
    /// `memoryEngine` 由 App 给出：名称要用 App 的本地化说法。
    ///
    /// `mcpTokens` 给出时，MCP 客户端（`external:mcp:<名称>`）的授权同时管理它的令牌（`HubMCPTokens`）：加授权时确保它有令牌文件，
    /// 撤销它的最后一条授权时吊销令牌、删掉文件。界面上的操作与开关关闭时相同。
    public static func hub(
        _ hub: HubReadPath, memoryEngine: @escaping @Sendable () async -> MemoryEngineKind? = { nil },
        mcpTokens: HubMCPTokens? = nil
    ) -> PrivacySettingsEnvironment {
        var env = PrivacySettingsEnvironment(
            grants: { try await hub.grants() },
            setGrant: { principal, scope, level, sensitiveConfirmed, allowsImages in
                // 先有令牌再写授权：令牌本身不带任何权限；反过来的话，中途失败会留下没有令牌的授权，别的设备会以为它属于自己。
                if let mcpTokens, let name = HubMCPTokens.clientName(of: principal) {
                    try await mcpTokens.ensureToken(for: name)
                }
                try await hub.setGrant(principal: principal, scope: scope, level: level, sensitiveConfirmed: sensitiveConfirmed, allowsImages: allowsImages)
            },
            removeGrant: { principal, scope in
                try await hub.removeGrant(principal: principal, scope: scope)
                guard let mcpTokens, let name = HubMCPTokens.clientName(of: principal) else { return }
                // 这个客户端没有任何授权了（设备操控另外授权）：它的令牌没有用处，吊销（立即生效）并删掉文件。
                if try await !hub.grants().contains(where: { $0.principal == principal.identifier }),
                   try await !hub.hasDeviceGrants(principal) {
                    try await mcpTokens.revokeTokens(for: name)
                }
            },
            statistics: { try await hub.statistics() },
            loadTextRetentionDays: {
                let retention = try await hub.retention()
                return retention.hasTextRetentionDays ? Int(retention.textRetentionDays) : nil
            },
            saveTextRetentionDays: { try await hub.setTextRetention(days: $0) },
            memoryEngine: memoryEngine,
            loadCloudEngineImages: { try await hub.settings().settings.cloudEngineImages },
            saveCloudEngineImages: { try await hub.setCloudEngineImages($0) }
        )
        env.imageRetention = {
            let retention = try await hub.retention()
            guard retention.storesImages else { return .notStored }
            return retention.hasImageRetentionDays ? .days(Int(retention.imageRetentionDays)) : .forever
        }
        if let mcpTokens {
            env.isOnAnotherDevice = { principal in
                guard let name = HubMCPTokens.clientName(of: principal) else { return false }
                return await (try? mcpTokens.isOnAnotherDevice(name)) ?? false
            }
        }
        // 定时备份是 Hub 才有的功能（v0.3.x 没有）：只在经 Hub 时提供。
        env.scheduledBackup = .init(
            load: { try await hub.scheduledBackup() },
            setEnabled: { try await hub.setScheduledBackup(enabled: $0) }
        )
        return env
    }
}
