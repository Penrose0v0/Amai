import AmaiCore
import AmaiModels
import SwiftUI

/// 设置里的"隐私"页：记忆生成引擎能处理什么、助手与外部 Agent 的访问授权、感知数据的保留期限、Hub 的定时备份、存储概况。
///
/// 两类主体分开呈现：
/// - **Amai 自己的记忆生成引擎**（本机模型，或用户选定的云端模型）：选定云端模型即构成授权，它处理除 L4 以外的全部内容。
///   这里只有一段只读的说明和"是否允许把图像发给云端引擎"的开关；引擎本身在模型设置里选择。
/// - **外部 Agent**（MCP 客户端等）：按范围授权。界面上要讲清楚的规则（由数据库保证，ADR-0015）：
///   等级不等于授权，没有授权记录就什么都读不到；上限最高 L2，L2 要经过单独的确认；
///   未分类、L3、L4 的内容不对它们开放；图像授权默认关闭。
/// - **内置助手**：与外部 Agent 同一套规则，授权在「助手」设置里修改，这里只读显示。
public struct PrivacySettingsView: View {
    @Bindable var model: PrivacySettingsModel
    @Environment(\.locale) private var locale

    public init(model: PrivacySettingsModel) {
        self.model = model
    }

    public var body: some View {
        Form {
            engineSection
            assistantSection
            grantsOverview
            ForEach(agents, id: \.self) { identifier in
                agentSection(identifier)
            }
            if !model.otherGrants.isEmpty { otherGrantsSection }
            retentionSection
            if model.scheduledBackup != nil { scheduledBackupSection }
            storageSection
        }
        .formStyle(.grouped)
        .task {
            if model.phase == .idle { await model.load() }
        }
        .sheet(isPresented: Binding(get: { model.draft != nil }, set: { if !$0 { model.cancelDraft() } })) {
            PrivacySettingsGrantEditor(model: model)
        }
        .confirmationDialog(
            "缩短感知文本的保留期限？",
            isPresented: Binding(
                get: { model.awaitingRetentionConfirmation }, set: { if !$0 { model.cancelRetentionConfirmation() } }
            ),
            titleVisibility: .visible
        ) {
            Button("保存并删除更早的文本", role: .destructive) { Task { await model.confirmRetention() } }
            Button("取消", role: .cancel) { model.cancelRetentionConfirmation() }
        } message: {
            Text("保存之后，早于 \(model.retentionDraft.days) 天的感知文本会被自动删除，删除后无法恢复。")
        }
    }

    // MARK: 记忆生成引擎

    /// 只读的说明加一个开关。引擎的选择不在这一页。
    private var engineSection: some View {
        Section {
            Text("Amai 用记忆生成引擎把感知数据整理成活动记录和记忆。引擎是本机模型，或者你在模型设置里选定的云端模型：选定云端模型，就表示允许它处理除 L4 以外的全部内容，包括未分类的内容。L4 的内容绝不会发送给云端模型。")
                .fixedSize(horizontal: false, vertical: true)
            if let engine = model.memoryEngine {
                LabeledContent("当前引擎", value: Self.engineName(engine))
            }
            switch model.cloudEngineImages {
            case .loading:
                ProgressView().controlSize(.small)
            case .failed(let error):
                Text("无法读取图像设置：\(error.message)")
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            case .loaded(let allowed):
                Toggle("允许把图像发给云端引擎", isOn: Binding(get: { allowed }, set: { value in
                    Task { await model.setCloudEngineImages(value) }
                }))
                if let error = model.cloudEngineImagesError {
                    Text(error)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } header: {
            Text("Amai 的记忆生成")
        } footer: {
            Text("图像默认不发给云端引擎，开启后生成记忆时可以附上脱敏后的屏幕画面。引擎使用本机模型时，内容不会离开这台 Mac。")
        }
    }

    // MARK: 内置助手

    /// 助手的授权：与外部 Agent 同一套规则，在「助手」设置里修改，这里只读显示。
    private var assistantSection: some View {
        Section {
            if case .loaded = model.phase {
                if model.assistantGrants.isEmpty {
                    Text("助手现在读不到任何记忆、活动或屏幕历史。")
                        .foregroundStyle(.secondary)
                }
                ForEach(model.assistantGrants, id: \.scope) { grant in
                    LabeledContent(GrantPresentation.scope(grant.scope).map(GrantPresentation.scopeName) ?? grant.scope) {
                        PrivacyLevelBadge(level: grant.maxLevel)
                    }
                }
                topicNote(model.assistantGrants)
            }
        } header: {
            Text("助手的访问授权")
        } footer: {
            Text("助手和外部 Agent 用同一套规则：只读得到授权范围里、不超过上限的内容，未分类、L3 和 L4 的内容读不到。在设置的「助手」里修改。")
        }
    }

    static func engineName(_ engine: MemoryEngineKind) -> String {
        switch engine {
        case .onDevice: String(localized: "本机模型")
        case .cloud(let name): String(localized: "云端模型 · \(name)")
        }
    }

    // MARK: 外部 Agent 的授权

    /// 有授权的外部 Agent，按授权表里的顺序。
    private var agents: [String] {
        var seen: [String] = []
        for grant in model.agentGrants where !seen.contains(grant.principal) { seen.append(grant.principal) }
        return seen
    }

    private var grantsOverview: some View {
        Section {
            Text("外部 Agent（MCP 客户端等）只有在这里有授权记录时才能读取数据，而且只能读到不超过上限的内容。等级不等于授权：一条数据标成 L1，只说明它最多可以开放到 L1。")
                .fixedSize(horizontal: false, vertical: true)
            switch model.phase {
            case .failed(let error):
                Label {
                    Text("无法读取授权：\(error.message)")
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.triangle")
                }
                .foregroundStyle(.orange)
                if error != .storeDisabled {
                    Button("重试") { Task { await model.load() } }
                }
            case .idle, .loading:
                ProgressView().controlSize(.small)
            case .loaded:
                if model.agentGrants.isEmpty {
                    Text("还没有任何授权：外部 Agent 现在读不到任何数据。")
                        .foregroundStyle(.secondary)
                }
                if let error = model.listError {
                    Text(error).foregroundStyle(.orange)
                }
                if let notice = model.listNotice {
                    Text(notice)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Button("添加授权…") { model.beginAdd() }
            }
        } header: {
            Text("外部 Agent 的访问授权")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                Text("上限最高是 L2，开放 L2 需要你单独确认。未分类、L3 和 L4 的内容不会开放给任何外部 Agent。")
                Text("活动记录和屏幕历史还受类别限制：内容涉及的每个类别都开放了，才读得到。类别由记忆模型在第一次读到之前判断；没有可用的模型时，没有判断过的内容只对开放了全部类别的 Agent 可见。")
            }
        }
    }

    private func agentSection(_ identifier: String) -> some View {
        let name = GrantPresentation.agentName(identifier)
        return Section {
            ForEach(model.agentGrants.filter { $0.principal == identifier }, id: \.scope) { grant in
                grantRow(grant)
            }
            topicNote(model.agentGrants.filter { $0.principal == identifier })
            Button("为这个 Agent 添加范围…") { model.beginAdd(principal: identifier) }
        } header: {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: "\(name.name) · \(name.kind)")
                Text(verbatim: identifier)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
    }

    @ViewBuilder
    private func topicNote(_ grants: [AccessGrant]) -> some View {
        if let note = GrantPresentation.topicNote(grants) {
            Text(note.text)
                .font(.callout)
                .foregroundStyle(note.isWarning ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func grantRow(_ grant: AccessGrant) -> some View {
        let scope = GrantPresentation.scope(grant.scope)
        return LabeledContent {
            HStack(spacing: 8) {
                Button("修改") { model.beginEdit(grant) }
                    .disabled(scope == nil)
                Button("撤销") { Task { await model.revoke(grant) } }
                    .disabled(scope == nil)
                    .help("撤销之后，这个 Agent 在这个范围什么都读不到")
            }
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(scope.map(GrantPresentation.scopeName) ?? grant.scope)
                Text(Self.summary(grant))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// 授权表里不属于外部 Agent 的记录（例如用命令行为本机任务设的上限）。它们的含义不由这一页决定：只显示，不提供修改。
    private var otherGrantsSection: some View {
        Section {
            ForEach(Array(model.otherGrants.enumerated()), id: \.offset) { _, grant in
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: "\(grant.principal) · \(GrantPresentation.scope(grant.scope).map(GrantPresentation.scopeName) ?? grant.scope)")
                    Text(String(localized: "上限 \(PrivacyLabels.name(grant.maxLevel))"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("其他记录")
        } footer: {
            Text("这些记录不属于外部 Agent 或助手，在这里只能查看。")
        }
    }

    /// 一条授权的摘要：等级上限、是否确认过开放 L2、是否允许图像。
    static func summary(_ grant: AccessGrant) -> String {
        var parts = [String(localized: "上限 \(PrivacyLabels.name(grant.maxLevel))")]
        if grant.sensitiveConfirmed { parts.append(String(localized: "已确认开放 L2")) }
        // 图像授权只对感知数据有意义。
        if grant.scope == AccessScope.observation.storageValue {
            parts.append(grant.allowsImages ? String(localized: "允许图像") : String(localized: "不含图像"))
        }
        return parts.joined(separator: " · ")
    }

    // MARK: 保留期限

    private var retentionSection: some View {
        Section {
            switch model.retention {
            case .loading:
                ProgressView().controlSize(.small)
            case .failed(let error):
                Text("无法读取保留期限：\(error.message)")
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            case .loaded:
                Picker("感知文本", selection: $model.retentionDraft.keepsForever) {
                    Text("永久保留").tag(true)
                    Text("只保留一段时间").tag(false)
                }
                if !model.retentionDraft.keepsForever {
                    LabeledContent("保留天数") {
                        HStack(spacing: 6) {
                            TextField("保留天数", value: $model.retentionDraft.days, format: .number)
                                .labelsHidden()
                                .multilineTextAlignment(.trailing)
                                .frame(width: 70)
                            Stepper("保留天数", value: $model.retentionDraft.days, in: 1...3650)
                                .labelsHidden()
                            Text("天")
                        }
                    }
                }
                if let error = model.retentionError {
                    Text(error)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if model.retentionIsDirty {
                    HStack {
                        Spacer()
                        Button("还原") { model.resetRetentionDraft() }
                        Button("保存") { Task { await model.saveRetention() } }
                            .disabled(model.isSavingRetention)
                    }
                }
            }
            // 屏幕画面的期限保存在配置文件里：这里只读展示，不放能点却不起作用的控件。
            if let retention = model.imageRetention {
                LabeledContent("图像") {
                    switch retention {
                    case .notStored: Text("不保存屏幕画面")
                    case .days(let days): Text("保留 \(days) 天")
                    case .forever: Text("一直保留")
                    }
                }
                .foregroundStyle(.secondary)
                .help("屏幕画面的保留期限在配置文件里修改（observations.imageRetentionDays），重新启动后生效。")
            }
        } header: {
            Text("保留期限")
        } footer: {
            Text("超过期限的感知文本会在后台自动删除，删除后无法恢复。文本与图像的期限分别设置。")
        }
    }

    // MARK: 定时备份

    /// Hub 的定时备份（只在经 Hub 时出现）。默认关闭；说明占用的空间，以及已删除的内容会留在备份里直到轮换。
    private var scheduledBackupSection: some View {
        Section {
            switch model.scheduledBackup {
            case .loading, nil:
                ProgressView().controlSize(.small)
            case .failed(let error):
                Text("无法读取备份设置：\(error.message)")
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            case .loaded(let backup):
                Toggle("定时备份", isOn: Binding(get: { backup.enabled }, set: { value in
                    Task { await model.setScheduledBackup(value) }
                }))
                .disabled(backup.directory.isEmpty)
                if backup.directory.isEmpty {
                    Text("Hub 没有配置备份目录，无法定时备份。")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    LabeledContent("保留", value: String(localized: "最近 \(backup.keep) 份 · 每 \(backup.intervalHours) 小时一份"))
                    LabeledContent("位置") {
                        Text(verbatim: backup.directory)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                            .help(backup.directory)
                    }
                }
                if let error = model.scheduledBackupError {
                    Text(error)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } header: {
            Text("定时备份")
        } footer: {
            Text(Self.scheduledBackupNote(databaseBytes: model.statistics?.fileBytes))
        }
    }

    /// 占用的空间与"已删除的内容留在备份里直到轮换"。知道数据库大小时给出现在的大小。
    static func scheduledBackupNote(databaseBytes: Int64?) -> String {
        if let bytes = databaseBytes {
            let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
            return String(localized: "每份备份是整个数据库的快照，约占一个数据库大小的空间（现在约 \(size)）；屏幕画面在同一块磁盘上以克隆方式保存，不额外占用空间。已删除的内容会留在较早的备份里，直到这些备份按份数轮换掉。关闭后不再生成新的备份，已有的备份保留。")
        }
        return String(localized: "每份备份是整个数据库的快照，约占一个数据库大小的空间；屏幕画面在同一块磁盘上以克隆方式保存，不额外占用空间。已删除的内容会留在较早的备份里，直到这些备份按份数轮换掉。关闭后不再生成新的备份，已有的备份保留。")
    }

    // MARK: 存储概况

    private var storageSection: some View {
        Section {
            if let stats = model.statistics {
                LabeledContent("感知数据", value: String(localized: "\(stats.observations) 条"))
                LabeledContent("内容块", value: String(localized: "\(stats.blocks) 个"))
                // 各等级的块数：统计里有几个等级就列几行（存储层加上 L4 之后这里自动多一行）。
                ForEach(stats.blocksByLevel.indices, id: \.self) { rawValue in
                    LabeledContent {
                        Text("\(stats.blocksByLevel[rawValue]) 个")
                    } label: {
                        PrivacyLevelBadge(rawValue: rawValue)
                    }
                }
                LabeledContent {
                    Text("\(stats.unclassifiedBlocks) 个")
                } label: {
                    PrivacyLevelBadge(rawValue: nil)
                }
                if let bytes = stats.fileBytes {
                    LabeledContent("数据库大小", value: ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
                }
                if let earliest = stats.earliest, let latest = stats.latest {
                    LabeledContent("时间跨度", value: Self.span(earliest, latest, locale: locale))
                }
                Button("刷新") { Task { await model.load() } }
            } else if case .failed(let error) = model.phase {
                Text(error.message)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ProgressView().controlSize(.small)
            }
        } header: {
            Text("存储概况")
        } footer: {
            Text(PrivacyLabels.unclassifiedNote)
        }
    }

    static func span(_ earliest: Date, _ latest: Date, locale: Locale) -> String {
        guard earliest < latest else {
            return earliest.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: locale))
        }
        return Date.IntervalFormatStyle(date: .abbreviated, time: .shortened, locale: locale).format(earliest..<latest)
    }
}

// MARK: - 新增 / 修改授权

/// 新增或修改一个外部 Agent 的授权。等级上限只到 L2；选 L2 时保存前要再确认一次。
struct PrivacySettingsGrantEditor: View {
    @Bindable var model: PrivacySettingsModel

    var body: some View {
        if let draft = model.draft {
            VStack(alignment: .leading, spacing: 0) {
                Form {
                    Section {
                        if draft.editing == nil {
                            Picker("类型", selection: binding(\.kind, draft)) {
                                Text("MCP 客户端").tag(GrantDraft.PrincipalKind.mcpClient)
                                Text("其他外部 Agent").tag(GrantDraft.PrincipalKind.otherExternal)
                            }
                            TextField("名称", text: binding(\.name, draft), prompt: Text(verbatim: draft.kind == .mcpClient ? "claude-desktop" : "agent-name"))
                        }
                        LabeledContent("标识") {
                            Text(verbatim: draft.principal?.identifier ?? "—")
                                .font(.callout.monospaced())
                                .textSelection(.enabled)
                        }
                        if draft.editing == nil {
                            Picker("范围", selection: binding(\.scope, draft)) {
                                ForEach(GrantPresentation.scopes, id: \.self) { scope in
                                    Text(GrantPresentation.scopeName(scope)).tag(scope)
                                }
                            }
                        } else {
                            LabeledContent("范围", value: GrantPresentation.scopeName(draft.scope))
                        }
                    } footer: {
                        if draft.editing == nil, draft.kind == .mcpClient {
                            Text("名称就是启动 amai-mcp 时 --client 后面的名字。名称对不上的客户端读不到任何数据。")
                        }
                    }

                    Section {
                        Picker("等级上限", selection: binding(\.maxLevel, draft)) {
                            ForEach(PrivacyLabels.grantable, id: \.self) { level in
                                Text(PrivacyLabels.name(level)).tag(level)
                            }
                        }
                        if draft.scope == .observation {
                            Toggle("允许读取图像", isOn: binding(\.allowsImages, draft))
                        }
                    } footer: {
                        VStack(alignment: .leading, spacing: 6) {
                            if draft.maxLevel.rawValue > PrivacyLabels.agentDefaultCeiling {
                                Text("L2 是高敏感内容，例如医疗信息、证件号、账户和薪资。保存时会再向你确认一次。")
                            } else {
                                Text("这个 Agent 能读到不超过上限的内容。")
                            }
                            Text("未分类、L3 和 L4 的内容不会开放给外部 Agent，所以上限最高只到 L2。")
                            if draft.scope == .observation {
                                Text("图像授权默认关闭。开启后，这个 Agent 可以读取脱敏后的屏幕画面。")
                            }
                        }
                    }

                    if case .memory(let topic) = draft.scope {
                        Section {
                            PrivacyTopicExamplesView(topics: [topic])
                        } header: {
                            Text("这个主题的等级示例")
                        }
                    }

                    if let error = model.draftError {
                        Section {
                            Label(error, systemImage: "exclamationmark.triangle")
                                .foregroundStyle(.orange)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .formStyle(.grouped)

                HStack {
                    if model.isSaving { ProgressView().controlSize(.small) }
                    Spacer()
                    Button("取消") { model.cancelDraft() }
                        .keyboardShortcut(.cancelAction)
                    Button("保存") { Task { await model.saveDraft() } }
                        .keyboardShortcut(.defaultAction)
                        .disabled(model.isSaving)
                }
                .padding(16)
            }
            .frame(width: 500, height: 600)
            .interactiveDismissDisabled(model.isSaving)
            .confirmationDialog(
                "允许这个外部 Agent 读取 L2 高敏感内容？",
                isPresented: Binding(
                    get: { model.awaitingSensitiveConfirmation }, set: { if !$0 { model.cancelSensitiveConfirmation() } }
                ),
                titleVisibility: .visible
            ) {
                Button("允许读取 L2", role: .destructive) { Task { await model.confirmSensitiveGrant() } }
                Button("取消", role: .cancel) { model.cancelSensitiveConfirmation() }
            } message: {
                Text(Self.sensitiveWarning(draft))
            }
        }
    }

    /// 把 L2 开放给外部 Agent 的后果，写在单独的确认里。
    static func sensitiveWarning(_ draft: GrantDraft) -> String {
        let identifier = draft.principal?.identifier ?? ""
        return String(localized: "\(identifier) 将能读取「\(GrantPresentation.scopeName(draft.scope))」里标为 L2 的内容，例如医疗信息、证件号、账户和薪资。它读到的内容会离开这台 Mac，发送给它背后的服务；发出去之后无法收回。")
    }

    private func binding<Value>(_ keyPath: WritableKeyPath<GrantDraft, Value>, _ draft: GrantDraft) -> Binding<Value> {
        Binding(get: { model.draft?[keyPath: keyPath] ?? draft[keyPath: keyPath] }, set: { value in
            model.updateDraft { $0[keyPath: keyPath] = value }
        })
    }
}
