import AmaiAgent
import AmaiCore
import Darwin
import Foundation
import MCP
import System

/// 内部 MCP 入口（方案 §5.6）：把一次运行的工具目录投影成 MCP 工具，给 CLI 类 Runtime（Claude Code 等）使用。
///
/// - 只在一次运行期间存在；与对外的 `amai-mcp` 分开，不写进任何用户可见的 MCP 配置。
/// - 传输：私有目录（0700）里的 Unix 套接字。CLI 以 stdio 启动一个转接进程（`mcp-relay`），由它连到这个套接字；
///   连接时先发一行一次性令牌，令牌不对立即断开。只接受一个连接。
/// - 每次调用都经过同一个 `AgentRunHost`：参数校验、预算、串行、访问主体与写入审计与原生循环完全相同。
public final class InternalMCPEndpoint: @unchecked Sendable {
    public let socketPath: String
    public let token: String
    private let directory: URL
    private let listener: Int32
    private let host: AgentRunHost
    private let lock = NSLock()
    private var server: Server?
    private var acceptTask: Task<Void, Never>?

    public enum EndpointError: Error {
        case socket(Int32)
    }

    public init(host: AgentRunHost) throws {
        self.host = host
        token = UUID().uuidString + UUID().uuidString
        // 路径要短于 sockaddr_un 的 104 字节上限：放在系统临时目录下的一个新目录里。
        var template = Array((NSTemporaryDirectory() + "amai-mcp-XXXXXX").utf8CString)
        guard let created = mkdtemp(&template) else { throw EndpointError.socket(errno) }
        directory = URL(fileURLWithPath: String(cString: created), isDirectory: true)
        chmod(directory.path, 0o700)
        socketPath = directory.appendingPathComponent("s").path

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw EndpointError.socket(errno) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { close(fd); throw EndpointError.socket(ENAMETOOLONG) }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            for (index, byte) in bytes.enumerated() { raw[index] = byte }
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, listen(fd, 1) == 0 else { let code = errno; close(fd); throw EndpointError.socket(code) }
        chmod(socketPath, 0o600)
        listener = fd
    }

    /// 开始等待转接进程连接。
    public func start() {
        let listener = listener, token = token, host = host
        // accept 与读令牌是阻塞的系统调用：放在专门的线程上，不占 Swift 并发的协作线程
        //（每次运行都占一个、又一直等不到连接时，协作线程池会被耗尽）。
        let accepted = AcceptResult()
        let thread = Thread {
            let connection = accept(listener, nil, nil)
            guard connection >= 0 else {
                host.trace("mcp.accept_failed", "errno=\(errno)")
                return accepted.finish(nil)
            }
            guard Self.readLine(connection) == token else {
                host.trace("mcp.token_rejected")
                close(connection)
                return accepted.finish(nil)
            }
            host.trace("mcp.connected")
            accepted.finish(connection)
        }
        thread.start()
        acceptTask = Task.detached { [weak self] in
            guard let connection = await accepted.value() else { return }
            // 发送缓冲调大：工具结果常有几十 KB（中文转义后更大），默认的套接字缓冲区要分很多次写。
            var bufferSize: Int32 = 1 << 20
            setsockopt(connection, SOL_SOCKET, SO_SNDBUF, &bufferSize, socklen_t(MemoryLayout<Int32>.size))
            // 串行发送：并行调用的两条回复不能交错（见 `SerializedTransport`）。
            let transport = SerializedTransport(StdioTransport(
                input: FileDescriptor(rawValue: connection), output: FileDescriptor(rawValue: dup(connection))
            ))
            let server = Server(
                name: "amai-internal", version: "1",
                capabilities: .init(tools: .init(listChanged: false))
            )
            let tools = Self.tools(host.catalog)
            await server.withMethodHandler(ListTools.self) { _ in
                host.trace("mcp.list_tools", "\(tools.count)")
                return .init(tools: tools)
            }
            await server.withMethodHandler(CallTool.self) { params in
                // 收到与回复分开记：两者之间是宿主的排队与工具执行；回复之后 CLI 没有动静，问题就在 CLI 或转接一侧。
                // 工具名由模型给出：目录里没有的记为占位名。
                let name = host.catalog.tool(named: params.name)?.name ?? AgentEvent.unknownToolName
                host.trace("mcp.call_received", name)
                let result = await Self.call(params, host: host)
                host.trace("mcp.call_replied", name)
                return result
            }
            do {
                try await server.start(transport: transport)
                self?.lock.withLock { self?.server = server }
            } catch {
                host.trace("mcp.server_start_failed", String(describing: type(of: error)))
                close(connection)
            }
        }
    }

    public func stop() async {
        acceptTask?.cancel()
        let server = lock.withLock { self.server }
        await server?.stop()
        // 还在 accept 的线程：shutdown 让它返回。
        shutdown(listener, SHUT_RDWR)
        close(listener)
        try? FileManager.default.removeItem(at: directory)
    }

    static func tools(_ catalog: ToolCatalog) -> [Tool] {
        catalog.tools.map { tool in
            let schema = (try? JSONDecoder().decode(Value.self, from: Data(tool.parametersJSON.utf8))) ?? .object(["type": "object"])
            return Tool(
                name: tool.name, description: tool.description, inputSchema: schema,
                annotations: .init(readOnlyHint: tool.access == .read, openWorldHint: false)
            )
        }
    }

    static func call(_ params: CallTool.Parameters, host: AgentRunHost) async -> CallTool.Result {
        let arguments = params.arguments ?? [:]
        let json = (try? JSONEncoder().encode(arguments)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        let invocation = await host.invoke(id: UUID().uuidString, name: params.name, argumentsJSON: json)
        var content: [Tool.Content] = [.text(text: invocation.text, annotations: nil, _meta: nil)]
        for image in invocation.images {
            content.append(.image(data: image.base64EncodedString(), mimeType: "image/jpeg", annotations: nil, _meta: nil))
        }
        return .init(content: content, isError: invocation.outcome != .ok)
    }

    /// 读一行（令牌）。最多 256 字节，超出视为不合格。
    static func readLine(_ fd: Int32) -> String? {
        var bytes: [UInt8] = []
        var byte: UInt8 = 0
        while bytes.count < 256 {
            let count = read(fd, &byte, 1)
            guard count == 1 else { return nil }
            if byte == 0x0A { return String(decoding: bytes, as: UTF8.self) }
            bytes.append(byte)
        }
        return nil
    }
}

/// 转接进程：CLI 把它当作 stdio MCP 服务器启动；它连到内部入口的套接字，发令牌，然后在 stdin/stdout 与套接字之间原样转发。
public enum InternalMCPRelay {
    public static func run(socketPath: String, token: String) -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return 1 }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return 1 }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            for (index, byte) in bytes.enumerated() { raw[index] = byte }
        }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard connected == 0 else { return 1 }
        let line = Array((token + "\n").utf8)
        guard write(fd, line, line.count) == line.count else { return 1 }
        let upstream = Thread { pump(from: STDIN_FILENO, to: fd); shutdown(fd, SHUT_WR) }
        upstream.start()
        pump(from: fd, to: STDOUT_FILENO)
        return 0
    }

    private static func pump(from source: Int32, to destination: Int32) {
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = read(source, &buffer, buffer.count)
            guard count > 0 else { return }
            var offset = 0
            while offset < count {
                let written = buffer[offset..<count].withUnsafeBytes { write(destination, $0.baseAddress, count - offset) }
                guard written > 0 else { return }
                offset += written
            }
        }
    }
}

/// accept 线程把结果交给异步一侧。
final class AcceptResult: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Int32??
    private var waiter: CheckedContinuation<Int32?, Never>?

    func finish(_ fd: Int32?) {
        let pending = lock.withLock { () -> CheckedContinuation<Int32?, Never>? in
            guard result == nil else { return nil }
            result = .some(fd)
            defer { waiter = nil }
            return waiter
        }
        pending?.resume(returning: fd)
    }

    func value() async -> Int32? {
        await withCheckedContinuation { continuation in
            let ready = lock.withLock { () -> Int32?? in
                if let result { return result }
                waiter = continuation
                return nil
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }
}

