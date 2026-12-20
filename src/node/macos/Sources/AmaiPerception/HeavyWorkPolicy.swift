import Foundation

/// 这台设备现在能不能做重活（文字识别、事后识别、读完旧原始缓冲、记忆生成）。
///
/// 电池低于 40%、低电量模式或过热时推迟重活（`PowerProfile` 的 `saver` / `paused`），插电后追赶；
/// 用户正在用助手时后台任务也整批推迟：交互式推理优先，不与它争 GPU 和内存。
/// 原来是 `AppModel` 里的一个闭包（host-client-architecture P8）；判断的顺序与条件没有改变。
/// 两个输入都是注入的：电源档位来自感知层，"交互式推理刚刚在用"来自模型运行时——这个类型不依赖它们的实现。
public struct HeavyWorkPolicy: Sendable {
    /// 发布前的隔离验证（变体包）：总是允许，让验证不受电源与助手的影响。
    public var alwaysAllow: Bool
    public var interactiveRecentlyActive: @Sendable () -> Bool
    public var powerProfile: @Sendable () -> PowerProfile

    public init(
        alwaysAllow: Bool = false, interactiveRecentlyActive: @escaping @Sendable () -> Bool,
        powerProfile: @escaping @Sendable () -> PowerProfile
    ) {
        self.alwaysAllow = alwaysAllow
        self.interactiveRecentlyActive = interactiveRecentlyActive
        self.powerProfile = powerProfile
    }

    public func allows() -> Bool {
        if alwaysAllow { return true }
        if interactiveRecentlyActive() { return false }
        switch powerProfile() {
        case .performance, .balanced: return true
        case .saver, .paused: return false
        }
    }

    /// 交给各条后台流程的判断（它们只认一个闭包）。
    public var predicate: @Sendable () -> Bool {
        let policy = self
        return { policy.allows() }
    }
}
