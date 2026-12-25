import AmaiCore
import AmaiHubClient
import AmaiHubIngest
import AmaiHubReadPath
import AmaiProtocol
import CoreGraphics
import Darwin
import Foundation

// 测试共用：起真实的 Go Hub 子进程（正式构建，不带测试控制服务）、合成的采集批次、可以注入故障的传输层。

enum GoHub {
    static let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    static var available: Bool { go != nil }

    static var go: String? {
        let candidates = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map { "\($0)/go" }
            + ["/opt/homebrew/bin/go", "/usr/local/go/bin/go", "/usr/local/bin/go"]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var built: URL?

    /// 构建一次 amai-hub（go 自己有构建缓存）。
    static func binary() throws -> URL {
        try lock.withLock {
            if let built { return built }
            guard let go else { throw TestHubError("go is not available") }
            let out = FileManager.default.temporaryDirectory.appendingPathComponent("amai-hub-ingest-test-\(UUID().uuidString)")
            let process = Process()
            process.executableURL = URL(fileURLWithPath: go)
            process.arguments = ["build", "-o", out.path, "./cmd/amai-hub"]
            process.currentDirectoryURL = repository.appendingPathComponent("src/hub", isDirectory: true)
            let pipe = Pipe()
            process.standardError = pipe
            try process.run()
            let output = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw TestHubError("go build: \(String(decoding: output, as: UTF8.self))") }
            built = out
            return out
        }
    }
}

struct TestHubError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

func temporaryDirectory(_ name: String) -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("amai-ingest-\(name)-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// 一个 Go Hub 进程：数据目录在测试的临时目录里，可以被杀掉再在同一个目录上重启。记忆生成关闭（不调用任何模型）。
final class TestHub: @unchecked Sendable {
    let binary: URL
    let dataDirectory: URL
    let runtimeDirectory: URL
    let socket: String
    /// TLS 的监听地址；nil 表示只开 Unix socket。固定端口，重启后设备用原来的地址还能连上。
    let listen: String?
    private let lock = NSLock()
    private var process: Process?

    init(remote: Bool = false) throws {
        listen = remote ? "127.0.0.1:\(try Self.freePort())" : nil
        binary = try GoHub.binary()
        dataDirectory = temporaryDirectory("host")
        var template = Array("/tmp/amai-hi-XXXXXX".utf8CString)
        guard let made = mkdtemp(&template) else { throw POSIXError(.EIO) }
        runtimeDirectory = URL(fileURLWithPath: String(cString: made), isDirectory: true)
        socket = runtimeDirectory.appendingPathComponent("h.sock").path
        try Data().write(to: runtimeDirectory.appendingPathComponent("host.toml"))
    }

    static func launch(remote: Bool = false) async throws -> TestHub {
        let hub = try TestHub(remote: remote)
        try await hub.start()
        return hub
    }

    /// 系统分配的一个空闲回环端口（取得之后就放开，随后由 Hub 监听）。
    private static func freePort() throws -> UInt16 {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, size) == 0 && getsockname(fd, $0, &size) == 0 }
        }
        guard ok else { throw POSIXError(.EADDRINUSE) }
        return UInt16(bigEndian: address.sin_port)
    }

    /// 与 `amai-hub pair --json` 相同的配对信息（经本机的管理端点）。
    struct Invitation: Decodable {
        var pairing_code: String
        var fingerprint: String
        var addresses: [String]
    }

    func invitation(roles: [String] = ["sensor"]) async throws -> Invitation {
        let client = client()
        defer { Task { await client.close() } }
        let response = try await client.http(
            method: "POST", path: "/v1/admin/pairing-codes", contentType: "application/json", body: JSONEncoder().encode(["roles": roles])
        )
        return try JSONDecoder().decode(Invitation.self, from: response.body)
    }

    var isRunning: Bool { lock.withLock { process?.isRunning ?? false } }

    func start() async throws {
        let log = runtimeDirectory.appendingPathComponent("host.log")
        if !FileManager.default.fileExists(atPath: log.path) { FileManager.default.createFile(atPath: log.path, contents: nil) }
        let handle = try FileHandle(forWritingTo: log)
        handle.seekToEndOfFile()
        let process = Process()
        process.executableURL = binary
        process.arguments = [
            "serve", "--config", runtimeDirectory.appendingPathComponent("host.toml").path, "--data-dir", dataDirectory.path,
            "--socket", socket, "--listen", listen ?? "off", "--log-level", "warn", "--memory-generation=off",
            // 测试进程被杀（来不及 cleanup 与 deinit）时 Hub 自己退出。
            "--exit-with-parent",
        ]
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("AMAI_HUB_") }
        environment["TZ"] = TimeZone.current.identifier
        environment["AMAI_HUB_SECRETS"] = "file"
        environment["AMAI_HUB_BACKUP_DIR"] = "off"
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = handle
        try process.run()
        lock.withLock { self.process = process }
        // 就绪：能用本地令牌调用一次 GetStreamState。没有就绪（含被取消）就结束进程再抛错。
        let deadline = Date().addingTimeInterval(60)
        let probe = client(timeout: 2)
        defer { Task { await probe.close() } }
        do {
            while true {
                guard process.isRunning else {
                    throw TestHubError("amai-hub exited: \((try? String(contentsOf: log, encoding: .utf8)).map { String($0.suffix(2000)) } ?? "")")
                }
                var request = Amai_V1_GetStreamStateRequest()
                request.streamID = "probe"
                if (try? await probe.unary("amai.v1.IngestService/GetStreamState", request, as: Amai_V1_GetStreamStateResponse.self)) != nil { break }
                guard Date() < deadline else { throw TestHubError("amai-hub not ready") }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
        } catch {
            stop()
            throw error
        }
    }

    /// 测试中途抛错、没有走到 `cleanup()` 时：随最后一个引用结束进程。
    deinit { stop() }

    /// SIGKILL：不收尾，模拟崩溃。
    func kill() {
        guard let process = lock.withLock({ self.process }), process.isRunning else { return }
        Darwin.kill(process.processIdentifier, SIGKILL)
        Self.waitForExit(process, timeout: 10)
    }

    /// 不用 `waitUntilExit`：它在并发测试的线程上转 RunLoop，进程已经退出时偶尔也不返回。
    static func waitForExit(_ process: Process, timeout: TimeInterval) {
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning, Date() < deadline { usleep(20_000) }
    }

    /// SIGTERM，10 秒内没退出就 SIGKILL（Hub 收尾时会等还开着的连接）。
    func stop() {
        guard let process = lock.withLock({ self.process }), process.isRunning else { return }
        process.terminate()
        Self.waitForExit(process, timeout: 10)
        if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) }
        Self.waitForExit(process, timeout: 10)
    }

    func cleanup() {
        stop()
        try? FileManager.default.removeItem(at: runtimeDirectory)
        try? FileManager.default.removeItem(at: dataDirectory)
    }

    /// 经本地令牌（同机的 `local` 设备，sensor 与 owner 两种角色）。
    func client(timeout: TimeInterval = 30) -> HubClient {
        HubClient(configuration: .init(socketPath: socket, defaultTimeout: timeout), authenticator: LocalTokenAuthenticator(dataDirectory: dataDirectory))
    }

    func readPath() -> HubReadPath { HubReadPath(client: client()) }

    func streamState(_ streamId: String) async throws -> Amai_V1_GetStreamStateResponse {
        var request = Amai_V1_GetStreamStateRequest()
        request.streamID = streamId
        let client = client()
        defer { Task { await client.close() } }
        return try await client.unary("amai.v1.IngestService/GetStreamState", request, as: Amai_V1_GetStreamStateResponse.self)
    }
}

/// 包一层真实传输，记录调用并按脚本注入故障。
actor ScriptedTransport: IngestTransport {
    let base: any IngestTransport
    private(set) var submits = 0
    private(set) var heads = 0
    private(set) var headHits = 0
    private(set) var puts = 0
    /// 每次 Submit 带的批次标识（按发出的先后），以及发出时是否正在删除。
    private(set) var submittedBatches: [(id: String, duringErase: Bool)] = []
    private var erasing = false
    private var loseResponseOn: Set<Int> = []
    private var failPutAfterUpload = 0
    private var onSubmit: [Int: @Sendable () async -> Void] = [:]
    private var delay: TimeInterval = 0

    init(base: any IngestTransport) { self.base = base }

    /// 第 n 次 Submit：照常发给 Hub，然后丢掉响应、抛错（Hub 已经保存，Node 不知道）。
    func loseResponse(onSubmit n: Int) { loseResponseOn.insert(n) }
    /// 第 n 次 Submit 发出之前执行。
    func before(submit n: Int, _ action: @escaping @Sendable () async -> Void) { onSubmit[n] = action }
    /// 接下来 n 次 PUT：照常上传，然后抛错（上传成功、Node 没收到结果）。
    func failAfterUpload(_ n: Int) { failPutAfterUpload = n }
    func setDelay(_ seconds: TimeInterval) { delay = seconds }
    func setErasing(_ value: Bool) { erasing = value }

    func blobExists(sha256: String, contentType: String) async throws -> Bool {
        heads += 1
        let exists = try await base.blobExists(sha256: sha256, contentType: contentType)
        if exists { headHits += 1 }
        return exists
    }

    func uploadBlob(sha256: String, contentType: String, data: Data) async throws -> BlobUploadResult {
        puts += 1
        let result = try await base.uploadBlob(sha256: sha256, contentType: contentType, data: data)
        if failPutAfterUpload > 0 {
            failPutAfterUpload -= 1
            throw URLError(.networkConnectionLost)
        }
        return result
    }

    func submit(_ request: Amai_V1_SubmitRequest) async throws -> Amai_V1_SubmitResponse {
        submits += 1
        let n = submits
        if let action = onSubmit[n] { await action() }
        if delay > 0 { try await Task.sleep(nanoseconds: UInt64(delay * 1e9)) }
        for record in request.records {
            if case .batch(let batch)? = record.body { submittedBatches.append((batch.batchID, erasing)) }
        }
        let response = try await base.submit(request)
        if loseResponseOn.contains(n) { throw URLError(.networkConnectionLost) }
        return response
    }

    func eraseRange(from: Date, to: Date) async throws {
        try await base.eraseRange(from: from, to: to)
    }
}

/// 合成的采集批次。所有内容都是虚构的。
enum Synth {
    /// 三天前的上午十点（Hub 的记忆生成关着；时间只用来排序与删除时间段）。
    static let base: Date = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar.startOfDay(for: Date().addingTimeInterval(-3 * 86400)).addingTimeInterval(10 * 3600)
    }()

    static func at(_ seconds: TimeInterval) -> Date { base.addingTimeInterval(seconds) }

    static func uid(_ n: Int) -> UUID { UUID(uuidString: String(format: "00000000-0000-7000-8000-%012d", n))! }

    static let window = CGRect(x: 100, y: 100, width: 400, height: 300)
    static let display = CGRect(x: 0, y: 0, width: 1280, height: 800)

    static func picture(width: Int, height: Int, seed: Int) -> Data {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        for row in 0..<16 {
            context.setFillColor(
                red: CGFloat((row * 37 + seed * 11) % 255) / 255, green: CGFloat((row * 91 + seed * 7) % 255) / 255, blue: 0.5, alpha: 1
            )
            context.fill(CGRect(x: 0, y: row * height / 16, width: width, height: height / 16 + 1))
        }
        return ImageCodec.jpeg(context.makeImage()!, quality: 0.9)!
    }

    static func text(_ lines: [String]) -> OCRResult {
        OCRResult(lines: lines.enumerated().map {
            OCRLine(text: $1, confidence: 0.9, box: OCRBox(x: 0.1, y: 0.06 * Double($0) + 0.05, width: 0.6, height: 0.05))
        })
    }

    static func windowSurface(
        _ id: UUID, window: UInt32 = 7, frame: CGRect = window, coverage: CGRect? = nil, title: String? = "Notes",
        text: TextExtraction, accessibility: AccessibilityExtraction = .skipped("budget"), image: CapturedImage? = nil,
        app: String = "Notes", bundle: String = "com.apple.Notes", focused: Bool = true, zOrder: Int = 0, rawRef: String? = nil
    ) -> CapturedSurface {
        let coverage = coverage ?? frame
        return CapturedSurface(
            id: id, scope: .window, displayId: 1, windowId: window, appName: app, bundleId: bundle, windowTitle: title,
            isFocused: focused, text: text, rawRef: rawRef,
            window: WindowSurface(
                pid: 42, frame: frame, layer: 0, zOrder: zOrder, visibleRegion: [coverage], visibleFraction: 1,
                imageState: .changed, imageCoverage: coverage
            ),
            accessibility: accessibility, image: image
        )
    }

    static func batch(_ n: Int, at seconds: TimeInterval, trigger: CaptureTrigger = CaptureTrigger(.click), skip: String? = nil, _ surfaces: [CapturedSurface]) -> CaptureBatch {
        CaptureBatch(
            id: uid(n), wallTime: at(seconds), monoTime: UInt64(seconds * 1e9) + 7, trigger: trigger, idleSeconds: 2.5, skipReason: skip,
            surfaces: surfaces, displays: [CapturedDisplay(displayId: 1, bounds: display, pixelWidth: 2560, pixelHeight: 1600)],
            excludedWindowCount: 0, keyIdleSeconds: 1.25
        )
    }

    /// 第 n 批：一个窗口，带几行文字；`image` 时带一张画面（种子决定像素）。`id` 只换标识（两台设备上内容相同的批次）。
    static func simple(_ n: Int, at seconds: TimeInterval, image: Int? = nil, title: String = "Notes", id: Int? = nil) -> CaptureBatch {
        batch(id ?? n, at: seconds, [
            windowSurface(
                uid((id ?? n) * 100 + 1), window: UInt32(n % 5 + 1), title: "\(title) \(n)",
                text: .fresh(text(["line one of batch \(n)", "second line \(n) walrus"])),
                image: image.map { CapturedImage(jpeg: picture(width: 400, height: 300, seed: $0), displayPixelHeight: 800) }
            ),
        ])
    }
}

/// 等到条件成立（或超时）。
func eventually(timeout: TimeInterval = 60, _ condition: () async throws -> Bool) async throws -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if try await condition() { return true }
        try await Task.sleep(nanoseconds: 50_000_000)
    }
    return try await condition()
}
