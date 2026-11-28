import AmaiCore
import AmaiStore
import SwiftUI

/// 右侧的详情栏：按选中条目的读取状态显示详情、加载中、已不存在或出错。
struct ObservationDetailPane: View {
    @Bindable var model: ObservationBrowserModel

    var body: some View {
        switch model.detail {
        case .none:
            ContentUnavailableView {
                Label("选择一条感知数据", systemImage: "text.viewfinder")
            } description: {
                Text("在左侧选择一条，查看它的全部内容块和隐私等级。")
            }
        case .loading:
            ProgressView()
        case .missing:
            ContentUnavailableView {
                Label("这条感知数据已不存在", systemImage: "trash")
            } description: {
                Text("它可能已被删除，或者超过了保留期限。")
            }
        case .failed(let error):
            ContentUnavailableView {
                Label("无法读取这条感知数据", systemImage: "exclamationmark.triangle")
            } description: {
                Text(error.message)
            }
        case .loaded(let detail):
            ObservationDetailView(model: model, detail: detail)
        }
    }
}

/// 一条感知数据的全部内容：窗口信息、按阅读顺序排列的内容块，以及它们各自的隐私等级。
///
/// 等级可以逐块调整、整条调整，应用与窗口标题分别调整；调整立即写入并记为用户设定。
struct ObservationDetailView: View {
    @Bindable var model: ObservationBrowserModel
    let detail: ObservationDetail
    @Environment(\.locale) private var locale
    @State private var showsLegend = false

    private var busy: Bool { model.isApplyingPrivacy }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                notes
                screenshotSlot
                if let error = model.privacyError {
                    Label {
                        Text("等级没有修改：\(error.message)")
                    } icon: {
                        Image(systemName: "exclamationmark.triangle")
                    }
                    .font(.callout)
                    .foregroundStyle(.orange)
                }
                metadata
                blocks
            }
            .padding(20)
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: 标题与说明

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(ObservationHitRow.appName(detail.appName, bundleId: detail.bundleId))
                    .font(.title2.bold())
                    .lineLimit(2)
                Spacer()
                Button("删除…", role: .destructive) { Task { await model.beginErase() } }
                    .help("删除这条感知数据所在的时间段")
            }
            if let title = detail.windowTitle, !title.isEmpty {
                Text(title)
                    .font(.headline)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .textSelection(.enabled)
            }
            Text(detail.wallTime.formatted(Date.FormatStyle(date: .long, time: .standard, locale: locale)))
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
            if let hit = model.selectedHit, hit.count > 1 {
                Text("同样的内容在 \(ObservationHitRow.timeText(hit, locale: locale)) 之间出现了 \(hit.count) 次，这里显示的是最近的一次。")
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

    /// 这条感知数据保存的截图（已永久脱敏）。点击放大。
    private var screenshotSlot: some View {
        ObservationScreenshot(load: model.imageLoader, observationId: detail.id)
    }

    // MARK: 窗口信息

    private var metadata: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("窗口信息").font(.headline)
            VStack(spacing: 0) {
                metadataRow(
                    String(localized: "应用"),
                    value: ObservationHitRow.appName(detail.appName, bundleId: detail.bundleId),
                    level: detail.appPrivacyLevel, field: .app
                )
                if let title = detail.windowTitle {
                    Divider()
                    metadataRow(String(localized: "窗口标题"), value: title, level: detail.titlePrivacyLevel, field: .title)
                }
            }
            .padding(.horizontal, 12)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
            Text("「用了这个应用」和窗口标题各有自己的等级，都标在「应用 + 窗口标题」这一组上：调整只影响这个应用在这个窗口标题下的记录。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func metadataRow(_ label: String, value: String, level: PrivacyLevel?, field: AmaiDatabase.ContextField) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label)
                .foregroundStyle(.secondary)
                .frame(width: 72, alignment: .leading)
            Text(value)
                .lineLimit(3)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            PrivacyLevelMenu(level: level, disabled: busy) { level in
                Task { await model.setMetadataLevel(field, to: level) }
            }
        }
        .padding(.vertical, 8)
    }

    // MARK: 内容块

    private var blocks: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("屏幕文字（\(detail.blocks.count) 块）").font(.headline)
                Spacer()
                Button("等级说明") { showsLegend = true }
                    .buttonStyle(.link)
                    .popover(isPresented: $showsLegend, arrowEdge: .bottom) { PrivacyLevelLegend() }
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
            Label {
                Text("内容块按「应用 + 窗口标题 + 位置」去重。调整一个块的等级，会作用于同一个应用、同一个窗口标题下这段文字的每一次出现，而不只是这一次截图。")
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "info.circle")
            }
            .font(.callout)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))

            if detail.blocks.contains(where: { $0.privacyLevel == nil }) {
                // 未分类是常态，不是待办：只说明它意味着什么。
                Text(PrivacyLabels.unclassifiedNote)
                    .font(.callout)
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
}

/// 一个内容块：文字、它的隐私等级与等级的由来，可以单独调整。
struct ObservationBlockRow: View {
    let block: ObservationBlock
    let disabled: Bool
    let onSelect: (PrivacyLevel) -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(block.text)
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

/// 一条感知数据的截图：读取中、图像、或没有图像的原因。
struct ObservationScreenshot: View {
    let load: (@Sendable (_ id: String, _ maxHeight: Int) async throws -> ObservationImage?)?
    let observationId: String

    private enum Phase {
        case loading
        case image(NSImage)
        case message(String)
    }

    @State private var phase = Phase.loading
    @State private var enlarged = false

    var body: some View {
        if load == nil {
            // 没有图像来源（测试、主数据库不可用）：不假设有截图。
            Label("这里只显示识别出来的屏幕文字。", systemImage: "photo")
                .font(.callout)
                .foregroundStyle(.secondary)
        } else {
            loaded
        }
    }

    private var loaded: some View {
        Group {
            switch phase {
            case .loading:
                ProgressView().controlSize(.small)
            case .image(let image):
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxHeight: 360, alignment: .leading)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
                    .onTapGesture { enlarged = true }
                    .help("点击放大")
            case .message(let text):
                Label(text, systemImage: "photo")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .task(id: observationId) { await reload() }
        .sheet(isPresented: $enlarged) {
            VStack {
                if case .image(let image) = phase {
                    Image(nsImage: image).resizable().scaledToFit()
                }
                Button("关闭") { enlarged = false }.keyboardShortcut(.cancelAction)
            }
            .padding()
            .frame(minWidth: 800, minHeight: 520)
        }
    }

    private func reload() async {
        guard let load else { return }
        phase = .loading
        do {
            switch try await load(observationId, 1440) {
            case .image(let image, _, _):
                phase = .image(NSImage(cgImage: image, size: .zero))
            case .unavailable(.withheld):
                phase = .message(String(localized: "这张截图没能完成脱敏，所以没有保存。"))
            case .unavailable(.expired), .unavailable(.fileMissing):
                phase = .message(String(localized: "截图已超过保留期限，已删除。"))
            case .unavailable(.unreadable):
                phase = .message(String(localized: "截图文件损坏，无法显示。"))
            case .unavailable(.none), nil:
                phase = .message(String(localized: "这一条没有保存截图。"))
            case .denied:
                phase = .message(String(localized: "无法显示截图。"))
            }
        } catch {
            phase = .message(String(localized: "无法显示截图。"))
        }
    }
}
