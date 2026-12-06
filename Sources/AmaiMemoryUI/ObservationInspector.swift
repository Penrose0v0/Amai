import AmaiCore
import AmaiStore
import SwiftUI

/// 右侧的详情：按选中条目的读取状态显示详情、加载中、已不存在或出错。
struct ObservationInspector: View {
    @Bindable var model: ObservationBrowserModel

    var body: some View {
        InspectorScaffold(title: String(localized: "屏幕记录"), close: { Task { await model.select(nil) } }) {
            switch model.detail {
            case .none:
                EmptyView()
            case .loading:
                ProgressView().frame(maxWidth: .infinity).padding(.top, 40)
            case .missing:
                MemoryInspectorMessage(
                    symbol: "trash", title: String(localized: "这条屏幕记录已不存在"),
                    detail: String(localized: "它可能已被删除，或者超过了保留期限。")
                )
            case .failed(let error):
                MemoryInspectorMessage(
                    symbol: "exclamationmark.triangle", title: String(localized: "无法读取这条屏幕记录"), detail: error.message
                )
            case .loaded(let detail):
                ObservationDetailView(model: model, detail: detail)
                    .id(detail.id)
            }
        }
    }
}

/// 一条屏幕记录的全部内容：截图、应用与窗口、按阅读顺序排列的屏幕文字，以及它们各自的隐私等级。
///
/// 等级可以逐块调整、整条调整，应用与窗口标题分别调整；调整立即写入并记为用户设定。
/// 识别状态、辅助功能读到的文字、各种标识等技术细节收在最下面，默认不展开。
struct ObservationDetailView: View {
    @Bindable var model: ObservationBrowserModel
    let detail: ObservationDetail
    @Environment(\.locale) private var locale
    @State private var showsLegend = false
    @State private var showsTechnical = false

    private var busy: Bool { model.isApplyingPrivacy }

    var body: some View {
        // 与另外两页的详情同样的层次：这条记录本身在上；下面各节靠留白与小标题分开，只在第一层后面画一条线。
        VStack(alignment: .leading, spacing: 22) {
            VStack(alignment: .leading, spacing: 14) {
                ObservationScreenshot(load: model.imageLoader, observationId: detail.id)
                header
                notes
                Button("删除…", role: .destructive) { Task { await model.beginErase() } }
                    .help("删除这条屏幕记录所在的时间段")
                if let error = model.privacyError {
                    Label {
                        Text("等级没有修改：\(error.message)")
                    } icon: {
                        Image(systemName: "exclamationmark.triangle")
                    }
                    .font(.callout)
                    .foregroundStyle(.orange)
                }
            }
            Divider()
            blocks
            metadata
            technical
        }
    }

    // MARK: 标题与说明

    private var header: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 7) {
                AppIcon(bundleId: detail.bundleId, size: 20)
                Text(ScreenRecordText.appName(detail.appName, bundleId: detail.bundleId))
                    .font(.title3.weight(.semibold))
                    .lineLimit(2)
            }
            if let title = detail.windowTitle, !title.isEmpty {
                Text(title)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .textSelection(.enabled)
            }
            Text(detail.wallTime.formatted(Date.FormatStyle(date: .long, time: .standard, locale: locale)))
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
            if let hit = model.selectedHit, hit.count > 1 {
                Text("同样的内容在 \(ScreenRecordText.timeText(hit, locale: locale)) 之间出现了 \(hit.count) 次，这里显示的是最近的一次。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// 这一条有哪些需要用户知道的情况：没有文字的原因、脱敏、截断。
    @ViewBuilder
    private var notes: some View {
        let lines = Self.notes(for: detail)
        if !lines.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(lines, id: \.self) { line in
                    Text(line)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    static func notes(for detail: ObservationDetail) -> [String] {
        var lines: [String] = []
        if detail.blocks.isEmpty {
            if detail.scope == "app" {
                lines.append(String(localized: "这是一条应用切换记录：只记下了当时在前台的应用，没有屏幕文字。"))
            } else if detail.ocrState.hasPrefix("skipped") {
                lines.append(String(localized: "这一次跳过了文字识别，没有保存屏幕文字。"))
            } else if detail.ocrState == "deferred" {
                lines.append(String(localized: "文字识别推迟到了之后（省电或正在使用助手时）。画面还在原始缓冲里，稍后会补上文字。"))
            } else if detail.ocrState == "failed:frame-expired" {
                lines.append(String(localized: "推迟的文字识别没能补上：原始画面已超过保留期限。"))
            } else if detail.ocrState == "failed" || detail.ocrState.hasPrefix("failed:") {
                lines.append(String(localized: "这一次文字识别失败，没有保存屏幕文字。"))
            } else {
                lines.append(String(localized: "这一次的画面里没有识别出文字。"))
            }
        }
        if detail.redactionCount > 0 {
            lines.append(String(localized: "保存之前已经隐去 \(detail.redactionCount) 处密码、密钥等凭据。"))
        }
        if detail.truncated {
            lines.append(String(localized: "文字超出了存储上限，后面的部分没有保存。"))
        }
        return lines
    }

    // MARK: 屏幕文字

    private var blocks: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("屏幕文字（\(detail.blocks.count) 块）").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                Menu("整条设为") {
                    ForEach(PrivacyLabels.assignable, id: \.self) { level in
                        Button(PrivacyLabels.name(level)) {
                            Task { await model.setObservationLevel(level) }
                        }
                    }
                }
                .fixedSize()
                .disabled(busy)
                .help("把这一条的全部内容块、应用和窗口标题设为同一个等级")
            }
            // 用户必须知道的一件事：等级不是标在"这一次截图"上的。
            Text("内容块按「应用 + 窗口标题 + 位置」去重。调整一个块的等级，会作用于同一个应用、同一个窗口标题下这段文字的每一次出现，而不只是这一次截图。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("等级说明") { showsLegend = true }
                .buttonStyle(.link)
                .font(.caption)
                .popover(isPresented: $showsLegend, arrowEdge: .bottom) { PrivacyLevelLegend() }

            if detail.blocks.contains(where: { $0.privacyLevel == nil }) {
                // 未分类是常态，不是待办：只说明它意味着什么。
                Text(PrivacyLabels.unclassifiedNote)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !detail.blocks.isEmpty {
                // 一屏文字常有几十到上百块：按需创建。
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(detail.blocks) { block in
                        ObservationBlockRow(block: block, disabled: busy) { level in
                            Task { await model.setBlockLevel(block.id, to: level) }
                        }
                        Divider()
                    }
                }
            }
        }
    }

    // MARK: 应用与窗口

    private var metadata: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("窗口信息").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            VStack(spacing: 0) {
                metadataRow(
                    String(localized: "应用"),
                    value: ScreenRecordText.appName(detail.appName, bundleId: detail.bundleId),
                    level: detail.appPrivacyLevel, field: .app
                )
                if let title = detail.windowTitle {
                    Divider()
                    metadataRow(String(localized: "窗口标题"), value: title, level: detail.titlePrivacyLevel, field: .title)
                }
            }
            Text("「用了这个应用」和窗口标题各有自己的等级，都标在「应用 + 窗口标题」这一组上：调整只影响这个应用在这个窗口标题下的记录。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func metadataRow(_ label: String, value: String, level: PrivacyLevel?, field: AmaiDatabase.ContextField) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label)
                .foregroundStyle(.secondary)
                .frame(width: 64, alignment: .leading)
            Text(value)
                .lineLimit(3)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            PrivacyLevelMenu(level: level, disabled: busy) { level in
                Task { await model.setMetadataLevel(field, to: level) }
            }
        }
        .font(.callout)
        .padding(.vertical, 7)
    }

    // MARK: 技术细节

    /// 识别状态、辅助功能、标识等。排查问题与反馈时有用，平时不需要看，所以默认收起。
    private var technical: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) { showsTechnical.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .rotationEffect(.degrees(showsTechnical ? 90 : 0))
                    Text("技术细节").font(.subheadline.weight(.semibold))
                }
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if showsTechnical {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Self.technicalFacts(for: detail), id: \.label) { fact in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text(fact.label)
                                .foregroundStyle(.secondary)
                                .frame(width: 96, alignment: .leading)
                            Text(fact.value)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .font(.caption)
                    }
                }
                if !detail.axBlocks.isEmpty {
                    Text("辅助功能读到的文字（\(detail.axBlocks.count) 块）")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.top, 4)
                    Text("来自应用的界面结构，可能包括屏幕上看不到的部分。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(detail.axBlocks) { block in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(block.text)
                                    .font(.caption)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                if let role = block.role {
                                    Text(role)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.tertiary)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    struct TechnicalFact: Equatable {
        let label: String
        let value: String
    }

    /// 技术细节里的各项。值是存储里的原始写法（状态名、标识），不翻译：反馈问题时要能原样对上。
    static func technicalFacts(for detail: ObservationDetail) -> [TechnicalFact] {
        var facts = [
            TechnicalFact(label: String(localized: "记录标识"), value: detail.id),
            TechnicalFact(label: String(localized: "采集批次"), value: detail.captureId),
            TechnicalFact(label: String(localized: "触发方式"), value: detail.triggerKind),
            TechnicalFact(label: String(localized: "范围"), value: detail.scope + (detail.isFocused ? " · focused" : "")),
            TechnicalFact(label: String(localized: "文字识别"), value: detail.ocrState),
            TechnicalFact(label: String(localized: "辅助功能"), value: detail.axState + (detail.axTruncated ? " · truncated" : "")),
            TechnicalFact(label: String(localized: "脱敏规则版本"), value: String(detail.redactionVersion)),
        ]
        if !detail.blocks.isEmpty {
            let ids = detail.blocks.prefix(40).map { String($0.id) }.joined(separator: ", ")
            facts.append(TechnicalFact(
                label: String(localized: "内容块标识"), value: detail.blocks.count > 40 ? ids + " …" : ids
            ))
        }
        if let frame = detail.frame {
            facts.append(TechnicalFact(
                label: String(localized: "窗口范围"),
                value: "\(Int(frame.origin.x)), \(Int(frame.origin.y)) · \(Int(frame.width))×\(Int(frame.height))"
            ))
        }
        if let raw = detail.rawRef { facts.append(TechnicalFact(label: String(localized: "原始画面"), value: raw)) }
        return facts
    }
}

/// 一个内容块：文字、它的隐私等级与等级的由来，可以单独调整。
struct ObservationBlockRow: View {
    let block: ObservationBlock
    let disabled: Bool
    let onSelect: (PrivacyLevel) -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(block.text)
                .font(.callout)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .trailing, spacing: 2) {
                PrivacyLevelMenu(level: block.privacyLevel, disabled: disabled, onSelect: onSelect)
                if let basis = PrivacyLabels.basis(block.privacyBasis, level: block.privacyLevel) {
                    Text(basis)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .help(PrivacyLabels.classifyingModel(block.privacyBasis) ?? basis)
                }
            }
        }
        .padding(.vertical, 6)
    }
}

/// 一条屏幕记录的截图：读取中、图像、或没有图像的原因。点击放大。
struct ObservationScreenshot: View {
    let load: ScreenshotLoader?
    let observationId: String

    @State private var state = ScreenshotState.loading
    @State private var enlarged = false

    var body: some View {
        if let load {
            Group {
                switch state {
                case .loading:
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.primary.opacity(0.05))
                        .aspectRatio(16.0 / 10.0, contentMode: .fit)
                case .image(let image):
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color.primary.opacity(0.10)))
                        .onTapGesture { enlarged = true }
                        .help("点击放大")
                case .unavailable(let issue):
                    Label(issue.message, systemImage: issue.symbol)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .task(id: observationId) {
                state = .loading
                state = await ScreenshotCache.shared.load(observationId, maxHeight: 1440, with: load)
            }
            .sheet(isPresented: $enlarged) {
                if case .image(let image) = state {
                    EnlargedScreenshot(image: image) { enlarged = false }
                }
            }
        } else {
            // 没有图像来源（测试、数据不可用）：不假设有截图。
            Label("这里只显示识别出来的屏幕文字。", systemImage: "text.alignleft")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }
}
