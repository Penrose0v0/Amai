import AmaiCore
import AmaiStore
import SwiftUI

/// 时间线（主数据库，ADR-0014 切换之后）：当天的活动记录按时间排列，每条配一张这段时间里焦点窗口的截图；
/// 点开后在右侧看这段时间的截图（均匀抽取）并可删除这条活动。
///
/// 截图是感知数据保存的已脱敏图像（`observation.image_blob_id`），经 `observationImage(id:as:)` 读取，不读原始录屏。
/// 活动与截图之间按时间段对应，而不是按证据关联：Agent 写活动时多半关联内容块，直接关联到感知数据的很少。
struct DatabaseTimelineView: View {
    let model: AppModel
    let day: Date

    @State private var activities: [ActivityRecord] = []
    @State private var selection: ActivityRecord.ID?
    @State private var showIdle = false
    @State private var showErase = false
    @State private var loaded = false

    private var visible: [ActivityRecord] {
        showIdle ? activities : activities.filter { !$0.isIdle && !$0.origin.hasPrefix("rule:") }
    }

    var body: some View {
        VStack(spacing: 0) {
            if visible.isEmpty {
                if loaded {
                    ContentUnavailableView {
                        Label("这一天没有活动记录", systemImage: "clock")
                    } description: {
                        Text("Amai 记录屏幕活动后，会在这里按时间显示。")
                    }
                } else {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                ScrollViewReader { proxy in
                    List(selection: $selection) {
                        ForEach(visible) { activity in
                            DatabaseTimelineRow(model: model, activity: activity)
                                .tag(activity.id)
                                .id(activity.id)
                                .listRowSeparator(.hidden)
                        }
                    }
                    .listStyle(.inset)
                    .onAppear {
                        if Calendar.current.isDateInToday(day), let last = visible.last { proxy.scrollTo(last.id, anchor: .bottom) }
                    }
                }
            }
            Divider()
            HStack {
                Spacer()
                Toggle("显示空闲与跳过", isOn: $showIdle)
                    .toggleStyle(.checkbox)
                    .font(.caption)
                Button("删除时间段…") { showErase = true }
                    .controlSize(.small)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
        .inspector(isPresented: Binding(get: { selection != nil }, set: { if !$0 { selection = nil } })) {
            if let activity = activities.first(where: { $0.id == selection }) {
                DatabaseActivityDetail(model: model, activity: activity) {
                    selection = nil
                    Task { await reload() }
                }
                .id(activity.id)
                .inspectorColumnWidth(min: 360, ideal: 440, max: 640)
            }
        }
        .task(id: day) {
            loaded = false
            selection = nil
            await reload()
            loaded = true
        }
        .task(id: day) {
            // 记忆生成每 20 分钟左右写一次活动：看今天时定期刷新。
            guard Calendar.current.isDateInToday(day) else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                await reload()
            }
        }
        .sheet(isPresented: $showErase) {
            EraseRangeSheet(model: model, day: day) {
                Task { await reload() }
            }
        }
    }

    private func reload() async {
        activities = await model.activities(on: day)
    }
}

extension ActivityRecord {
    var isIdle: Bool { category == ActivityCategory.idle.rawValue }

    var durationText: String {
        let minutes = Int((end.timeIntervalSince(start) / 60).rounded())
        return minutes >= 60 ? String(localized: "\(minutes / 60) 小时 \(minutes % 60) 分") : String(localized: "\(minutes) 分钟")
    }
}

private struct DatabaseTimelineRow: View {
    let model: AppModel
    let activity: ActivityRecord
    @State private var thumbnail: NSImage?
    @State private var hasFrame = true

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .trailing, spacing: 2) {
                Text(activity.start.formatted(date: .omitted, time: .shortened))
                    .font(.callout.monospacedDigit())
                Text(activity.end.formatted(date: .omitted, time: .shortened))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .frame(width: 52, alignment: .trailing)

            // 活动不按主题分类（2026-11-28）：色条只区分空闲。
            RoundedRectangle(cornerRadius: 2)
                .fill(activity.isIdle ? Color.gray : Color.accentColor)
                .frame(width: 4)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(activity.title.isEmpty ? String(localized: "（没有标题）") : activity.title)
                        .font(.headline)
                        .lineLimit(2)
                    if activity.isIdle { CategoryBadge(category: .idle) }
                }
                if !activity.summary.isEmpty {
                    Text(activity.summary)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                }
                HStack(spacing: 8) {
                    if !activity.apps.isEmpty {
                        Text(activity.apps.prefix(3).joined(separator: " · "))
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                    Text(activity.durationText).font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Group {
                if let thumbnail {
                    Image(nsImage: thumbnail).resizable().scaledToFill()
                } else {
                    Rectangle().fill(.quaternary.opacity(0.5))
                        .overlay(Image(systemName: hasFrame ? "photo" : "photo.badge.exclamationmark").foregroundStyle(.tertiary))
                }
            }
            .frame(width: 136, height: 78)
            .clipShape(RoundedRectangle(cornerRadius: 6))
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .task(id: activity.id) {
            // 这段时间中间的一张焦点窗口截图。
            guard let frame = await model.frames(from: activity.start, to: activity.end, limit: 1).first else {
                hasFrame = false
                return
            }
            thumbnail = await model.image(ofObservation: frame.id, maxHeight: 180)
            hasFrame = thumbnail != nil
        }
    }
}

private struct DatabaseActivityDetail: View {
    let model: AppModel
    let activity: ActivityRecord
    let onDeleted: () -> Void

    /// 详情里最多显示几张截图。
    static let frameLimit = 12

    @State private var frames: [ObservationFrame] = []
    @State private var images: [String: NSImage] = [:]
    @State private var loading = true
    @State private var confirmDelete = false
    @State private var enlarged: ObservationFrame?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                header
                screenshots
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task { await load() }
        .confirmationDialog("删除这条活动记录？", isPresented: $confirmDelete) {
            Button("删除", role: .destructive) {
                Task {
                    _ = await model.deleteActivity(id: activity.id)
                    onDeleted()
                }
            }
        } message: {
            Text("引用它的记忆会保留。截图与屏幕文字不受影响，要一并删除请使用“删除时间段”。")
        }
        .sheet(item: $enlarged) { frame in
            VStack {
                if let image = images[frame.id] {
                    Image(nsImage: image).resizable().scaledToFit()
                }
                Button("关闭") { enlarged = nil }.keyboardShortcut(.cancelAction)
            }
            .padding()
            .frame(minWidth: 800, minHeight: 520)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(activity.title.isEmpty ? String(localized: "（没有标题）") : activity.title).font(.title2.bold())
                Spacer()
                Button(role: .destructive) { confirmDelete = true } label: {
                    Label("删除", systemImage: "trash")
                }
            }
            if !activity.summary.isEmpty { Text(activity.summary).textSelection(.enabled) }
            HStack(spacing: 10) {
                if activity.isIdle { CategoryBadge(category: .idle) }
                Text("\(activity.start.formatted(date: .abbreviated, time: .shortened)) – \(activity.end.formatted(date: .omitted, time: .shortened))")
                Text(activity.durationText)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            if !activity.apps.isEmpty {
                Text("应用：\(activity.apps.joined(separator: "、"))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text("推断结果：由模型根据屏幕内容生成，可能有误。")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
    }

    @ViewBuilder
    private var screenshots: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("截图（\(frames.count)）").font(.headline)
            if frames.isEmpty {
                Text(loading ? String(localized: "正在读取…") : String(localized: "这段时间没有保存截图。"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 180), spacing: 8)], alignment: .leading, spacing: 10) {
                    ForEach(frames) { frame in
                        VStack(alignment: .leading, spacing: 2) {
                            Group {
                                if let image = images[frame.id] {
                                    Image(nsImage: image).resizable().scaledToFit()
                                } else {
                                    Rectangle().fill(.quaternary).frame(height: 100)
                                }
                            }
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                            .onTapGesture { if images[frame.id] != nil { enlarged = frame } }
                            Text(frame.time.formatted(date: .omitted, time: .standard))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                            if let caption = [frame.appName, frame.windowTitle].compactMap({ $0 }).first(where: { !$0.isEmpty }) {
                                Text(caption)
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(1)
                            }
                        }
                    }
                }
            }
        }
    }

    private func load() async {
        frames = await model.frames(from: activity.start, to: activity.end, limit: Self.frameLimit)
        loading = false
        for frame in frames {
            if Task.isCancelled { return }
            if let image = await model.image(ofObservation: frame.id, maxHeight: 720) { images[frame.id] = image }
        }
        // 读不到的图（已过期、文件缺失）不留空位。
        frames.removeAll { images[$0.id] == nil }
    }
}
