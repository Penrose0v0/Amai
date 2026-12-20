import AmaiModels
import Foundation

/// 迁移到主数据库之后仍留在磁盘上的旧数据与备份：旧架构的抽取结果与索引、迁移前的记忆归档、升级备份。
///
/// 迁移从不删除它们（refactor-plan §9：不自动删除任何已有数据），它们是回到旧版本的依据。但它们也是用户数据的副本：
/// 在主窗口里删除一段时间的记录并不会改动这些副本。所以要让用户看得到它们占了多少空间，并能在确认之后一次删掉。
/// Hub 拒绝接管还有未迁移 v0.2 数据的安装（这时应用不运行），所以能走到这里的安装都已经迁移完成。
public enum UpgradeRemnants {
    public struct Item: Sendable, Equatable {
        public enum Kind: String, Sendable, CaseIterable {
            /// 旧架构的抽取结果（`extracted/`、`extracted.bak-*`）。
            case extracted
            /// 旧整理留下的每日快照（`snapshots/`）。
            case snapshots
            /// 迁移前的记忆目录归档（`<记忆目录>/.archive/` 下）。
            case memoryArchive
            /// 应用内升级与命令行切换时做的备份（`upgrade-backup-*`、`switch-archive-*`、`rollback-archive-*`）。
            case backup
            /// 旧 Markdown 记忆的检索索引与旧同步、整理的状态文件（可重建的派生数据）。
            case legacyIndex
        }

        public var kind: Kind
        public var url: URL
        public var bytes: Int64
    }

    /// 列出存在的项目与各自占用的空间。只读目录结构与文件大小，不读内容。
    public static func scan(_ paths: UpgradePaths) -> [Item] {
        candidates(paths).compactMap { kind, url in
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            let bytes = size(of: url)
            // 空目录不算（例如应用每次启动都会创建的空 `extracted/`）。
            guard bytes > 0 else { return nil }
            return Item(kind: kind, url: url, bytes: bytes)
        }
    }

    /// 删除给定的项目。返回没能删掉的那些；主数据库、当前的记忆导出与配置都不在候选里，不会被碰到。
    @discardableResult
    public static func remove(_ items: [Item], from paths: UpgradePaths) -> [Item] {
        // 只删这次扫描认得的路径：调用方传进来的列表不能把别的东西带进来。
        let allowed = Set(candidates(paths).map { $0.1.standardizedFileURL.path })
        var failed: [Item] = []
        for item in items {
            guard allowed.contains(item.url.standardizedFileURL.path) else {
                failed.append(item)
                continue
            }
            do {
                try FileManager.default.removeItem(at: item.url)
            } catch {
                if FileManager.default.fileExists(atPath: item.url.path) { failed.append(item) }
            }
        }
        return failed
    }

    private static func candidates(_ paths: UpgradePaths) -> [(Item.Kind, URL)] {
        let fm = FileManager.default
        var result: [(Item.Kind, URL)] = [(.extracted, paths.extracted)]
        let support = (try? fm.contentsOfDirectory(at: paths.support, includingPropertiesForKeys: nil)) ?? []
        for url in support.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let name = url.lastPathComponent
            if name.hasPrefix("extracted.bak-") { result.append((.extracted, url)) }
            if name == "snapshots" { result.append((.snapshots, url)) }
            if ["upgrade-backup-", "switch-archive-", "rollback-archive-"].contains(where: name.hasPrefix) {
                result.append((.backup, url))
            }
        }
        let archive = paths.memory.appendingPathComponent(MemoryDirectory.archiveDirectory, isDirectory: true)
        for url in ((try? fm.contentsOfDirectory(at: archive, includingPropertiesForKeys: nil)) ?? [])
            .sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let name = url.lastPathComponent
            if name.hasPrefix("pre-sqlite-") || name == "schema-v1" { result.append((.memoryArchive, url)) }
        }
        let index = paths.support.appendingPathComponent("index", isDirectory: true)
        for name in ["memory.sqlite", "memory.sqlite-wal", "memory.sqlite-shm", "memory-sync.json", "consolidation.json"] {
            result.append((.legacyIndex, index.appendingPathComponent(name)))
        }
        return result
    }

    private static func size(of url: URL) -> Int64 {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey]
        func fileSize(_ file: URL) -> Int64 {
            guard let values = try? file.resourceValues(forKeys: keys), values.isRegularFile == true else { return 0 }
            return Int64(values.totalFileAllocatedSize ?? values.fileSize ?? 0)
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return 0 }
        guard isDirectory.boolValue else { return fileSize(url) }
        var total: Int64 = 0
        if let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys)) {
            for case let file as URL in enumerator { total += fileSize(file) }
        }
        return total
    }
}
