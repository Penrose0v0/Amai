import Foundation
import os

/// 经 Host 时"保存画面"以 Host 的 `stores_images` 为准（阶段 5）。采集与事后识别每批现问这里。
///
/// Host 的设置镜像（`AppModel.hostModelSettings`）每次更新时写进来，并记在偏好里：Host 不可达时沿用最近一次已知的值；
/// 从来没有连上过 Host 时按**不保存**处理（fail-closed：不知道用户是否允许保存画面时不保存）。
final class HostImagePolicy: Sendable {
    static let defaultsKey = "amai.hostStoresImages"

    private let state: OSAllocatedUnfairLock<Bool>

    init() {
        state = OSAllocatedUnfairLock(initialState: UserDefaults.standard.object(forKey: Self.defaultsKey) as? Bool ?? false)
    }

    var storesImages: Bool { state.withLock { $0 } }

    func update(_ value: Bool) {
        state.withLock { $0 = value }
        if UserDefaults.standard.object(forKey: Self.defaultsKey) as? Bool != value {
            UserDefaults.standard.set(value, forKey: Self.defaultsKey)
        }
    }
}
