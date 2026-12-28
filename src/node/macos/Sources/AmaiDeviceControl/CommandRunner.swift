import Foundation
import os

/// 运行一条命令：没有终端，标准输入是空的；命令和它启动的进程在同一个进程组里，超时或取消时整组结束。
///
/// 命令以当前用户的身份运行，没有沙箱；系统把它需要的隐私权限（访问"文稿"、自动化等）算在 Amai 头上。
/// 它能运行，是因为用户看过并批准了这一条（ADR-0031）。
struct CommandRunner: Sendable {
    struct Output: Sendable, Equatable {
        /// 没有自己退出（超时、被信号结束）时为 nil。
        var exitCode: Int32?
        var stdout: String
        var stderr: String
        var truncated = false
        var timedOut = false
    }

    enum Failure: Error, Equatable {
        case noSuchDirectory
        /// 进程没能启动；`errno`。
        case notStarted(Int32)
    }

    static let shell = "/bin/zsh"

    /// 每个输出流开头与结尾各留这么多字节，中间的省略。
    var kept = 32 << 10
    /// 收到 SIGTERM 之后还给多久，之后 SIGKILL。
    var grace: Duration = .seconds(2)
    /// 命令退出之后，输出仍被它留下的后台进程占着时，再等多久。
    var drain: Duration = .milliseconds(500)
    var environment = CommandRunner.loginEnvironment()

    /// 在 `directory` 里运行。所在的 Task 被取消时结束整个进程组，等它真的结束了才返回。
    func run(_ command: String, in directory: String, timeout: Duration) async throws -> Output {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw Failure.noSuchDirectory
        }
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // 一条命令占一个线程：读输出、等退出、计时都在同一个循环里，没有并发的清理顺序要操心。
                Thread.detachNewThread {
                    continuation.resume(with: Result {
                        try runToEnd(command, in: directory, timeout: timeout) { cancelled.withLock { $0 } }
                    })
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }

    private func runToEnd(_ command: String, in directory: String, timeout: Duration, isCancelled: () -> Bool) throws -> Output {
        var streams = [try OutputStream(keeping: kept), try OutputStream(keeping: kept)]
        defer { streams.forEach { $0.close() } }
        let pid = try spawn(command, in: directory, stdout: streams[0].writeEnd, stderr: streams[1].writeEnd)
        for index in streams.indices { streams[index].closeWriteEnd() }

        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        var output = Output(stdout: "", stderr: "")
        var exitedAt: ContinuousClock.Instant?
        var stoppedAt: ContinuousClock.Instant?
        while true {
            Self.read(&streams)
            let now = clock.now
            // 只看有没有退出，不回收：回收之前这个进程组号不会被别的进程用上，下面的 kill 不会误伤。
            if exitedAt == nil, Self.hasExited(pid) { exitedAt = now }
            if let stoppedAt {
                if exitedAt != nil || now - stoppedAt >= grace {
                    kill(-pid, SIGKILL)
                    break
                }
            } else if let exitedAt {
                if streams.allSatisfy(\.ended) || now - exitedAt >= drain { break }
            } else if isCancelled() || now >= deadline {
                output.timedOut = !isCancelled()
                stoppedAt = now
                kill(-pid, SIGTERM)
            }
        }
        var status: Int32 = 0
        while waitpid(pid, &status, 0) == -1, errno == EINTR {}
        Self.read(&streams)
        // WIFEXITED / WEXITSTATUS 是宏，Swift 里没有。
        if stoppedAt == nil, status & 0x7F == 0 { output.exitCode = (status >> 8) & 0xFF }
        output.stdout = streams[0].text
        output.stderr = streams[1].text
        output.truncated = streams.contains { $0.truncated }
        return output
    }

    private func spawn(_ command: String, in directory: String, stdout: Int32, stderr: Int32) throws -> pid_t {
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, stdout, STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&actions, stderr, STDERR_FILENO)
        posix_spawn_file_actions_addchdir_np(&actions, directory)

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // 自己的进程组；除了上面三个，不继承任何打开的文件；信号的处理方式恢复成缺省。
        let flags = POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
        posix_spawnattr_setflags(&attributes, Int16(flags))
        posix_spawnattr_setpgroup(&attributes, 0)
        var signals = sigset_t()
        sigfillset(&signals)
        posix_spawnattr_setsigdefault(&attributes, &signals)
        sigemptyset(&signals)
        posix_spawnattr_setsigmask(&attributes, &signals)

        // -l：读用户的登录配置，PATH 才和用户在终端里用的差不多。
        var arguments: [UnsafeMutablePointer<CChar>?] = [Self.shell, "-lc", command].map { strdup($0) } + [nil]
        var variables: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { (arguments + variables).forEach { free($0) } }
        var pid: pid_t = 0
        let result = posix_spawn(&pid, Self.shell, &actions, &attributes, &arguments, &variables)
        guard result == 0 else { throw Failure.notStarted(result) }
        return pid
    }

    /// 等到有输出、有一端关闭，或过了 50 毫秒；读走现有的输出。
    private static func read(_ streams: inout [OutputStream]) {
        let open = streams.indices.filter { !streams[$0].ended }
        var polled = open.map { pollfd(fd: streams[$0].readEnd, events: Int16(POLLIN), revents: 0) }
        guard poll(&polled, nfds_t(polled.count), 50) > 0 else { return }
        for (index, entry) in zip(open, polled) where entry.revents != 0 { streams[index].readOnce() }
    }

    private static func hasExited(_ pid: pid_t) -> Bool {
        var info = siginfo_t()
        return waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT) == 0 && info.si_pid == pid
    }

    /// 命令的环境：与用户登录后得到的差不多，不带 Amai 进程自己的变量。
    static func loginEnvironment(_ own: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var out = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "SHELL": shell, "TERM": "dumb", "HOME": NSHomeDirectory()]
        for name in ["USER", "LOGNAME", "TMPDIR", "SSH_AUTH_SOCK"] { out[name] = own[name] }
        // 从访达启动的应用没有 LANG；没有它，有的程序把非 ASCII 的输出换成问号。
        out["LANG"] = own["LANG"] ?? "en_US.UTF-8"
        return out
    }
}

/// 一个输出流：管道，加上只保留开头与结尾的缓冲。
private struct OutputStream {
    let readEnd: Int32
    private(set) var writeEnd: Int32
    private(set) var ended = false
    private var kept: HeadAndTail

    init(keeping limit: Int) throws {
        var ends: [Int32] = [-1, -1]
        guard pipe(&ends) == 0 else { throw CommandRunner.Failure.notStarted(errno) }
        (readEnd, writeEnd) = (ends[0], ends[1])
        // 别的线程同时启动的子进程不该继承它们。
        for end in ends { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
        kept = HeadAndTail(limit: limit)
    }

    var text: String { kept.text }
    var truncated: Bool { kept.omitted > 0 }

    mutating func closeWriteEnd() {
        guard writeEnd >= 0 else { return }
        Darwin.close(writeEnd)
        writeEnd = -1
    }

    func close() {
        Darwin.close(readEnd)
        if writeEnd >= 0 { Darwin.close(writeEnd) }
    }

    mutating func readOnce() {
        var buffer = [UInt8](repeating: 0, count: 64 << 10)
        let count = Darwin.read(readEnd, &buffer, buffer.count)
        if count > 0 {
            kept.append(buffer[..<count])
        } else if count == 0 || (errno != EINTR && errno != EAGAIN) {
            ended = true
        }
    }
}

/// 只保留开头与结尾各 `limit` 字节的缓冲：很长的输出里，最有用的是开头和最后的错误。
struct HeadAndTail {
    let limit: Int
    private var head = Data()
    private var tail = Data()
    private var dropped = 0

    init(limit: Int) {
        self.limit = limit
    }

    mutating func append(_ bytes: some Collection<UInt8>) {
        let room = limit - head.count
        head.append(contentsOf: bytes.prefix(room))
        tail.append(contentsOf: bytes.dropFirst(room))
        // 攒到两倍再裁，免得每次追加都移动整段。
        if tail.count > 2 * limit { trim() }
    }

    private mutating func trim() {
        let extra = tail.count - limit
        guard extra > 0 else { return }
        tail = Data(tail.suffix(limit))
        dropped += extra
    }

    /// 省略了多少字节。
    var omitted: Int { dropped + max(0, tail.count - limit) }

    /// 省略处往回（往后）找换行的范围。
    private static let lineSearch = 4 << 10

    /// 不是合法 UTF-8 的字节换成 U+FFFD。省略处尽量落在换行上：从中间切开的一行里可能留着半个凭据，替换规则认不出来。
    var text: String {
        var copy = self
        copy.trim()
        guard copy.dropped > 0 else { return String(decoding: copy.head + copy.tail, as: UTF8.self) }
        let newline = UInt8(ascii: "\n")
        let start = copy.head.suffix(Self.lineSearch).lastIndex(of: newline).map { copy.head[...$0] } ?? copy.head[...]
        let end = copy.tail.prefix(Self.lineSearch).firstIndex(of: newline).map { copy.tail[$0...].dropFirst() } ?? copy.tail[...]
        let omitted = copy.dropped + copy.head.count - start.count + copy.tail.count - end.count
        return String(decoding: start, as: UTF8.self) + "\n[… \(omitted) bytes left out …]\n" + String(decoding: end, as: UTF8.self)
    }
}
