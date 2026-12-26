import Foundation
import os

/// 经 Hub 时"保存画面"以 Hub 的 `stores_images` 为准（阶段 5）。采集与事后识别每批现问这里。
///
/// Hub 的设置镜像（`AppModel.hubModelSettings`）每次更新时写进来，并记在偏好里：Hub 不可达时沿用最近一次已知的值；
/// 从来没有连上过 Hub 时按**不保存**处理（fail-closed：不知道用户是否允许保存画面时不保存）。每个 Hub 各记各的。
final class HubImagePolicy: Sendable {
    static let defaultsKey = "amai.hostStoresImages"

    private let state: OSAllocatedUnfairLock<Bool>
    private let key: String

    /// - Parameter hub: 远程 Hub 的目录名（`RemoteHub.key`）；nil 是这台 Mac 上的。
    init(hub: String? = nil) {
        key = hub.map { "\(Self.defaultsKey).\($0)" } ?? Self.defaultsKey
        state = OSAllocatedUnfairLock(initialState: UserDefaults.standard.object(forKey: key) as? Bool ?? false)
    }

    var storesImages: Bool { state.withLock { $0 } }

    func update(_ value: Bool) {
        state.withLock { $0 = value }
        if UserDefaults.standard.object(forKey: key) as? Bool != value {
            UserDefaults.standard.set(value, forKey: key)
        }
    }
}
