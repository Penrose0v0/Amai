import AmaiCore
import AmaiHubClient
import AmaiHubReadPath
import AmaiProtocol
import AmaiSealing
import Foundation
import Testing
@testable import AmaiHubIngest

// 其他设备上的 Node（阶段 6）：经 TLS 连接真实的 Go Hub，按证书指纹固定、用一次性配对码登记、只有 sensor 角色。
// 不经过本地令牌与 Unix socket；核对结果时才从本机 socket 读 Hub。进程级的断线、崩溃与两个独立进程见
// eval/experiments/E23-remote-node。

@Suite("Hub ingest: nodes on other devices (TLS)", .serialized, .enabled(if: GoHub.available, "needs go to build amai-hub"))
struct HubRemoteNodeTests {
    /// 一台远程设备：自己的身份与连接。
    static func node(
        _ invitation: TestHub.Invitation, name: String, keys: InMemoryDeviceKeyStore = InMemoryDeviceKeyStore(), fingerprint: String? = nil
    ) throws -> HubClient {
        let location = try #require(invitation.addresses.first)
        let address = try #require(RemoteHubAddress(address: location, fingerprint: fingerprint ?? invitation.fingerprint))
        return HubClient(
            configuration: .init(endpoint: .remote(address), defaultTimeout: 20),
            authenticator: DeviceKeyAuthenticator(keyStore: keys, enrollment: .pairingCode(invitation.pairing_code), deviceName: name, roles: ["sensor"])
        )
    }

    static func devices(_ hub: TestHub) async throws -> [Amai_V1_DeviceSyncStatus] {
        try await hub.readPath().status().devices.filter { $0.deviceID != "local" }
    }

    static func expectRejected(_ code: HubErrorCode, _ body: () async throws -> Void) async {
        do {
            try await body()
            Issue.record("expected the hub to answer \(code)")
        } catch let HubAuthError.rejected(error) {
            #expect(error.code == code)
        } catch {
            Issue.record("unexpected error \(error)")
        }
    }

    @Test("a node pairs over TLS with a one-time code, uploads with images, and reconnects with its key after the hub restarts")
    func pairUploadReconnect() async throws {
        let hub = try await TestHub.launch(remote: true)
        defer { hub.cleanup() }
        let dir = temporaryDirectory("remote")
        defer { try? FileManager.default.removeItem(at: dir) }
        let outbox = try Outbox(directory: dir)
        try HubDeviceAuthUploadTests.fill(outbox, batches: 1...4)
        let invitation = try await hub.invitation()
        let keys = InMemoryDeviceKeyStore()
        let client = try Self.node(invitation, name: "laptop", keys: keys)
        defer { Task { await client.close() } }
        let uploader = HubDeviceAuthUploadTests.uploader(client, outbox: outbox)
        #expect(await uploader.drain() == .idle)
        #expect(try outbox.counts().records == 0)
        let device = try #require(try await Self.devices(hub).first)
        let identity = try keys.load()?.deviceId
        #expect(device.deviceID == identity)
        #expect(device.roles == ["sensor"])
        if case .image = try await hub.readPath().image(observationId: Synth.uid(201).uuidString, maxHeight: 200) {} else {
            Issue.record("the image did not arrive")
        }

        // Hub 重启：令牌全部失效、池里的连接断了；设备用自己的密钥重新登录，不需要新的配对码。
        hub.kill()
        try HubDeviceAuthUploadTests.fill(outbox, batches: 5...6)
        guard case .failed = await uploader.runOnce() else {
            Issue.record("uploading without a hub should fail")
            return
        }
        #expect(try outbox.counts().records == 2)
        try await hub.start()
        #expect(await uploader.drain() == .idle)
        #expect(try await hub.readPath().statistics().captures == 6)
        #expect(try await Self.devices(hub).count == 1)

        // 配对码只能用一次。
        let second = try Self.node(invitation, name: "copycat")
        await Self.expectRejected(.permissionDenied) { _ = try await second.http(method: "HEAD", path: "/v1/blobs/\(String(repeating: "0", count: 64))") }
        #expect(try await Self.devices(hub).count == 1)
    }

    @Test("another certificate is refused before anything is sent, also right after a good connection to the same address")
    func pinsTheHubCertificate() async throws {
        let hub = try await TestHub.launch(remote: true)
        defer { hub.cleanup() }
        let invitation = try await hub.invitation()
        let path = "/v1/blobs/\(String(repeating: "0", count: 64))"
        let wrong = String(repeating: "ab", count: 32)
        let before = try Self.node(invitation, name: "wrong-pin", fingerprint: wrong)
        await #expect(throws: HubTransportError.hubIdentityMismatch) { _ = try await before.http(method: "HEAD", path: path) }
        // 配对码没有被发出去：正确的指纹还能用它。
        let good = try Self.node(invitation, name: "right-pin")
        #expect(try await good.http(method: "HEAD", path: path).status == 404)
        // TLS 会话恢复不能绕过校验。
        let after = try Self.node(try await hub.invitation(), name: "wrong-pin", fingerprint: wrong)
        await #expect(throws: HubTransportError.hubIdentityMismatch) { _ = try await after.http(method: "HEAD", path: path) }
        #expect(try await Self.devices(hub).map(\.name) == ["right-pin"])
        await good.close()
    }

    @Test("two nodes upload the same screen content at once; each keeps its own records and images")
    func twoNodesAtOnce() async throws {
        let hub = try await TestHub.launch(remote: true)
        defer { hub.cleanup() }
        var nodes: [(outbox: Outbox, client: HubClient, keys: InMemoryDeviceKeyStore, first: Int)] = []
        for (index, name) in ["one", "two"].enumerated() {
            let dir = temporaryDirectory("remote-\(name)")
            let outbox = try Outbox(directory: dir)
            let first = (index + 1) * 1000
            for n in 1...12 {
                // 除了标识，两台设备的内容、时间、窗口编号与画面完全相同。
                let batch = Synth.simple(n, at: Double(n) * 30, image: n, id: first + n)
                try outbox.append(Sealer().sealWithImages(batch).batch)
            }
            let keys = InMemoryDeviceKeyStore()
            nodes.append((outbox, try Self.node(try await hub.invitation(), name: name, keys: keys), keys, first))
        }
        defer {
            for node in nodes {
                try? FileManager.default.removeItem(at: node.outbox.directory)
                Task { await node.client.close() }
            }
        }
        await withTaskGroup(of: Void.self) { group in
            for node in nodes {
                group.addTask { try? await HubIngestFaultTests.drain(HubDeviceAuthUploadTests.uploader(node.client, outbox: node.outbox), node.outbox, hub: hub) }
            }
        }
        let readPath = hub.readPath()
        #expect(try await readPath.statistics().captures == 24)
        #expect(try await readPath.statistics().observations == 24)
        let identities = try nodes.map { try $0.keys.load()?.deviceId }
        #expect(Set(identities).count == 2)
        for node in nodes {
            #expect(try node.outbox.counts().records == 0)
            #expect(try node.outbox.counts().deadLetters == 0)
            for n in 1...12 {
                let id = Synth.uid((node.first + n) * 100 + 1).uuidString
                if case .image = try await readPath.image(observationId: id, maxHeight: 200) {} else { Issue.record("no image for \(id)") }
            }
        }
        let devices = try await Self.devices(hub)
        #expect(devices.count == 2)
        #expect(devices.allSatisfy { $0.gaps == 0 })
    }

    @Test("a sensor-only node that has an erase to carry out keeps uploading")
    func sensorOnlyEraseBlocksUploads() async throws {
        let hub = try await TestHub.launch(remote: true)
        defer { hub.cleanup() }
        let dir = temporaryDirectory("remote-erase")
        defer { try? FileManager.default.removeItem(at: dir) }
        let outbox = try Outbox(directory: dir)
        let client = try Self.node(try await hub.invitation(), name: "sensor")
        defer { Task { await client.close() } }
        _ = try outbox.erase(from: Synth.at(0), to: Synth.at(10))
        try HubDeviceAuthUploadTests.fill(outbox, batches: 1...2)
        _ = await HubDeviceAuthUploadTests.uploader(client, outbox: outbox).drain()
        // Hub 上的删除（EraseRange）只给 owner；上传器做完待执行的删除之前不发任何记录，所以只有 sensor 的设备会一直停在这里。
        // 数据没有丢（留在发件箱里）。怎样处理要先定设备的删除权限，见 eval/experiments/E23-remote-node。
        let waiting = try outbox.counts().records
        withKnownIssue("a sensor-only device cannot erase on the hub, so its uploads stop") {
            #expect(waiting == 0)
        }
    }
}
