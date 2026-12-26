import enum AmaiCore.AccessPrincipal
import AmaiHubClient
import struct AmaiModels.AccessGrant
import CryptoKit
import Foundation

/// 对外 MCP 客户端的令牌（docs/host-client-architecture.md §8.7）。
///
/// `amai-mcp` 是 Hub 的薄转发，要一个令牌，令牌决定主体 `external:mcp:<名称>`（权限隔离仍由授权表执行）。
/// 用户在隐私设置页上的操作不变：给一个 MCP 客户端加授权时，这里经 Hub 的管理端点为它签发令牌，写到 `amai-mcp` 约定的位置
/// `<Hub 数据目录>/mcp-tokens/<名称>.token`（目录 0700，文件 0600）；撤销它的最后一条授权时吊销 Hub 上它的令牌并删掉文件。
///
/// 授权与令牌以 Hub 为准，几台设备上的 App 都能管理（ADR-0026）。Hub 记下每个令牌签发给哪台设备，这里只补签、替换
/// 这台设备自己的；别的设备上的 Agent 的令牌，这台设备没有文件是正常的，不能因此吊销重签。用命令行签发、交给没有 App 的
/// 机器的令牌（docs/mcp.md）记的是 Hub 这台，同样没有文件。
public struct HubMCPTokens: Sendable {
    public let client: HubClient
    /// `<Hub 数据目录>/mcp-tokens`。
    public let directory: URL
    /// 这台设备在 Hub 上的设备 ID；nil 表示 App 与 Hub 在同一台机器上（那里签发的令牌不记设备）。
    public let deviceId: String?

    public init(client: HubClient, hubDataDirectory: URL, deviceId: String? = nil) {
        self.client = client
        self.deviceId = deviceId
        directory = hubDataDirectory.appendingPathComponent("mcp-tokens", isDirectory: true)
    }

    /// 管理端点给出的一个令牌的记录（不含令牌原文）。
    public struct Record: Sendable, Equatable, Decodable {
        public var id: String
        public var client: String
        public var revoked: Bool
        /// 签发给哪台设备；nil 是 Hub 所在的机器。
        public var deviceId: String?
        /// 令牌 SHA-256 的前 8 个字节（十六进制），用来认出手里的令牌文件是哪一条。
        public var fingerprint: String

        private enum CodingKeys: String, CodingKey {
            case id, client, fingerprint, revokedAt = "revoked_at", deviceId = "device_id"
        }

        init(id: String, client: String, revoked: Bool = false, deviceId: String? = nil, fingerprint: String) {
            (self.id, self.client, self.revoked, self.deviceId, self.fingerprint) = (id, client, revoked, deviceId, fingerprint)
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            client = try c.decode(String.self, forKey: .client)
            revoked = try c.decodeIfPresent(String.self, forKey: .revokedAt) != nil
            deviceId = try c.decodeIfPresent(String.self, forKey: .deviceId)
            fingerprint = try c.decode(String.self, forKey: .fingerprint)
        }
    }

    /// 令牌的签发或吊销没有完成（管理端点的 HTTP 状态；400 是客户端名称不合规：1–64 个字母、数字与 -_.）。
    /// 界面按其余错误处理（"操作没有完成"）；这个模块不在 String Catalog 的收集范围里，不带界面文字。
    public struct Failure: Error, Sendable, Equatable {
        public var status: Int
    }

    /// 授权表里的主体是不是 MCP 客户端（`external:mcp:<名称>`）；是的话给出名称。
    public static func clientName(of principal: AccessPrincipal) -> String? {
        guard case .external(let name) = principal, name.hasPrefix("mcp:") else { return nil }
        let client = String(name.dropFirst(4))
        return client.isEmpty ? nil : client
    }

    /// `amai-mcp --client <名称>` 读的令牌文件。
    public func file(for client: String) -> URL {
        directory.appendingPathComponent("\(client).token", isDirectory: false)
    }

    // MARK: 管理端点

    public func records() async throws -> [Record] {
        let response = try await client.http(method: "GET", path: "/v1/admin/mcp-tokens")
        guard response.status == 200 else { throw Failure(status: response.status) }
        return try JSONDecoder().decode([Record].self, from: response.body)
    }

    func issue(_ name: String) async throws -> String {
        let body = try JSONSerialization.data(withJSONObject: ["client": name])
        let response = try await client.http(method: "POST", path: "/v1/admin/mcp-tokens", contentType: "application/json", body: body)
        guard response.status == 200 else { throw Failure(status: response.status) }
        struct Issued: Decodable { var token: String }
        return try JSONDecoder().decode(Issued.self, from: response.body).token
    }

    func revoke(id: String) async throws {
        let escaped = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        let response = try await client.http(method: "DELETE", path: "/v1/admin/mcp-tokens/\(escaped)")
        // 404：已经不在了（别处吊销过），不算错误。
        guard response.status == 200 || response.status == 404 else { throw Failure(status: response.status) }
    }

    /// 打开对外 MCP 的总开关：关着时没有哪个客户端读得到东西、做得了事。每个客户端能做什么仍由授权决定。
    public func enableMCP() async throws {
        let response = try await client.http(
            method: "PATCH", path: "/v1/admin/host-settings", contentType: "application/json", body: Data(#"{"mcp_enabled": true}"#.utf8)
        )
        guard response.status == 200 else { throw Failure(status: response.status) }
    }

    // MARK: 签发与吊销

    /// 对一个客户端要做的事（见 `plan`）。
    enum Plan: Equatable {
        /// 手里的令牌还有效。
        case keep
        /// 这个客户端不在这台设备上：不签发，也不动它的令牌。
        case leaveToOtherDevice
        /// 签发一个新的（原文 Hub 不保存，丢了只能重签），再吊销它替换的。
        case issue(replacing: [String])
    }

    /// 由 Hub 上的记录与手里的令牌文件决定做什么。`requested`：用户正在这台设备上给它授权（而不是就绪之后的例行补签）。
    static func plan(
        for name: String, records: [Record], fileFingerprint: String?, deviceId: String?, requested: Bool, shared: Bool = false
    ) -> Plan {
        let active = records.filter { $0.client == name && !$0.revoked }
        if let fileFingerprint, active.contains(where: { $0.fingerprint == fileFingerprint }) { return .keep }
        let mine = active.filter { $0.deviceId == deviceId }
        if !mine.isEmpty {
            // 有文件、里面的已经失效：这个客户端在这台设备上，换掉。没有文件：令牌可能在别的机器上用着，不能作废它。
            if fileFingerprint != nil { return .issue(replacing: mine.map(\.id)) }
            return requested ? .issue(replacing: []) : .leaveToOtherDevice
        }
        if !active.isEmpty, !shared { return .leaveToOtherDevice }
        // 哪里都没有令牌：从 v0.3.x 接管过来的授权只可能属于 Hub 所在的机器；别的设备等用户在它上面授权时才签发。
        return requested || deviceId == nil ? .issue(replacing: []) : .leaveToOtherDevice
    }

    /// 确保这个客户端在这台设备上有可用的令牌文件（`plan`）。用户在这台设备上给它授权时调用。
    /// - Parameter shared: 几台设备都用它（Amai Agent）：别处已经有令牌时，这里照样签发自己的一个。
    public func ensureToken(for name: String, shared: Bool = false) async throws {
        try await ensureToken(for: name, requested: true, shared: shared)
    }

    private func ensureToken(for name: String, requested: Bool, shared: Bool = false) async throws {
        let plan = Self.plan(
            for: name, records: try await records(), fileFingerprint: fileFingerprint(for: name), deviceId: deviceId,
            requested: requested, shared: shared
        )
        guard case .issue(let replaced) = plan else { return }
        try write(try await issue(name), for: name)
        for id in replaced { try await revoke(id: id) }
    }

    /// 这个客户端有可用的令牌，但都签发给了别的设备。
    public func isOnAnotherDevice(_ name: String) async throws -> Bool {
        let active = try await records().filter { $0.client == name && !$0.revoked }
        return !active.isEmpty && !active.contains { $0.deviceId == deviceId }
    }

    /// 令牌文件里那个令牌的指纹；没有文件、读不出来时为 nil。
    func fileFingerprint(for name: String) -> String? {
        guard let text = try? String(contentsOf: file(for: name), encoding: .utf8) else { return nil }
        let token = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return nil }
        return SHA256.hash(data: Data(token.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// 授权表里有授权的 MCP 客户端都要有可用的令牌（App 每次在 Hub 就绪之后做一遍）。从 v0.3.x 升级上来时，授权随主数据库一起接管，
    /// 那时还没有令牌：不补上的话外部客户端升级之后连不上，要用户在隐私设置里重新保存一次授权。已有可用令牌的、在别的设备上的客户端不动。
    /// 名称不合 Hub 规则的客户端（400）签发不了，跳过它，不让整步一直重试。
    public func ensureTokens(forGrants grants: [AccessGrant]) async throws {
        let prefix = "external:mcp:"
        let names = Set(grants.compactMap { grant -> String? in
            guard grant.principal.hasPrefix(prefix) else { return nil }
            let name = String(grant.principal.dropFirst(prefix.count))
            return name.isEmpty ? nil : name
        })
        for name in names.sorted() {
            do {
                try await ensureToken(for: name, requested: false)
            } catch let failure as Failure where failure.status == 400 {
                continue
            }
        }
    }

    /// 吊销这个客户端在 Hub 上的全部令牌（立即生效），并删掉令牌文件。只在用户撤销它的最后一条授权时调用：那是撤销这个 Agent
    /// 本身，它在哪台设备上都一样。
    public func revokeTokens(for name: String) async throws {
        for record in try await records() where record.client == name && !record.revoked {
            try await revoke(id: record.id)
        }
        do {
            try FileManager.default.removeItem(at: file(for: name))
        } catch CocoaError.fileNoSuchFile {
            // 本来就没有。
        }
    }

    /// 目录 0700、文件 0600；先写到同一目录下的临时文件再换名，读的一方不会读到写了一半的令牌。
    func write(_ token: String, for name: String) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let temporary = directory.appendingPathComponent(".\(name).\(UUID().uuidString).tmp")
        guard manager.createFile(atPath: temporary.path, contents: Data((token + "\n").utf8), attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        do {
            guard rename(temporary.path, file(for: name).path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        } catch {
            try? manager.removeItem(at: temporary)
            throw error
        }
    }
}
