import AmaiCore
import AmaiMemory
import Foundation

/// 切换之前的归档与回滚用的恢复（refactor-plan §9"记忆迁移"第 1、6 步）。
/// 导入不会调用这两个函数：由上层在切换时调用。
public enum MemoryMigrationArchive {
    public static let prefix = "pre-sqlite-"

    public enum ArchiveError: Error, Equatable {
        case rootMissing
        /// 同名的归档已经存在。不覆盖，也不合并。
        case archiveExists(String)
        /// 复制失败。相对路径。
        case copyFailed(String)
        /// 副本与原文件的内容不一致。相对路径。
        case hashMismatch(String)
        case archiveMissing
        /// 恢复的目标目录不是空的。不覆盖。
        case targetNotEmpty
    }

    public struct Manifest: Codable, Sendable, Equatable {
        public var createdAt: Date
        /// 相对路径 → SHA-256。
        public var files: [String: String]
    }

    public struct RestoreReport: Sendable, Equatable {
        public var files = 0
        /// 是否对照归档时记下的清单核对过哈希。清单不在时只核对"恢复出来的与归档里的一致"。
        public var checkedAgainstManifest = false
    }

    /// 归档清单的位置：与归档目录并排，不放进归档里面——归档目录本身是记忆目录的原样副本。
    public static func manifestURL(for archive: URL) -> URL {
        archive.deletingLastPathComponent().appendingPathComponent(archive.lastPathComponent + ".manifest.json")
    }

    /// 把整个记忆目录原样复制到 `<记忆目录>/.archive/pre-sqlite-<时间戳>/`，逐文件核对哈希。
    ///
    /// 这是迁移里唯一写进记忆目录的操作，而且只新增：不改动、不移动、不删除任何已有文件。
    /// `.archive/` 自身（更早的归档）不复制进去，它原样留在原处。已有同名归档时抛错，不覆盖。
    /// 先复制到一个临时名字的目录，全部核对通过之后才改成正式的名字：中途失败不会留下看起来完整的归档。
    public static func archive(root: URL, now: Date = Date()) throws -> URL {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue else { throw ArchiveError.rootMissing }
        let container = root.appendingPathComponent(MemoryDirectory.archiveDirectory, isDirectory: true)
        let name = prefix + stamp(now)
        let destination = container.appendingPathComponent(name, isDirectory: true)
        guard !fm.fileExists(atPath: destination.path), !fm.fileExists(atPath: manifestURL(for: destination).path) else {
            throw ArchiveError.archiveExists(name)
        }
        let staging = container.appendingPathComponent(".\(name).partial-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        do {
            let files = try copy(from: root, to: staging, skippingTopLevel: [MemoryDirectory.archiveDirectory])
            let manifest = Manifest(createdAt: now, files: files)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try fm.moveItem(at: staging, to: destination)
            try encoder.encode(manifest).write(to: manifestURL(for: destination), options: [.atomic])
            AmaiLog.logger("memory.archive").info("archived \(files.count) files before the switch")
            return destination
        } catch {
            // 清掉的只是这次调用自己刚建的临时目录。
            try? fm.removeItem(at: staging)
            throw error
        }
    }

    /// 把归档恢复到指定的目录（回滚用）。目标必须不存在或是空目录；恢复之后逐文件核对哈希。
    @discardableResult
    public static func restore(archive: URL, to target: URL) throws -> RestoreReport {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: archive.path, isDirectory: &isDirectory), isDirectory.boolValue else { throw ArchiveError.archiveMissing }
        let existed = fm.fileExists(atPath: target.path)
        if existed {
            guard let contents = try? fm.contentsOfDirectory(atPath: target.path), contents.isEmpty else { throw ArchiveError.targetNotEmpty }
        }
        var report = RestoreReport()
        var manifest: Manifest?
        if let data = try? Data(contentsOf: manifestURL(for: archive)) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            manifest = try? decoder.decode(Manifest.self, from: data)
        }
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        do {
            let files = try copy(from: archive, to: target, skippingTopLevel: [])
            if let manifest {
                // 归档自身在归档之后没有被改动或缺失。
                for (path, hash) in manifest.files.sorted(by: { $0.key < $1.key }) where files[path] != hash {
                    throw ArchiveError.hashMismatch(path)
                }
                report.checkedAgainstManifest = true
            }
            report.files = files.count
            return report
        } catch {
            // 目标原本是空的：清掉这次调用自己写进去的东西，让调用方可以重试。
            if let contents = try? fm.contentsOfDirectory(at: target, includingPropertiesForKeys: nil) {
                for url in contents { try? fm.removeItem(at: url) }
            }
            if !existed { try? fm.removeItem(at: target) }
            throw error
        }
    }

    /// 逐文件复制并核对：副本的哈希必须与原文件相同。返回相对路径 → 哈希。隐藏文件也复制；符号链接按链接本身复制。
    private static func copy(from source: URL, to destination: URL, skippingTopLevel skipped: Set<String>) throws -> [String: String] {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(atPath: source.path) else { throw ArchiveError.rootMissing }
        var hashes: [String: String] = [:]
        while let relative = enumerator.nextObject() as? String {
            if let top = relative.split(separator: "/").first, skipped.contains(String(top)) {
                enumerator.skipDescendants()
                continue
            }
            let url = source.appendingPathComponent(relative)
            let target = destination.appendingPathComponent(relative)
            let type = enumerator.fileAttributes?[.type] as? FileAttributeType
            if type == .typeDirectory {
                try fm.createDirectory(at: target, withIntermediateDirectories: true)
                continue
            }
            do {
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.copyItem(at: url, to: target)
            } catch {
                throw ArchiveError.copyFailed(relative)
            }
            guard type == .typeRegular else { continue }
            guard let original = try? Data(contentsOf: url), let copied = try? Data(contentsOf: target) else {
                throw ArchiveError.copyFailed(relative)
            }
            let hash = SchemaMigration.sha256(original)
            guard SchemaMigration.sha256(copied) == hash else { throw ArchiveError.hashMismatch(relative) }
            hashes[relative] = hash
        }
        return hashes
    }

    private static func stamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: date)
    }
}
