import enum AmaiCore.PrivacyLevel
import AmaiMemoryMigration
import AmaiMemoryUI
import AmaiStore
import Foundation

// 界面接口的协议实现：与 `.database(_:)` 一一对应，闭包换成 `HostReadPath` 的 RPC。界面代码不变。

extension ObservationBrowserEnvironment {
    /// "屏幕记录"页经 Host 读写。`erase` 只删 Host 一侧；设备上的原始缓冲与本机数据库由 App 接上（与进程内的 `eraseEverything` 一样）。
    public static func host(_ host: HostReadPath) -> ObservationBrowserEnvironment {
        ObservationBrowserEnvironment(
            search: { try await host.searchObservations($0) },
            detail: { try await host.observation(id: $0) },
            setBlockPrivacy: { ids, level in try await host.setBlockPrivacy(ids: ids, level: level) },
            setContextPrivacy: { id, field, level in try await host.setContextPrivacy(observationId: id, field: field, level: level) },
            setObservationPrivacy: { id, level in try await host.setObservationPrivacy(id: id, level: level) },
            erase: { from, to in try await host.eraseRange(from: from, to: to) },
            derivedImpact: { from, to in try await host.previewErase(from: from, to: to) },
            image: { id, maxHeight in try await host.image(observationId: id, maxHeight: maxHeight) }
        )
    }
}

extension PeopleEnvironment {
    /// 人物经 Host 读写。`identify` 留空，由 App 接上（结论的文字在 App 里本地化）。
    public static func host(_ host: HostReadPath) -> PeopleEnvironment {
        PeopleEnvironment(
            overview: { try await host.peopleOverview() },
            person: { try await host.person(id: $0) },
            memories: { try await host.memories(ofPerson: $0) },
            linkedPeople: { try await host.people(linkedTo: $0) },
            links: { try await host.personLinks() },
            sources: { try await host.personSources(id: $0) },
            revisions: { try await host.personRevisions(id: $0) },
            search: { keywords in
                var query = PersonQuery()
                query.keywords = keywords
                query.limit = 50
                return try await host.searchPeople(query)
            },
            merges: { statuses, person in try await host.personMerges(statuses: statuses, involving: person) },
            mergedProfiles: { try await host.profilesMerged(into: $0) },
            create: { person, memories in try await host.createPerson(person, memories: memories) },
            update: { id, change in try await host.updatePerson(id: id, change) },
            delete: { try await host.deletePerson(id: $0) },
            setPrivacy: { id, level in try await host.setPersonPrivacy(id: id, level: level) },
            link: { person, memory in try await host.linkPersonMemory(personId: person, memoryId: memory) },
            unlink: { person, memory in try await host.unlinkPersonMemory(personId: person, memoryId: memory) },
            merge: { keeping, merging, proposal in try await host.mergePeople(keeping: keeping, merging: merging, proposal: proposal) },
            undoMerge: { try await host.undoPersonMerge(id: $0) },
            rejectMerge: { try await host.rejectPersonMerge(id: $0) }
        )
    }
}

extension MemoryManagementEnvironment {
    /// 记忆页、活动页与导出经 Host 读写。导出由 Host 渲染、在这台设备上落盘（`HostMarkdownExport`、`HostJSONExport`）。
    /// `recordingStatus` 与 `openEvidence` 由 App 接上（采集状态是设备本机的；跳转是界面内部的）。
    public static func host(
        _ host: HostReadPath, isPreview: Bool, reservedExportDirectories: [URL] = [],
        openEvidence: (@MainActor @Sendable (EvidenceDestination) -> Void)? = nil
    ) -> MemoryManagementEnvironment {
        // 界面接口的逐字段构造器不是公开的：从"不可用"的实现出发，逐个换上协议实现（每个闭包都换掉）。
        var env = MemoryManagementEnvironment.unavailable(.unusable, isPreview: isPreview)
        env.searchMemories = { try await host.searchMemories($0) }
        env.memory = { try await host.memory(id: $0) }
        env.createMemory = { try await host.createMemory($0) }
        env.updateMemory = { id, change in try await host.updateMemory(id: id, change) }
        env.confirmMemory = { try await host.confirmMemory(id: $0) }
        env.retireMemory = { try await host.retireMemory(id: $0) }
        env.deleteMemory = { try await host.deleteMemory(id: $0) }
        env.setMemoryPrivacy = { id, level in try await host.setMemoryPrivacy(id: id, level: level) }
        env.memoryRevisions = { try await host.memoryRevisions(id: $0) }
        env.mergedMemories = { try await host.mergedMemories(into: $0) }
        env.activities = { try await host.activities(day: $0) }
        env.activity = { try await host.activity(id: $0) }
        env.saveActivity = { try await host.saveActivity($0) }
        env.deleteActivity = { try await host.deleteActivity(id: $0) }
        env.setActivityPrivacy = { id, level in try await host.setActivityPrivacy(id: id, level: level) }
        env.notes = { try await host.notes(scope: $0) }
        env.createNote = { scope, body, level in try await host.createNote(scope: scope, body: body, level: level) }
        env.updateNote = { id, body in try await host.updateNote(id: id, body: body) }
        env.deleteNote = { try await host.deleteNote(id: $0) }
        env.setNotePrivacy = { id, level in try await host.setNotePrivacy(id: id, level: level) }
        env.evidence = { try await host.evidence(of: $0) }
        env.describeEvidence = { try await host.describeEvidence($0) }
        env.openEvidence = openEvidence
        env.exportMarkdown = { directory, replacing in try await HostMarkdownExport(host: host, root: directory).run(replacing: replacing) }
        env.exportJSON = { directory in try await HostJSONExport(host: host).write(to: directory) }
        env.reservedExportDirectories = reservedExportDirectories
        env.now = { Date() }
        env.searchActivities = { keywords in
            var query = ActivityQuery()
            query.keywords = keywords
            query.limit = 100
            return try await host.searchActivities(query)
        }
        env.frames = { from, to, limit in try await host.frames(from: from, to: to, limit: limit) }
        env.image = { id, maxHeight in try await host.image(observationId: id, maxHeight: maxHeight) }
        env.latestObservation = { from, to in try await host.latestObservation(from: from, to: to) }
        env.people = .host(host)
        return env
    }
}

extension PrivacySettingsEnvironment {
    /// 授权、统计与保留期限（文字与画面）经 Host；"是否允许把图像发给云端引擎"与定时备份是 Host 的设置。
    /// `memoryEngine` 由 App 给出：名称要用 App 的本地化说法。
    ///
    /// `mcpTokens` 给出时，MCP 客户端（`external:mcp:<名称>`）的授权同时管理它的令牌（`HostMCPTokens`）：加授权时确保它有令牌文件，
    /// 撤销它的最后一条授权时吊销令牌、删掉文件。界面上的操作与开关关闭时相同。
    public static func host(
        _ host: HostReadPath, memoryEngine: @escaping @Sendable () async -> MemoryEngineKind? = { nil },
        mcpTokens: HostMCPTokens? = nil
    ) -> PrivacySettingsEnvironment {
        var env = PrivacySettingsEnvironment(
            grants: { try await host.grants() },
            setGrant: { principal, scope, level, sensitiveConfirmed, allowsImages in
                try await host.setGrant(principal: principal, scope: scope, level: level, sensitiveConfirmed: sensitiveConfirmed, allowsImages: allowsImages)
                if let mcpTokens, let name = HostMCPTokens.clientName(of: principal) {
                    try await mcpTokens.ensureToken(for: name)
                }
            },
            removeGrant: { principal, scope in
                try await host.removeGrant(principal: principal, scope: scope)
                guard let mcpTokens, let name = HostMCPTokens.clientName(of: principal) else { return }
                // 这个客户端没有任何授权了：它的令牌没有用处，吊销（立即生效）并删掉文件。
                if try await !host.grants().contains(where: { $0.principal == principal.identifier }) {
                    try await mcpTokens.revokeTokens(for: name)
                }
            },
            statistics: { try await host.statistics() },
            loadTextRetentionDays: {
                let retention = try await host.retention()
                return retention.hasTextRetentionDays ? Int(retention.textRetentionDays) : nil
            },
            saveTextRetentionDays: { try await host.setTextRetention(days: $0) },
            memoryEngine: memoryEngine,
            loadCloudEngineImages: { try await host.settings().settings.cloudEngineImages },
            saveCloudEngineImages: { try await host.setCloudEngineImages($0) }
        )
        env.imageRetention = {
            let retention = try await host.retention()
            guard retention.storesImages else { return .notStored }
            return retention.hasImageRetentionDays ? .days(Int(retention.imageRetentionDays)) : .forever
        }
        // 定时备份是 Host 才有的功能（v0.3.x 没有）：只在经 Host 时提供。
        env.scheduledBackup = .init(
            load: { try await host.scheduledBackup() },
            setEnabled: { try await host.setScheduledBackup(enabled: $0) }
        )
        return env
    }
}
