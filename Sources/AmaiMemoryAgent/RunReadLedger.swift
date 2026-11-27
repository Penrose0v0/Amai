import AmaiCore
import AmaiStore
import Foundation

/// 一次 Agent 运行读到过什么等级的内容：只用于运行记录（`agent_run.read_max_level`）与事后审计。
///
/// 它不决定派生数据的等级。引擎读不到 L4，所以一次运行不会把"绝不能发给云端"的内容带进它写下的活动与记忆；
/// L0–L3 的语义等级由模型在写入时给出，再与关键证据里已有的等级取高（由存储层计算，方案 §4.9）。
public actor RunReadLedger {
    public private(set) var disclosure = Disclosure.nothing
    /// 读取类工具被调用的次数。
    public private(set) var reads = 0

    public init() {}

    public func record(_ disclosure: Disclosure) {
        self.disclosure.merge(disclosure)
        reads += 1
    }
}
