import AmaiCore
import Foundation

/// 2026-10-19T03:00:00Z
let base = Date(timeIntervalSince1970: 1_792_378_800)
func at(_ seconds: TimeInterval) -> Date { base.addingTimeInterval(seconds) }

final class TestClock: AmaiClock, @unchecked Sendable {
    private let lock = NSLock()
    private var date: Date
    init(_ date: Date) { self.date = date }
    func now() -> Date { lock.withLock { date } }
    func monotonicNanoseconds() -> UInt64 { 1 }
    func set(_ d: Date) { lock.withLock { date = d } }
}
