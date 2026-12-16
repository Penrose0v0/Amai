import AmaiHostClient
import AmaiHostReadPath
import AmaiHostSupervisor
import AmaiStore
import Foundation
import Testing

// 一体形态的端到端（docs/host-client-architecture.md §8.8）：App 的 HostSupervisor 启动真实的（正式构建的）amai-host。
// Swift 的存储层先写一份合成库，摆成 Swift 应用的布局（<根目录>/store），监管者接管它、启动 Host、握手；
// 经协议读到的数量与接管前相同；kill -9 之后按退避重启并重新握手；停止之后没有留下进程。不启动推理服务、不调用模型。

@Suite("Host supervisor with the real amai-host", .serialized, .enabled(if: HostTestSupport.goAvailable, "needs go to build amai-host"))
struct HostSupervisorIntegrationTests {
    final class Phases: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [HostSupervisor.Phase] = []
        func append(_ phase: HostSupervisor.Phase) { lock.withLock { values.append(phase) } }
        var all: [HostSupervisor.Phase] { lock.withLock { values } }
        var last: HostSupervisor.Phase? { lock.withLock { values.last } }
        var runningCount: Int { lock.withLock { values.filter { if case .running = $0 { true } else { false } }.count } }
    }

    static func wait(timeout: TimeInterval = 120, until condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(50)) }
    }

    @Test("adopts a Swift database, serves it, restarts after kill -9 and stops cleanly")
    func lifecycle() async throws {
        let root = HostTestSupport.temporary("supervisor")
        defer { try? FileManager.default.removeItem(at: root) }
        let storeDirectory = root.appendingPathComponent("store", isDirectory: true)
        let database = try AmaiDatabase(directory: storeDirectory)
        _ = try await ReadPathFixture.seed(database)
        let before = try await database.statistics()
        let memoriesBefore = try await database.searchMemories(MemoryQuery(), as: .owner).count
        try database.close()

        let binary = try HostTestSupport.build(tags: [])
        var configuration = HostSupervisor.Configuration(
            layout: ManagedHostLayout(supportRoot: root), executables: .init(host: binary, inference: nil),
            swiftRoot: root, memoryDirectory: root.appendingPathComponent("memory", isDirectory: true), clientVersion: "test"
        )
        configuration.restart.delays = [0.2, 0.5]
        configuration.secretsInFile = true
        configuration.memoryGenerationOff = true
        configuration.exitWithParent = true
        let phases = Phases()
        let supervisor = HostSupervisor(configuration: configuration) { phases.append($0) }
        await supervisor.start()
        await Self.wait { phases.runningCount >= 1 || { if case .failed = phases.last { true } else { false } }() }
        // 失败时也要停掉 Host：不在测试机上留下进程。
        func exercise() async throws -> pid_t? {
            guard case .running(let handshake) = phases.last else {
                Issue.record("the host did not become ready: \(phases.all)")
                return nil
            }
            #expect(handshake.protocolVersion >= 1)
            #expect(phases.all.contains(.adopting))

            // 接管：日志已提交，备份在 store-adoption-backups 下，数据库归 Host。
            let journal = try JSONSerialization.jsonObject(with: Data(contentsOf: storeDirectory.appendingPathComponent("host-adoption.json"))) as? [String: Any]
            #expect(journal?["state"] as? String == "committed")
            let backups = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("store-adoption-backups").path)
            #expect(backups.count == 1)

            // 经协议读：数量与接管前相同。
            let layout = configuration.layout
            let readPath = HostReadPath(client: HostClient(
                configuration: .init(socketPath: layout.hostSocketPath),
                authenticator: LocalTokenAuthenticator(dataDirectory: layout.dataDirectory)
            ))
            let statistics = try await readPath.statistics()
            #expect(statistics.observations == before.observations)
            #expect(statistics.captures == before.captures)
            #expect(try await readPath.searchMemories(MemoryQuery()).count == memoriesBefore)

            // App 的钥匙串凭据经管理端点交给 Host（AppModel.importKeychainSecretsIntoHost 的那一次请求）：只填空。
            let body = try JSONSerialization.data(withJSONObject: ["items": [["name": "anthropic", "value": "sk-ant-synthetic"]]])
            for expected in [1, 0] {
                let response = try await readPath.client.http(method: "POST", path: "/v1/admin/secrets/import", contentType: "application/json", body: body)
                #expect(response.status == 200)
                let imported = (try JSONSerialization.jsonObject(with: response.body) as? [String: Any])?["imported"] as? [String]
                #expect(imported?.count == expected)
            }

            // kill -9：按退避重启（每次重启前的接管在已接管时什么都不做），重新握手。
            let pidText = try String(contentsOf: layout.runDirectory.appendingPathComponent("host.pid"), encoding: .utf8)
            let pid = try #require(pid_t(pidText.trimmingCharacters(in: .whitespacesAndNewlines)))
            kill(pid, SIGKILL)
            await Self.wait { phases.runningCount >= 2 }
            #expect(phases.all.contains { if case .restarting(1, _, let reason) = $0 { reason == "signal 9" } else { false } })
            #expect(phases.runningCount >= 2)
            let restartedPID = pid_t((try String(contentsOf: layout.runDirectory.appendingPathComponent("host.pid"), encoding: .utf8))
                .trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
            #expect(restartedPID != pid && restartedPID > 0)
            #expect(try await readPath.statistics().observations == before.observations)
            return restartedPID

        }
        var restartedPID: pid_t?
        do {
            restartedPID = try await exercise()
        } catch {
            Issue.record(error)
        }
        await supervisor.stop()
        #expect(await supervisor.phase == .stopped)
        if let restartedPID { #expect(kill(restartedPID, 0) != 0) }
        #expect(!FileManager.default.fileExists(atPath: configuration.layout.hostSocketPath))
    }
}
