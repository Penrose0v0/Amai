import enum AmaiCore.AccessPrincipal
import enum AmaiCore.AmaiLog
import AmaiAgentClient
import AmaiHubClient
import AmaiHubReadPath
import struct AmaiModels.AssistantAccess
import Foundation
import Observation

/// Agent 与 Amai 之间的连接（对外 MCP），以及它能读到哪些个人记忆。
///
/// 对 Hub 来说它是一个外部 Agent（`AssistantAccess.principal`），与其他 MCP 客户端用同一套授权；操控设备另外授权（`DeviceControlModel`）。
/// 两边由这里接起来：Hub 签发令牌、写授权，再告诉 Agent 怎样连过来。
@MainActor
@Observable
final class AgentAccessModel {
    enum Link: Equatable {
        case unknown
        /// 还没有由这里连接。`hasOwn`：它自己的配置里有一个，用的是别的身份，这里的授权对它不起作用。
        case off(hasOwn: Bool)
        case connected(tools: Int)
        case failed(String)
    }

    struct Environment {
        var hub: HubReadPath
        var tokens: HubMCPTokens
        var agent: AgentModel
        var devices: DevicesModel
    }

    /// 现在的授权（以 Hub 为准）；nil：还没有读到。
    private(set) var access: AssistantAccess?
    /// 还没有授权过时建议的一份：以前的内置助手有的，或默认的。
    private(set) var suggestion = AssistantAccess.default
    private(set) var link = Link.unknown
    private(set) var isWorking = false
    private(set) var problem: String?
    private let env: Environment

    init(env: Environment) {
        self.env = env
        watchConnection()
    }

    /// 要让另一台机器上的 Agent 读到这台 Mac 上的记忆，这台 Mac 得接受来自网络的连接。
    var opensNetwork: Bool { !env.agent.isLocal && env.devices.remote == nil && !env.devices.networkEnabled }

    func load() async {
        if let access = try? await env.hub.access(of: AssistantAccess.principal) { self.access = access }
        if let former = try? await env.hub.access(of: .assistant), !former.ceilings.isEmpty { suggestion = former }
        await check()
    }

    /// 让 Agent 现在连一次 Amai。
    func check() async {
        guard !isWorking else { return }
        link = await currentLink()
    }

    private func currentLink() async -> Link {
        guard env.agent.status == .connected, let client = env.agent.state.client, let settings = env.agent.settings else { return .unknown }
        guard env.agent.connection?.hub != nil, settings.amai.enabled else { return .off(hasOwn: settings.amai.enabled) }
        do {
            let state = try await client.amai()
            if let error = state.error, !error.isEmpty { return .failed(error) }
            return .connected(tools: state.tools.count)
        } catch {
            return .unknown
        }
    }

    /// 保存授权，再让 Agent 连过来。L2 与打开网络由界面先确认。
    func apply(_ new: AssistantAccess) async {
        await work {
            let hub = self.env.hub, old = try await hub.access(of: AssistantAccess.principal)
            try await self.env.tokens.enableMCP()
            // 先有令牌再写授权，与隐私设置页相同。
            try await self.env.tokens.ensureToken(for: AssistantAccess.client, shared: true)
            for scope in AssistantAccess.scopes where new.ceiling(scope) != old.ceiling(scope) {
                if let level = new.ceiling(scope) {
                    try await hub.setGrant(
                        principal: AssistantAccess.principal, scope: scope, level: level, sensitiveConfirmed: level == .sensitive, allowsImages: false
                    )
                } else {
                    try await hub.removeGrant(principal: AssistantAccess.principal, scope: scope)
                }
            }
            self.access = new
            self.link = await self.currentLink()
            if case .connected = self.link { return }
            try await self.connect()
        }
    }

    /// 再告诉 Agent 一次怎样连过来：令牌或地址变了之后。
    func reconnect() async {
        await work {
            try await self.env.tokens.enableMCP()
            try await self.env.tokens.ensureToken(for: AssistantAccess.client, shared: true)
            try await self.connect()
        }
    }

    /// 不再使用这个 Agent 时：收回它读取记忆、操作设备的权限与令牌。别的设备上的 App 也在用它时，权限留着。
    func revokeAll() async {
        await work {
            let tokens = self.env.tokens
            guard try await !tokens.records().contains(where: { $0.client == AssistantAccess.client && !$0.revoked && $0.deviceId != tokens.deviceId })
            else { return }
            if self.env.agent.connection?.hub != nil, self.env.agent.state.isConnected {
                try? await self.env.agent.state.change(.init(amai: .init(enabled: false)))
            }
            for scope in try await self.env.hub.access(of: AssistantAccess.principal).ceilings.keys {
                try await self.env.hub.removeGrant(principal: AssistantAccess.principal, scope: scope)
            }
            for grant in try await self.env.hub.client.deviceControl().grants where grant.principal == AssistantAccess.principal.identifier {
                try await self.env.hub.client.setDeviceGrant(principal: grant.principal, device: grant.deviceId, grant.capability, nil)
            }
            try await tokens.revokeTokens(for: AssistantAccess.client)
            self.access = AssistantAccess()
            self.link = .unknown
        }
    }

    private func work(_ body: () async throws -> Void) async {
        guard !isWorking else { return }
        isWorking = true
        problem = nil
        do { try await body() } catch {
            AmaiLog.logger("agent").error("connecting the agent to the hub failed: \(String(describing: type(of: error)), privacy: .public)")
            problem = Self.describe(error)
        }
        isWorking = false
    }

    // MARK: 告诉 Agent 怎样连过来

    enum Failure: Error {
        /// 没有随 App 附带 `amai-mcp`（从源码构建时可以没有）。
        case noForwarder
        /// 这台 Mac 的 Hub 没有在网络上监听。
        case noNetwork(String?)
    }

    private func connect() async throws {
        guard env.agent.state.client != nil else { throw AgentError.notConnected }
        let route = try await route()
        try await env.agent.state.change(.init(amai: route))
        env.agent.remember(hub: route.url ?? "amai-mcp")
        link = await currentLink()
    }

    /// 本机的 Agent 与其他外部 Agent 一样经 `amai-mcp`：Hub 在哪里、连不连得上都由它处理。另一台机器上的直接连 Hub 的 MCP 地址。
    private func route() async throws -> AgentSettingsChange.Amai {
        if env.agent.isLocal {
            guard let forwarder = Bundle.main.url(forAuxiliaryExecutable: "amai-mcp") else { throw Failure.noForwarder }
            return .init(enabled: true, command: VerifyRun.helperPrefix + [forwarder.path, "--client", AssistantAccess.client])
        }
        let token = try String(contentsOf: env.tokens.file(for: AssistantAccess.client), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        if let hub = env.devices.remote {
            return .init(enabled: true, url: "https://\(hub.address.text)/mcp", fingerprint: hub.address.fingerprint, token: token)
        }
        if !env.devices.networkEnabled { env.devices.setNetwork(enabled: true) }
        for _ in 0..<60 where env.devices.network?.listen.isEmpty != false { try await Task.sleep(for: .milliseconds(250)) }
        guard let network = env.devices.network, let url = ownURL(network) else { throw Failure.noNetwork(env.devices.networkError) }
        return .init(enabled: true, url: url, fingerprint: network.fingerprint, token: token)
    }

    /// 这台 Mac 上的 Hub 对 Agent 那台机器来说的 MCP 地址。没有指定监听哪个网络时，用与 Agent 说话时这台 Mac 自己的那个地址。
    private func ownURL(_ network: HubNetworkAccess) -> String? {
        guard let port = network.listen.split(separator: ":").last, let remote = env.agent.connection?.remote,
              let agent = RemoteHubAddress(address: remote.address, fingerprint: remote.fingerprint)
        else { return nil }
        let fixed = env.devices.networkHost
        guard let host = fixed.isEmpty ? LocalAddresses.facing(agent.host, port: agent.port) : fixed else { return nil }
        return "https://\(host.contains(":") ? "[\(host)]" : host):\(port)/mcp"
    }

    /// 每次连上 Agent 时：这台 Mac 换了网络、地址变了的话，它记着的是旧的，替它改过来。
    private func watchConnection() {
        let status = withObservationTracking { env.agent.status } onChange: { [weak self] in
            Task { @MainActor in self?.watchConnection() }
        }
        guard status == .connected else { return }
        Task {
            if let known = env.agent.connection?.hub, env.agent.settings?.amai.url == known, let network = env.devices.network,
               let now = ownURL(network), now != known {
                await reconnect()
            } else {
                await check()
            }
        }
    }

    private static func describe(_ error: any Error) -> String {
        switch error {
        case Failure.noForwarder: String(localized: "这个版本的 Amai 没有附带 amai-mcp。")
        case Failure.noNetwork(let reason): reason ?? String(localized: "这台 Mac 没有能让 Agent 连过来的地址，请检查网络。")
        case is AgentError: AgentModel.describe(error)
        case is HubTransportError, is HubCallError, is HubAuthError: String(localized: "连不上 Amai Hub。")
        default: String(localized: "操作没有完成，请重试。")
        }
    }
}
