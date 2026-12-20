import enum AmaiCore.AccessPrincipal
import AmaiHubClient
import struct AmaiModels.AccessGrant
import Foundation

/// 对外 MCP 客户端的令牌（docs/host-client-architecture.md §8.7）。
///
/// `amai-mcp` 是 Hub 的薄转发，要一个令牌，令牌决定主体 `external:mcp:<名称>`（权限隔离仍由授权表执行）。
/// 用户在隐私设置页上的操作不变：给一个 MCP 客户端加授权时，这里经 Hub 的管理端点为它签发令牌，写到 `amai-mcp` 约定的位置
/// `<Hub 数据目录>/mcp-tokens/<名称>.token`（目录 0700，文件 0600）；撤销它的最后一条授权时吊销 Hub 上它的令牌并删掉文件。
public struct HubMCPTokens: Sendable {
    public let client: HubClient
    /// `<Hub 数据目录>/mcp-tokens`。
    public let directory: URL

    public init(client: HubClient, hubDataDirectory: URL) {
        self.client = client
        directory = hubDataDirectory.appendingPathComponent("mcp-tokens", isDirectory: true)
    }

    /// 管理端点给出的一个令牌的记录（不含令牌原文）。
    public struct Record: Sendable, Equatable, Decodable {
        public var id: String
        public var client: String
        public var revoked: Bool

        private enum CodingKeys: String, CodingKey { case id, client, revokedAt = "revoked_at" }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            client = try c.decode(String.self, forKey: .client)
            revoked = try c.decodeIfPresent(String.self, forKey: .revokedAt) != nil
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

    // MARK: 签发与吊销

    /// 确保这个客户端有可用的令牌文件：文件在、Hub 上也有它没吊销的令牌时什么都不做；否则吊销它在 Hub 上剩下的令牌，
    /// 签发一个新的并写进文件（之前的令牌原文 Hub 不保存，丢了只能重签）。
    public func ensureToken(for name: String) async throws {
        let active = try await records().filter { $0.client == name && !$0.revoked }
        if FileManager.default.fileExists(atPath: file(for: name).path), !active.isEmpty { return }
        for record in active { try await revoke(id: record.id) }
        let token = try await issue(name)
        try write(token, for: name)
    }

    /// 授权表里有授权的 MCP 客户端都要有可用的令牌（App 每次在 Hub 就绪之后做一遍）。从 v0.3.x 升级上来时，授权随主数据库一起接管，
    /// 那时还没有令牌：不补上的话外部客户端升级之后连不上，要用户在隐私设置里重新保存一次授权。已有可用令牌的客户端不动。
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
                try await ensureToken(for: name)
            } catch let failure as Failure where failure.status == 400 {
                continue
            }
        }
    }

    /// 吊销这个客户端在 Hub 上的全部令牌（立即生效），并删掉令牌文件。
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
