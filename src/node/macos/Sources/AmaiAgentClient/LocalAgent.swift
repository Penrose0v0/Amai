import AmaiCore
import Foundation

/// 这台 Mac 上的 Agent：程序、数据目录与后台服务。服务由 `amai-agent service` 交给 launchd，与 App 的进程无关：
/// 退出 App 之后它照常运行（定时任务、其他设备的连接）。
///
/// App 只管它自己安装的那一份程序（`<数据目录>/bin/amai-agent`）。用户自己另外安装的，这里只连接，不更新也不停止。
public struct LocalAgent: Sendable {
    public enum Failure: Error, Sendable, Equatable {
        /// 这个 App 里没有附带 Agent 的程序（从源码构建时可以没有）。
        case notBundled
        /// 没有成功；程序给出的最后一行说明（英文）。
        case failed(String)
    }

    static let standardPort: UInt16 = 7717

    /// 数据目录。
    public let home: URL
    private let bundled: URL?
    private let newPort: UInt16

    /// - Parameters:
    ///   - bundled: 随 App 附带的程序。
    ///   - port: 第一次安装时用的端口；已经有配置文件时以它为准。
    public init(home: URL, bundled: URL?, port: UInt16 = 7717) {
        self.home = home
        self.bundled = bundled
        newPort = port
    }

    public var isBundled: Bool { bundled != nil }
    var program: URL { home.appendingPathComponent("bin/amai-agent") }
    /// 由 App 安装过。
    public var isInstalled: Bool { FileManager.default.fileExists(atPath: program.path) }

    public var endpoint: AgentEndpoint { .local(port: port, tokenFile: home.appendingPathComponent("credentials/api-token")) }

    private var configFile: URL { home.appendingPathComponent("config.toml") }

    private var port: UInt16 {
        guard let config = try? String(contentsOf: configFile, encoding: .utf8) else { return newPort }
        let listen = config.firstMatch(of: /(?m)^[ \t]*listen[ \t]*=[ \t]*["'][^"'\n]*:(\d+)["']/)
        return listen.flatMap { UInt16($0.1) } ?? Self.standardPort
    }

    /// 放好随 App 附带的程序，启动后台服务。已经装过时换成附带的版本，重新启动。
    public func install() async throws {
        guard let bundled else { throw Failure.notBundled }
        let manager = FileManager.default, directory = program.deletingLastPathComponent()
        try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // 写一份新的而不是复制文件：不带上下载时的隔离标记。换名替换，正在运行的旧程序不受影响。
        let fresh = directory.appendingPathComponent(".amai-agent.\(UUID().uuidString)")
        defer { try? manager.removeItem(at: fresh) }
        try Data(contentsOf: bundled).write(to: fresh)
        try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fresh.path)
        guard rename(fresh.path, program.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        if newPort != Self.standardPort, !manager.fileExists(atPath: configFile.path) {
            try Data("[server]\nlisten = \"127.0.0.1:\(newPort)\"\n".utf8).write(to: configFile)
        }
        // 停下旧的最多要半分钟。
        _ = try await Self.run(program.path, ["--home", home.path, "service", "install"], path: await Self.userPath(), seconds: 90)
    }

    /// 停下后台服务；程序与数据留着。
    public func stop() async throws {
        _ = try await Self.run(program.path, ["--home", home.path, "service", "uninstall"], seconds: 60)
    }

    /// App 更新之后，后台服务里的还是旧程序：换成新的。不换回更旧的版本，它可能读不了现在的数据。
    public func update() async throws {
        guard let bundled, isInstalled else { return }
        let old = try await Self.version(program), new = try await Self.version(bundled)
        if old.compare(new, options: .numeric) == .orderedAscending { try await install() }
    }

    private static func version(_ program: URL) async throws -> String {
        try await run(program.path, ["--version"], seconds: 10).split(whereSeparator: \.isWhitespace).last.map(String.init) ?? ""
    }

    /// 用户在终端里用的 PATH：执行层运行命令时应该找得到同样的程序，而从访达启动的 App 只有系统目录。
    static func userPath(shell: String = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh", seconds: Double = 5) async -> String {
        // 不少人把 PATH 写在交互式 shell 的配置里。它可能还打印别的，或者停下来等输入：只看有标记的一行，限时。
        let mark = "amai-path:"
        if let output = try? await run(shell, ["-ilc", "echo; echo \"\(mark)$PATH\""], seconds: seconds),
           let line = output.split(separator: "\n").last(where: { $0.hasPrefix(mark) }) {
            return String(line.dropFirst(mark.count))
        }
        return "/opt/homebrew/bin:/usr/local/bin:\(NSHomeDirectory())/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
    }

    /// 运行到结束，返回它的输出。
    private static func run(_ program: String, _ arguments: [String], path: String? = nil, seconds: Double) async throws -> String {
        // 输出写进文件而不是管道：它留下的后台进程占着管道时，读取会一直等下去。
        let manager = FileManager.default
        let file = manager.temporaryDirectory.appendingPathComponent("amai-agent-\(UUID().uuidString).log")
        guard manager.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw CocoaError(.fileWriteUnknown) }
        defer { try? manager.removeItem(at: file) }
        let output = try FileHandle(forWritingTo: file)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: program)
        process.arguments = arguments
        if let path { process.environment = ProcessInfo.processInfo.environment.merging(["PATH": path], uniquingKeysWith: { $1 }) }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = output
        let (ended, end) = AsyncStream<Void>.makeStream()
        process.terminationHandler = { _ in end.finish() }
        try process.run()
        do {
            try await Deadline.run(seconds: seconds, timeoutError: { Failure.failed("timed out") }) {
                for await _ in ended {}
                try Task.checkCancellation()
            }
        } catch {
            kill(process.processIdentifier, SIGKILL)
            throw error
        }
        let text = String(decoding: try Data(contentsOf: file), as: UTF8.self)
        guard process.terminationStatus == 0 else {
            throw Failure.failed(text.split(separator: "\n").last.map(String.init) ?? "exit code \(process.terminationStatus)")
        }
        return text
    }
}
