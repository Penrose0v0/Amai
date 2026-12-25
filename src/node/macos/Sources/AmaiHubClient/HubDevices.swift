import AmaiProtocol
import Foundation

/// 一个待处理或刚结束的配对请求。名称与平台是对方自报的，不可信，只用来显示。
public struct HubPairingRequest: Sendable, Equatable, Identifiable {
    public var id: String
    public var deviceName: String
    public var platform: String
    public var state: RemotePairing.State
    public var requestedAt: Date
    public var expiresAt: Date

    public init(id: String, deviceName: String, platform: String, state: RemotePairing.State, requestedAt: Date, expiresAt: Date) {
        self.id = id
        self.deviceName = deviceName
        self.platform = platform
        self.state = state
        self.requestedAt = requestedAt
        self.expiresAt = expiresAt
    }
}

/// 登记在 Hub 上的一台设备。
public struct HubDevice: Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var platform: String
    public var roles: [String]
    public var pairedAt: Date
    public var lastSeenAt: Date?
    public var revokedAt: Date?
    /// 就是发起这次请求的设备。
    public var isCaller: Bool
    /// Hub 本机的管理身份（命令行用），不是一台配对的设备。
    public var isHub: Bool

    public init(
        id: String, name: String, platform: String, roles: [String], pairedAt: Date, lastSeenAt: Date? = nil, revokedAt: Date? = nil,
        isCaller: Bool = false, isHub: Bool = false
    ) {
        self.id = id
        self.name = name
        self.platform = platform
        self.roles = roles
        self.pairedAt = pairedAt
        self.lastSeenAt = lastSeenAt
        self.revokedAt = revokedAt
        self.isCaller = isCaller
        self.isHub = isHub
    }
}

/// Hub 对网络的监听（`/v1/admin/network`，只在 Hub 所在的机器上可以读写）。
public struct HubNetworkAccess: Sendable, Equatable, Codable {
    /// 实际监听的地址；为空表示不接受其他设备的连接。
    public var listen: String
    public var fingerprint: String

    public init(listen: String, fingerprint: String) {
        self.listen = listen
        self.fingerprint = fingerprint
    }
}

/// owner 设备上的配对确认与设备管理（ADR-0026、ADR-0027）。
extension HubClient {
    public func pairingRequests() async throws -> [HubPairingRequest] {
        let reply: Amai_V1_ListPairingRequestsResponse = try await unary(
            "amai.v1.PairingService/ListPairingRequests", Amai_V1_ListPairingRequestsRequest(), timeout: 10
        )
        return reply.requests.map {
            HubPairingRequest(
                id: $0.requestID, deviceName: $0.deviceName, platform: $0.platform, state: .init($0.state),
                requestedAt: $0.requestedAt.date, expiresAt: $0.expiresAt.date
            )
        }
    }

    /// 确认请求，返回要在新设备上输入的验证码。
    public func approvePairing(_ id: String) async throws -> String {
        var request = Amai_V1_ApprovePairingRequestRequest()
        request.requestID = id
        let reply: Amai_V1_ApprovePairingRequestResponse = try await unary("amai.v1.PairingService/ApprovePairingRequest", request)
        return reply.code
    }

    public func denyPairing(_ id: String) async throws {
        var request = Amai_V1_DenyPairingRequestRequest()
        request.requestID = id
        let _: Amai_V1_DenyPairingRequestResponse = try await unary("amai.v1.PairingService/DenyPairingRequest", request)
    }

    public func devices() async throws -> [HubDevice] {
        let reply: Amai_V1_ListDevicesResponse = try await unary("amai.v1.PairingService/ListDevices", Amai_V1_ListDevicesRequest(), timeout: 10)
        return reply.devices.map {
            HubDevice(
                id: $0.id, name: $0.name, platform: $0.platform, roles: $0.roles, pairedAt: $0.pairedAt.date,
                lastSeenAt: $0.hasLastSeenAt ? $0.lastSeenAt.date : nil, revokedAt: $0.hasRevokedAt ? $0.revokedAt.date : nil,
                isCaller: $0.isCaller, isHub: $0.isHub
            )
        }
    }

    public func revokeDevice(_ id: String) async throws {
        var request = Amai_V1_RevokeDeviceRequest()
        request.deviceID = id
        let _: Amai_V1_RevokeDeviceResponse = try await unary("amai.v1.PairingService/RevokeDevice", request)
    }

    public func networkAccess() async throws -> HubNetworkAccess {
        try Self.networkAccess(await http(method: "GET", path: "/v1/admin/network"))
    }

    /// 改变监听的地址；空字符串表示停止监听。地址打不开时是 HTTP 409。
    @discardableResult
    public func setNetworkAccess(listen: String) async throws -> HubNetworkAccess {
        try Self.networkAccess(await http(
            method: "PUT", path: "/v1/admin/network", contentType: "application/json", body: JSONEncoder().encode(["listen": listen])
        ))
    }

    private static func networkAccess(_ response: HTTPResponse) throws -> HubNetworkAccess {
        guard response.status == 200 else {
            throw HubCallError.decode(procedure: "/v1/admin/network", status: response.status, body: response.body)
        }
        return try JSONDecoder().decode(HubNetworkAccess.self, from: response.body)
    }
}
