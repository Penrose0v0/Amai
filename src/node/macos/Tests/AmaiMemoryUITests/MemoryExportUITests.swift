import AmaiCore
import AmaiModels
import Foundation
import os
import Testing
@testable import AmaiMemoryUI

private typealias Scene = MemoryUIScene

@Suite("Memory export from the management pages")
@MainActor
struct MemoryExportUITests {
    // 导出文件的内容（类别与 daily 文件、JSON 的字段与排序、冲突的判定与另存）由 Hub 与读路径负责，在它们的测试里检查；
    // 这里检查导出页面的流程：结果的呈现、冲突交给用户决定、只替换用户同意的文件。
    @Test("conflicts are shown, nothing is replaced until the user agrees, and then exactly the conflicting files are replaced")
    func markdownConflicts() async throws {
        let scene = try await Scene.make()
        let directory = temporaryExportDirectory()
        let requests = ExportProbe()
        var env = scene.environment()
        env.exportMarkdown = { target, replacing in
            requests.record(replacing)
            var report = ExportReport()
            if replacing.isEmpty {
                report.written = ["daily/\(Scene.today).md"]
                report.conflicts = [
                    .restored(path: "work.md", reason: .notCreatedByExport, pending: target.appendingPathComponent(".conflicts/work.md")),
                    .restored(path: "goals.md", reason: .unreadable, pending: nil),
                ]
            } else {
                report.replaced = replacing.sorted().map { .restored(path: $0, userCopy: target.appendingPathComponent(".conflicts/\($0)")) }
            }
            return report
        }
        let model = MemoryExportModel(env: env)

        await model.exportMarkdown(to: directory)
        guard case .markdown(let report, let target) = model.phase else { throw ObservationUITestFailure() }
        #expect(target == directory)
        #expect(report.conflicts.map(\.path) == ["work.md", "goals.md"])
        #expect(requests.calls == [[]])
        #expect(MemoryExportResultView.reason(.notCreatedByExport) == "那里已经有一个不是由导出生成的同名文件。")

        // 读不出来的文件不在替换之列。
        await model.replaceConflicts()
        guard case .markdown(let replaced, _) = model.phase else { throw ObservationUITestFailure() }
        #expect(requests.calls == [[], ["work.md"]])
        #expect(replaced.conflicts.isEmpty && replaced.replaced.map(\.path) == ["work.md"])
        // 没有冲突时不再请求替换。
        await model.replaceConflicts()
        #expect(requests.calls.count == 2)
        model.reset()
        #expect(model.phase == .idle)
    }

    @Test("export is allowed in the preview, refused into Amai's memory directory, and failures are reported")
    func guards() async throws {
        let scene = try await Scene.make()
        let reserved = temporaryExportDirectory()
        var previewEnv = scene.environment(isPreview: true, reserved: [reserved])
        previewEnv.exportJSON = { directory in
            .restored(file: directory.appendingPathComponent("amai-memory-test.json"), memories: 3, activities: 2, notes: 2, bytes: 1)
        }
        let preview = MemoryExportModel(env: previewEnv)
        #expect(preview.isPreview)

        await preview.exportJSON(to: reserved.appendingPathComponent("sub/../inside", isDirectory: true))
        #expect(preview.phase == .failed(.reservedDirectory))
        await preview.exportMarkdown(to: reserved)
        #expect(preview.phase == .failed(.reservedDirectory))
        #expect(!FileManager.default.fileExists(atPath: reserved.path))

        let elsewhere = temporaryExportDirectory()
        defer { try? FileManager.default.removeItem(at: elsewhere) }
        #expect(!MemoryExportModel.isReserved(elsewhere, among: [reserved]))
        #expect(!MemoryExportModel.isReserved(URL(fileURLWithPath: reserved.path + "-other"), among: [reserved]))
        await preview.exportJSON(to: elsewhere)
        guard case .json = preview.phase else { throw ObservationUITestFailure() }

        var env = scene.environment()
        env.exportMarkdown = { _, _ in throw CocoaError(.fileWriteNoPermission) }
        let failing = MemoryExportModel(env: env)
        await failing.exportMarkdown(to: elsewhere)
        guard case .failed(.failed) = failing.phase else { throw ObservationUITestFailure() }
        let unavailable = MemoryExportModel(env: .unavailable(.unusable, isPreview: false))
        await unavailable.exportJSON(to: elsewhere)
        #expect(unavailable.phase == .failed(.storeUnusable))
    }
}

/// 记下导出页面请求替换的文件。
final class ExportProbe: Sendable {
    private let state = OSAllocatedUnfairLock<[Set<String>]>(initialState: [])
    var calls: [Set<String>] { state.withLock { $0 } }
    func record(_ replacing: Set<String>) { state.withLock { $0.append(replacing) } }
}
