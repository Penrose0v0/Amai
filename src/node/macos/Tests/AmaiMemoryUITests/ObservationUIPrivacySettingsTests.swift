import AmaiCore
import AmaiModels
import AmaiPreviewStore
import Foundation
import Testing
@testable import AmaiMemoryUI

private typealias Fixture = ObservationUIFixture

/// 直接在授权表里给 claude-desktop 写一条授权（相当于从前直接调用主数据库）。
private func grant(
    _ store: PreviewFixture, _ scope: AccessScope, _ level: PrivacyLevel, sensitiveConfirmed: Bool = false
) async throws {
    try await store.write {
        try $0.setGrant(
            principal: .external("mcp:claude-desktop"), scope: scope, maxLevel: level, sensitiveConfirmed: sensitiveConfirmed, allowsImages: false
        )
    }
}

@Suite("Privacy settings · grants")
@MainActor
struct ObservationUIGrantTests {
    private let client = AccessPrincipal.external("mcp:claude-desktop")

    // 授权在读取时的执行（没有授权读不到、只读得到上限以内的内容）由 Hub 负责，在 Hub 的测试里检查；这里只检查界面写下的授权。
    @Test("with no grants nothing is listed; adding one stores exactly that scope and level")
    func addGrant() async throws {
        let store = try await Fixture.seeded()
        let model = PrivacySettingsModel(env: Fixture.settingsEnvironment(store))
        await model.load()
        #expect(model.phase == .loaded)
        #expect(model.grants.isEmpty)

        model.beginAdd()
        let initial = try #require(model.draft)
        // 默认值：感知数据、上限 L1、不含图像。
        #expect(initial.scope == .observation)
        #expect(initial.maxLevel == .personal)
        #expect(!initial.allowsImages)
        model.updateDraft { $0.name = "claude-desktop" }
        #expect(model.draft?.principal == client)
        await model.saveDraft()

        #expect(model.draft == nil)
        #expect(model.draftError == nil)
        #expect(model.grants == [AccessGrant(principal: "external:mcp:claude-desktop", scope: "observation", maxLevel: .personal)])
        #expect(await store.read { $0.grants() } == model.grants)
        #expect(PrivacySettingsView.summary(model.grants[0]).contains(PrivacyLabels.name(.personal)))
    }

    @Test("granting L2 to an external principal needs its own confirmation; cancelling stores nothing")
    func sensitiveConfirmation() async throws {
        let store = try await Fixture.seeded()
        let model = PrivacySettingsModel(env: Fixture.settingsEnvironment(store))
        await model.load()
        model.beginAdd()
        model.updateDraft {
            $0.name = "claude-desktop"
            $0.maxLevel = .sensitive
        }

        await model.saveDraft()
        #expect(model.awaitingSensitiveConfirmation)
        #expect(model.draft != nil)
        #expect(await store.read { $0.grants() }.isEmpty)

        // 取消确认：没有写入。没有经过确认直接调用确认：也没有写入。
        model.cancelSensitiveConfirmation()
        await model.confirmSensitiveGrant()
        #expect(await store.read { $0.grants() }.isEmpty)

        // 等待确认时改了草稿：确认作废。
        await model.saveDraft()
        #expect(model.awaitingSensitiveConfirmation)
        model.updateDraft { $0.allowsImages = true }
        #expect(!model.awaitingSensitiveConfirmation)
        await model.confirmSensitiveGrant()
        #expect(await store.read { $0.grants() }.isEmpty)

        await model.saveDraft()
        await model.confirmSensitiveGrant()
        #expect(model.draft == nil)
        #expect(await store.read { $0.grants() } == [
            AccessGrant(principal: "external:mcp:claude-desktop", scope: "observation", maxLevel: .sensitive, sensitiveConfirmed: true, allowsImages: true),
        ])
        #expect(PrivacySettingsGrantEditor.sensitiveWarning(GrantDraft(editing: model.grants[0])).contains("external:mcp:claude-desktop"))
    }

    @Test("editing: lowering from L2 drops the confirmation; an already confirmed L2 grant is not asked again")
    func edit() async throws {
        let store = try await Fixture.seeded()
        try await grant(store, .observation, .sensitive, sensitiveConfirmed: true)
        let model = PrivacySettingsModel(env: Fixture.settingsEnvironment(store))
        await model.load()
        let grant = try #require(model.grants.first)

        // 只改图像：L2 已经确认过，不再询问。
        model.beginEdit(grant)
        #expect(model.draft?.maxLevel == .sensitive)
        #expect(model.draft?.principal == client)
        model.updateDraft { $0.allowsImages = true }
        await model.saveDraft()
        #expect(!model.awaitingSensitiveConfirmation)
        #expect(model.grants.first?.allowsImages == true)
        #expect(model.grants.first?.sensitiveConfirmed == true)

        // 降到 L1：额外授权随之取消。
        model.beginEdit(try #require(model.grants.first))
        model.updateDraft { $0.maxLevel = .personal }
        await model.saveDraft()
        #expect(model.grants == [
            AccessGrant(principal: "external:mcp:claude-desktop", scope: "observation", maxLevel: .personal, sensitiveConfirmed: false, allowsImages: true),
        ])

        // 再升回 L2：需要重新确认。
        model.beginEdit(try #require(model.grants.first))
        model.updateDraft { $0.maxLevel = .sensitive }
        await model.saveDraft()
        #expect(model.awaitingSensitiveConfirmation)
        #expect(model.grants.first?.maxLevel == .personal)
    }

    @Test("levels above L2 cannot be granted to an external agent: the database refuses and the editor shows why")
    func restrictedIsRefused() async throws {
        let store = try await Fixture.seeded()
        let model = PrivacySettingsModel(env: Fixture.settingsEnvironment(store))
        await model.load()
        // 界面的选项只到 L2：L3（以及存储层加上之后的 L4）不在其中。
        #expect(PrivacyLabels.grantable.map(\.rawValue) == [0, 1, 2])

        // 即使绕过界面把草稿设成 L3 并确认，后端也拒绝，界面给出原因、草稿保留。
        model.beginAdd()
        model.updateDraft {
            $0.name = "claude-desktop"
            $0.maxLevel = .restricted
        }
        await model.saveDraft()
        #expect(model.awaitingSensitiveConfirmation)
        await model.confirmSensitiveGrant()
        #expect(model.draft != nil)
        #expect(model.draftError == PrivacySettingsModel.message(
            for: StoreError.invalidGrant(""), level: .restricted, principal: client
        ))
        #expect(model.draftError?.contains("L2") == true)
        #expect(await store.read { $0.grants() }.isEmpty)
        #expect(!model.isSaving)
    }

    @Test("a backend refusal of an unconfirmed L2 grant is explained instead of being swallowed")
    func unconfirmedSensitiveIsRefused() async throws {
        let store = try await Fixture.seeded()
        var env = Fixture.settingsEnvironment(store)
        // 一个有缺陷的装配：把确认标记丢掉了。后端仍然拒绝，界面仍然要把拒绝呈现出来。
        env.setGrant = { principal, scope, level, _, images in
            try await store.write {
                try $0.setGrant(principal: principal, scope: scope, maxLevel: level, sensitiveConfirmed: false, allowsImages: images)
            }
        }
        let model = PrivacySettingsModel(env: env)
        await model.load()
        model.beginAdd()
        model.updateDraft {
            $0.name = "claude-desktop"
            $0.maxLevel = .sensitive
        }
        await model.saveDraft()
        await model.confirmSensitiveGrant()
        #expect(model.draftError == PrivacySettingsModel.message(
            for: StoreError.invalidGrant(""), level: .sensitive, principal: client
        ))
        #expect(model.draft != nil)
        #expect(await store.read { $0.grants() }.isEmpty)
    }

    // 撤销之后读取被拒绝由 Hub 执行（见 Hub 的测试）；这里检查授权确实从授权表里删掉了。
    @Test("revoking removes the grant from the grant table")
    func revoke() async throws {
        let store = try await Fixture.seeded()
        try await grant(store, .observation, .personal)
        try await grant(store, .memory("work"), .shareable)
        let model = PrivacySettingsModel(env: Fixture.settingsEnvironment(store))
        await model.load()
        #expect(model.grants.count == 2)

        await model.revoke(try #require(model.grants.first { $0.scope == "observation" }))
        #expect(model.grants.map(\.scope) == ["memory:work"])
        #expect(model.listError == nil)
        #expect(await store.read { $0.grants() }.map(\.scope) == ["memory:work"])
    }

    @Test("names are validated, pasted identifiers are normalised and duplicates are refused")
    func names() async throws {
        let store = try await Fixture.seeded()
        try await grant(store, .observation, .personal)
        let model = PrivacySettingsModel(env: Fixture.settingsEnvironment(store))
        await model.load()

        model.beginAdd()
        await model.saveDraft()
        #expect(model.draftError != nil)
        #expect(model.draft != nil)

        model.updateDraft { $0.name = "has space" }
        #expect(model.draft?.principal == nil)

        // 粘贴了完整的标识。
        model.updateDraft { $0.name = " external:mcp:claude-desktop " }
        #expect(model.draft?.principal == client)
        #expect(model.draftError == nil)
        // 这个主体在感知数据上已经有授权：新增会悄悄覆盖它，所以拒绝。
        await model.saveDraft()
        #expect(model.draftError != nil)
        #expect(await store.read { $0.grants() }.count == 1)

        model.updateDraft {
            $0.kind = .otherExternal
            $0.name = "model:cloud"
        }
        #expect(model.draft?.principal == .external("model:cloud"))
        model.cancelDraft()
        #expect(model.draft == nil)

        // 为已有的主体再加一个范围：默认选它还没有授权的第一个范围。
        model.beginAdd(principal: "external:mcp:claude-desktop")
        #expect(model.draft?.principal == client)
        #expect(model.draft?.scope == .activity)
    }

    @Test("grants for a memory topic are stored without images; the assistant is one of the agents, its predecessor's grants are not listed")
    func memoryScopeAndAssistant() async throws {
        let store = try await Fixture.seeded()
        try await store.write { data in
            for principal in [AssistantAccess.principal, .assistant] {
                try data.setGrant(principal: principal, scope: .memory("work"), maxLevel: .personal, sensitiveConfirmed: false, allowsImages: false)
            }
        }
        let model = PrivacySettingsModel(env: Fixture.settingsEnvironment(store))
        await model.load()
        model.beginAdd()
        model.updateDraft {
            $0.name = "claude-desktop"
            $0.scope = .memory("finance")
            // 图像授权只对感知数据有意义：其他范围不写入。
            $0.allowsImages = true
        }
        await model.saveDraft()
        #expect(model.agentGrants.map(\.principal) == ["external:mcp:amai-agent", "external:mcp:claude-desktop"])
        let grant = try #require(model.agentGrants.last)
        #expect(grant.scope == "memory:finance")
        #expect(!grant.allowsImages)
        #expect(model.otherGrants.isEmpty)
        // 助手的授权在这里也能撤销。
        await model.revoke(model.agentGrants[0])
        #expect(model.agentGrants.map(\.principal) == ["external:mcp:claude-desktop"])
    }

    @Test("the note on categories appears only when activity or screen history is open and a category is not")
    func topicNote() {
        func grants(_ scopes: [AccessScope]) -> [AccessGrant] {
            scopes.map { AccessGrant(principal: "external:mcp:x", scope: $0.storageValue, maxLevel: .personal) }
        }
        let all = MemoryCategory.topicNames.map { AccessScope.memory($0) }
        #expect(GrantPresentation.topicNote(grants(all + [.activity, .observation])) == nil)
        #expect(GrantPresentation.topicNote(grants([.memory("work")])) == nil)
        #expect(GrantPresentation.topicNote(grants([.observation]))?.isWarning == true)
        let partial = GrantPresentation.topicNote(grants([.activity] + all.dropLast()))
        #expect(partial?.isWarning == false)
        #expect(partial?.text.contains(MemoryCategory(rawValue: "finance")?.localizedName ?? "?") == true)
    }

    @Test("only external agents are managed here: other records in the grant table are listed but cannot be edited or revoked")
    func otherRecords() async throws {
        let store = try await Fixture.seeded()
        // 授权表里不属于外部 Agent 的记录：Amai 自己的云端引擎的授权。
        await store.write { $0.authorizeCloudEngine("summarizer") }
        try await grant(store, .observation, .personal)
        let model = PrivacySettingsModel(env: Fixture.settingsEnvironment(store))
        await model.load()
        #expect(model.agentGrants.map(\.principal) == ["external:mcp:claude-desktop"])
        #expect(model.otherGrants.map(\.principal) == ["engine:summarizer"])

        let other = try #require(model.otherGrants.first)
        model.beginEdit(other)
        #expect(model.draft == nil)
        await model.revoke(other)
        #expect(model.listError != nil)
        #expect(await store.read { $0.grants() }.count == 2)
    }

    @Test("the memory engine is described read-only; sending images to a cloud engine is off by default and saved when switched")
    func memoryEngine() async throws {
        let config = Fixture.RetentionStore()
        let model = PrivacySettingsModel(env: Fixture.settingsEnvironment(
            try await Fixture.seeded(), retention: config, engine: .cloud(name: "Example Cloud")
        ))
        await model.load()
        #expect(model.memoryEngine == .cloud(name: "Example Cloud"))
        #expect(model.cloudEngineImages == .loaded(allowed: false))
        // 引擎不走授权表：选定云端模型不会产生任何授权记录。
        #expect(model.grants.isEmpty)

        await model.setCloudEngineImages(true)
        #expect(model.cloudEngineImages == .loaded(allowed: true))
        #expect(config.engineImageSaves == [true])
        // 没有变化时不重复保存。
        await model.setCloudEngineImages(true)
        #expect(config.engineImageSaves == [true])

        // 保存失败：界面上的值不变，并给出原因。
        config.setFailing(true)
        await model.setCloudEngineImages(false)
        #expect(model.cloudEngineImages == .loaded(allowed: true))
        #expect(model.cloudEngineImagesError != nil)
        #expect(config.engineImages)

        // App 没有提供引擎信息时不显示引擎，只保留通用说明。
        let unknown = PrivacySettingsModel(env: Fixture.settingsEnvironment(try await Fixture.seeded()))
        await unknown.load()
        #expect(unknown.memoryEngine == nil)
    }

    @Test("scheduled backups appear only when the app provides them (through the Hub); the switch saves and keeps the value on failure")
    func scheduledBackup() async throws {
        // 开关 hostReadPath 关闭时（进程内的实现）没有定时备份：不显示这一段。
        let inProcess = PrivacySettingsModel(env: Fixture.settingsEnvironment(try await Fixture.seeded()))
        await inProcess.load()
        #expect(inProcess.scheduledBackup == nil)

        final class Saved: @unchecked Sendable {
            let lock = NSLock()
            var value = PrivacySettingsEnvironment.ScheduledBackup(enabled: false, keep: 7, intervalHours: 24, directory: "/backups")
            var saves: [Bool] = []
            var failing = false
        }
        struct SaveFailure: Error {}
        let saved = Saved()
        var env = Fixture.settingsEnvironment(try await Fixture.seeded())
        env.scheduledBackup = .init(
            load: { saved.lock.withLock { saved.value } },
            setEnabled: { enabled in
                try saved.lock.withLock {
                    if saved.failing { throw SaveFailure() }
                    saved.saves.append(enabled)
                    saved.value.enabled = enabled
                    return saved.value
                }
            }
        )
        let model = PrivacySettingsModel(env: env)
        #expect(model.scheduledBackup == .loading)
        await model.load()
        // 默认关闭。
        #expect(model.scheduledBackup == .loaded(.init(enabled: false, keep: 7, intervalHours: 24, directory: "/backups")))
        await model.setScheduledBackup(true)
        #expect(model.scheduledBackup == .loaded(.init(enabled: true, keep: 7, intervalHours: 24, directory: "/backups")))
        // 没有变化时不重复保存。
        await model.setScheduledBackup(true)
        #expect(saved.saves == [true])
        // 保存失败：界面上的值不变，并给出原因。
        saved.lock.withLock { saved.failing = true }
        await model.setScheduledBackup(false)
        #expect(model.scheduledBackup == .loaded(.init(enabled: true, keep: 7, intervalHours: 24, directory: "/backups")))
        #expect(model.scheduledBackupError != nil)
        // 说明里给出数据库的大小（知道时）。
        #expect(PrivacySettingsView.scheduledBackupNote(databaseBytes: 1_100_000_000) != PrivacySettingsView.scheduledBackupNote(databaseBytes: nil))
    }

    @Test("level names and explanations are defined for the integers 0–4 and for unclassified, independent of the stored enum")
    func levelLabels() {
        // L4 的名称与说明已经就位；`PrivacyLevel` 加上取值 4 之后，它会自动出现在调整等级的菜单里。
        let names = PrivacyLabels.knownLevels.map { PrivacyLabels.name(rawValue: $0) } + [PrivacyLabels.name(rawValue: nil)]
        #expect(Set(names).count == 6)
        #expect(names[4].hasPrefix("L4"))
        let audiences = PrivacyLabels.knownLevels.map { PrivacyLabels.audience(rawValue: $0) } + [PrivacyLabels.audience(rawValue: nil)]
        #expect(Set(audiences).count == 6)
        // 界面不认识的等级照实显示编号。
        #expect(PrivacyLabels.name(rawValue: 7) == "L7")
        // 可选的等级来自存储层的枚举：有几个就提供几个。
        #expect(PrivacyLabels.assignable == PrivacyLevel.allCases)
        for level in PrivacyLevel.allCases { #expect(PrivacyLabels.name(level) == PrivacyLabels.name(rawValue: level.rawValue)) }

        // 等级的由来：用户设定、由模型分类、本地规则分开显示；未分类且没有分类记录时不标注。
        let labels = [
            PrivacyLabels.basis(.user, level: .personal),
            PrivacyLabels.basis(.auto(version: "llm:some-model"), level: .personal),
            PrivacyLabels.basis(.auto(version: "rules-1"), level: .personal),
            PrivacyLabels.basis(.rule("seed"), level: .personal),
            PrivacyLabels.basis(.inherited, level: .personal),
        ]
        #expect(Set(labels.compactMap { $0 }).count == 5)
        #expect(PrivacyLabels.basis(nil, level: nil) == nil)
        #expect(PrivacyLabels.basis(.auto(version: "rules-1"), level: nil) == nil)
        #expect(PrivacyLabels.basis(.auto(version: "llm:some-model"), level: nil) != nil)
        #expect(PrivacyLabels.classifyingModel(.auto(version: "llm:some-model")) == "some-model")
        #expect(PrivacyLabels.classifyingModel(.auto(version: "rules-1")) == nil)
    }

    @Test("stored principals and scopes are parsed back; unknown ones are left alone")
    func presentation() {
        #expect(GrantPresentation.principal("external:mcp:claude-desktop") == .external("mcp:claude-desktop"))
        #expect(GrantPresentation.principal("device:consolidator") == .onDevice("consolidator"))
        #expect(GrantPresentation.principal("owner") == nil)
        #expect(GrantPresentation.principal("external:") == nil)
        #expect(GrantPresentation.scope("observation") == .observation)
        #expect(GrantPresentation.scope("activity") == .activity)
        #expect(GrantPresentation.scope("memory:work") == .memory("work"))
        #expect(GrantPresentation.scope("memory:") == nil)
        #expect(GrantPresentation.scope("something") == nil)
        #expect(GrantPresentation.agentName("external:mcp:claude-desktop").name == "claude-desktop")
        #expect(GrantPresentation.isAgent("external:mcp:claude-desktop"))
        #expect(!GrantPresentation.isAgent("device:consolidator"))
        #expect(GrantPresentation.scopes.count == 8)
        #expect(Set(GrantPresentation.scopes.map(GrantPresentation.scopeName)).count == 8)
    }
}

@Suite("Privacy settings · storage, retention and failures")
@MainActor
struct ObservationUISettingsStateTests {
    @Test("the storage overview reports counts per level and unclassified blocks")
    func statistics() async throws {
        let store = try await Fixture.seeded()
        let model = PrivacySettingsModel(env: Fixture.settingsEnvironment(store))
        await model.load()
        let stats = try #require(model.statistics)
        #expect(stats.observations == 9)
        // Xcode 三行 + 另一个窗口的一行 + Safari 两行 + Notes 两行 + Mail 一行 + Terminal 一行。
        #expect(stats.blocks == 10)
        #expect(stats.blocksByLevel == [2, 4, 2, 1, 0])
        #expect(stats.unclassifiedBlocks == 1)
        // 内存里没有数据库文件：占用空间按文字与图像的字节数计。
        #expect(stats.fileBytes == stats.blockBytes + stats.imageBytes)
    }

    @Test("an unusable database is shown as an error, while retention (kept in the config file) still works")
    func storeUnusable() async throws {
        let retention = Fixture.RetentionStore(30)
        let model = PrivacySettingsModel(env: Fixture.unavailableSettings(.unusable, retention: retention))
        await model.load()
        #expect(model.phase == .failed(.storeUnusable))
        #expect(model.grants.isEmpty)
        #expect(model.statistics == nil)
        #expect(model.retention == .loaded(days: 30))
        #expect(model.cloudEngineImages == .loaded(allowed: false))

        model.beginAdd()
        model.updateDraft { $0.name = "claude-desktop" }
        await model.saveDraft()
        #expect(model.draftError == ObservationUIError.storeUnusable.message)
        #expect(model.draft != nil)
    }

    @Test("a failed revoke is reported and the grant stays listed")
    func revokeFailure() async throws {
        let store = try await Fixture.seeded()
        try await grant(store, .observation, .personal)
        var env = Fixture.settingsEnvironment(store)
        env.removeGrant = { _, _ in throw ObservationUITestFailure() }
        let model = PrivacySettingsModel(env: env)
        await model.load()
        await model.revoke(model.grants[0])
        #expect(model.listError != nil)
        #expect(model.grants.count == 1)
    }

    @Test("text is kept forever by default; shortening the retention needs a confirmation, extending it does not")
    func retention() async throws {
        let retention = Fixture.RetentionStore(nil)
        let model = PrivacySettingsModel(env: Fixture.settingsEnvironment(try await Fixture.seeded(), retention: retention))
        await model.load()
        #expect(model.retention == .loaded(days: nil))
        #expect(model.retentionDraft.keepsForever)
        #expect(!model.retentionIsDirty)

        // 没有改动时保存：不写配置。
        await model.saveRetention()
        #expect(retention.saves.isEmpty)

        // 永久 → 30 天：会删除数据，先确认。
        model.retentionDraft = RetentionDraft(keepsForever: false, days: 30)
        #expect(model.retentionIsDirty)
        await model.saveRetention()
        #expect(model.awaitingRetentionConfirmation)
        #expect(retention.saves.isEmpty)
        model.cancelRetentionConfirmation()
        await model.confirmRetention()
        #expect(retention.saves.isEmpty)

        await model.saveRetention()
        await model.confirmRetention()
        #expect(retention.saves == [30])
        #expect(model.retention == .loaded(days: 30))
        #expect(!model.retentionIsDirty)

        // 30 → 90 天：不删除任何东西，直接保存。
        model.retentionDraft.days = 90
        await model.saveRetention()
        #expect(!model.awaitingRetentionConfirmation)
        #expect(retention.saves == [30, 90])

        // 90 → 7 天：再次确认。
        model.retentionDraft.days = 7
        await model.saveRetention()
        #expect(model.awaitingRetentionConfirmation)
        model.cancelRetentionConfirmation()
        model.resetRetentionDraft()
        #expect(model.retentionDraft == RetentionDraft(keepsForever: false, days: 90))

        // 回到永久保留：直接保存。
        model.retentionDraft.keepsForever = true
        await model.saveRetention()
        #expect(retention.saves == [30, 90, nil])
        #expect(retention.value == nil)
    }

    @Test("an invalid or unsaved retention is reported and the saved value is unchanged")
    func retentionErrors() async throws {
        let retention = Fixture.RetentionStore(60)
        let model = PrivacySettingsModel(env: Fixture.settingsEnvironment(try await Fixture.seeded(), retention: retention))
        await model.load()

        model.retentionDraft.days = 0
        await model.saveRetention()
        #expect(model.retentionError != nil)
        #expect(!model.awaitingRetentionConfirmation)
        #expect(retention.saves.isEmpty)

        retention.setFailing(true)
        model.retentionDraft.days = 120
        await model.saveRetention()
        #expect(model.retentionError != nil)
        #expect(model.retention == .loaded(days: 60))
        #expect(model.retentionIsDirty)
        #expect(!model.isSavingRetention)

        // 配置读不出来：显示错误，不显示成"永久保留"。
        let unreadable = PrivacySettingsModel(env: try await Fixture.seeded().privacySettingsEnvironment(
            loadTextRetentionDays: { throw ObservationUITestFailure() }, saveTextRetentionDays: { _ in }, memoryEngine: { nil },
            loadCloudEngineImages: { throw ObservationUITestFailure() }, saveCloudEngineImages: { _ in }
        ))
        await unreadable.load()
        #expect(unreadable.retention == .failed(.failed("ObservationUITestFailure")))
        // 读不出来的开关不显示成"关闭"。
        #expect(unreadable.cloudEngineImages == .failed(.failed("ObservationUITestFailure")))
        #expect(unreadable.phase == .loaded)
    }
}
