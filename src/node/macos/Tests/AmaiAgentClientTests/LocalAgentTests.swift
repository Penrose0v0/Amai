@testable import AmaiAgentClient
import Foundation
import Testing

/// 安装、更新与停止：程序是一个记下自己怎么被调用的脚本，不碰 launchd（那一部分由 amai-agent 自己的测试覆盖）。
@Suite("在这台 Mac 上安装 Agent")
struct LocalAgentTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("local-agent-\(UUID().uuidString)", isDirectory: true)

    private func program(version: String, failing: Bool = false) throws -> URL {
        let file = root.appendingPathComponent("bundled-\(version)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try """
        #!/bin/sh
        [ "$1" = --version ] && echo "amai-agent version \(version)" && exit 0
        echo "\(version) $* PATH=$PATH" >> "\(root.path)/calls"
        \(failing ? "echo first; echo 'Error: it does not start' >&2; exit 1" : "")
        """.write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        return file
    }

    private var calls: [String] {
        ((try? String(contentsOf: root.appendingPathComponent("calls"), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    @Test("安装、更新到更新的版本、停止")
    func installing() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("home", isDirectory: true)
        let old = LocalAgent(home: home, bundled: try program(version: "v0.2.0-9-gabc"), port: 7727)
        #expect(!old.isInstalled && old.endpoint == .local(port: 7727, tokenFile: home.appendingPathComponent("credentials/api-token")))
        // 没有装过：更新什么也不做。
        try await old.update()
        #expect(calls.isEmpty)

        try await old.install()
        #expect(old.isInstalled && calls.count == 1 && calls[0].hasPrefix("v0.2.0-9-gabc --home \(home.path) service install PATH="))
        #expect(calls[0].contains("/usr/bin"))
        #expect(try String(contentsOf: home.appendingPathComponent("config.toml"), encoding: .utf8).contains("127.0.0.1:7727"))

        let new = LocalAgent(home: home, bundled: try program(version: "v0.2.0-10-gabc"), port: 7727)
        try await new.update()
        try await new.update()
        #expect(calls.count == 2 && calls[1].hasPrefix("v0.2.0-10-gabc --home"))
        // 附带的比装好的旧：不换。
        try await old.update()
        try await old.stop()
        #expect(calls.count == 3 && calls[2].contains("service uninstall") && new.isInstalled)

        await #expect(throws: LocalAgent.Failure.notBundled) { try await LocalAgent(home: home, bundled: nil).install() }
        let broken = LocalAgent(home: home, bundled: try program(version: "v0.3.0", failing: true))
        await #expect(throws: LocalAgent.Failure.failed("Error: it does not start")) { try await broken.install() }
    }

    @Test("端口以配置文件为准", arguments: [
        ("", 7717), ("[server]\nlisten = \"127.0.0.1:9000\"", 9000), ("# listen = \"127.0.0.1:9000\"", 7717),
        ("[server]\n  listen='localhost:8001' # note", 8001), ("listen = \"off\"", 7717),
    ])
    func port(config: String, port: UInt16) throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try config.write(to: root.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)
        #expect(LocalAgent(home: root, bundled: nil, port: 7727).endpoint == .local(port: port, tokenFile: root.appendingPathComponent("credentials/api-token")))
    }

    @Test("PATH 取自用户的 shell；它打印别的、卡住、留下后台进程都没关系")
    func userPath() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        func shell(_ name: String, _ body: String) throws -> String {
            let file = root.appendingPathComponent(name)
            try "#!/bin/sh\n\(body)".write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
            return file.path
        }
        let chatty = try shell("chatty", "printf 'welcome'; sleep 30 & PATH=/mine:/usr/bin:/bin; eval \"$2\"; echo bye")
        #expect(await LocalAgent.userPath(shell: chatty) == "/mine:/usr/bin:/bin")
        let stuck = try shell("stuck", "sleep 30")
        let start = ContinuousClock.now
        #expect(await LocalAgent.userPath(shell: stuck, seconds: 0.3).hasSuffix(":/usr/bin:/bin:/usr/sbin:/sbin"))
        #expect(ContinuousClock.now - start < .seconds(5))
        #expect(await LocalAgent.userPath(shell: "/nonexistent").contains("/opt/homebrew/bin"))
    }
}
