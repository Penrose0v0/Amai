import AmaiModels
import Foundation

/// 一天的活动一共占了多少时间。活动可以同时进行（一边看视频一边写代码、几台设备各做各的，ADR-0028）：
/// 合计按时间的并集算，同一时刻不论有几件事只算一次；离开、空闲与暂停的时段不是活动，不算。
struct DayActivityStatistics: Sendable, Equatable {
    /// 各条活动时间范围的并集。
    private(set) var total: TimeInterval = 0
    /// 其中有两件以上事情同时进行的时间。
    private(set) var parallel: TimeInterval = 0
    /// 与每条活动同时进行的其他活动（按标识），按开始时间排列。没有的不在里面。
    private(set) var concurrent: [String: [String]] = [:]

    /// 重叠至少这么久，或达到两条中较短一条的一半，才说它们"同时进行"：相邻的两件事在交界处重叠一两分钟不算。
    static let notableOverlap: TimeInterval = 600

    init() {}

    init(_ records: [ActivityRecord]) {
        let activities = records.filter { !$0.isPlaceholder && $0.end > $0.start }.sorted { ($0.start, $0.id) < ($1.start, $1.id) }
        // 同一时刻先结束、后开始：首尾相接的两条不算同时进行。
        let edges = activities.flatMap { [($0.start, 1), ($0.end, -1)] }.sorted { ($0.0, $0.1) < ($1.0, $1.1) }
        var running = 0
        var previous: Date?
        for (time, change) in edges {
            if let previous, running > 0 {
                let passed = time.timeIntervalSince(previous)
                total += passed
                if running > 1 { parallel += passed }
            }
            running += change
            previous = time
        }
        for (index, first) in activities.enumerated() {
            for second in activities[(index + 1)...] {
                guard second.start < first.end else { break }
                let overlap = min(first.end, second.end).timeIntervalSince(second.start)
                let shorter = min(first.end.timeIntervalSince(first.start), second.end.timeIntervalSince(second.start))
                guard overlap >= Self.notableOverlap || overlap >= shorter / 2 else { continue }
                concurrent[first.id, default: []].append(second.id)
                concurrent[second.id, default: []].append(first.id)
            }
        }
    }
}
