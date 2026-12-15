import AmaiCore
import Foundation
import os

/// 按保留期限清理的两个定时任务（D2、D8：文本与图像分别设置）：原来写在 `AppModel` 里（host-client-architecture P9），
/// 间隔、日志与错误处理原样搬过来。时钟与等待可以注入，便于测试。
public enum RetentionJobs {
    /// 两个任务都是每小时一次。
    public static let interval: Duration = .seconds(3600)

    /// 等一个间隔。默认是 `Task.sleep`；被取消时立即返回（循环随之结束）。
    public typealias Sleep = @Sendable (Duration) async -> Void
    public static let taskSleep: Sleep = { try? await Task.sleep(for: $0) }

    /// 按保留期限清理过期的感知文本（每小时一次）。清理只看时间，与抽取、记忆生成是否完成无关。
    /// 没有期限（永久保留）时不启动，返回 nil。
    public static func startTextRetention(
        _ store: AmaiDatabase, retentionDays: Int?, clock: any AmaiClock = SystemClock(), sleep: @escaping Sleep = taskSleep
    ) -> Task<Void, Never>? {
        guard let retentionDays else { return nil }
        return Task.detached(priority: .utility) {
            while !Task.isCancelled {
                await purgeText(store, retentionDays: retentionDays, now: clock.now())
                await sleep(interval)
            }
        }
    }

    /// 一轮文本清理。
    public static func purgeText(_ store: AmaiDatabase, retentionDays: Int, now: Date) async {
        let log = AmaiLog.logger("app")
        let cutoff = now.addingTimeInterval(-Double(retentionDays) * 86_400)
        do {
            let report = try await store.purgeObservations(before: cutoff)
            if report.captures > 0 { log.info("observation retention removed \(report.captures) capture(s)") }
        } catch {
            // 清理失败意味着数据会超过用户设定的期限留存：不能无声。
            log.error("observation retention purge failed: \(String(describing: type(of: error)), privacy: .public)")
        }
    }

    /// 按图像的保留期限清理过期的画面（每小时一次）。只删图像，文字不动。没有期限时不启动，返回 nil。
    public static func startImageRetention(
        _ store: AmaiDatabase, retentionDays: Int?, clock: any AmaiClock = SystemClock(), sleep: @escaping Sleep = taskSleep
    ) -> Task<Void, Never>? {
        guard let retentionDays else { return nil }
        return Task.detached(priority: .utility) {
            while !Task.isCancelled {
                await purgeImages(store, retentionDays: retentionDays, now: clock.now())
                await sleep(interval)
            }
        }
    }

    /// 一轮图像清理。
    public static func purgeImages(_ store: AmaiDatabase, retentionDays: Int, now: Date) async {
        let log = AmaiLog.logger("app")
        do {
            let outcome = try await store.purgeImages(olderThan: now.addingTimeInterval(-Double(retentionDays) * 86_400))
            if outcome.images > 0 { log.info("image retention removed \(outcome.images) image(s)") }
            if outcome.filesNotRemoved > 0 { log.error("image retention could not remove \(outcome.filesNotRemoved) file(s)") }
        } catch {
            log.error("image retention purge failed: \(String(describing: type(of: error)), privacy: .public)")
        }
    }
}
