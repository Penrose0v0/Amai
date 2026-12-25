import AmaiCore
import AmaiHubClient
import Foundation

/// 一个 Node 测试实例的目录：连接信息、设备身份、发件箱、进度。一个目录就是一台"设备"，几个实例互不相干。
/// 身份放在文件里（0600）而不是钥匙串：测试实例不碰用户的钥匙串。正式的 App 仍然用 `KeychainDeviceKeyStore`。
struct NodeInstance: Sendable {
    let directory: URL

    init(directory: URL) throws {
        self.directory = directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    struct Connection: Codable {
        var address: String
        var fingerprint: String
    }

    /// `amai-hub pair --json` 的输出（transport.PairingInfo）。
    struct Invitation: Decodable {
        var pairing_code: String
        var fingerprint: String
        var addresses: [String]
    }

    var keyStore: FileDeviceKeyStore { FileDeviceKeyStore(file: directory.appendingPathComponent("identity.json")) }
    var outbox: URL { directory.appendingPathComponent("outbox", isDirectory: true) }
    /// 每张封装好的图像的哈希（先写它，再写发件箱）：核对 Hub 收到的就是这台设备封装的。
    var ledger: URL { directory.appendingPathComponent("images.jsonl") }
    private var connectionFile: URL { directory.appendingPathComponent("connection.json") }
    private var progressFile: URL { directory.appendingPathComponent("progress") }

    func saveConnection(_ connection: Connection) throws {
        try JSONEncoder().encode(connection).write(to: connectionFile, options: .atomic)
    }

    func client(enrollment: HubEnrollment, name: String = "probe", timeout: TimeInterval) throws -> (HubClient, DeviceKeyAuthenticator) {
        guard let data = try? Data(contentsOf: connectionFile), let saved = try? JSONDecoder().decode(Connection.self, from: data) else {
            throw ProbeError("this instance has no hub yet; run `pair` first")
        }
        return try Self.client(saved, keyStore: keyStore, enrollment: enrollment, name: name, timeout: timeout)
    }

    static func client(
        _ connection: Connection, keyStore: any HubDeviceKeyStore, enrollment: HubEnrollment, name: String, timeout: TimeInterval
    ) throws -> (HubClient, DeviceKeyAuthenticator) {
        guard let address = RemoteHubAddress(address: connection.address, fingerprint: connection.fingerprint) else {
            throw ProbeError("the hub address or fingerprint is not valid")
        }
        let authenticator = DeviceKeyAuthenticator(keyStore: keyStore, enrollment: enrollment, deviceName: name, roles: ["sensor"])
        return (HubClient(configuration: .init(endpoint: .remote(address), defaultTimeout: timeout), authenticator: authenticator), authenticator)
    }

    /// 已经写进发件箱的最后一批。写在发件箱之后：在两者之间被杀掉时，重启会用同一个批次标识再写一次，由 Hub 判重。
    var progress: Int {
        (try? String(contentsOf: progressFile, encoding: .utf8)).flatMap { Int($0) } ?? 0
    }

    func setProgress(_ n: Int) throws { try Data(String(n).utf8).write(to: progressFile, options: .atomic) }

    func recordImages(_ entries: [(surface: String, sha256: String)]) throws {
        guard !entries.isEmpty else { return }
        if !FileManager.default.fileExists(atPath: ledger.path) { FileManager.default.createFile(atPath: ledger.path, contents: nil) }
        let handle = try FileHandle(forWritingTo: ledger)
        defer { try? handle.close() }
        try handle.seekToEnd()
        for entry in entries { try handle.write(contentsOf: Data("{\"surface\":\"\(entry.surface)\",\"sha256\":\"\(entry.sha256)\"}\n".utf8)) }
    }
}

struct FileDeviceKeyStore: HubDeviceKeyStore {
    let file: URL

    func load() throws -> HubDeviceIdentity? {
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        return try JSONDecoder().decode(HubDeviceIdentity.self, from: Data(contentsOf: file))
    }

    func save(_ identity: HubDeviceIdentity) throws {
        // 先以 0600 建出空文件再写：私钥不会有一刻是别人可读的。
        try? FileManager.default.removeItem(at: file)
        guard FileManager.default.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw ProbeError("could not create the identity file")
        }
        let handle = try FileHandle(forWritingTo: file)
        try handle.write(contentsOf: JSONEncoder().encode(identity))
        try handle.close()
    }

    func delete() throws { try? FileManager.default.removeItem(at: file) }
}

struct ProbeError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}
