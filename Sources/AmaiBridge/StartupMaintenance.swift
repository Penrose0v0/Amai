import AmaiCore
import AmaiStore
import Foundation
import os

/// 主数据库启动时的一次维护：完整性检查 → 本地 L4 检测的补做 → 图像目录的孤儿清扫。原来写在 `AppModel` 里
///（host-client-architecture P9）；顺序、日志与错误处理原样搬过来：每一步出错只记日志（只有错误类型），不影响下一步。
public enum StartupMaintenance {
    /// 三个步骤，可以替换（测试用替身）。返回值只用于日志。
    public struct Steps: Sendable {
        /// 返回发现的问题条数。
        public var integrityCheck: @Sendable () async throws -> Int
        /// 返回重新检测的条数。
        public var recheckCloudProhibition: @Sendable () async throws -> Int
        public var sweepBlobs: @Sendable () async throws -> BlobSweepReport

        public init(
            integrityCheck: @escaping @Sendable () async throws -> Int,
            recheckCloudProhibition: @escaping @Sendable () async throws -> Int,
            sweepBlobs: @escaping @Sendable () async throws -> BlobSweepReport
        ) {
            self.integrityCheck = integrityCheck
            self.recheckCloudProhibition = recheckCloudProhibition
            self.sweepBlobs = sweepBlobs
        }

        /// 正式的三步。没有 Bridge（没有 L4 检测器）时不做补做。
        public static func standard(store: AmaiDatabase, bridge: ObservationBridge?) -> Steps {
            Steps(
                integrityCheck: { try await store.integrityProblems().count },
                recheckCloudProhibition: { try await bridge?.recheckCloudProhibition() ?? 0 },
                sweepBlobs: { try await store.sweepBlobs() }
            )
        }
    }

    public static func run(_ steps: Steps) async {
        let log = AmaiLog.logger("app")
        do {
            let problems = try await steps.integrityCheck()
            if problems > 0 { log.error("observation store integrity check reported \(problems) problem(s)") }
        } catch {
            log.error("observation store integrity check failed: \(String(describing: type(of: error)), privacy: .public)")
        }
        // 本地 L4 检测的规则升级后，旧内容不应继续按旧结论对模型可见：启动时把由旧版本检测的、以及没检测过的内容重新检测一遍。
        do {
            let rechecked = try await steps.recheckCloudProhibition()
            if rechecked > 0 { log.info("re-ran the local cloud-prohibition check on \(rechecked) item(s)") }
        } catch {
            log.error("cloud-prohibition recheck failed: \(String(describing: type(of: error)), privacy: .public)")
        }
        // 上次退出前没删完的图像文件、写到一半的临时文件：清扫掉。只动图像目录里自己格式的文件。
        do {
            let swept = try await steps.sweepBlobs()
            if swept.orphanFiles + swept.trashedFiles + swept.missingFiles > 0 {
                log.info("image store sweep: \(swept.orphanFiles) orphan, \(swept.trashedFiles) trashed, \(swept.missingFiles) missing")
            }
        } catch {
            log.error("image store sweep failed: \(String(describing: type(of: error)), privacy: .public)")
        }
    }
}
