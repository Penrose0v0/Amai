import AmaiCore
import Foundation
import Testing
@testable import AmaiHubClient
@testable import AmaiHubIngest

// 经 TLS 对真实的 Hub 走完整的配对（ADR-0027）：新设备请求、owner 设备确认、输入验证码，然后用得到的身份工作。

@Suite("Pairing with a remote hub", .serialized, .enabled(if: GoHub.available, "needs go to build amai-hub"))
struct RemotePairingTests {
    private func paired(_ hub: TestHub, owner: HubClient, name: String = "Air") async throws -> (address: RemoteHubAddress, identity: HubDeviceIdentity) {
        let pairing = try await RemotePairing.request(address: try #require(hub.listen), deviceName: name)
        let request = try #require(try await owner.pairingRequests().first { $0.state == .pending })
        #expect(request.deviceName == name)
        let code = try await owner.approvePairing(request.id)
        guard case .paired(let identity) = try await pairing.complete(code: code) else { throw TestHubError("not paired") }
        return (pairing.address, identity)
    }

    private func client(_ address: RemoteHubAddress, _ identity: HubDeviceIdentity?) -> HubClient {
        HubClient(
            configuration: .init(endpoint: .remote(address), defaultTimeout: 20),
            authenticator: DeviceKeyAuthenticator(keyStore: InMemoryDeviceKeyStore(identity), enrollment: .none)
        )
    }

    @Test(.timeLimit(.minutes(2)))
    func requestApproveCompleteUseRevoke() async throws {
        let hub = try await TestHub.launch(remote: true)
        defer { hub.cleanup() }
        let owner = hub.client()

        let pairing = try await RemotePairing.request(address: try #require(hub.listen), deviceName: "Air")
        #expect(try await pairing.state() == .pending)
        let request = try #require(try await owner.pairingRequests().first)
        let code = try await owner.approvePairing(request.id)
        #expect(try await pairing.state() == .approved)
        #expect(try await pairing.complete(code: "0000-0000") == .wrongCode(attemptsLeft: 2))
        // 用户输入时不分大小写，也可以不写中间的横线。
        guard case .paired(let identity) = try await pairing.complete(code: code.lowercased().replacingOccurrences(of: "-", with: " ")) else {
            Issue.record("not paired")
            return
        }
        #expect(try await owner.pairingRequests().first?.state == .completed)

        // 新设备同时是 owner：能读设置、能看设备列表，并认得出自己。
        let remote = client(pairing.address, identity)
        #expect(try await remote.devices().first { $0.isCaller }?.id == identity.deviceId)
        guard case .connected = await HubConnectionMonitor.probe(remote, clientVersion: "test") else {
            Issue.record("not connected")
            return
        }
        // 网络监听只能在 Hub 所在的机器上改。
        await #expect(throws: HubCallError.self) { try await remote.setNetworkAccess(listen: "") }

        try await owner.revokeDevice(identity.deviceId)
        #expect(await HubConnectionMonitor.probe(remote, clientVersion: "test") == .needsPairing)
        #expect(try await owner.devices().first { $0.id == identity.deviceId }?.revokedAt != nil)
    }

    @Test(.timeLimit(.minutes(2)))
    func deniedUnreachableAndChangedIdentityAreToldApart() async throws {
        let hub = try await TestHub.launch(remote: true)
        defer { hub.cleanup() }
        let owner = hub.client()
        let pairing = try await RemotePairing.request(address: try #require(hub.listen), deviceName: "Air")
        try await owner.denyPairing(try #require(try await owner.pairingRequests().first).id)
        #expect(try await pairing.state() == .denied)

        let (address, identity) = try await paired(hub, owner: owner)
        let other = try #require(RemoteHubAddress(address: address.text, fingerprint: String(repeating: "ab", count: 32)))
        #expect(await HubConnectionMonitor.probe(client(other, identity), clientVersion: "test") == .identityChanged)
        #expect(await HubConnectionMonitor.probe(client(address, nil), clientVersion: "test") == .needsPairing)

        // 停止监听之后连不上，重新打开之后恢复；本机一直可用。
        try await owner.setNetworkAccess(listen: "")
        #expect(await HubConnectionMonitor.probe(client(address, identity), clientVersion: "test") == .unreachable)
        #expect(try await owner.setNetworkAccess(listen: address.text).fingerprint == address.fingerprint)
        guard case .connected = await HubConnectionMonitor.probe(client(address, identity), clientVersion: "test") else {
            Issue.record("not connected again")
            return
        }
    }
}
