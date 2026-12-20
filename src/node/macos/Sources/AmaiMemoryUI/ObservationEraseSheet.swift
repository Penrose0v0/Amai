import AmaiCore
import AmaiModels
import SwiftUI

/// 删除感知数据：选范围 → 说明会删什么（时间范围、条数、波及的派生内容）→ 单独的确认 → 删除 → 结果。
///
/// 删除是按时间段进行的：范围内所有应用与窗口的数据都会删除，所以这里把范围和条数写在最显眼的位置。
struct ObservationEraseSheet: View {
    @Bindable var model: ObservationBrowserModel
    @Environment(\.locale) private var locale

    var body: some View {
        if let flow = model.erase {
            VStack(alignment: .leading, spacing: 14) {
                Text("删除屏幕记录").font(.headline)
                if let report = flow.report {
                    finished(report)
                } else {
                    scopePicker(flow)
                    summary(flow)
                    if let error = flow.error {
                        Text("没有删除：\(error.message)")
                            .font(.callout)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack {
                        if flow.isErasing { ProgressView().controlSize(.small) }
                        Spacer()
                        Button("取消") { model.endErase() }
                            .keyboardShortcut(.cancelAction)
                            .disabled(flow.isErasing)
                        Button("删除…", role: .destructive) { model.requestEraseConfirmation() }
                            .disabled(!Self.canRequest(flow))
                    }
                }
            }
            .padding(20)
            .frame(width: 520)
            .interactiveDismissDisabled(flow.isErasing)
            .confirmationDialog(
                "永久删除这段时间的屏幕记录？",
                isPresented: Binding(get: { model.erase?.awaitingConfirmation == true }, set: { if !$0 { model.cancelEraseConfirmation() } }),
                titleVisibility: .visible
            ) {
                Button("永久删除", role: .destructive) { Task { await model.confirmErase() } }
                Button("取消", role: .cancel) { model.cancelEraseConfirmation() }
            } message: {
                Text(Self.confirmationMessage(flow, locale: locale))
            }
        }
    }

    static func canRequest(_ flow: ObservationEraseFlow) -> Bool {
        guard !flow.isErasing, flow.range != nil, case .ready = flow.preview else { return false }
        return true
    }

    // MARK: 范围

    @ViewBuilder
    private func scopePicker(_ flow: ObservationEraseFlow) -> some View {
        Picker("删除范围", selection: Binding(get: { flow.scope }, set: { scope in Task { await model.setEraseScope(scope) } })) {
            // 选项的文字保持简短（单选按钮不换行）；确切的起止时间写在下面的说明里。
            if flow.moment != nil {
                Text("只删除这一刻").tag(ObservationEraseFlow.Scope.moment)
            }
            if flow.span != nil {
                Text("这段内容出现的整个时间段（共 \(flow.spanCount) 次）").tag(ObservationEraseFlow.Scope.span)
            }
            Text("自定义时间范围").tag(ObservationEraseFlow.Scope.custom)
        }
        .pickerStyle(.radioGroup)
        .labelsHidden()
        .disabled(flow.isErasing)

        if flow.scope == .custom {
            VStack(alignment: .leading, spacing: 6) {
                DatePicker("开始", selection: Binding(
                    get: { flow.customStart },
                    set: { start in Task { await model.setEraseCustomRange(start: start, end: flow.customEnd) } }
                ))
                DatePicker("结束", selection: Binding(
                    get: { flow.customEnd },
                    set: { end in Task { await model.setEraseCustomRange(start: flow.customStart, end: end) } }
                ))
            }
            .padding(.leading, 20)
            .disabled(flow.isErasing)
        }
    }

    // MARK: 会删除什么

    private func summary(_ flow: ObservationEraseFlow) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            switch flow.preview {
            case .loading:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在统计这段时间内的屏幕记录…")
                }
            case .invalidRange:
                Text("结束时间必须晚于开始时间").foregroundStyle(.orange)
            case .failed(let error):
                Text("无法统计这段时间内的屏幕记录：\(error.message)")
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            case .ready(let count, let isLowerBound, let impact):
                Text(Self.countLine(flow, count: count, isLowerBound: isLowerBound, locale: locale))
                    .fontWeight(.semibold)
                    .fixedSize(horizontal: false, vertical: true)
                if count == 0, !isLowerBound {
                    Text("这段时间内目前没有已保存的屏幕记录。继续删除会记下这段时间：还没有处理完的画面之后也不会写入。")
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let impact { impactList(impact) }
            }
            Text("删除的是这段时间内所有应用和窗口的屏幕文字、窗口标题和应用记录，而不只是你选中的那一条。同样的文字如果在这段时间之外也出现过，那些记录会保留。")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text("删除后无法恢复，这段时间之后也不会再被补录。")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.callout)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
    }

    /// 由 App 注入的预览给出：哪些派生内容会一并删除，哪些因为还有别的证据而保留。没有注入时不显示。
    @ViewBuilder
    private func impactList(_ impact: ObservationEraseImpact) -> some View {
        if !impact.removed.isEmpty {
            Text("由这些数据生成、将一并删除的内容（\(impact.removed.count)）").fontWeight(.medium)
            ForEach(Array(impact.removed.prefix(Self.impactLimit).enumerated()), id: \.offset) { _, title in
                Text(verbatim: "· \(title)").lineLimit(2)
            }
            if impact.removed.count > Self.impactLimit {
                Text("……以及另外 \(impact.removed.count - Self.impactLimit) 项").foregroundStyle(.secondary)
            }
        }
        if !impact.removedPeople.isEmpty {
            Text("只在这些数据里出现过、将一并删除的人物档案（\(impact.removedPeople.count)）").fontWeight(.medium)
            ForEach(Array(impact.removedPeople.prefix(Self.impactLimit).enumerated()), id: \.offset) { _, name in
                Text(verbatim: "· \(name)").lineLimit(1)
            }
            if impact.removedPeople.count > Self.impactLimit {
                Text("……以及另外 \(impact.removedPeople.count - Self.impactLimit) 项").foregroundStyle(.secondary)
            }
        }
        if !impact.retained.isEmpty {
            Text("还有其他来源、会保留的内容（\(impact.retained.count)）").fontWeight(.medium)
            ForEach(Array(impact.retained.prefix(Self.impactLimit).enumerated()), id: \.offset) { _, title in
                Text(verbatim: "· \(title)").lineLimit(2)
            }
            if impact.retained.count > Self.impactLimit {
                Text("……以及另外 \(impact.retained.count - Self.impactLimit) 项").foregroundStyle(.secondary)
            }
        }
    }

    static let impactLimit = 8

    // MARK: 结果

    private func finished(_ report: EraseReport) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(Self.resultLine(report))
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("完成") { model.endErase() }
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    // MARK: 文案

    static func rangeText(_ flow: ObservationEraseFlow, locale: Locale, timeZone: TimeZone = .current) -> String {
        switch flow.scope {
        case .moment: flow.moment.map { instant($0, locale: locale, timeZone: timeZone) } ?? ""
        case .span: flow.span.map { interval($0, locale: locale, timeZone: timeZone) } ?? ""
        case .custom: flow.customStart < flow.customEnd ? interval(flow.customStart...flow.customEnd, locale: locale, timeZone: timeZone) : ""
        }
    }

    static func countLine(_ flow: ObservationEraseFlow, count: Int, isLowerBound: Bool, locale: Locale) -> String {
        let range = rangeText(flow, locale: locale)
        if flow.scope == .moment {
            return isLowerBound
                ? String(localized: "将删除 \(range) 这一刻的全部屏幕记录，不少于 \(count) 条。")
                : String(localized: "将删除 \(range) 这一刻的全部屏幕记录，共 \(count) 条。")
        }
        return isLowerBound
            ? String(localized: "将删除 \(range) 之间的全部屏幕记录，不少于 \(count) 条。")
            : String(localized: "将删除 \(range) 之间的全部屏幕记录，共 \(count) 条。")
    }

    static func confirmationMessage(_ flow: ObservationEraseFlow, locale: Locale) -> String {
        guard case .ready(let count, let isLowerBound, _) = flow.preview else { return "" }
        return countLine(flow, count: count, isLowerBound: isLowerBound, locale: locale) + "\n" + String(localized: "删除后无法恢复。")
    }

    static func resultLine(_ report: EraseReport) -> String {
        report.observations == 0
            ? String(localized: "这段时间内没有已保存的屏幕记录。已经记下这段时间，之后不会再写入。")
            : String(localized: "已删除 \(report.observations) 条屏幕记录，以及 \(report.blocks) 个不再被引用的内容块。")
    }

    static func instant(_ date: Date, locale: Locale, timeZone: TimeZone = .current) -> String {
        var style = Date.FormatStyle(date: .abbreviated, time: .standard, locale: locale)
        style.timeZone = timeZone
        return style.format(date)
    }

    static func interval(_ range: ClosedRange<Date>, locale: Locale, timeZone: TimeZone = .current) -> String {
        var style = Date.IntervalFormatStyle(date: .abbreviated, time: .standard, locale: locale)
        style.timeZone = timeZone
        return style.format(range.lowerBound..<range.upperBound)
    }
}
