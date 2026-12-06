import AmaiCore
import AmaiPerception
import SwiftUI

/// 设置中的"运行状态"：采集、感知数据、记忆生成与导出的详细指标。菜单里只显示简要状态。
struct RuntimeStatusView: View {
    let model: AppModel

    var body: some View {
        Form {
            if !model.issues.isEmpty {
                Section("需要注意") {
                    ForEach(model.issues) { Text($0.message).foregroundStyle(.orange) }
                }
            }
            captureSection
            observationSection
            generationSection
            exportSection
        }
        .formStyle(.grouped)
    }

    // MARK: - 采集

    @ViewBuilder
    private var captureSection: some View {
        Section("屏幕采集") {
            if let s = model.status {
                LabeledContent("状态", value: label(s.state))
                LabeledContent("已截图", value: String(localized: "\(s.screen.captured)（其中画面重复 \(s.screen.duplicates)）"))
                if s.screen.displays > 0 {
                    LabeledContent("显示器", value: String(localized: "\(s.screen.displays) 块"))
                }
                LabeledContent("跳过", value: "\(s.screen.skipped)")
                    .help("暂停、密码输入、排除的应用等原因跳过的截图次数。")
                LabeledContent("失败", value: "\(s.screen.failures)")
                if let last = s.screen.lastCaptureAt {
                    LabeledContent("上次截图", value: last.formatted(date: .omitted, time: .standard))
                }
                if let error = s.screen.lastError {
                    LabeledContent("上次错误", value: String(describing: error))
                }
                LabeledContent("应用切换", value: "\(s.focusChanges)")
                LabeledContent("原始数据缓冲", value: ByteCountFormatter.string(fromByteCount: s.spoolBytes, countStyle: .file))
                LabeledContent("电源档位", value: String(localized: "\(label(s.powerProfile)) · 间隔 \(s.effectiveInterval.isFinite ? String(localized: "\(Int(s.effectiveInterval)) 秒") : "暂停")"))
                if s.systemBlocked {
                    LabeledContent("系统", value: String(localized: "睡眠或锁屏，暂不截图"))
                }
                LabeledContent("屏幕录制权限", value: s.screenRecordingGranted ? "已授权" : "未授权")
            } else {
                Text("正在启动…")
            }
        }
    }

    // MARK: - 感知数据

    /// 主数据库里的感知数据。它不依赖记忆模型：模型没配或出错时这里照常增长。
    @ViewBuilder
    private var observationSection: some View {
        if let s = model.observationStatistics {
            Section("感知数据") {
                LabeledContent("已保存", value: String(localized: "记录 \(s.observations) 条 · 文字 \(s.contents) 份"))
                    .help("每个窗口每次采集一条记录；画面不变时多条记录共用同一份文字。")
                if let bytes = s.fileBytes {
                    LabeledContent("占用空间", value: ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
                }
                if let latest = s.latest {
                    LabeledContent("最新一条", value: latest.formatted(date: .abbreviated, time: .standard))
                }
            }
        }
    }

    // MARK: - 记忆生成

    @ViewBuilder
    private var generationSection: some View {
        Section("记忆生成") {
            LabeledContent("记忆模型", value: model.consolidationModelLabel)
            if let g = model.memoryGenerationState {
                LabeledContent("状态", value: MemoryGenerationSection.label(g))
                if let until = g.processedUntil {
                    LabeledContent("已整理到", value: until.formatted(date: .abbreviated, time: .shortened))
                }
                if let last = g.lastRunAt {
                    LabeledContent("最近一次运行", value: last.formatted(date: .abbreviated, time: .standard))
                }
                LabeledContent("本次启动累计", value: String(localized: "模型运行 \(g.agentRuns) 次 · 占位时间线 \(g.fallbackRuns) 次"))
                    .help("没有可用的模型时，只按屏幕记录写不经模型的占位时间线。")
                if g.consecutiveFailures > 0 {
                    LabeledContent("连续失败", value: "\(g.consecutiveFailures)")
                }
            }
            if let error = model.memoryGenerationError {
                LabeledContent("引擎授权", value: error)
            }
            if model.consolidationModel.mode == .chatgptPlan, let g = model.chatGPTStatus {
                LabeledContent("ChatGPT", value: g.signedIn ? String(localized: "已登录 \(g.email ?? "")") + (g.planUsageGranted ? " · Using ChatGPT plan" : String(localized: " · 未授予套餐用量")) : String(localized: "未登录"))
            }
        }
    }

    // MARK: - 记忆导出

    @ViewBuilder
    private var exportSection: some View {
        Section("Markdown 导出") {
            LabeledContent("文件上次修改", value: model.lastMemoryUpdate?.formatted(date: .abbreviated, time: .standard) ?? String(localized: "尚无"))
                .help("记忆保存在主数据库里，每 10 分钟导出一次到记忆文件夹；没有变化的文件不重写。")
        }
    }

    // MARK: - Labels

    private func label(_ state: PerceptionState) -> String {
        switch state {
        case .running: String(localized: "正在记录")
        case .paused, .stopped: String(localized: "已暂停")
        case .permissionMissing: String(localized: "缺少屏幕录制权限")
        case .error: String(localized: "截图连续失败")
        }
    }

    private func label(_ profile: PowerProfile) -> String {
        switch profile {
        case .performance: String(localized: "高性能")
        case .balanced: String(localized: "平衡")
        case .saver: String(localized: "省电")
        case .paused: String(localized: "暂停")
        }
    }
}
