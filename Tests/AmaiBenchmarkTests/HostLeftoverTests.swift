import Darwin
import Foundation
import Testing
@testable import AmaiBenchmark

// 测试与评测不得在机器上留下 amai-host（docs/audits/2026-12-16-memory-footprint.md §9.2）。
// 两种情形：测试中途抛错（没有走到 destroyStore / stop）；启动 Host 的进程被 SIGKILL（deinit、defer、atexit 都不执行）。
// 前者由各启动点的 deinit 与失败路径负责，后者由 Host 的 `--exit-with-parent` 兜底。
@Suite("No host is left behind", .serialized, .enabled(if: HostTestSupport.goAvailable, "needs go to build amai-host"))
struct HostLeftoverTests {
    struct Planned: Error {}

    static func alive(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 }

    /// 等进程退出，最多 `timeout` 秒。返回是否已经退出。
    static func waitGone(_ pid: pid_t, timeout: TimeInterval = 30) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while alive(pid), Date() < deadline { try? await Task.sleep(nanoseconds: 20_000_000) }
        return !alive(pid)
    }

    @Test("a test that throws before destroyStore does not leave the HostSUT process running")
    func hostSUTThrows() async throws {
        let binary = try HostTestSupport.build(tags: ["amai_testcontrol"])
        var pid: pid_t = 0
        func body() async throws {
            let sut = try await HostDriver(binary: binary).createStore(SUTStoreSpec(directory: nil))
            pid = try #require(await sut.hostProcessIdentifiers().first)
            #expect(Self.alive(pid))
            throw Planned()
        }
        do {
            try await body()
            Issue.record("expected the planned error")
        } catch is Planned {}
        #expect(pid > 0)
        #expect(await Self.waitGone(pid), "amai-host \(pid) is still running")
    }

    @Test("a test that throws before stop does not leave the adopted host running")
    func adoptedHostThrows() async throws {
        var pid: pid_t = 0
        func body() async throws {
            let host = try await AdoptedHost(copying: nil)
            pid = host.process.processIdentifier
            #expect(Self.alive(pid))
            throw Planned()
        }
        do {
            try await body()
            Issue.record("expected the planned error")
        } catch is Planned {}
        #expect(pid > 0)
        #expect(await Self.waitGone(pid), "amai-host \(pid) is still running")
    }

    /// 启动 Host 的进程被 SIGKILL：用一个 shell 代替测试进程，以评测驱动（HostSUT）同一份命令行起 Host，再杀掉 shell。
    @Test("a host started with the benchmark driver's command line exits when its parent is killed")
    func parentKilled() async throws {
        let binary = try HostTestSupport.build(tags: ["amai_testcontrol"])
        let data = HostTestSupport.temporary("orphan")
        var template = Array("/tmp/amai-or-XXXXXX".utf8CString)
        let runtime = URL(fileURLWithPath: String(cString: try #require(mkdtemp(&template))), isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: data)
            try? FileManager.default.removeItem(at: runtime)
        }
        let config = runtime.appendingPathComponent("host.toml")
        try Data().write(to: config)
        let arguments = HostSUT.serveArguments(config: config.path, dataDirectory: data.path, socket: runtime.appendingPathComponent("h.sock").path)
        #expect(arguments.contains("--exit-with-parent"))

        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        // sh 在后台起 Host、打印它的进程号，然后一直等。
        shell.arguments = ["-c", #""$@" 2>/dev/null & echo $!; wait"#, "sh", binary.path] + arguments
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("AMAI_HOST_") }
        environment["AMAI_HOST_SECRETS"] = "file"
        environment["AMAI_HOST_BACKUP_DIR"] = "off"
        shell.environment = environment
        let out = Pipe()
        shell.standardOutput = out
        shell.standardError = FileHandle.nullDevice
        try shell.run()
        var hostPid: pid_t = 0
        defer {
            if shell.isRunning { kill(shell.processIdentifier, SIGKILL) }
            if hostPid > 0, Self.alive(hostPid) { kill(hostPid, SIGKILL) }
        }
        // 只读第一行（进程号）：shell 不结束，读到 EOF 会一直等。
        var line = Data()
        while true {
            let byte = out.fileHandleForReading.readData(ofLength: 1)
            if byte.isEmpty || byte == Data("\n".utf8) { break }
            line.append(byte)
        }
        hostPid = try #require(pid_t(String(decoding: line, as: UTF8.self)))

        // 等 Host 就绪（写下运行信息），再杀掉它的父进程。
        let ready = Date().addingTimeInterval(60)
        while !FileManager.default.fileExists(atPath: data.appendingPathComponent("host.json").path), Date() < ready {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(FileManager.default.fileExists(atPath: data.appendingPathComponent("host.json").path))
        #expect(Self.alive(hostPid))
        kill(shell.processIdentifier, SIGKILL)
        #expect(await Self.waitGone(hostPid), "amai-host \(hostPid) outlived its killed parent")
    }
}
