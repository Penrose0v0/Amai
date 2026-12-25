import AmaiCore
import AmaiHubClient
import AmaiHubReadPath
import AmaiProtocol
import AmaiSealing
import Foundation
import Testing
@testable import AmaiHubIngest

// 应用实际使用的认证配置（设备密钥 + 本机配对，`HubReadPathSetting.makeReadPath`）下的上传：
// 起真实的 Go Hub 子进程，Node 一侧是正式的发件箱与上传器。之前的上传测试都用本地令牌（`local` 设备本来就有 sensor），
// 没有覆盖到"本机配对出来的设备只有 owner、Submit 被拒"这个缺陷（docs/switch-to-host.md 的已知问题）。

@Suite("Hub ingest: device-key authentication", .serialized, .enabled(if: GoHub.available, "needs go to build amai-hub"))
struct HubDeviceAuthUploadTests {
    /// 与应用相同：设备密钥，没有身份时经本地令牌配对。
    static func deviceClient(_ hub: TestHub, store: InMemoryDeviceKeyStore, roles: [String]) -> HubClient {
        let auth = DeviceKeyAuthenticator(
            keyStore: store, enrollment: .localPairing(LocalTokenAuthenticator(dataDirectory: hub.dataDirectory)), deviceName: "upload-test",
            roles: roles
        )
        return HubClient(configuration: .init(socketPath: hub.socket, defaultTimeout: 30), authenticator: auth)
    }

    static func uploader(_ client: HubClient, outbox: Outbox, eraseScope: HubEraseScope = .allDevices) -> OutboxUploader {
        var options = OutboxUploader.Options()
        options.minBackoff = 0.05
        options.maxBackoff = 0.2
        return OutboxUploader(outbox: outbox, transport: HubIngestTransport(client: client, eraseScope: eraseScope), options: options)
    }

    static func fill(_ outbox: Outbox, batches: ClosedRange<Int>) throws {
        for n in batches {
            try outbox.append(Sealer().sealWithImages(Synth.simple(n, at: Double(n) * 30, image: n % 2 == 0 ? n : nil)).batch)
        }
    }

    /// 除 `local` 之外的设备（本机配对出来的）。
    static func pairedDevices(_ hub: TestHub) async throws -> [Amai_V1_DeviceSyncStatus] {
        try await hub.readPath().status().devices.filter { $0.deviceID != "local" }
    }

    @Test("a fresh install pairs with sensor and owner, and the outbox upload is stored")
    func freshPairingUploads() async throws {
        let hub = try await TestHub.launch()
        defer { hub.cleanup() }
        let dir = temporaryDirectory("device-fresh")
        defer { try? FileManager.default.removeItem(at: dir) }
        let outbox = try Outbox(directory: dir)
        try Self.fill(outbox, batches: 1...4)
        let client = Self.deviceClient(hub, store: InMemoryDeviceKeyStore(), roles: DeviceKeyAuthenticator.localClientRoles)
        defer { Task { await client.close() } }

        let result = await Self.uploader(client, outbox: outbox).drain()
        #expect(result == .idle, "last round: \(result)")
        #expect(try outbox.counts().records == 0)
        #expect(try await hub.readPath().statistics().captures == 4)
        let devices = try await Self.pairedDevices(hub)
        #expect(devices.count == 1)
        #expect(Set(devices.first?.roles ?? []) == ["sensor", "owner"])
    }

    @Test("an identity paired by an older version with only owner gets sensor added and uploads, without a new device")
    func ownerOnlyIdentityRecovers() async throws {
        let hub = try await TestHub.launch()
        defer { hub.cleanup() }
        let dir = temporaryDirectory("device-legacy")
        defer { try? FileManager.default.removeItem(at: dir) }
        let outbox = try Outbox(directory: dir)
        try Self.fill(outbox, batches: 1...3)
        let keys = InMemoryDeviceKeyStore()

        // 旧版：配对时只申请 owner。上传被拒（缺陷的原样）。
        let legacy = Self.deviceClient(hub, store: keys, roles: ["owner"])
        let denied = await Self.uploader(legacy, outbox: outbox).runOnce()
        guard case .failed = denied else {
            Issue.record("expected the owner-only upload to fail, got \(denied)")
            return
        }
        await legacy.close()
        let paired = try #require(try keys.load()).deviceId
        #expect(try await Self.pairedDevices(hub).first?.roles == ["owner"])
        #expect(try outbox.counts().records == 3)

        // 新版（同一个钥匙串身份）：登录前经本地令牌补上 sensor，积压的记录发出去。
        let upgraded = Self.deviceClient(hub, store: keys, roles: DeviceKeyAuthenticator.localClientRoles)
        defer { Task { await upgraded.close() } }
        let result = await Self.uploader(upgraded, outbox: outbox).drain()
        #expect(result == .idle, "last round: \(result)")
        #expect(try outbox.counts().records == 0)
        #expect(try await hub.readPath().statistics().captures == 3)
        // 设备没有换：没有新的设备行，同一台设备有了两个角色。
        #expect(try keys.load()?.deviceId == paired)
        let devices = try await Self.pairedDevices(hub)
        #expect(devices.map(\.deviceID) == [paired])
        #expect(Set(devices.first?.roles ?? []) == ["sensor", "owner"])
        #expect(devices.first?.revoked == false)
    }
}
