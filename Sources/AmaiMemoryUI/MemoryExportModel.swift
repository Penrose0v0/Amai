import AmaiMemoryMigration
import Foundation
import Observation

/// 导出：Markdown（`MemoryExporter`，被外部改过的文件不覆盖、如实列出冲突）与 JSON（`MemoryJSONExporter`）。
///
/// 导出只读主数据库、只写用户选择的本地目录，不经过任何外发。导出不是编辑：切换之前的只读预览里也可以导出，
/// 界面会说明导出的是导入后的预览。
@MainActor
@Observable
public final class MemoryExportModel {
    public enum Phase: Sendable, Equatable {
        case idle
        case exporting
        case markdown(ExportReport, directory: URL)
        case json(JSONExportReport)
        case failed(MemoryUIError)
    }

    public private(set) var phase = Phase.idle

    private let env: MemoryManagementEnvironment

    public init(env: MemoryManagementEnvironment) {
        self.env = env
    }

    public var isPreview: Bool { env.isPreview }

    public var isExporting: Bool { phase == .exporting }

    /// 导出 Markdown 到 `directory`。
    public func exportMarkdown(to directory: URL) async {
        await run(directory) { env in .markdown(try await env.exportMarkdown(directory, []), directory: directory) }
    }

    /// 用户看过冲突列表之后同意替换：先把目标位置的版本另存到 `.conflicts/`，再写入导出的内容。
    public func replaceConflicts() async {
        guard case .markdown(let report, let directory) = phase, !report.conflicts.isEmpty else { return }
        let paths = Set(report.conflicts.filter { $0.reason != .unreadable }.map(\.path))
        guard !paths.isEmpty else { return }
        await run(directory) { env in .markdown(try await env.exportMarkdown(directory, paths), directory: directory) }
    }

    /// 导出 JSON 到 `directory` 下一个新文件。
    public func exportJSON(to directory: URL) async {
        await run(directory) { env in .json(try await env.exportJSON(directory)) }
    }

    public func reset() {
        guard phase != .exporting else { return }
        phase = .idle
    }

    private func run(_ directory: URL, _ work: @Sendable (MemoryManagementEnvironment) async throws -> Phase) async {
        guard phase != .exporting else { return }
        if Self.isReserved(directory, among: env.reservedExportDirectories) {
            phase = .failed(.reservedDirectory)
            return
        }
        phase = .exporting
        // 用户在打开面板里选的目录可能带安全范围；访问期间保持打开。
        let scoped = directory.startAccessingSecurityScopedResource()
        defer { if scoped { directory.stopAccessingSecurityScopedResource() } }
        do {
            phase = try await work(env)
        } catch {
            phase = .failed(MemoryUIError(error))
        }
    }

    /// `directory` 是不是保留目录本身或在它里面。比较前解析符号链接与 `..`。
    static func isReserved(_ directory: URL, among reserved: [URL]) -> Bool {
        let target = directory.standardizedFileURL.resolvingSymlinksInPath().path
        return reserved.contains { root in
            let base = root.standardizedFileURL.resolvingSymlinksInPath().path
            return target == base || target.hasPrefix(base.hasSuffix("/") ? base : base + "/")
        }
    }
}
