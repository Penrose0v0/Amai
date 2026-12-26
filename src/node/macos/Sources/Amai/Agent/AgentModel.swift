import struct AmaiCore.AmaiInstance
import enum AmaiCore.AmaiLog
import AmaiAgentClient
import AmaiHubClient
import AppKit
import Foundation
import Observation

/// 这个 App 用的 Amai Agent（ADR-0030）：在这台 Mac 上，或在另一台机器上。助手由它驱动；没有启用时，记录与记忆照常。
@MainActor
@Observable
final class AgentModel {
    /// 用哪一个 Agent。令牌不在这里：本机的由 Agent 自己保管，远程的在钥匙串。
    struct Connection: Codable, Equatable {
        struct Remote: Codable, Equatable {
            /// `主机:端口`。
            var address: String
            /// 配对时确认过的证书。
            var fingerprint: String
            /// Agent 给这台 Mac 的编号。
            var client: String
        }

        /// nil：这台 Mac 上的。
        var remote: Remote?
        /// 那台机器自己报的名称。
        var machine = ""
        var isEnabled = true
        /// 由这里告诉它怎样连 Amai 的（`AgentAccessModel`）：MCP 地址，或 `amai-mcp`。nil：还没有。
        var hub: String?
    }

    enum Status: Equatable {
        case notSetUp
        case disabled
        case connecting
        case connected
        /// 会一直重试。
        case offline(String)
        /// 重试没有用。
        case needsPairing(String)
    }

    let state = AgentState()
    let conversation: AgentConversation
    private(set) var connection: Connection? {
        didSet { defaults.set(connection.flatMap { try? JSONEncoder().encode($0) }, forKey: Self.key) }
    }
    /// 正在安装、启动或停止这台 Mac 上的 Agent。
    private(set) var isWorking = false
    /// 上一件事没有做成的原因。
    private(set) var problem: String?

    private static let key = "amai.agent"
    private let defaults: UserDefaults
    private let local: LocalAgent
    private let keychainService: String

    init(defaults: UserDefaults = .standard, local: LocalAgent = .bundled, keychainPrefix: String) {
        self.defaults = defaults
        self.local = local
        keychainService = keychainPrefix + ".agent"
        conversation = AgentConversation(state)
        connection = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(Connection.self, from: $0) }
    }

    // MARK: 状态

    var isEnabled: Bool { connection?.isEnabled == true }
    var isLocal: Bool { connection.map { $0.remote == nil } ?? false }
    var settings: AgentSettings? { state.settings }

    /// 给用户看的位置。
    var place: String {
        guard let connection else { return "" }
        if connection.remote == nil { return String(localized: "这台 Mac") }
        return connection.machine
    }

    var status: Status {
        guard let connection else { return .notSetUp }
        guard connection.isEnabled else { return .disabled }
        switch state.status {
        case .connected: return .connected
        case .stopped, .connecting(failure: nil): return .connecting
        case .connecting(let failure?):
            let reason = Self.describe(failure)
            return failure == .unauthorized || failure == .identityMismatch ? .needsPairing(reason) : .offline(reason)
        }
    }

    // MARK: 启用与停用

    /// App 启动时。
    func start() {
        guard let connection, connection.isEnabled else { return }
        connect()
        guard connection.remote == nil else { return }
        Task {
            do { try await local.update() } catch {
                AmaiLog.logger("agent").error("updating the local agent failed: \(String(describing: error), privacy: .public)")
            }
        }
    }

    private func connect() {
        guard let connection, connection.isEnabled else { return state.use(nil) }
        guard let remote = connection.remote else { return state.use(local.endpoint) }
        guard let address = RemoteHubAddress(address: remote.address, fingerprint: remote.fingerprint) else { return }
        let item = token(remote.fingerprint)
        Task {
            // 换过签名的构建读钥匙串时系统会先问用户：不在主线程上等。
            let token = await Task.detached { (try? item.load()).map { String(decoding: $0, as: UTF8.self) } }.value
            if self.connection == connection { state.use(.remote(address, token: token ?? "")) }
        }
    }

    /// App 退出时。正在执行的一轮属于 Agent，照常执行。
    func stop() { state.use(nil) }

    func remember(hub: String) { connection?.hub = hub }

    private func token(_ fingerprint: String) -> KeychainItem { KeychainItem(service: keychainService, account: fingerprint) }

    /// 停用这台 Mac 上由 App 安装的 Agent 时，它的后台服务也停下；别的机器上的、用户自己安装的只是断开。
    func setEnabled(_ enabled: Bool) async {
        guard connection != nil, isEnabled != enabled, !isWorking else { return }
        await work {
            if self.isLocal, self.local.isInstalled {
                if enabled { try await self.local.install() } else { try await self.local.stop() }
            }
            self.connection?.isEnabled = enabled
            self.connect()
        }
    }

    /// 在这台 Mac 上安装并启动；已经有一个在运行（用户自己安装的）就直接用它。
    func installLocally() async {
        guard connection == nil, !isWorking else { return }
        await work {
            let running = self.local.isInstalled ? nil : try? await AgentClient(endpoint: self.local.endpoint).settings()
            if running == nil { try await self.local.install() }
            self.connection = Connection()
            self.connect()
        }
    }

    var canInstallLocally: Bool { local.isBundled }

    /// 不再使用这个 Agent。它自己的对话与记忆都留在原处，以后可以再连。
    func forget() async {
        guard let old = connection, !isWorking else { return }
        await work {
            if old.remote == nil, old.isEnabled, self.local.isInstalled { try await self.local.stop() }
            // 让那台机器不再接受这台 Mac。现在连不上就算了：令牌随后删掉，那里留下的只是一条记录。
            if let remote = old.remote, self.state.isConnected { try? await self.state.client?.removeClient(remote.client) }
            self.connection = nil
            self.connect()
            if let remote = old.remote { try? self.token(remote.fingerprint).delete() }
        }
    }

    private func work(_ body: @escaping () async throws -> Void) async {
        isWorking = true
        problem = nil
        do { try await body() } catch { problem = Self.describe(error) }
        isWorking = false
    }

    // MARK: 与另一台机器上的 Agent 配对

    enum Pairing: Equatable {
        case address
        case requesting
        /// 那台机器上显示着验证码，等用户在这里输入。
        case code
        case checking
    }

    private(set) var pairing: Pairing?
    private(set) var pairingProblem: String?
    var pairingAddress = ""
    private var offer: AgentPairing?
    private var pairingTask: Task<Void, Never>?

    func beginPairing() {
        pairingAddress = connection?.remote?.address ?? ""
        pairingProblem = nil
        pairing = .address
    }

    func cancelPairing() {
        pairingTask?.cancel()
        pairingTask = nil
        offer = nil
        pairing = nil
    }

    func requestPairing() {
        guard pairing == .address else { return }
        pairingProblem = nil
        pairing = .requesting
        let address = pairingAddress
        pairingTask = Task {
            do {
                let offer = try await AgentPairing.request(address: address, deviceName: DevicesModel.deviceName)
                guard !Task.isCancelled else { return }
                self.offer = offer
                pairing = .code
                try await Task.sleep(for: .seconds(max(0, offer.expiresAt.timeIntervalSinceNow)))
                if pairing == .code { restartPairing(String(localized: "验证码已过期，请重新开始。")) }
            } catch {
                if !Task.isCancelled { restartPairing(Self.describePairing(error)) }
            }
        }
    }

    func submitPairing(code: String) async {
        guard let offer, pairing == .code else { return }
        pairingProblem = nil
        pairing = .checking
        do {
            switch try await offer.complete(code: code) {
            case .wrongCode(let left) where left > 0:
                pairingProblem = String(localized: "验证码不对，还可以再试 \(left) 次。")
                pairing = .code
            case .wrongCode:
                restartPairing(String(localized: "验证码输错的次数太多，请重新开始。"))
            case .paired(let address, let token, let client):
                // 顺便确认令牌可用，并取得那台机器的名称。
                let machine = try await AgentClient(endpoint: .remote(address, token: token)).settings().machine
                try self.token(address.fingerprint).save(Data(token.utf8))
                // 重新配对的是同一个 Agent：它连着的 Amai 不变。
                let hub = connection?.remote?.fingerprint == address.fingerprint ? connection?.hub : nil
                connection = Connection(
                    remote: .init(address: address.text, fingerprint: address.fingerprint, client: client), machine: machine, hub: hub
                )
                cancelPairing()
                state.use(.remote(address, token: token))
            }
        } catch AgentError.unreachable {
            // 网络断了一下：验证码还有效，可以再试。
            pairingProblem = Self.describePairing(AgentError.unreachable(""))
            pairing = .code
        } catch {
            restartPairing(Self.describePairing(error))
        }
    }

    private func restartPairing(_ problem: String) {
        cancelPairing()
        pairingProblem = problem
        pairing = .address
    }

    // MARK: 改 Agent 的设置

    /// 已经交给 Agent、还没有生效的修改：界面先显示新的值。
    private(set) var changing: AgentSettingsChange?

    /// 返回是否成功；没有成功的原因在 `problem`。
    @discardableResult
    func change(_ change: AgentSettingsChange) async -> Bool {
        guard changing == nil else { return false }
        changing = change
        problem = nil
        defer { changing = nil }
        do {
            try await state.change(change)
            return true
        } catch {
            problem = Self.describe(error)
            return false
        }
    }

    // MARK: 执行层的安装与登录（在 Agent 那台机器上）

    struct BackendSetup: Equatable {
        var backend: String
        var progress = ""
        var page: AgentSetup.Page?
    }

    private(set) var backendSetup: BackendSetup?
    @ObservationIgnored private var setupTask: Task<Void, Never>?
    @ObservationIgnored private var agentSetup: AgentSetup?

    /// 装好并登录之后，如果现在的执行层用不了，就换成它。
    func setUp(_ backend: String) {
        guard backendSetup == nil, let client = state.client else { return }
        backendSetup = BackendSetup(backend: backend)
        problem = nil
        setupTask = Task {
            do {
                let setup = try AgentSetup(client: client, backend: backend, login: true)
                agentSetup = setup
                for try await step in setup.steps {
                    switch step {
                    case .progress(let text): backendSetup?.progress = text
                    case .open(let page):
                        backendSetup?.page = page
                        if !page.isOpen { NSWorkspace.shared.open(page.url) }
                    }
                }
                try Task.checkCancellation()
                try await state.refreshSettings()
                if let settings, !settings.isUsable(settings.defaultBackend) { await change(.init(defaultBackend: backend)) }
            } catch {
                if !Task.isCancelled { problem = Self.describe(error) }
            }
            guard !Task.isCancelled else { return }
            cancelSetup()
        }
    }

    func submitSetup(code: String) async {
        do { try await agentSetup?.submit(code: code) } catch { problem = Self.describe(error) }
    }

    func cancelSetup() {
        setupTask?.cancel()
        setupTask = nil
        agentSetup = nil
        backendSetup = nil
    }

    // MARK: 给用户看的说明

    static func name(ofBackend backend: String) -> String {
        switch backend {
        case "claude": "Claude Code"
        case "codex": "Codex"
        case "pi": "Pi"
        default: backend
        }
    }

    static func describe(_ error: any Error) -> String {
        switch error {
        case AgentError.unreachable, AgentError.notConnected:
            String(localized: "连不上 Amai Agent。它所在的机器可能没有开机、睡眠了，或者不在同一个网络。")
        case AgentError.unauthorized: String(localized: "Amai Agent 不再接受这台 Mac，需要重新配对。")
        case AgentError.identityMismatch: String(localized: "这个地址上的不是配对时的 Amai Agent。如果那台机器重装过，请重新配对。")
        case AgentError.refused(let problem): describe(problem)
        case AgentError.malformed: String(localized: "Amai Agent 的版本与这个 App 不匹配，请更新。")
        case LocalAgent.Failure.notBundled: String(localized: "这个版本的 Amai 没有附带 Amai Agent。")
        case LocalAgent.Failure.failed(let reason): String(localized: "Amai Agent 没有启动：\(reason)")
        case is KeychainItem.Failure: String(localized: "没能把 Agent 的令牌保存到钥匙串。")
        default: String(localized: "操作没有完成，请重试。")
        }
    }

    /// Agent 给出的错误：认识的用这里的说法，其余用它的原文。
    static func describe(_ problem: AgentProblem) -> String {
        switch problem.code {
        case "busy": String(localized: "Agent 正在执行任务，等它结束之后再试。")
        case "login_required": String(localized: "执行层还没有登录，请在设置的「助手」里登录。")
        case "not_installed": String(localized: "执行层还没有安装，请在设置的「助手」里安装。")
        case "timeout": String(localized: "用的时间太长，没有完成。")
        case "canceled": String(localized: "已停止。")
        default: problem.message.isEmpty ? String(localized: "操作没有完成，请重试。") : problem.message
        }
    }

    private static func describePairing(_ error: any Error) -> String {
        switch error {
        case AgentError.invalidAddress: String(localized: "地址的格式不对。可以输入 IP 地址或主机名，例如 192.168.1.5。")
        case AgentError.unreachable:
            String(localized: "连不上这个地址。请确认那台机器上的 Amai Agent 正在运行，并且允许其他设备连接。如果系统问过是否允许 Amai 查找本地网络上的设备，需要选择允许。")
        case AgentError.notVerified, AgentError.identityMismatch:
            String(localized: "无法确认对方就是你要连接的 Agent，没有完成配对。请检查地址后重新开始。")
        case AgentError.refused(let problem) where problem.code == "not_found" || problem.code == "timeout":
            String(localized: "请求已过期，请重新开始。")
        default: describe(error)
        }
    }
}

extension AgentModel {
    /// 隔离预览用：没有启用 Agent 时的样子，不读写任何保存过的东西。
    static var preview: AgentModel {
        let suite = "preview-\(UUID().uuidString)"
        return AgentModel(defaults: UserDefaults(suiteName: suite) ?? .standard, keychainPrefix: suite)
    }
}

extension AgentSettings {
    /// 装好了，而且没有发现缺少登录。
    func isUsable(_ backend: String) -> Bool { backends.contains { $0.name == backend && $0.installed && $0.login != "none" } }
}

extension LocalAgent {
    /// 随 App 附带的 Agent。开发变体用自己的数据目录与端口，不碰正式的那一份。
    static var bundled: LocalAgent {
        let isOfficial = AmaiInstance.current.isOfficial
        return LocalAgent(
            home: URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                .appendingPathComponent(isOfficial ? ".amai-agent" : ".amai-agent-dev", isDirectory: true),
            bundled: Bundle.main.url(forAuxiliaryExecutable: "amai-agent"), port: isOfficial ? 7717 : 7727
        )
    }
}
