@testable import AmaiDeviceControl
import Foundation
import Testing

/// 用真实的 /bin/zsh 跑合成的命令。
@Suite("commands run on this Mac")
struct CommandRunnerTests {
    private let home = NSHomeDirectory()

    private func alive(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 }

    /// 命令把自己（或后台进程）的 pid 写在输出的第一行。
    private func pid(in output: CommandRunner.Output) throws -> pid_t {
        try #require(pid_t(output.stdout.split(separator: "\n").first.map(String.init) ?? ""))
    }

    @Test("output, exit code, working directory, no input and no variables of our own")
    func basics() async throws {
        var runner = CommandRunner()
        var output = try await runner.run("echo out; echo err >&2; cat; exit 3", in: home, timeout: .seconds(20))
        #expect(output == .init(exitCode: 3, stdout: "out\n", stderr: "err\n"))

        output = try await runner.run("pwd; print -r -- \"$TERM\"", in: "/private/tmp", timeout: .seconds(20))
        #expect(output.stdout == "/private/tmp\ndumb\n" && output.exitCode == 0)

        runner.environment = CommandRunner.loginEnvironment(["AMAI_SECRET": "x", "USER": "someone", "LANG": "ja_JP.UTF-8"])
        output = try await runner.run("env", in: home, timeout: .seconds(20))
        #expect(!output.stdout.contains("AMAI_SECRET") && output.stdout.contains("USER=someone\n") && output.stdout.contains("LANG=ja_JP.UTF-8\n"))

        await #expect(throws: CommandRunner.Failure.noSuchDirectory) { try await runner.run("true", in: "/nonexistent", timeout: .seconds(5)) }
    }

    @Test("a command that takes too long is stopped with everything it started")
    func timeout() async throws {
        var runner = CommandRunner()
        runner.grace = .milliseconds(300)
        // 后台的子进程和不理会 SIGTERM 的都要结束。
        let started = ContinuousClock.now
        let output = try await runner.run("(trap '' TERM; sleep 60) & echo $!; echo partial; wait", in: home, timeout: .seconds(1))
        #expect(output.timedOut && output.exitCode == nil && output.stdout.contains("partial"))
        #expect(ContinuousClock.now - started < .seconds(5))
        let child = try pid(in: output)
        for _ in 0..<50 where alive(child) { try await Task.sleep(for: .milliseconds(20)) }
        #expect(!alive(child))
    }

    @Test("cancelling stops the command before returning")
    func cancellation() async throws {
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent("amai-run-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: marker) }
        let task = Task { try await CommandRunner().run("echo $$ > '\(marker.path)'; sleep 60", in: home, timeout: .seconds(60)) }
        var child: pid_t?
        for _ in 0..<250 where child == nil {
            try await Task.sleep(for: .milliseconds(20))
            child = (try? String(contentsOf: marker, encoding: .utf8)).flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        }
        let pid = try #require(child)
        #expect(alive(pid))
        task.cancel()
        let output = try await task.value
        #expect(!output.timedOut && output.exitCode == nil)
        #expect(!alive(pid))
    }

    @Test("a program left in the background does not hold the result, and keeps running")
    func background() async throws {
        let started = ContinuousClock.now
        let output = try await CommandRunner().run("sleep 30 & echo $!", in: home, timeout: .seconds(20))
        #expect(ContinuousClock.now - started < .seconds(10))
        #expect(output.exitCode == 0 && !output.timedOut)
        let child = try pid(in: output)
        #expect(alive(child))
        kill(child, SIGKILL)
    }

    @Test("a command killed by a signal has no exit code")
    func signalled() async throws {
        let output = try await CommandRunner().run("kill -9 $$", in: home, timeout: .seconds(20))
        #expect(output.exitCode == nil && !output.timedOut)
    }

    @Test("long output keeps its beginning and its end")
    func longOutput() async throws {
        var runner = CommandRunner()
        runner.kept = 1000
        let output = try await runner.run("for i in {1..20000}; do echo \"line $i\"; done", in: home, timeout: .seconds(30))
        #expect(output.truncated && output.exitCode == 0)
        #expect(output.stdout.hasPrefix("line 1\nline 2\n") && output.stdout.hasSuffix("line 19999\nline 20000\n"))
        #expect(output.stdout.contains("bytes left out"))
        #expect(output.stdout.utf8.count < 2200)
        // 省略处在换行上：剩下的都是完整的行。
        for line in output.stdout.split(separator: "\n") where !line.contains("bytes left out") { #expect(line.hasPrefix("line ")) }
    }

    @Test("the head-and-tail buffer counts what it left out")
    func headAndTail() {
        var buffer = HeadAndTail(limit: 4)
        buffer.append(Array("abc".utf8))
        #expect(buffer.text == "abc" && buffer.omitted == 0)
        buffer.append(Array("defgh".utf8))
        #expect(buffer.text == "abcdefgh" && buffer.omitted == 0)
        for _ in 0..<10 { buffer.append(Array("ijkl".utf8)) }
        #expect(buffer.omitted == 40)
        #expect(buffer.text == "abcd\n[… 40 bytes left out …]\nijkl")
        // 不是合法 UTF-8 的字节不会让整段丢掉。
        var broken = HeadAndTail(limit: 10)
        broken.append([0x61, 0xFF, 0x62])
        #expect(broken.text == "a\u{FFFD}b")
    }
}
