import AmaiCore
import AmaiMemoryMigration
import AmaiStore
import Foundation
import Testing
@testable import AmaiMemoryUI

private typealias Scene = MemoryUIScene

@Suite("Memory export from the management pages")
@MainActor
struct MemoryExportUITests {
    @Test("Markdown export writes the category and daily files; a second export changes nothing")
    func markdown() async throws {
        let scene = try await Scene.make()
        let model = MemoryExportModel(env: scene.environment())
        let directory = temporaryExportDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        await model.exportMarkdown(to: directory)
        guard case .markdown(let report, let target) = model.phase else { throw ObservationUITestFailure() }
        #expect(target == directory)
        #expect(report.conflicts.isEmpty)
        #expect(report.memories == 3)
        #expect(report.activities == 2)
        #expect(report.written.contains("work.md"))
        #expect(report.written.contains("daily/\(Scene.today).md"))
        let work = try String(contentsOf: directory.appendingPathComponent("work.md"), encoding: .utf8)
        #expect(work.contains("正在开发 Amai 的截图采集"))
        #expect(work.contains("id:\(scene.m1)"))
        // 撤下与被合并掉的不写进 Markdown。
        #expect(!work.contains("在做一个截图工具"))
        let finance = try String(contentsOf: directory.appendingPathComponent("finance.md"), encoding: .utf8)
        #expect(finance.contains("11 月工资 30000 元"))
        let daily = try String(contentsOf: directory.appendingPathComponent("daily/\(Scene.today).md"), encoding: .utf8)
        #expect(daily.contains("实现截图采集"))
        #expect(daily.contains("今天和小林约了周五吃饭"))

        await model.exportMarkdown(to: directory)
        guard case .markdown(let again, _) = model.phase else { throw ObservationUITestFailure() }
        #expect(again.written.isEmpty && again.conflicts.isEmpty && again.unchanged.count == report.written.count)
        model.reset()
        #expect(model.phase == .idle)
    }

    @Test("files changed elsewhere are not overwritten; the conflict is shown and can be replaced after a copy is saved")
    func markdownConflicts() async throws {
        let scene = try await Scene.make()
        let model = MemoryExportModel(env: scene.environment())
        let directory = temporaryExportDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let mine = Data("# 我自己的工作笔记\n".utf8)
        try mine.write(to: directory.appendingPathComponent("work.md"))

        await model.exportMarkdown(to: directory)
        guard case .markdown(let report, _) = model.phase else { throw ObservationUITestFailure() }
        let conflict = try #require(report.conflicts.first)
        #expect(report.conflicts.count == 1)
        #expect(conflict.path == "work.md")
        #expect(conflict.reason == .notCreatedByExport)
        #expect(try Data(contentsOf: directory.appendingPathComponent("work.md")) == mine)
        let pending = try #require(conflict.pending)
        #expect(try String(contentsOf: pending, encoding: .utf8).contains("正在开发 Amai 的截图采集"))
        #expect(MemoryExportResultView.reason(conflict.reason) == "那里已经有一个不是由导出生成的同名文件。")

        await model.replaceConflicts()
        guard case .markdown(let replaced, _) = model.phase else { throw ObservationUITestFailure() }
        #expect(replaced.conflicts.isEmpty)
        let replacement = try #require(replaced.replaced.first)
        #expect(try Data(contentsOf: replacement.userCopy) == mine)
        #expect(try String(contentsOf: directory.appendingPathComponent("work.md"), encoding: .utf8).contains("正在开发 Amai 的截图采集"))
    }

    @Test("JSON export: every active memory, activity and note with levels and source ids, no observation text, stable sorted keys")
    func json() async throws {
        let scene = try await Scene.make()
        let model = MemoryExportModel(env: scene.environment())
        let directory = temporaryExportDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        await model.exportJSON(to: directory)
        guard case .json(let report) = model.phase else { throw ObservationUITestFailure() }
        #expect(report.memories == 3 && report.activities == 2 && report.notes == 2)
        #expect(report.file.deletingLastPathComponent().standardizedFileURL == directory.standardizedFileURL)
        #expect(report.file.lastPathComponent.hasPrefix("amai-memory-") && report.file.pathExtension == "json")
        let data = try Data(contentsOf: report.file)
        let text = try #require(String(data: data, encoding: .utf8))

        // 不含感知数据的原文：内容块与屏幕文字一律不写出，只有标识。
        for line in ObservationUIFixture.xcodeLines { #expect(!text.contains(line.0)) }
        #expect(!text.contains("明日の東京は晴れ"))
        // 中文原样写出，没有转义。
        #expect(text.contains("正在开发 Amai 的截图采集"))
        #expect(text.contains("今天和小林约了周五吃饭"))

        let root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(root["format"] as? String == "amai-memory-export")
        #expect(root["version"] as? Int == 1)
        let memories = try #require(root["memories"] as? [[String: Any]])
        #expect(memories.compactMap { $0["id"] as? String } == [scene.m2, scene.m1, scene.m3])
        let m1 = try #require(memories.first { $0["id"] as? String == scene.m1 })
        #expect(m1["origin"] as? String == "agent:run-test")
        let privacy = try #require(m1["privacy"] as? [String: Any])
        // 继承自关键证据（xcode 的内容里有 L2 的块）。
        #expect(privacy["level"] as? Int == 2 && privacy["basis"] as? String == "inherited")
        let evidence = try #require(m1["evidence"] as? [[String: String]])
        #expect(evidence.contains { $0["kind"] == "activity" && $0["id"] == scene.a1 && $0["role"] == "key" && $0["state"] == "valid" })
        #expect(evidence.contains { $0["kind"] == "block" && $0["id"] == String(scene.blockId) })
        #expect(evidence.contains { $0["kind"] == "observation" && $0["id"] == "safari-1" && $0["state"] == "source_deleted" })
        let m2 = try #require(memories.first { $0["id"] as? String == scene.m2 })
        #expect((m2["privacy"] as? [String: Any])?["basis"] as? String == "rule:migration")
        #expect(m2["sourceDays"] as? [String] == ["2026-10-17"])
        #expect(m2["confirmedAt"] is NSNull)
        let m3 = try #require(memories.first { $0["id"] as? String == scene.m3 })
        #expect(m3["attributes"] as? [String: String] == ["amount": "30000", "currency": "CNY"])

        let activities = try #require(root["activities"] as? [[String: Any]])
        #expect(activities.compactMap { $0["id"] as? String } == [scene.a2, scene.a1])
        #expect(activities.last?["origin"] as? String == "agent:run-test")
        let notes = try #require(root["notes"] as? [[String: Any]])
        #expect(Set(notes.compactMap { $0["id"] as? String }) == [scene.note, scene.digest])
        #expect(notes.first { $0["id"] as? String == scene.digest }?["isDayDigest"] as? Bool == true)
        #expect(notes.first { $0["id"] as? String == scene.note }?["scope"] as? String == "daily:\(Scene.today)")

        // 键按字典序；同样的数据导出两次逐字节相同。
        let exporter = MemoryJSONExporter(database: scene.database)
        let first = try await exporter.render(now: Scene.now)
        let second = try await exporter.render(now: Scene.now)
        #expect(first == second)
        let rendered = try #require(String(data: first, encoding: .utf8))
        let keys = ["\"activities\"", "\"exportedAt\"", "\"format\"", "\"memories\"", "\"notes\"", "\"version\""]
        let positions = keys.compactMap { rendered.range(of: $0)?.lowerBound }
        #expect(positions.count == keys.count && positions == positions.sorted())

        // 再导出一次：另起一个文件，不覆盖上一次的。
        await model.exportJSON(to: directory)
        guard case .json(let next) = model.phase else { throw ObservationUITestFailure() }
        #expect(next.file != report.file)
        #expect(try Data(contentsOf: report.file) == data)
    }

    @Test("export is allowed in the preview, refused into Amai's memory directory, and failures are reported")
    func guards() async throws {
        let scene = try await Scene.make()
        let reserved = temporaryExportDirectory()
        let preview = MemoryExportModel(env: scene.environment(isPreview: true, reserved: [reserved]))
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

    @Test("the store's management queries are for the owner only")
    func ownerOnlyQueries() async throws {
        let scene = try await Scene.make()
        let stranger = AccessPrincipal.external("someone")
        await #expect(throws: StoreError.self) { try await scene.database.allNotes(as: stranger) }
        await #expect(throws: StoreError.self) { try await scene.database.allEvidenceLinks(as: .onDevice("engine")) }
        await #expect(throws: StoreError.self) { try await scene.database.memoriesMerged(into: scene.m1, as: stranger) }
        await #expect(throws: StoreError.self) { try await scene.database.blockEvidence(id: scene.blockId, as: stranger) }

        #expect(try await scene.database.memoriesMerged(into: scene.m1, as: .owner).map(\.id) == [scene.m5])
        #expect(try await scene.database.allNotes(as: .owner).count == 2)
        let block = try #require(try await scene.database.blockEvidence(id: scene.blockId, as: .owner))
        #expect(block.observationId == "xcode-3" && block.appName == "Xcode")
        #expect(try await scene.database.blockEvidence(id: 9_999_999, as: .owner) == nil)
        let links = try await scene.database.allEvidenceLinks(as: .owner)
        #expect(links[.memory(scene.m1)]?.count == 3)
        #expect(links[.activity(scene.a1)]?.map(\.target) == [.observation("xcode-1")])
    }
}
