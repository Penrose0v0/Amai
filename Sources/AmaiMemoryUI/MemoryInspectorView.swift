import AmaiCore
import AmaiModels
import SwiftUI

// 记忆的详情（右侧的 Inspector）。
//
// 从上到下分三层，越往下越次要：
// 1. 这条记忆本身：在哪个分类与小节、正文、两个常用的操作（编辑、确认）与"更多"里的撤下、删除，以及一行"它受不受你的保护"；
// 2. 它和什么有关：相关人物、证据；
// 3. 关于这条记录：隐私等级、来源日期、结构化字段、由来、更新时间，最后是历史版本（点开才读）。
// 各层之间靠留白分开，只在第一层后面画一条线。较长的解释放在悬停提示里，不占版面。

/// 右侧的详情：选中的那条记忆。
struct MemoryInspector: View {
    @Bindable var model: MemoryPageModel

    var body: some View {
        InspectorScaffold(title: String(localized: "记忆"), close: { Task { await model.select(nil) } }) {
            switch model.detail {
            case .none:
                EmptyView()
            case .loading:
                ProgressView().frame(maxWidth: .infinity).padding(.top, 40)
            case .missing:
                MemoryInspectorMessage(symbol: "trash", title: String(localized: "这条记忆已不存在"), detail: String(localized: "它可能刚被删除。"))
            case .failed(let error):
                MemoryInspectorMessage(symbol: "exclamationmark.triangle", title: String(localized: "无法读取这条记忆"), detail: error.message)
            case .loaded(let record):
                MemoryDetailView(model: model, record: record)
                    .id(record.id)
            }
        }
    }
}

struct MemoryInspectorMessage: View {
    let symbol: String
    let title: String
    let detail: String

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.title2)
                .foregroundStyle(.tertiary)
            Text(title).font(.headline)
            Text(detail)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 40)
    }
}

struct MemoryDetailView: View {
    @Bindable var model: MemoryPageModel
    let record: MemoryRecord
    @Environment(\.locale) private var locale

    private var editable: Bool { !model.isReadOnly && !model.isWorking }

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            core
            Divider()
            if model.peopleAvailable {
                RelatedPeopleSection(model: model, record: record)
            }
            EvidenceSection(phase: model.evidence, canOpen: model.canOpenEvidence) { model.open($0) }
            details
            history
        }
    }

    // MARK: 这条记忆本身

    private var core: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(MemoryEntryRow.location(record, locale: locale))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    if record.status != .active { TagChip(text: MemoryLabels.status(record.status)) }
                }
                Text(record.text)
                    .font(.title3)
                    .lineSpacing(4)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            actions
            MemoryActionMessage(error: model.actionError, notice: model.notice)
            protection
        }
    }

    /// 常用的两个操作直接放着；撤下与删除不常用、也更重，收在"更多"里。
    private var actions: some View {
        HStack(spacing: 8) {
            Button("编辑") { model.beginEdit() }
                .disabled(!editable || record.status != .active)
            Button("确认") { Task { await model.confirmSelected() } }
                .disabled(!editable || record.status != .active || record.confirmedAt != nil)
                .help("确认这条记忆是对的。确认过的记忆，Amai 不会自动改写、合并、撤下或删除。")
            Menu {
                Button("撤下") { Task { await model.retireSelected() } }
                    .disabled(record.status != .active)
                    .help("这条记忆不再有效：不再出现在记忆里，历史版本保留。")
                Divider()
                Button("删除…", role: .destructive) { Task { await model.requestDeleteSelected() } }
            } label: {
                Text("更多")
            }
            .fixedSize()
            .disabled(!editable)
            .help("撤下或删除这条记忆")
            if model.isWorking { ProgressView().controlSize(.small) }
            Spacer(minLength: 0)
        }
    }

    /// 一行：这条记忆受不受你的保护。完整的解释在悬停提示里。
    @ViewBuilder
    private var protection: some View {
        let reasons = MemoryLabels.protectionReasons(record)
        if reasons.isEmpty {
            Label {
                Text("由 Amai 整理，之后的整理可以改写、合并或撤下它。")
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "sparkles")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .help("你编辑或确认之后，它就受你的保护。")
        } else {
            Label {
                Text("受你的保护（\(reasons.joined(separator: String(localized: "、")))）")
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "lock.fill")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .help("Amai 不会自动改写、合并、撤下或删除它。")
        }
    }

    // MARK: 关于这条记录

    private var details: some View {
        InspectorSection(title: String(localized: "详细信息")) {
            VStack(alignment: .leading, spacing: 8) {
                DerivedPrivacyRow(level: record.privacyLevel, basis: record.privacyBasis, editable: editable) { level in
                    Task { await model.setLevel(level) }
                }
                if !record.sourceDays.isEmpty {
                    MemoryFactRow(label: String(localized: "来源日期")) {
                        Text(record.sourceDays.joined(separator: String(localized: "、")))
                            .textSelection(.enabled)
                    }
                }
                if !record.attributes.isEmpty {
                    MemoryFactRow(label: String(localized: "结构化字段")) {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(record.attributes.keys.sorted(), id: \.self) { key in
                                // 字段名与值是数据里的原样写法，不随界面语言变化。
                                Text(verbatim: "\(key): \(record.attributes[key] ?? "")").textSelection(.enabled)
                            }
                        }
                    }
                }
                MemoryFactRow(label: String(localized: "由来")) {
                    Text(MemoryLabels.origin(record.origin))
                }
                MemoryFactRow(label: String(localized: "更新于")) {
                    Text(record.updatedAt.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: locale)))
                }
            }
        }
    }

    @ViewBuilder
    private var history: some View {
        InspectorSection(title: String(localized: "历史版本")) {
            if model.revisions == .hidden {
                Button("查看历史版本") { Task { await model.showRevisions() } }
                    .buttonStyle(.link)
                    .font(.caption)
                    .help("每次修改都会留下修改前的版本，只有你能查看。")
            } else {
                Button("收起") { model.hideRevisions() }
                    .buttonStyle(.link)
                    .font(.caption)
            }
        } content: {
            switch model.revisions {
            case .hidden:
                EmptyView()
            case .loading:
                ProgressView().controlSize(.small)
            case .failed(let error):
                Text("历史版本没有读出来：\(error.message)")
                    .font(.callout)
                    .foregroundStyle(.orange)
            case .loaded(let revisions):
                if revisions.isEmpty {
                    Text("这条记忆还没有被修改过。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(Array(revisions.enumerated().reversed()), id: \.offset) { _, revision in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(revision.text)
                                    .font(.callout)
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                                Text(Self.revisionCaption(revision, locale: locale))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
            }
        }
    }

    /// "某时由谁替换掉的"：历史版本记下的是修改之前的内容，时间与写入者是把它替换掉的那次修改。
    static func revisionCaption(_ revision: MemoryRevision, locale: Locale) -> String {
        let time = revision.changedAt.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: locale))
        let author = MemoryLabels.origin(revision.changedBy)
        let section = revision.section ?? String(localized: "未分小节")
        return String(localized: "\(time) 被替换（\(author)）· 当时在「\(section)」· \(MemoryLabels.status(revision.status))")
    }
}

