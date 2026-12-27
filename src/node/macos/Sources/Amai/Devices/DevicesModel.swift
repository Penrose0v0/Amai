import enum AmaiCore.AmaiLog
import struct AmaiCore.AmaiInstance
import AmaiHubClient
import AmaiHubIngest
import AppKit
import Foundation
import Observation
import SystemConfiguration

/// 设置的「设备」页与配对确认窗口的状态（ADR-0026、ADR-0027）。
///
/// 两种角色都在这里：这台 Mac 就是 Hub 时，决定是否接受其他设备、确认它们的配对请求；这台 Mac 连接着另一台 Mac 上的 Hub 时，
/// 显示连接状态与换下来的发件箱。两边都能看设备列表、吊销设备。
@MainActor
@Observable
final class DevicesModel {
    struct Environment {
        var client: HubClient?
        var defaults = UserDefaults.standard
        /// 在用的远程 Hub；nil 表示用的是这台 Mac 上的。
        var remote: RemoteHub?
        /// App 自己启动的 Hub（一体形态）：只有这时能改网络监听。
        var managesHub = false
        var ingest: HubIngestPipeline?
    }

    private let env: Environment
    /// 换了 Hub 或地址之后重新启动 App。
    @ObservationIgnored var relaunch: @MainActor () -> Void = {}
    /// 监听的设置变了：重做同步里的那一步（失败时它会一直重试）。
    @ObservationIgnored var networkPreferenceChanged: @MainActor () -> Void = {}

    init(env: Environment) {
        self.env = env
        networkEnabled = env.defaults.bool(forKey: Self.networkEnabledKey)
        networkHost = env.defaults.string(forKey: Self.networkHostKey) ?? ""
        known = RemoteHub.known(in: env.defaults)
    }

    var remote: RemoteHub? { env.remote }
    var managesHub: Bool { env.managesHub }
    var ingest: HubIngestPipeline? { env.ingest }
    /// 配对过、现在没有在用的 Hub（可以直接接回去）。
    private(set) var known: RemoteHub?

    // MARK: 到远程 Hub 的连接

    var connection: HubConnectionPhase = .connecting

    /// 菜单里的问题提示。正常或还在连接时为 nil。
    var connectionIssue: String? {
        guard let remote else { return nil }
        switch connection {
        case .connecting, .connected: return nil
        case .unreachable: return String(localized: "连不上「\(remote.name)」上的 Amai Hub。屏幕记录先保存在这台 Mac 上，连上之后自动补传。")
        case .needsPairing: return String(localized: "「\(remote.name)」上的 Amai Hub 不再接受这台 Mac，需要重新配对。")
        case .identityChanged: return String(localized: "这个地址上的不是配对时的 Amai Hub。如果那台 Mac 重装过 Amai，请重新配对。")
        case .incompatible(let handshake): return String(localized: "Hub 的版本（\(handshake.hostVersion)）与这个 App 不兼容。")
        }
    }

    // MARK: 允许其他设备连接（这台 Mac 是 Hub）

    private static let networkEnabledKey = "hubNetworkEnabled", networkHostKey = "hubNetworkHost", networkPortKey = "hubNetworkPort"

    private(set) var networkEnabled: Bool
    /// 只在这个地址上监听；空表示所有网络。
    private(set) var networkHost: String
    private(set) var network: HubNetworkAccess?
    private(set) var networkError: String?

    private var networkPort: UInt16 {
        UInt16(clamping: env.defaults.integer(forKey: Self.networkPortKey)).nonZero ?? AmaiInstance.current.hubNetworkPort
    }

    private var requestedListen: String {
        guard networkEnabled else { return "" }
        let host = networkHost.isEmpty ? "" : networkHost.contains(":") ? "[\(networkHost)]" : networkHost
        return "\(host):\(networkPort)"
    }

    /// 在新设备上可以输入的地址：缺省端口不写。
    var reachableAddresses: [String] {
        let hosts = networkHost.isEmpty ? LocalAddresses.current() : [networkHost]
        guard networkPort != RemotePairing.defaultPort else { return hosts }
        return hosts.map { "\($0):\(networkPort)" }
    }

    func setNetwork(enabled: Bool? = nil, host: String? = nil) {
        if let enabled { networkEnabled = enabled }
        if let host { networkHost = host }
        env.defaults.set(networkEnabled, forKey: Self.networkEnabledKey)
        env.defaults.set(networkHost, forKey: Self.networkHostKey)
        networkError = nil
        networkPreferenceChanged()
    }

    /// 让 Hub 按这里的设置监听。Hub 不持久化它：每次就绪之后做一遍（`HubReadySync` 的一步，失败时退避重试）。
    func applyNetwork() async throws {
        guard env.managesHub, let client = env.client else { return }
        do {
            network = try await client.setNetworkAccess(listen: requestedListen)
            networkError = nil
        } catch {
            network = nil
            networkError = Self.networkMessage(error)
            throw error
        }
    }

    private static func networkMessage(_ error: any Error) -> String {
        if let call = error as? HubCallError, call.httpStatus == 409 {
            return String(localized: "这个地址现在用不了（网络没有连上，或端口被其他程序占用）。Amai 会自动重试。")
        }
        return String(localized: "连不上 Amai Hub。")
    }

    // MARK: 设备

    private(set) var devices: [HubDevice] = []
    private(set) var devicesError: String?

    /// 没有吊销的在前；Hub 本机的管理身份不是用户的设备，不列出。
    func loadDevices() async {
        guard let client = env.client else { return }
        do {
            devices = try await client.devices().filter { !$0.isHub && $0.revokedAt == nil }
                .sorted { ($0.isCaller ? 0 : 1, $0.pairedAt) < ($1.isCaller ? 0 : 1, $1.pairedAt) }
            devicesError = nil
        } catch {
            devicesError = String(localized: "连不上 Amai Hub。")
        }
        if !env.managesHub || network != nil { return }
        network = try? await client.networkAccess()
    }

    func revoke(_ device: HubDevice) async {
        guard let client = env.client else { return }
        do {
            try await client.revokeDevice(device.id)
            await loadDevices()
        } catch {
            devicesError = String(localized: "没有移除「\(device.name)」，请稍后再试。")
        }
    }

    // MARK: 确认其他设备的配对请求

    enum Approval: Equatable {
        case asking(HubPairingRequest)
        case code(HubPairingRequest, String)
        case finished(HubPairingRequest)
        case failed(HubPairingRequest, String)

        var request: HubPairingRequest {
            switch self {
            case .asking(let r), .code(let r, _), .finished(let r), .failed(let r, _): r
            }
        }
    }

    /// 正在问用户的请求。一次只问一个。
    private(set) var approval: Approval? {
        didSet { if (approval == nil) != (oldValue == nil) { onApprovalChange?(approval != nil) } }
    }
    @ObservationIgnored var onApprovalChange: ((Bool) -> Void)?
    /// 用户关掉窗口、没有回答的请求：不再弹出，让它自己过期。
    private var ignored: Set<String> = []
    private var approving = false
    private var polling: Task<Void, Never>?

    /// 现在有没有可能出现配对请求。
    private var canReceiveRequests: Bool {
        if case .connected = connection { return true }
        return env.managesHub && network?.listen.isEmpty == false
    }

    func startPolling() {
        guard polling == nil, env.client != nil else { return }
        polling = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if self.canReceiveRequests || self.approval != nil { await self.pollRequests() }
                // 经网络时慢一些；正在等新设备输入验证码时快一些。
                let seconds: Double = self.approval != nil ? 1.5 : self.env.managesHub ? 2 : 8
                try? await Task.sleep(for: .seconds(seconds))
            }
        }
    }

    func stopPolling() {
        polling?.cancel()
        polling = nil
    }

    func pollRequests() async {
        guard let client = env.client, let requests = try? await client.pairingRequests(), !approving else { return }
        handle(requests)
    }

    func handle(_ requests: [HubPairingRequest]) {
        if let approval {
            let id = approval.request.id
            let state = requests.first { $0.id == id }?.state ?? .expired
            switch approval {
            case .asking:
                // 对方取消重来、过期，或在另一台设备上回答过了。
                if state != .pending { self.approval = nil }
            case .code(let request, _):
                switch state {
                case .completed:
                    self.approval = .finished(request)
                    Task { await loadDevices() }
                case .pending, .approved: break
                case .failed: self.approval = .failed(request, String(localized: "验证码输错的次数太多，请在新设备上重新开始。"))
                case .denied, .expired: self.approval = .failed(request, String(localized: "验证码已过期，请在新设备上重新开始。"))
                }
            case .finished, .failed: break
            }
        }
        if approval == nil, let next = requests.first(where: { $0.state == .pending && !ignored.contains($0.id) }) {
            approval = .asking(next)
        }
    }

    func approve() async {
        guard case .asking(let request)? = approval, let client = env.client, !approving else { return }
        approving = true
        defer { approving = false }
        do {
            approval = .code(request, try await client.approvePairing(request.id))
        } catch {
            approval = .failed(request, String(localized: "请求已经失效，请在新设备上重新开始。"))
        }
    }

    func deny() async {
        guard case .asking(let request)? = approval, let client = env.client else { return }
        ignored.insert(request.id)
        approval = nil
        try? await client.denyPairing(request.id)
    }

    /// 关掉窗口。还没有回答的请求不当作拒绝。
    func dismissApproval() {
        if let approval { ignored.insert(approval.request.id) }
        approval = nil
    }

    // MARK: 把这台 Mac 连接到另一台 Mac 上的 Hub

    enum Joining: Equatable {
        case address
        case requesting
        /// 等对方确认。
        case waiting(hub: String)
        case code(hub: String)
        case checking(hub: String)
        case done(hub: String)

        var isBusy: Bool {
            switch self {
            case .requesting, .checking: true
            default: false
            }
        }
    }

    private(set) var joining: Joining?
    private(set) var joiningError: String?
    var joiningAddress = ""
    private var pairing: RemotePairing?
    private var joiningTask: Task<Void, Never>?

    func beginJoining() {
        joiningAddress = (env.remote ?? known)?.address.shortText ?? ""
        joiningError = nil
        joining = .address
    }

    func cancelJoining() {
        joiningTask?.cancel()
        joiningTask = nil
        if let pairing { Task { await pairing.close() } }
        pairing = nil
        joining = nil
    }

    func requestJoining() {
        guard joining == .address else { return }
        joiningError = nil
        joining = .requesting
        let address = joiningAddress
        joiningTask = Task {
            do {
                let pairing = try await RemotePairing.request(address: address, deviceName: Self.deviceName)
                guard !Task.isCancelled else { return await pairing.close() }
                self.pairing = pairing
                let hub = Self.displayName(pairing.hubName, fallback: pairing.address.host)
                joining = .waiting(hub: hub)
                await waitForApproval(pairing, hub: hub)
            } catch {
                guard !Task.isCancelled else { return }
                restartJoining(Self.joiningMessage(error))
            }
        }
    }

    private func waitForApproval(_ pairing: RemotePairing, hub: String) async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(1.5))
            // 输入验证码、核对期间也看着：请求可能在这时过期。暂时连不上不算失败。
            guard !Task.isCancelled, let state = try? await pairing.state(), !Task.isCancelled else { continue }
            switch (state, joining) {
            case (.pending, _): break
            case (.approved, .waiting?): joining = .code(hub: hub)
            case (.approved, _), (.completed, _): break
            case (_, .checking?): break
            case (.denied, _): return restartJoining(String(localized: "对方没有允许这台 Mac 连接。"))
            case (.failed, _): return restartJoining(String(localized: "验证码输错的次数太多，请重新开始。"))
            case (.expired, _): return restartJoining(String(localized: "请求已过期，请重新开始。"))
            }
            if case .done? = joining { return }
        }
    }

    private func restartJoining(_ message: String) {
        joiningTask?.cancel()
        joiningTask = nil
        if let pairing { Task { await pairing.close() } }
        pairing = nil
        joiningError = message
        joining = .address
    }

    func submitCode(_ code: String) async {
        guard let pairing, case .code(let hub)? = joining else { return }
        joiningError = nil
        joining = .checking(hub: hub)
        do {
            switch try await pairing.complete(code: code) {
            case .wrongCode(let left) where left > 0:
                joiningError = String(localized: "验证码不对，还可以再试 \(left) 次。")
                joining = .code(hub: hub)
            case .wrongCode:
                restartJoining(String(localized: "验证码输错的次数太多，请重新开始。"))
            case .paired(let identity):
                try Self.keyStore(pairing.address).save(identity)
                let hubEntry = RemoteHub(address: pairing.address, deviceId: identity.deviceId, name: hub)
                hubEntry.save(to: env.defaults)
                RemoteHub.setInUse(true, defaults: env.defaults)
                known = hubEntry
                joiningTask?.cancel()
                joining = .done(hub: hub)
            }
        } catch let error as HubTransportError where error != .hubIdentityMismatch {
            // 网络断了一下：验证码还有效，可以再试。
            joiningError = Self.joiningMessage(error)
            joining = .code(hub: hub)
        } catch {
            restartJoining(Self.joiningMessage(error))
        }
    }

    func finishJoining() { relaunch() }

    /// 接回配对过的 Hub，或改用这台 Mac 上的。两边的数据都留在原处，不迁移。
    func switchHub(toRemote: Bool) {
        RemoteHub.setInUse(toRemote, defaults: env.defaults)
        relaunch()
    }

    private static func joiningMessage(_ error: any Error) -> String {
        switch error {
        case RemotePairing.Failure.invalidAddress:
            return String(localized: "地址的格式不对。可以输入 IP 地址或主机名，例如 192.168.1.5。")
        case RemotePairing.Failure.hubNotVerified, HubTransportError.hubIdentityMismatch:
            return String(localized: "无法确认对方就是你要连接的 Mac，没有完成配对。请检查地址后重新开始。")
        case let call as HubCallError where call.code == .resourceExhausted || call.httpStatus == 429:
            return String(localized: "那台 Mac 暂时不接受新的请求（刚拒绝过，或请求太多）。几分钟后再试。")
        case let call as HubCallError where call.code == .unimplemented || call.httpStatus == 404:
            return String(localized: "那台 Mac 上的 Amai 版本太旧，请先更新。")
        case is HubTransportError:
            return String(localized: "连不上这个地址。请确认两台 Mac 在同一个网络、那台 Mac 上的 Amai 正在运行，并且在设置的「设备」里打开了「允许其他设备连接」。如果系统问过是否允许 Amai 查找本地网络上的设备，需要选择允许。")
        case is KeychainDeviceKeyStore.KeychainFailure:
            return String(localized: "没能把这台 Mac 的密钥保存到钥匙串，没有完成配对。")
        default:
            return String(localized: "配对没有完成，请重新开始。")
        }
    }

    // MARK: 远程 Hub 的地址

    private(set) var addressMessage: String?
    private(set) var isChangingAddress = false

    /// Hub 换了地址（路由器重新分配了 IP）：证书指纹相同就是同一个 Hub，不用重新配对。
    func changeAddress(_ typed: String) async {
        guard var hub = env.remote, !isChangingAddress else { return }
        isChangingAddress = true
        defer { isChangingAddress = false }
        do {
            guard let normalized = RemotePairing.normalizedAddress(typed), let seen = try await RemotePairing.seenAddress(normalized) else {
                addressMessage = Self.joiningMessage(RemotePairing.Failure.invalidAddress)
                return
            }
            guard seen.fingerprint == hub.address.fingerprint else {
                addressMessage = String(localized: "这个地址上的不是现在连接的 Hub。要换成它，请重新配对。")
                return
            }
            hub.address = seen
            hub.save(to: env.defaults)
            relaunch()
        } catch {
            addressMessage = Self.joiningMessage(error)
        }
    }

    // MARK: 换下来的发件箱

    private(set) var setAside: [SetAsideOutbox] = []
    private(set) var recovering: String?
    private(set) var recoveryMessage: String?

    func loadSetAside() async {
        guard recovering == nil, let outboxes = env.ingest?.setAside else { return }
        setAside = await outboxes.waiting()
    }

    /// 换下来的发件箱是不是同一个 Hub 上的。
    func isSameHub(_ item: SetAsideOutbox) -> Bool { env.remote.map { RemoteHub.key($0.address.fingerprint) == item.hub } ?? false }

    func recover(_ item: SetAsideOutbox) async {
        guard recovering == nil, let ingest = env.ingest else { return }
        recovering = item.id
        recoveryMessage = nil
        do {
            let count = try await ingest.recover(item)
            recoveryMessage = String(localized: "已恢复 \(count) 条，正在上传。")
        } catch {
            AmaiLog.logger("app").error("recovering a set-aside outbox failed: \(String(describing: type(of: error)), privacy: .public)")
            recoveryMessage = String(localized: "没有全部恢复，剩下的还在，可以再试一次。")
        }
        recovering = nil
        await loadSetAside()
    }

    func discard(_ item: SetAsideOutbox) async {
        guard recovering == nil else { return }
        do { try await env.ingest?.setAside?.discard(item) } catch { recoveryMessage = String(localized: "没有删除，请稍后再试。") }
        await loadSetAside()
    }

    // MARK: -

    nonisolated static func keyStore(_ address: RemoteHubAddress) -> KeychainDeviceKeyStore {
        KeychainDeviceKeyStore(service: AmaiInstance.current.hubDeviceKeyService, account: address.fingerprint)
    }

    static var deviceName: String { Host.current().localizedName ?? "Mac" }

    private static func displayName(_ name: String, fallback: String) -> String {
        let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? fallback : cleaned
    }
}

extension DevicesModel {
    /// 隔离预览与截图用：不连接任何 Hub，直接给出状态。
    static func preview(
        remote: RemoteHub? = nil, connection: HubConnectionPhase = .connecting, devices: [HubDevice] = [], network: HubNetworkAccess? = nil,
        approval: Approval? = nil, joining: Joining? = nil, joiningError: String? = nil, setAside: [SetAsideOutbox] = []
    ) -> DevicesModel {
        let model = DevicesModel(env: Environment(client: nil, defaults: UserDefaults(suiteName: "amai-devices-preview")!, remote: remote, managesHub: remote == nil))
        model.connection = connection
        model.devices = devices
        model.network = network
        model.networkEnabled = network != nil
        model.approval = approval
        model.joining = joining
        model.joiningError = joiningError
        model.setAside = setAside
        return model
    }
}

extension RemoteHubAddress {
    /// 给用户看、也能原样输入的写法：缺省端口不写。
    var shortText: String { port == RemotePairing.defaultPort ? host : text }
}

private extension UInt16 {
    var nonZero: UInt16? { self == 0 ? nil : self }
}

/// 这台 Mac 在各个网络上的地址。
enum LocalAddresses {
    /// 与 `host` 说话时这台 Mac 用的地址。不发出任何东西：连接一个 UDP 套接字只是让系统选好路由。
    static func facing(_ host: String, port: UInt16) -> String? {
        var hints = addrinfo(), list: UnsafeMutablePointer<addrinfo>?
        hints.ai_socktype = SOCK_DGRAM
        guard getaddrinfo(host, String(port), &hints, &list) == 0, let first = list?.pointee else { return nil }
        defer { freeaddrinfo(list) }
        let fd = socket(first.ai_family, SOCK_DGRAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var own = sockaddr_storage(), size = socklen_t(MemoryLayout<sockaddr_storage>.size)
        return withUnsafeMutablePointer(to: &own) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                guard connect(fd, first.ai_addr, first.ai_addrlen) == 0, getsockname(fd, address, &size) == 0 else { return nil }
                return numeric(address)
            }
        }
    }

    private static func numeric(_ address: UnsafePointer<sockaddr>) -> String? {
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { return nil }
        return String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// 已连接的网络接口的 IPv4 地址，最后是 Bonjour 名称（`….local`）。
    static func current() -> [String] {
        var out: [String] = []
        var list: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&list) == 0 {
            defer { freeifaddrs(list) }
            var next = list
            while let entry = next {
                defer { next = entry.pointee.ifa_next }
                let flags = Int32(entry.pointee.ifa_flags)
                guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0, let address = entry.pointee.ifa_addr,
                      address.pointee.sa_family == UInt8(AF_INET), let text = numeric(address)
                else { continue }
                // 自动分配的本地链路地址（没有连上网络时）输入了也没有用。
                if !text.hasPrefix("169.254."), !out.contains(text) { out.append(text) }
            }
        }
        // 不用 ProcessInfo.hostName：它反查每个地址的 DNS，查不到时在主线程上等半分钟以上。
        if let name = SCDynamicStoreCopyLocalHostName(nil) as String?, !name.isEmpty { out.append("\(name).local") }
        return out
    }
}
