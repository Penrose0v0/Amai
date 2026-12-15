import AmaiCore
import Foundation
import Testing
@testable import AmaiStore

/// 保留期限的两个定时任务（原来在 `AppModel` 里）：间隔、截止时间的算法、没有期限时不启动。时钟与等待都是替身。
@Suite struct RetentionJobsTests {
    final class FixedClock: AmaiClock, @unchecked Sendable {
        private let lock = NSLock()
        private var date: Date
        private(set) var reads = 0
        init(_ date: Date) { self.date = date }
        func now() -> Date { lock.withLock { reads += 1; return date } }
        func monotonicNanoseconds() -> UInt64 { 1 }
    }

    /// 记下每次等待的时长；第 `rounds` 次等待时取消所在的任务，循环随之结束。
    final class CountingSleep: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var durations: [Duration] = []
        let rounds: Int
        init(rounds: Int) { self.rounds = rounds }
        var sleep: RetentionJobs.Sleep {
            { duration in
                let count = self.lock.withLock { self.durations.append(duration); return self.durations.count }
                if count >= self.rounds { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
    }

    static let now = Date(timeIntervalSince1970: 1_792_378_800)

    static func capture(_ store: AmaiDatabase, daysAgo: Double, id: String) async throws {
        _ = try await store.write(CaptureWrite(
            id: id, wallTime: now.addingTimeInterval(-daysAgo * 86_400), monoTime: 1, triggerKind: "timer", origin: "test",
            observations: [ObservationWrite(
                id: "o-\(id)", scope: "window", context: ContextWrite(appName: "Editor"),
                blocks: [BlockWrite(text: "第 \(id) 条", cloudCheck: "rules-2")], ocrState: "fresh", redactionVersion: 2
            )]
        ))
    }

    @Test("a text retention round deletes what is older than the period, counted from the injected clock")
    func textRound() async throws {
        let store = try AmaiDatabase.inMemory()
        try await Self.capture(store, daysAgo: 31, id: "old")
        try await Self.capture(store, daysAgo: 29, id: "recent")
        await RetentionJobs.purgeText(store, retentionDays: 30, now: Self.now)
        #expect(try await store.observation(id: "o-old", as: .owner) == nil)
        #expect(try await store.observation(id: "o-recent", as: .owner) != nil)
    }

    @Test("the loops run hourly, read the clock every round, and are not started without a period")
    func loops() async throws {
        let store = try AmaiDatabase.inMemory()
        #expect(RetentionJobs.startTextRetention(store, retentionDays: nil) == nil)
        #expect(RetentionJobs.startImageRetention(store, retentionDays: nil) == nil)

        try await Self.capture(store, daysAgo: 8, id: "a")
        let clock = FixedClock(Self.now)
        let sleep = CountingSleep(rounds: 3)
        let textTask = RetentionJobs.startTextRetention(store, retentionDays: 7, clock: clock, sleep: sleep.sleep)
        let text = try #require(textTask)
        await text.value
        #expect(sleep.durations == [.seconds(3600), .seconds(3600), .seconds(3600)])
        #expect(clock.reads == 3)
        #expect(try await store.observation(id: "o-a", as: .owner) == nil)

        let imageClock = FixedClock(Self.now)
        let imageSleep = CountingSleep(rounds: 2)
        let imageTask = RetentionJobs.startImageRetention(store, retentionDays: 30, clock: imageClock, sleep: imageSleep.sleep)
        let images = try #require(imageTask)
        await images.value
        #expect(imageSleep.durations == [.seconds(3600), .seconds(3600)] && imageClock.reads == 2)
    }

    @Test("a cancelled loop stops before its next round")
    func cancellation() async throws {
        let store = try AmaiDatabase.inMemory()
        let clock = FixedClock(Self.now)
        let slow: RetentionJobs.Sleep = { _ in try? await Task.sleep(for: .seconds(60)) }
        let started = RetentionJobs.startTextRetention(store, retentionDays: 1, clock: clock, sleep: slow)
        let task = try #require(started)
        task.cancel()
        await task.value
        #expect(clock.reads <= 1)
    }
}
