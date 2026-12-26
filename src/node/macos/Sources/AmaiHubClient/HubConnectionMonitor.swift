import AmaiCore
import Foundation
import Network

/// 到远程 Hub 的连接现在怎么样。
public enum HubConnectionPhase: Sendable, Equatable {
    case connecting
    case connected(HubHandshake)
    /// 暂时连不上（不在同一个网络、Hub 的 Mac 睡着了或 Amai 没有运行）：照常采集，自动重试。
    case unreachable
    /// Hub 不再接受这台设备（被吊销，或 Hub 的数据换过）：要重新配对。
    case needsPairing
    /// 这个地址上的不是配对时的 Hub。
    case identityChanged
    case incompatible(HubHandshake)
}

/// 监视到远程 Hub 的连接：握手（版本是否兼容）加一次登录（设备是否还被接受）。
///
/// 连上之后每 30 秒确认一次；连不上时按 1、2、5、10、30、60 秒重试。要用户处理的三种状态（需要重新配对、Hub 的身份变了、
/// 版本不兼容）重试没有意义，每 5 分钟才看一次：地址可能只是换了网络之后暂时指向别的机器。
/// 网络变化、唤醒时马上重看（`checkNow`）。
public actor HubConnectionMonitor {
    private let client: HubClient
    private let clientVersion: String
    private let onChange: @Sendable (HubConnectionPhase) -> Void
    private var phase = HubConnectionPhase.connecting
    private var loop: Task<Void, Never>?
    private var failures = 0
    private var path: NWPathMonitor?
    private var sleeper: (id: Int, continuation: CheckedContinuation<Void, Never>)?
    private var sleeps = 0
    private var pendingCheck = false

    static let retryDelays: [TimeInterval] = [1, 2, 5, 10, 30, 60]
    static let connectedInterval: TimeInterval = 30
    static let blockedInterval: TimeInterval = 300

    public init(client: HubClient, clientVersion: String, onChange: @escaping @Sendable (HubConnectionPhase) -> Void) {
        self.client = client
        self.clientVersion = clientVersion
        self.onChange = onChange
    }

    public func start() {
        guard loop == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] _ in Task { await self?.checkNow() } }
        monitor.start(queue: DispatchQueue(label: "amai.hub-connection.path"))
        path = monitor
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.sleep(self.checkOnce())
            }
        }
    }

    public func stop() {
        path?.cancel()
        path = nil
        loop?.cancel()
        loop = nil
        wake()
    }

    /// 不等下一次重试，马上再看一次。
    public func checkNow() {
        failures = 0
        if sleeper != nil { wake() } else { pendingCheck = true }
    }

    /// 看一次，返回隔多久再看。
    func checkOnce() async -> TimeInterval {
        let found = await Self.probe(client, clientVersion: clientVersion)
        guard !Task.isCancelled else { return 0 }
        if found != phase {
            phase = found
            AmaiLog.logger("hub-client.monitor").notice("remote hub: \(Self.name(found), privacy: .public)")
            onChange(found)
        }
        switch found {
        case .connected:
            failures = 0
            return Self.connectedInterval
        case .connecting, .unreachable:
            failures += 1
            return Self.retryDelays[min(failures, Self.retryDelays.count) - 1]
        case .needsPairing, .identityChanged, .incompatible:
            return Self.blockedInterval
        }
    }

    static func probe(_ client: HubClient, clientVersion: String) async -> HubConnectionPhase {
        do {
            let handshake = try await client.hello(clientName: "Amai", clientVersion: clientVersion, timeout: 10)
            guard handshake.isCompatible(clientProtocol: client.configuration.protocolVersion) else { return .incompatible(handshake) }
            // 登录只在令牌将到期时才发生；吊销之后已有的令牌立即失效，所以要真的调用一次需要令牌的方法。
            let response = try await client.http(method: "GET", path: "/v1/admin/host-settings", timeout: 10)
            return response.status == 401 ? .needsPairing : .connected(handshake)
        } catch HubTransportError.hubIdentityMismatch {
            return .identityChanged
        } catch HubAuthError.notPaired {
            return .needsPairing
        } catch HubAuthError.rejected(let error) where error.code == .unauthenticated {
            return .needsPairing
        } catch {
            return .unreachable
        }
    }

    private static func name(_ phase: HubConnectionPhase) -> String {
        switch phase {
        case .connecting: "connecting"
        case .connected: "connected"
        case .unreachable: "unreachable"
        case .needsPairing: "needs pairing"
        case .identityChanged: "identity changed"
        case .incompatible: "incompatible"
        }
    }

    private func sleep(_ seconds: TimeInterval) async {
        if pendingCheck {
            pendingCheck = false
            return
        }
        guard loop != nil else { return }
        sleeps += 1
        let id = sleeps
        let timer = Task { [weak self] in
            try? await Deadline.sleep(seconds: max(0.05, seconds))
            await self?.timerFired(id)
        }
        await withCheckedContinuation { sleeper = (id, $0) }
        timer.cancel()
    }

    private func timerFired(_ id: Int) {
        if sleeper?.id == id { wake() }
    }

    private func wake() {
        sleeper?.continuation.resume()
        sleeper = nil
    }
}
