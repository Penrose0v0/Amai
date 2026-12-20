import AmaiProtocol
import Foundation

extension HubClient {
    /// `SessionService.Hello`（不带令牌）：Hub 的版本与协议版本。App 启动 Hub 之后用它判断"起来了"与"版本兼容"。
    public func hello(clientName: String, clientVersion: String, timeout: TimeInterval = 5) async throws -> HubHandshake {
        var request = Amai_V1_HelloRequest()
        request.protocolVersion = Int32(configuration.protocolVersion)
        request.minHostProtocolVersion = Int32(HubHandshake.minHostProtocolVersion)
        request.clientName = clientName
        request.clientVersion = clientVersion
        request.platform = "macos"
        let reply = try await anonymousUnary(
            "amai.v1.SessionService/Hello", request, as: Amai_V1_HelloResponse.self, timeout: timeout
        )
        return HubHandshake(
            hostVersion: reply.hostVersion, protocolVersion: Int(reply.protocolVersion),
            minClientProtocolVersion: Int(reply.minClientProtocolVersion)
        )
    }
}
