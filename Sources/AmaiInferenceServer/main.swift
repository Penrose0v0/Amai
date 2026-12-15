import AmaiInferenceService
import Darwin
import Foundation

// amai-inference：独立的本地推理服务进程。
//
//   amai-inference --socket <path> [--tcp-host 127.0.0.1 --tcp-port <port>] --token-file <path> [--verbose]
//
// 令牌从文件（权限必须只对所有者开放）或环境变量 AMAI_INFERENCE_TOKEN 读取，不接受命令行参数——参数会出现在 `ps` 里。
// TCP 没有传输加密：监听回环以外的地址必须显式加 --allow-remote-plaintext（跨设备部署要先有 TLS，尚未实现）。

func fail(_ message: String, code: Int32 = 64) -> Never {
    FileHandle.standardError.write(Data("amai-inference: \(message)\n".utf8))
    exit(code)
}

var socketPath: String?
var tcpHost = "127.0.0.1"
var tcpPort: UInt16?
var tokenFile: String?
var allowRemotePlaintext = false
var verbose = false

var arguments = Array(CommandLine.arguments.dropFirst())
@MainActor func value(for flag: String) -> String {
    guard !arguments.isEmpty else { fail("\(flag) needs a value") }
    return arguments.removeFirst()
}
while !arguments.isEmpty {
    let flag = arguments.removeFirst()
    switch flag {
    case "--socket": socketPath = value(for: flag)
    case "--tcp-host": tcpHost = value(for: flag)
    case "--tcp-port":
        guard let port = UInt16(value(for: flag)) else { fail("--tcp-port must be 0–65535") }
        tcpPort = port
    case "--token-file": tokenFile = value(for: flag)
    case "--allow-remote-plaintext": allowRemotePlaintext = true
    case "--verbose": verbose = true
    case "--help", "-h":
        print("usage: amai-inference --socket <path> [--tcp-host <address> --tcp-port <port>] --token-file <path> [--verbose]")
        exit(0)
    default: fail("unknown argument \(flag)")
    }
}

let token: String
if let tokenFile {
    var info = stat()
    guard stat(tokenFile, &info) == 0 else { fail("cannot read token file \(tokenFile)") }
    guard info.st_mode & 0o077 == 0 else { fail("token file \(tokenFile) must be readable by its owner only (chmod 600)") }
    guard let text = try? String(contentsOfFile: tokenFile, encoding: .utf8) else { fail("cannot read token file \(tokenFile)") }
    token = text.trimmingCharacters(in: .whitespacesAndNewlines)
} else if let text = ProcessInfo.processInfo.environment["AMAI_INFERENCE_TOKEN"] {
    token = text
} else {
    fail("no bearer token: give --token-file or set AMAI_INFERENCE_TOKEN")
}

if tcpPort != nil, !["127.0.0.1", "::1", "localhost"].contains(tcpHost.lowercased()), !allowRemotePlaintext {
    fail("refusing to listen on \(tcpHost) without transport encryption; pass --allow-remote-plaintext to override")
}

// MLX 在第一次用 GPU 时从可执行文件旁边加载着色器库；缺了它进程会在第一个请求时崩溃，所以启动时就检查。
let executable = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
let metallib = (Bundle.main.executableURL ?? executable).deletingLastPathComponent().appendingPathComponent("mlx.metallib")
guard FileManager.default.fileExists(atPath: metallib.path) else {
    fail("mlx.metallib not found next to the executable (\(metallib.path)); build it with scripts/build-mlx-metallib.sh", code: 78)
}

/// 带时间戳写到标准错误。只有元数据，没有请求或响应的内容。
final class StderrLog: @unchecked Sendable {
    private let lock = NSLock()
    private let formatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    func callAsFunction(_ message: String) {
        lock.withLock {
            FileHandle.standardError.write(Data("\(formatter.string(from: Date())) \(message)\n".utf8))
        }
    }
}
let log = StderrLog()

let configuration = InferenceHTTPServer.Configuration(
    unixSocketPath: socketPath, tcp: tcpPort.map { (tcpHost, $0) }, token: token
)
let verboseLogging = verbose
let server = InferenceHTTPServer(configuration: configuration, backend: MLXInferenceBackend()) { message in
    if verboseLogging { log(message) }
}

// 收到终止信号时收回监听并删掉 socket 文件。
signal(SIGINT, SIG_IGN)
signal(SIGTERM, SIG_IGN)
let signals = [SIGINT, SIGTERM].map { number -> DispatchSourceSignal in
    let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
    source.setEventHandler {
        server.stop()
        log("stopped")
        exit(0)
    }
    source.resume()
    return source
}

Task {
    do {
        let bound = try await server.start()
        if let path = bound.unixSocketPath { log("listening on unix socket \(path)") }
        if let port = bound.tcpPort { log("listening on tcp \(tcpHost):\(port)") }
    } catch {
        fail("\(error)", code: 71)
    }
}
withExtendedLifetime(signals) { dispatchMain() }
