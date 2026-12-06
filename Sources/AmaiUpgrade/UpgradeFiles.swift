import AmaiMemory
import CryptoKit
import Foundation

/// 迁移用到的文件操作：逐文件哈希、目录大小、磁盘剩余空间。只读源目录。
enum UpgradeFiles {
    enum FileError: Error {
        /// 目录里的某个文件读不出来。相对路径。
        case unreadable(String)
    }

    /// Finder 浏览目录时会随手改写它，不是用户的内容：不参与"源文件是否被改过"的比较。
    static let ignoredNames: Set<String> = [".DS_Store"]

    /// 目录下全部普通文件的相对路径 → SHA-256。目录不存在时为空。符号链接不跟随，也不算普通文件。
    /// - Parameters:
    ///   - skippingTopLevel: 跳过的顶层名字（记忆目录的 `.archive`：迁移自己会往里加归档）。
    ///   - includingIgnored: 是否包含 `.DS_Store`。与归档清单比较时要包含（归档原样复制了它）。
    static func hashes(in root: URL, skippingTopLevel: Set<String> = [], includingIgnored: Bool = false) throws -> [String: String] {
        var result: [String: String] = [:]
        // 用相对路径的枚举：按绝对路径截前缀在 /var 与 /private/var 这样的符号链接下会对不上。
        guard let enumerator = FileManager.default.enumerator(atPath: root.path) else { return [:] }
        while let relative = enumerator.nextObject() as? String {
            if let top = relative.split(separator: "/").first, skippingTopLevel.contains(String(top)) {
                enumerator.skipDescendants()
                continue
            }
            guard enumerator.fileAttributes?[.type] as? FileAttributeType == .typeRegular else { continue }
            if !includingIgnored, ignoredNames.contains((relative as NSString).lastPathComponent) { continue }
            guard let hash = sha256(of: root.appendingPathComponent(relative)) else { throw FileError.unreadable(relative) }
            result[relative] = hash
        }
        return result
    }

    /// 目录里既不是普通文件也不是目录的条目（符号链接等），相对路径。隐藏的文件与目录不看。
    ///
    /// 导入只读普通文件，也不跟着符号链接走进别的目录：一个链接到别处的 `work.md` 或 `daily/` 会被它**无声地**跳过。
    /// 迁移把它们与"不归迁移管的文件"一样列给用户，而不是当作没有。
    static func linkedEntries(in root: URL) -> [String] {
        guard let enumerator = FileManager.default.enumerator(atPath: root.path) else { return [] }
        var result: [String] = []
        while let relative = enumerator.nextObject() as? String {
            if (relative as NSString).lastPathComponent.hasPrefix(".") {
                enumerator.skipDescendants()
                continue
            }
            let type = enumerator.fileAttributes?[.type] as? FileAttributeType
            if type != .typeRegular, type != .typeDirectory { result.append(relative) }
        }
        return result.sorted()
    }

    /// 分块读取：`extracted/` 里的观察记录可以有几十 MB，不整个读进内存。
    static func sha256(of file: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        do {
            while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
                hasher.update(data: chunk)
            }
        } catch {
            return nil
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// 目录下全部普通文件的字节数之和。
    static func size(of root: URL, skippingTopLevel: Set<String> = []) -> Int64 {
        guard let enumerator = FileManager.default.enumerator(atPath: root.path) else { return 0 }
        var total: Int64 = 0
        while let relative = enumerator.nextObject() as? String {
            if let top = relative.split(separator: "/").first, skippingTopLevel.contains(String(top)) {
                enumerator.skipDescendants()
                continue
            }
            let attributes = enumerator.fileAttributes
            guard attributes?[.type] as? FileAttributeType == .typeRegular else { continue }
            total += (attributes?[.size] as? NSNumber)?.int64Value ?? 0
        }
        return total
    }

    static func fileSize(_ url: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
    }

    /// 主数据库的三个文件：库本身、WAL 与共享内存索引。
    static func databaseFiles(_ database: URL) -> [URL] {
        [database, URL(fileURLWithPath: database.path + "-wal"), URL(fileURLWithPath: database.path + "-shm")]
    }

    /// 目录里没有别人的东西了（只剩 Finder 的 `.DS_Store` 也算空）。
    static func isEffectivelyEmpty(_ directory: URL) -> Bool {
        guard let contents = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return false }
        return contents.allSatisfy(ignoredNames.contains)
    }

    /// `yyyyMMdd-HHmmss`，备份目录的名字用。
    static func stamp(_ date: Date, timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        formatter.timeZone = timeZone
        return formatter.string(from: date)
    }
}

/// 某个路径所在卷的剩余空间。
struct DiskProbe: Sendable, Equatable {
    /// 卷的标识：只用来判断两个目录是否在同一个卷上。
    var volume: String
    var available: Int64

    /// 读系统的值。路径还不存在时看它最近的已存在的上级目录。读不到返回 nil（那就不拦，也不假装空间足够）。
    static func system(_ url: URL) -> DiskProbe? {
        var current = url.standardizedFileURL
        let fm = FileManager.default
        while !fm.fileExists(atPath: current.path), current.path != "/" {
            current = current.deletingLastPathComponent()
        }
        let keys: Set<URLResourceKey> = [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey, .volumeURLKey]
        guard let values = try? current.resourceValues(forKeys: keys) else { return nil }
        // "重要用途"的值算上了系统可以腾出来的空间；有的卷上它是 0，这时退回普通的剩余空间。
        var available = values.volumeAvailableCapacityForImportantUsage ?? 0
        if available <= 0 { available = Int64(values.volumeAvailableCapacity ?? 0) }
        guard available > 0 else { return nil }
        return DiskProbe(volume: values.volume?.path ?? "/", available: available)
    }
}

/// 迁移需要的磁盘空间，按卷分摊。
struct DiskRequirement: Sendable, Equatable {
    /// 余量：数据库页的开销、日志、导出时的临时文件。
    static let margin: Int64 = 200 << 20

    struct Shortfall: Sendable, Equatable {
        var needed: Int64
        var available: Int64
    }

    /// 同一个卷上合计：记忆目录 × 3（归档一份、演练库一份、导入正式库一份）+ 主数据库 × 2（快照一份、
    /// 回滚时换回去之前的暂存一份）+ 余量。几个目录不在同一个卷上时，各卷只算落在它上面的那几份。
    static func check(
        paths: UpgradePaths, memoryBytes: Int64, databaseBytes: Int64, probe: (URL) -> DiskProbe?
    ) -> (shortfall: Shortfall?, lines: [String]) {
        // (目录, 落在这个目录所在卷上的字节数)
        let parts: [(URL, Int64)] = [
            (paths.memory, memoryBytes),
            (paths.support, memoryBytes + databaseBytes),
            (paths.store, memoryBytes + databaseBytes),
        ]
        var needed: [String: Int64] = [:]
        var available: [String: Int64] = [:]
        var unknown = 0
        for (url, bytes) in parts {
            guard let disk = probe(url) else {
                unknown += 1
                continue
            }
            needed[disk.volume, default: margin] += bytes
            available[disk.volume] = min(available[disk.volume] ?? disk.available, disk.available)
        }
        var lines = ["disk: memoryBytes=\(memoryBytes) databaseBytes=\(databaseBytes) volumes=\(needed.count) unknown=\(unknown)"]
        var shortfall: Shortfall?
        for volume in needed.keys.sorted() {
            let need = needed[volume] ?? 0
            let free = available[volume] ?? 0
            lines.append("disk: needed=\(need) available=\(free)")
            if free < need, shortfall == nil { shortfall = Shortfall(needed: need, available: free) }
        }
        return (shortfall, lines)
    }
}
