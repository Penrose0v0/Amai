import AmaiCore
import Darwin
import Foundation

// Node 在另一个进程里（docs/benchmark.md §7.13）：评测逐条发命令，并替它扮演操作系统，答复它在执行途中的请求。

/// 怎样启动这个进程。
public struct NodeProgram: Codable, Sendable {
    /// `amai-node-probe` 可执行文件。
    public var binary: URL
    public var arguments = ["bench-node"]
    /// 等它回话时，这么久没有收到任何消息就当它停住了。比一批里最慢的识别长得多。
    public var silenceLimit: TimeInterval = 180

    public init(binary: URL) { self.binary = binary }
}

public enum NodeProcessError: Error, CustomStringConvertible {
    case binaryMissing(String)
    case notStarted(String)
    /// 它自己报告的错误：命令没有做成。
    case failed(String)
    /// 命令还没有做完就退出了。带着它的退出状态与日志的末尾。
    case exited(String)
    case silent(seconds: TimeInterval, log: String)
    /// 标准输出上的不是约定的消息。
    case malformed(String)

    public var description: String {
        switch self {
        case .binaryMissing(let path): "找不到 Node 的可执行文件：\(path)"
        case .notStarted(let reason): "Node 的进程没有启动：\(reason)"
        case .failed(let message): "Node 报告了错误：\(message)"
        case .exited(let how): "Node 的进程提前退出了（\(how)）"
        case .silent(let seconds, let log): "Node 的进程 \(seconds.formatted()) 秒没有动静，已经结束它\(log)"
        case .malformed(let what): "Node 的进程发来了读不懂的内容：\(what)"
        }
    }
}

/// 一个运行着的 Node。命令一条一条地发：上一条结束之前不发下一条。
final class NodeProcess: @unchecked Sendable {
    typealias Reply = (message: NodeProtocol.Message, body: Data)

    let pid: pid_t
    /// 没有开优化的构建：耗时与资源读数没有意义。
    private(set) var isDebug = false

    private let process: Process
    private let input: FileHandle
    /// 写在自己的队列上：画面几十 MB，管道满了要等它读走，不能占着并发线程。
    private let writer = DispatchQueue(label: "amai.bench.node-input")
    private var messages: AsyncThrowingStream<Reply, any Error>.Iterator
    private let silence: SilenceGuard
    private let encoder = JSONEncoder()

    /// 启动并确认是同一个版本的协议。
    static func launch(_ program: NodeProgram) async throws -> NodeProcess {
        let node = try NodeProcess(program)
        do {
            let (message, _) = try await node.next()
            guard case .ready(let ready) = message else { throw NodeProcessError.malformed("第一条消息不是 ready") }
            guard ready.protocol == NodeProtocol.version else {
                throw NodeProcessError.malformed("协议版本是 \(ready.protocol)，评测用的是 \(NodeProtocol.version)：两边要用同一份代码构建")
            }
            node.isDebug = ready.isDebug
            return node
        } catch {
            await node.close(grace: 0)
            throw error
        }
    }

    private init(_ program: NodeProgram) throws {
        guard FileManager.default.isExecutableFile(atPath: program.binary.path) else { throw NodeProcessError.binaryMissing(program.binary.path) }
        let process = Process(), stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        process.executableURL = program.binary
        process.arguments = program.arguments
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        do { try process.run() } catch { throw NodeProcessError.notStarted("\(error)") }
        // 只有那个进程拿着读端：它退出之后，写会立即失败，不会一直等着没有人读的管道。
        try? stdin.fileHandleForReading.close()
        input = stdin.fileHandleForWriting
        // 它已经不在时，写得到的是错误，而不是把评测进程一起结束的 SIGPIPE。
        _ = fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1)
        self.process = process
        pid = process.processIdentifier

        let silence = SilenceGuard(limit: program.silenceLimit) { Self.kill(process) }
        self.silence = silence
        let log = LogTail()
        Self.forward(stderr.fileHandleForReading, to: log)
        let (stream, inbox) = AsyncThrowingStream<Reply, any Error>.makeStream()
        messages = stream.makeAsyncIterator()
        let output = stdout.fileHandleForReading
        Thread.detachNewThread {
            var malformed: NodeProcessError?
            do {
                while let frame = try Self.readFrame(output.fileDescriptor) {
                    if case .terminated = inbox.yield(try Self.decode(frame)) { break }
                }
            } catch {
                malformed = .malformed("\(error)")
                Self.kill(process)
            }
            Task.detached {
                // 输出关了，进程通常随即退出：等到有退出状态、日志也收完，再说明发生了什么。
                await Self.reap(process, grace: 5)
                await log.wait(atMost: 1)
                inbox.finish(throwing: malformed ?? (silence.hasFired ? .silent(seconds: program.silenceLimit, log: log.suffix) : .exited(Self.ending(process) + log.suffix)))
            }
        }
    }

    deinit {
        closeInput()
        let process = process
        if process.isRunning { Task.detached { await Self.reap(process, grace: 10) } }
    }

    // MARK: 命令

    /// 发一条命令，等到它的结束消息。途中它的请求交给 `serve`，由后者用 `reply` 答复。
    func perform(
        _ command: String, _ payload: some Encodable, body: Data = Data(), serve: (NodeProtocol.Message, Data) async throws -> Void = { _, _ in throw NodeProcess.unexpected }
    ) async throws -> Reply {
        try reply(command, payload, body: body)
        while true {
            let (message, body) = try await next()
            switch message {
            case .needScreen, .needWindow, .needAccessibility, .batch: try await serve(message, body)
            default: return (message, body)
            }
        }
    }

    func reply(_ type: String, _ payload: some Encodable, body: Data = Data()) throws {
        let header = try encoder.encode(NodeProtocol.Tagged(type: type, payload: payload))
        var frame = Data(capacity: 8 + header.count)
        for count in [header.count, body.count] { withUnsafeBytes(of: UInt32(count).littleEndian) { frame.append(contentsOf: $0) } }
        frame.append(header)
        // 写不进去说明它不在了：读的一侧会看到输出结束，由那里说明原因。
        writer.async { [input, frame] in
            try? input.write(contentsOf: frame)
            if !body.isEmpty { try? input.write(contentsOf: body) }
        }
    }

    static let unexpected = NodeProcessError.malformed("次序不对的消息")

    private func next() async throws -> Reply {
        silence.begin()
        defer { silence.end() }
        guard let reply = try await messages.next() else {
            try Task.checkCancellation()
            throw NodeProcessError.exited("之前已经结束")
        }
        if case .failed(let message) = reply.message { throw NodeProcessError.failed(message) }
        return reply
    }

    // MARK: 结束

    /// 让它自己结束，返回时进程已经退出（它的 CPU 时间这时计入评测进程已结束的子进程）。
    func close(grace: TimeInterval = 10) async {
        closeInput()
        await Self.reap(process, grace: grace)
    }

    /// 标准输入到了末尾，它就退出。评测进程自己崩溃或被结束时也是这样，不会留下它。
    private func closeInput() { writer.async { [input] in try? input.close() } }

    /// 等进程退出；过了 `grace` 秒还在就结束它。
    private static func reap(_ process: Process, grace: TimeInterval) async {
        func wait(_ seconds: TimeInterval) async {
            let deadline = Date().addingTimeInterval(seconds)
            while process.isRunning, Date() < deadline {
                // 调用方已被取消时 sleep 立即抛错：仍然要等。
                do { try await Deadline.sleep(seconds: 0.005) } catch { usleep(5000) }
            }
        }
        await wait(grace)
        guard process.isRunning else { return }
        kill(process)
        await wait(5)
    }

    private static func kill(_ process: Process) {
        if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) }
    }

    private static func ending(_ process: Process) -> String {
        guard !process.isRunning else { return "输出已经关闭" }
        return process.terminationReason == .uncaughtSignal ? "被信号 \(process.terminationStatus) 结束" : "退出码 \(process.terminationStatus)"
    }

    // MARK: 读

    /// 与 Rust 一侧相同的上限：超过说明流已经错位。
    private static let limits = (header: 64 << 20, body: 512 << 20)

    private struct Malformed: Error, CustomStringConvertible {
        var description: String
    }

    /// 两帧之间到了末尾时返回 nil。
    private static func readFrame(_ descriptor: Int32) throws -> (header: Data, body: Data)? {
        guard let lengths = try read(8, from: descriptor) else { return nil }
        let counts = lengths.withUnsafeBytes { bytes in (0..<2).map { Int(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self))) } }
        guard counts[0] <= limits.header, counts[1] <= limits.body else { throw Malformed(description: "标准输出上有协议之外的内容") }
        guard let header = try read(counts[0], from: descriptor), let body = try read(counts[1], from: descriptor) else {
            throw Malformed(description: "消息在中途断了")
        }
        return (header, body)
    }

    private static func read(_ count: Int, from descriptor: Int32) throws -> Data? {
        guard count > 0 else { return Data() }
        var data = Data(count: count)
        var filled = 0
        while filled < count {
            let read = data.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress! + filled, count - filled) }
            if read > 0 {
                filled += read
            } else if read == 0 {
                guard filled == 0 else { throw Malformed(description: "消息在中途断了") }
                return nil
            } else if errno != EINTR {
                throw Malformed(description: String(cString: strerror(errno)))
            }
        }
        return data
    }

    private static func decode(_ frame: (header: Data, body: Data)) throws -> Reply {
        do {
            return (try JSONDecoder().decode(NodeProtocol.Message.self, from: frame.header), frame.body)
        } catch let error as DecodingError {
            throw Malformed(description: "\(error)")
        }
    }

    /// 日志原样转到评测的标准错误，另留末尾一段写进错误说明。
    private static func forward(_ handle: FileHandle, to log: LogTail) {
        Thread.detachNewThread {
            while true {
                let data = handle.availableData
                if data.isEmpty { break }
                try? FileHandle.standardError.write(contentsOf: data)
                log.append(data)
            }
            log.finish()
        }
    }
}

/// 只在等对方回话时计时的看门狗。
private final class SilenceGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var since: DispatchTime?
    private var fired = false
    private let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))

    init(limit: TimeInterval, onSilence: @escaping @Sendable () -> Void) {
        let period = max(0.05, limit / 20)
        timer.schedule(deadline: .now() + period, repeating: period)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let isOver = lock.withLock {
                guard !fired, let since, DispatchTime.now() > since + limit else { return false }
                fired = true
                return true
            }
            if isOver { onSilence() }
        }
        timer.activate()
    }

    deinit { timer.cancel() }

    var hasFired: Bool { lock.withLock { fired } }
    func begin() { lock.withLock { since = .now() } }
    func end() { lock.withLock { since = nil } }
}

private final class LogTail: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes = Data()
    private var isFinished = false

    func append(_ data: Data) { lock.withLock { bytes = Data((bytes + data).suffix(4000)) } }
    func finish() { lock.withLock { isFinished = true } }

    /// 等到日志的管道关闭。它启动的别的进程可能还拿着这个管道，所以有上限。
    func wait(atMost seconds: TimeInterval) async {
        let deadline = Date().addingTimeInterval(seconds)
        while !lock.withLock({ isFinished }), Date() < deadline { try? await Deadline.sleep(seconds: 0.005) }
    }

    /// 接在错误说明后面的一段；没有日志时为空。
    var suffix: String {
        let text = String(decoding: lock.withLock { bytes }, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? "" : "：\(text)"
    }
}
