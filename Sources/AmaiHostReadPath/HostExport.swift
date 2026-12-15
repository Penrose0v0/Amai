import AmaiHostClient
import AmaiMemoryMigration
import AmaiProtocol
import CryptoKit
import Foundation

/// Markdown 导出经 Host：Host 渲染、这台设备落盘（export.proto）。
///
/// 冲突的判定与进程内的 `MemoryExporter.run` 相同，只是"上次导出写下的哈希"来自 Host 的导出台账（`previous_sha256`），
/// 写完后用 `ConfirmMarkdownExport` 报告实际写下的文件：
/// - 目标不存在 → 写；与这次内容逐字节相同 → 不动（必要时补记哈希）；与上次导出的相同 → 覆盖；
/// - 用户同意替换的 → 先把用户的版本另存到 `.conflicts/<文件名>.user-<时间>.md`（核对哈希，不覆盖），再写；
/// - 其余 → 不动它，把这次的内容放到 `.conflicts/<相对路径>`，报告为冲突。
///
/// 与进程内的差别：切换时"与导入来源逐字节相同则直接替换"（`replacingImportedSources`）只在迁移时用，界面的导出不用它，这里没有。
public struct HostMarkdownExport: Sendable {
    public let host: HostReadPath
    public let root: URL

    public init(host: HostReadPath, root: URL) {
        self.host = host
        self.root = root
    }

    /// 导出目标的稳定标识：目录真实路径的 SHA-256。
    public var target: String { Self.hex(Data(root.resolvingSymlinksInPath().path.utf8)) }

    public func run(replacing: Set<String> = [], now: Date = Date()) async throws -> ExportReport {
        let started = Date()
        var request = Amai_V1_ExportMarkdownRequest()
        request.target = target
        var files: [Amai_V1_ExportedFile] = []
        var summary = Amai_V1_MarkdownExportSummary()
        do {
            for try await item in host.client.serverStream("amai.v1.ExportService/ExportMarkdown", request, as: Amai_V1_ExportMarkdownResponse.self) {
                switch item.item {
                case .file(let file)?: files.append(file)
                case .summary(let s)?: summary = s
                case nil: break
                }
            }
        } catch {
            throw HostReadPath.translate(error)
        }

        var report = ExportReport()
        report.suppressedBlocks = summary.suppressedBlocks
        report.memories = Int(summary.memories)
        report.activities = Int(summary.activities)
        report.notes = Int(summary.notes)
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let conflicts = root.appendingPathComponent(MemoryExporter.conflictsDirectory, isDirectory: true)
        var confirmed: [Amai_V1_ConfirmedFile] = []
        func confirm(_ path: String, _ hash: String) {
            var c = Amai_V1_ConfirmedFile()
            c.path = path
            c.sha256 = hash
            confirmed.append(c)
        }

        for file in files.sorted(by: { $0.path < $1.path }) {
            try Task.checkCancellation()
            let path = file.path
            guard Self.isSafeRelativePath(path) else { throw HostTransportError.malformedResponse("export path") }
            let data = file.data
            let newHash = Self.hex(data)
            guard newHash == file.sha256.lowercased() else { throw HostTransportError.malformedResponse("export file hash") }
            let recorded = file.previousSha256.isEmpty ? nil : file.previousSha256.lowercased()
            let target = root.appendingPathComponent(path)
            let pending = conflicts.appendingPathComponent(path)

            func write() throws {
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: target, options: .atomic)
                confirm(path, newHash)
                try? fm.removeItem(at: pending)
                report.written.append(path)
            }

            guard fm.fileExists(atPath: target.path) else {
                try write()
                continue
            }
            guard let current = try? Data(contentsOf: target) else {
                report.conflicts.append(.restored(path: path, reason: .unreadable, pending: nil))
                continue
            }
            let currentHash = Self.hex(current)
            if currentHash == newHash {
                if recorded != newHash { confirm(path, newHash) }
                report.unchanged.append(path)
                continue
            }
            if recorded == currentHash {
                try write()
            } else if replacing.contains(path) {
                let copy = try Self.saveUserCopy(of: current, path: path, in: conflicts, now: now)
                try write()
                report.replaced.append(.restored(path: path, userCopy: copy))
            } else {
                try fm.createDirectory(at: pending.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: pending, options: .atomic)
                report.conflicts.append(.restored(path: path, reason: recorded == nil ? .notCreatedByExport : .modifiedExternally, pending: pending))
            }
        }

        var confirmation = Amai_V1_ConfirmMarkdownExportRequest()
        confirmation.target = target
        confirmation.files = confirmed
        let _: Amai_V1_ConfirmMarkdownExportResponse = try await host.call("ExportService/ConfirmMarkdownExport", confirmation)
        report.duration = Date().timeIntervalSince(started)
        return report
    }

    /// 与 `MemoryExporter.saveUserCopy` 相同：另存用户的版本，已有同名文件时另起名字，核对副本的内容。
    static func saveUserCopy(of data: Data, path: String, in conflicts: URL, now: Date) throws -> URL {
        let fm = FileManager.default
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stem = path.hasSuffix(".md") ? String(path.dropLast(3)) : path
        var name = "\(stem).user-\(formatter.string(from: now)).md"
        var attempt = 2
        while fm.fileExists(atPath: conflicts.appendingPathComponent(name).path) {
            name = "\(stem).user-\(formatter.string(from: now))-\(attempt).md"
            attempt += 1
        }
        let copy = conflicts.appendingPathComponent(name)
        do {
            try fm.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: copy, options: .withoutOverwriting)
        } catch {
            throw MemoryExporter.ExportError.userCopyFailed(path)
        }
        guard let saved = try? Data(contentsOf: copy), saved == data else { throw MemoryExporter.ExportError.userCopyFailed(path) }
        return copy
    }

    /// Host 给出的路径只能是导出目录下的相对路径：不能是绝对路径，不能有 `..` 或空的分量。
    static func isSafeRelativePath(_ path: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\\") else { return false }
        return path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    static func hex(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
}

/// JSON 导出经 Host：Host 渲染并分块流式返回，这台设备写到用户选的目录里一个新文件（与 `MemoryJSONExporter.write` 相同：
/// 以导出时间命名，同名时加序号，先写临时文件再移到目标名，不覆盖同时出现的同名文件）。
public struct HostJSONExport: Sendable {
    public let host: HostReadPath

    public init(host: HostReadPath) { self.host = host }

    public func write(to directory: URL) async throws -> JSONExportReport {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporary = directory.appendingPathComponent(".amai-memory-\(UUID().uuidString).tmp")
        var name = ""
        var expected = ""
        var data = Data()
        var finished = false
        do {
            for try await piece in host.client.serverStream("amai.v1.ExportService/ExportJSON", Amai_V1_ExportJSONRequest(), as: Amai_V1_ExportJSONResponse.self) {
                if !piece.fileName.isEmpty { name = piece.fileName }
                data.append(piece.chunk)
                if piece.last {
                    expected = piece.sha256.lowercased()
                    finished = true
                }
            }
        } catch {
            throw HostReadPath.translate(error)
        }
        guard finished, HostMarkdownExport.hex(data) == expected else { throw HostTransportError.malformedResponse("JSON export incomplete") }
        let stem: String
        if name.hasSuffix(".json"), HostMarkdownExport.isSafeRelativePath(name), !name.contains("/") {
            stem = String(name.dropLast(5))
        } else {
            stem = "amai-memory"
        }
        var target = directory.appendingPathComponent(stem + ".json")
        var suffix = 2
        while fm.fileExists(atPath: target.path) {
            target = directory.appendingPathComponent("\(stem)-\(suffix).json")
            suffix += 1
        }
        try data.write(to: temporary)
        do {
            try fm.moveItem(at: temporary, to: target)
        } catch {
            try? fm.removeItem(at: temporary)
            throw error
        }
        // 报告里的条数：从文档本身数（契约的流只带字节）。
        let document = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        func count(_ key: String) -> Int { (document?[key] as? [Any])?.count ?? 0 }
        return .restored(file: target, memories: count("memories"), activities: count("activities"), notes: count("notes"), bytes: data.count)
    }
}
