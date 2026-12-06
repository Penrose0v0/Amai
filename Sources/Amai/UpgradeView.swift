import enum AmaiPerception.ScreenRecordingPermission
import AmaiUpgrade
import ApplicationServices
import SwiftUI

/// 升级窗口：从 v0.2.1 及更早的版本升级后第一次启动时出现（`UpgradeController`）。
///
/// 这次升级改了什么 → 备份并迁移 → 权限 → 确认记忆模型 → 重新启动。
/// 迁移完成之前 Amai 不记录屏幕、不生成记忆；失败时数据恢复到升级前的状态。
struct UpgradeView: View {
    let model: AppModel
    let upgrade: UpgradeController

    @State private var screenGranted = ScreenRecordingPermission.isGranted()
    @State private var accessibilityGranted = AXIsProcessTrusted()

    var body: some View {
        VStack(spacing: 0) {
            progress
                .padding(.top, 14)
                .padding(.horizontal, 28)

            Group {
                switch upgrade.step {
                case .changes: changesPage
                case .migration: MigrationPage(model: model, upgrade: upgrade)
                case .permission: permissionPage
                case .memoryModel: memoryModelPage
                case .done: donePage
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(.horizontal, 32)
            .padding(.top, 20)

            footer
                .padding(.horizontal, 28)
                .padding(.bottom, 20)
        }
        .frame(width: 600, height: 560)
        // 菜单栏应用默认不在前台，升级窗口打开时要主动激活。
        .onAppear { NSApp.activate(ignoringOtherApps: true) }
        .task {
            // 用户常在系统设置里授权后切回来，状态应当自己更新（不触发系统弹窗）。
            while !Task.isCancelled {
                screenGranted = ScreenRecordingPermission.isGranted()
                accessibilityGranted = AXIsProcessTrusted()
                try? await Task.sleep(for: .milliseconds(700))
            }
        }
    }

    private var progress: some View {
        HStack(spacing: 6) {
            ForEach(UpgradeController.Step.allCases, id: \.rawValue) { s in
                Capsule()
                    .fill(s.rawValue <= upgrade.step.rawValue ? Color.accentColor : Color.secondary.opacity(0.25))
                    .frame(height: 3)
            }
        }
    }

    private var footer: some View {
        HStack {
            if upgrade.canGoBack {
                Button("上一步") { upgrade.back() }
            }
            Spacer()
            if upgrade.step == .done {
                Button("重新启动 Amai") { model.relaunch() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            } else {
                if upgrade.step == .memoryModel, upgrade.memoryModel != .applied {
                    // 不想现在决定：只保存屏幕记录，不生成记忆，之后在设置里选。
                    Button("稍后设置") {
                        Task {
                            _ = await model.applyMemoryGeneration(enabled: false)
                            upgrade.memoryModel = .later
                            upgrade.next()
                        }
                    }
                }
                // 记忆模型页里回车留给「保存并应用」。
                Button("下一步") { upgrade.next() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(upgrade.step == .memoryModel ? nil : .defaultAction)
                    .disabled(!upgrade.canAdvance)
            }
        }
    }

    // MARK: - Pages

    private var changesPage: some View {
        VStack(alignment: .leading, spacing: 16) {
            PageHeader(title: "Amai 升级了", subtitle: "这个版本换了一套记录屏幕和保存记忆的方式。继续之前，请先看一下有什么不同。")
            VStack(alignment: .leading, spacing: 14) {
                InfoRow("rectangle.on.rectangle", "屏幕记录", "以前 Amai 定时截图，由本机模型看图写出活动记录，截图只保留几天。现在它直接记下每个窗口里的文字，并保存一张涂掉敏感内容的画面：文字默认一直保留，画面默认保留 30 天，可以在主窗口的「屏幕记录」页查看和删除。")
                InfoRow("brain", "记忆", "记忆从 Markdown 文件搬进这台 Mac 上的数据库，在主窗口里查看、修改和删除。原来的文件夹继续保留，变成一份自动更新的 Markdown 导出。")
                InfoRow("icloud", "记忆模型读到的内容", "以前，云端模型只会收到活动摘要和记忆的文字。现在，记忆模型直接读取屏幕记录来写活动与记忆：如果选的是云端模型，屏幕上的文字会发送给它，密码、密钥和密码管理器里的内容除外。后面会请你重新确认用哪个模型。")
                InfoRow("externaldrive.badge.checkmark", "你的数据", "下一步 Amai 会先备份，再把以前的记忆和活动记录迁到新的存储。完成之前不会记录屏幕。")
            }
            Spacer()
        }
    }

    private var permissionPage: some View {
        VStack(alignment: .leading, spacing: 16) {
            PageHeader(title: "权限", subtitle: "新的记录方式可以用到辅助功能权限，它是可选的。屏幕录制权限沿用你以前的授权。")
            PermissionForm(model: model, screenGranted: screenGranted, accessibilityGranted: accessibilityGranted)
            Spacer()
        }
    }

    /// 与设置中的「记忆模型」是同一个组件，预先选中用户原来的来源；要点「保存并应用」确认，或在窗口底部选「稍后设置」。
    private var memoryModelPage: some View {
        VStack(alignment: .leading, spacing: 8) {
            PageHeader(title: "确认记忆模型", subtitle: "记忆模型现在直接读取屏幕记录来写活动记录和长期记忆。下面是你原来的选择，可以保留，也可以改选，然后点「保存并应用」。现在不想决定可以点「稍后设置」，Amai 会先只保存屏幕记录。")
            Form {
                MemoryModelSections(model: model, enablesGeneration: true) {
                    upgrade.memoryModel = .applied
                }
            }
            .formStyle(.grouped)
        }
    }

    private var donePage: some View {
        VStack(alignment: .leading, spacing: 16) {
            PageHeader(title: "升级完成", subtitle: "Amai 需要重新启动一次。重新启动后按你原来的状态继续记录。")
            VStack(alignment: .leading, spacing: 14) {
                InfoRow("rectangle.stack", "主窗口", "打开 Amai 可以看到三个页面：活动、记忆、屏幕记录。以前的记忆和每天的活动都在里面。")
                if upgrade.memoryModel == .later {
                    InfoRow("brain", "活动与记忆", "还没有确认记忆模型，Amai 会先只保存屏幕记录。在设置的「模型」里选好之后，才会继续生成活动记录与长期记忆。")
                } else {
                    InfoRow("brain", "活动与记忆", "Amai 大约每 20 分钟把新的屏幕记录整理成活动记录，每天结束后整理成长期记忆。")
                }
                InfoRow("externaldrive", "升级前的备份", "备份和旧版的数据都留在这台 Mac 上。确认新版本使用正常之后，可以在设置的「高级」里删除。")
            }
            Spacer()
        }
    }
}

/// 备份并迁移这一页：开始之前说明要做什么，进行中显示走到哪一步，结束后给出结果或失败后的出路。
private struct MigrationPage: View {
    let model: AppModel
    let upgrade: UpgradeController

    /// 给用户看的几个阶段；库里的步骤更细，几步合成一个阶段。
    private enum Stage: Int, CaseIterable {
        case backup, verify, importing, check, export

        var title: LocalizedStringKey {
            switch self {
            case .backup: "备份现有的记忆与设置"
            case .verify: "在副本上试迁移并逐条核对"
            case .importing: "迁入新的存储"
            case .check: "校验完整性"
            case .export: "导出 Markdown"
            }
        }

        init(_ step: UpgradeMigration.Step) {
            switch step {
            case .preflight, .backup: self = .backup
            case .rehearsal: self = .verify
            case .importing: self = .importing
            case .verifying, .reconciling, .committing: self = .check
            case .exporting: self = .export
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            switch upgrade.phase {
            case .idle:
                PageHeader(title: "备份并迁移", subtitle: "找到 \(upgrade.legacy.memoryFiles) 个记忆文件、\(upgrade.legacy.extractedDays) 天的活动记录。Amai 会按下面的顺序处理，任何一步出问题都会停下来，并把数据恢复成现在的样子。")
                stages(current: nil, finished: false)
                Button("备份并迁移") { start() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .padding(.top, 4)
            case .recovering:
                PageHeader(title: "正在迁移", subtitle: "请不要退出 Amai。数据多的时候需要几分钟。")
                stages(current: .backup, finished: false)
            case .running(let step):
                PageHeader(title: "正在迁移", subtitle: "请不要退出 Amai。数据多的时候需要几分钟。")
                stages(current: Stage(step), finished: false)
            case .succeeded(let summary):
                PageHeader(title: "迁移完成", subtitle: "以前的记忆和活动记录已经在新的存储里了。")
                stages(current: nil, finished: true)
                succeeded(summary)
            case .failed(let failure) where !failure.unmanagedFiles.isEmpty:
                PageHeader(title: "有几个文件不会被迁移", subtitle: "迁移还没有开始，你的数据没有任何改动。")
                unmanaged(failure)
            case .failed(let failure):
                PageHeader(
                    title: "迁移没有完成",
                    subtitle: failure.restored
                        ? "你的数据已经恢复到升级前的状态，没有丢失。"
                        : "数据没能自动恢复到升级前的状态。备份都还在，请不要删除数据文件夹里的任何内容。"
                )
                failed(failure)
            }
            Spacer()
        }
    }

    private func start(allowingUnmanagedFiles: Bool = false) {
        upgrade.migrate(allowingUnmanagedFiles: allowingUnmanagedFiles) {
            // 迁移完成后先不生成记忆：等用户在后面的步骤里确认模型（云端模型还要确认新的发送范围）。
            _ = await model.applyMemoryGeneration(enabled: false)
        }
    }

    private func stages(current: Stage?, finished: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Stage.allCases, id: \.rawValue) { stage in
                HStack(spacing: 10) {
                    Group {
                        if finished || (current.map { stage.rawValue < $0.rawValue } ?? false) {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        } else if stage == current {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "circle").foregroundStyle(.tertiary)
                        }
                    }
                    .frame(width: 20)
                    Text(stage.title)
                        .foregroundStyle(stage == current || finished ? .primary : .secondary)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func succeeded(_ summary: UpgradeMigration.Summary) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("迁入了 \(summary.memories) 条记忆、\(summary.activities) 条活动记录、\(summary.notes) 段你手写的笔记。")
                .fixedSize(horizontal: false, vertical: true)
            if summary.exportConflicts > 0 {
                Text("有 \(summary.exportConflicts) 个 Markdown 文件在迁移期间被改动过，没有覆盖；数据库里的版本另存在记忆文件夹的 .conflicts 里。")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Text("升级前的备份留在这台 Mac 上。").foregroundStyle(.secondary)
                Button("在访达中显示") { upgrade.revealBackup() }.buttonStyle(.link)
            }
        }
    }

    /// 记忆文件夹里有不归迁移管的文件：列出来，由用户决定是否继续。
    private func unmanaged(_ failure: UpgradeController.Failure) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(failure.message).fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 3) {
                ForEach(failure.unmanagedFiles.prefix(8), id: \.self) { file in
                    Text(verbatim: file).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle)
                }
                if failure.unmanagedFiles.count > 8 {
                    Text("……还有 \(failure.unmanagedFiles.count - 8) 个").foregroundStyle(.secondary)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
            HStack(spacing: 10) {
                Button("继续迁移") { start(allowingUnmanagedFiles: true) }
                    .buttonStyle(.borderedProminent)
                Button("在访达中显示记忆文件夹") { model.openMemoryFolder() }
            }
        }
    }

    private func failed(_ failure: UpgradeController.Failure) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Label {
                Text(failure.message).fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
            if !failure.locations.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(failure.locations.prefix(6), id: \.self) { location in
                        Text(verbatim: location).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle)
                    }
                    if failure.locations.count > 6 {
                        Text("……还有 \(failure.locations.count - 6) 处").foregroundStyle(.secondary)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
            }
            HStack(spacing: 10) {
                Button("重试") { start() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!failure.restored)
                Button("复制诊断信息") { upgrade.copyDiagnostics() }
                    .help("只包含步骤、数量、错误类型与文件名，不包含任何记忆内容。")
                Button("显示备份") { upgrade.revealBackup() }
                if !failure.locations.isEmpty {
                    Button("显示记忆文件夹") { model.openMemoryFolder() }
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("在迁移成功之前，Amai 不会记录屏幕。想继续使用以前的版本，可以下载旧版本安装：你的数据仍是旧版本可以直接读取的样子。")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 10) {
                    Button("下载旧版本…") { model.updates.openReleasesPage() }.buttonStyle(.link)
                    Button("退出 Amai") { model.quit() }.buttonStyle(.link)
                }
            }
        }
    }
}
