import AmaiCore
import AmaiHubClient
import AmaiProtocol
import AmaiSealing
import Darwin
import Foundation
import SwiftProtobuf

// Hub 驱动：被测系统是一个独立的 Go Hub 进程（amai-hub serve，带构建标签 amai_testcontrol 的测试构建），
// 评测经 Unix socket 与本地令牌、用 Connect 协议调用它（docs/benchmark.md §7.4，docs/host-client-architecture.md §9.6）。
//
// 感知一侧不变：批次仍由本进程里同一份 Swift 代码（`Sealer`）封装，之后经 `IngestService.Submit` 上报，图像先 `PUT /v1/blobs/{sha256}`。
// 评价另一个进程里的 Node 时（`HubDriver.node`）由它封装，上报的这一段相同。
// 产品本来就有的读写走正式的服务（ObservationService、ActivityService、MemoryService、PeopleService、EvidenceService、PrivacyService）；
// 只有测试需要的入口走 TestControlService（src/proto/amai/v1/testcontrol.proto，只在测试构建里存在）。
// 以别的访问主体读取时带请求头 Amai-Test-Principal（测试构建才识别）：验证的是存储层按主体过滤，不是"令牌 → 主体"的映射。
//
// 带模型的部分（记忆生成、助手问答、隐私分类）也走测试控制服务（RunGeneration、AskAssistant、DrainClassificationQueue……），
// 与进程内驱动同样的装配、同一种模型来源（本机的 Claude Code）；对应关系见 src/hub/internal/testcontrol 的 generation.go、
// assistant.go、classification.go 与 docs/benchmark.md §7.4。Hub 的后台调度器关掉（--memory-generation=off）：
// 与进程内驱动相同，记忆生成只按评测的游标运行。

/// Hub 驱动的装配。
public struct HubDriver: SUTDriver {
    public let name = "host"
    /// 带 amai_testcontrol 标签构建的 amai-hub 可执行文件。
    public var binary: URL
    /// 等 Hub 就绪的上限。
    public var startTimeout: TimeInterval = 30
    /// 额外交给 Hub 进程的环境变量。测试用它选择测试构建里不调用模型的替身（`AMAI_HUB_TEST_GENERATION_ENGINE=scripted` 等，
    /// 见 src/hub/internal/testcontrol/testcontrol.go 的 testFakes）；正式运行不设。
    public var environment: [String: String] = [:]
    public var node: NodeProgram?

    public init(binary: URL) { self.binary = binary }

    public func createStore(_ spec: SUTStoreSpec) async throws -> any SystemUnderTest {
        var environment = environment
        // 测试构建：对外 MCP 的"现在"（src/hub/internal/testcontrol 的 EnvMCPNow）。
        if let now = spec.externalNow { environment["AMAI_HUB_TEST_MCP_NOW"] = ISO8601DateFormatter().string(from: now) }
        return try await HubSUT.launch(binary: binary, spec: spec, startTimeout: startTimeout, environment: environment, node: node)
    }
}

public enum HubDriverError: Error, CustomStringConvertible {
    case binaryMissing(String)
    case notATestBuild(String)
    case startFailed(String)

    public var description: String {
        switch self {
        case .binaryMissing(let path): "找不到 amai-hub：\(path)"
        case .notATestBuild(let path): "\(path) 不是测试构建（go build -tags amai_testcontrol）：没有测试控制服务"
        case .startFailed(let reason): "amai-hub 没有启动：\(reason)"
        }
    }
}

public final class HubSUT: SystemUnderTest, @unchecked Sendable {
    static let control = "amai.v1.TestControlService/"
    static let observations = "amai.v1.ObservationService/"

    let spec: SUTStoreSpec
    /// Hub 的数据目录（库、图像、Hub 身份与令牌、墓碑日志）。
    public let dataDirectory: URL
    /// 放 socket、空的配置文件与 Hub 日志的短路径目录（sun_path 只有 104 字节）。不在数据目录里：不计入数据目录的字节与泄漏扫描。
    let runtimeDirectory: URL
    let process: Process
    /// 经 `AmaiHubClient` 连接（与 macOS Node 的读路径同一份实现）。请求一个一个地走（评测本来就是顺序调用的），
    /// 没有总时限：记忆生成的一次运行可能要几十分钟，由评测自己的超时管。
    let client: HubClient
    /// 封装按构造生成的批次的另一个进程；nil 时用本进程里的 `Sealer`。
    private let nodeTools: NodeTools?
    /// 删除数据目录：spec 没有给目录时，目录是驱动自己建的临时目录。
    private let ownsDirectory: Bool
    private let state = State()

    /// 封装一侧（Node）的计数：只在批次首次写入时累加（与 `ObservationBridge.Statistics` 相同的口径）。
    private actor State {
        var seq: Int64 = 0
        var client = (redactions: 0, withheldTexts: 0, truncatedAXContents: 0, deferredSurfaces: 0)
        var destroyed = false
        /// 记忆生成时做读后分类（`enableReadClassification` 开启之后，每次运行都带上）。
        var readClassification = false
        /// 读后分类用的记忆模型（Claude Code 的模型别名）。
        var classifierModel: String?
        let streamId = UUID().uuidString.lowercased()

        func nextSeq() -> Int64 {
            seq += 1
            return seq
        }

        func add(_ batch: SUTSealedBatch) {
            client.redactions += batch.redactions
            client.withheldTexts += batch.withheldTexts
            client.truncatedAXContents += batch.truncatedAXContents
            client.deferredSurfaces += batch.deferredSurfaces
        }

        func enableReadClassification(model: String) { (readClassification, classifierModel) = (true, model) }

        func markDestroyed() -> Bool {
            defer { destroyed = true }
            return !destroyed
        }
    }

    private init(spec: SUTStoreSpec, dataDirectory: URL, runtimeDirectory: URL, ownsDirectory: Bool, process: Process, client: HubClient, node: NodeProgram?) {
        self.spec = spec
        nodeTools = node.map(NodeTools.init)
        self.dataDirectory = dataDirectory
        self.runtimeDirectory = runtimeDirectory
        self.ownsDirectory = ownsDirectory
        self.process = process
        self.client = client
        HubProcesses.shared.add(process)
    }

    deinit {
        // 没有被 destroyStore 收尾的 Hub（评测只在压力实验里显式删库）：随评测进程里最后一个引用结束。
        if process.isRunning { process.terminate() }
        HubProcesses.shared.remove(process)
        try? FileManager.default.removeItem(at: runtimeDirectory)
    }

    // MARK: 启动

    static func launch(
        binary: URL, spec: SUTStoreSpec, startTimeout: TimeInterval, environment extra: [String: String] = [:], node: NodeProgram? = nil
    ) async throws -> HubSUT {
        guard FileManager.default.isExecutableFile(atPath: binary.path) else { throw HubDriverError.binaryMissing(binary.path) }
        let fm = FileManager.default
        let ownsDirectory = spec.directory == nil
        let dataDirectory = spec.directory ?? fm.temporaryDirectory.appendingPathComponent("amai-bench-hub-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
        var template = Array("/tmp/amai-bench-XXXXXX".utf8CString)
        guard let made = mkdtemp(&template) else { throw HubDriverError.startFailed("mkdtemp: \(errno)") }
        let runtimeDirectory = URL(fileURLWithPath: String(cString: made), isDirectory: true)
        let socket = runtimeDirectory.appendingPathComponent("h.sock").path
        let config = runtimeDirectory.appendingPathComponent("host.toml")
        // 空的配置文件：不读用户默认数据目录（Amai-Host）里的配置。
        try Data().write(to: config)
        let log = runtimeDirectory.appendingPathComponent("host.log")
        fm.createFile(atPath: log.path, contents: nil)

        let process = Process()
        process.executableURL = binary
        process.arguments = serveArguments(config: config.path, dataDirectory: dataDirectory.path, socket: socket)
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("AMAI_HUB_") }
        environment["TZ"] = TimeZone.current.identifier
        environment.merge(extra) { _, new in new }
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = try FileHandle(forWritingTo: log)
        try process.run()

        // 就绪：Hub 写下运行信息（host.json）时已经在监听；本地令牌在它之前写好。
        // 等待期间任何失败（含调用方被取消）都结束这个进程：此时还没有 HubSUT，deinit 管不到它。
        let deadline = Date().addingTimeInterval(startTimeout)
        let runtimeFile = dataDirectory.appendingPathComponent("host.json")
        let tokenFile = dataDirectory.appendingPathComponent("local-token")
        do {
            while !(fm.fileExists(atPath: runtimeFile.path) && fm.fileExists(atPath: tokenFile.path)) {
                guard process.isRunning else {
                    let tail = (try? String(contentsOf: log, encoding: .utf8)).map { String($0.suffix(2000)) } ?? ""
                    throw HubDriverError.startFailed("进程退出（\(process.terminationStatus)）：\(tail)")
                }
                guard Date() < deadline else { throw HubDriverError.startFailed("\(Int(startTimeout)) 秒内没有就绪") }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
        } catch {
            await Self.terminate(process)
            try? fm.removeItem(at: runtimeDirectory)
            throw error
        }
        let sut = HubSUT(
            spec: spec, dataDirectory: dataDirectory, runtimeDirectory: runtimeDirectory, ownsDirectory: ownsDirectory, process: process,
            client: HubClient(
                configuration: .init(socketPath: socket, defaultTimeout: 24 * 3600, maxConcurrentUnary: 1),
                authenticator: LocalTokenAuthenticator(tokenFile: tokenFile)
            ),
            node: node
        )
        // 确认是测试构建：正式构建没有测试控制服务。
        do {
            _ = try await sut.control("GetIngestStatistics", Amai_V1_GetIngestStatisticsRequest(), as: Amai_V1_GetIngestStatisticsResponse.self)
        } catch let error as HubCallError where error.code == .unimplemented || error.httpStatus == 404 {
            await sut.destroyStore()
            throw HubDriverError.notATestBuild(binary.path)
        }
        do {
            try await sut.keepImages()
        } catch {
            await sut.destroyStore()
            throw error
        }
        if spec.writesSyntheticMarker {
            try Data("synthetic data written by amai-bench\n".utf8).write(to: dataDirectory.appendingPathComponent("SYNTHETIC"))
        }
        return sut
    }

    /// `amai-hub` 的命令行。
    ///
    /// - `--memory-generation=off`：不起 Hub 的后台调度器（定时运行、兜底时间线）。记忆生成只经 RunGeneration、按评测持有的游标运行，
    ///   与进程内驱动相同（它也不起调度器）。
    /// - `--exit-with-parent`：评测或测试进程被 SIGKILL、崩溃、被 Ctrl-C 结束时，deinit 与 atexit 都不会执行；
    ///   Hub 发现父进程不在了就自己退出，不留在机器上。
    static func serveArguments(config: String, dataDirectory: String, socket: String) -> [String] {
        [
            "serve", "--config", config, "--data-dir", dataDirectory, "--socket", socket, "--listen", "off", "--log-level", "warn",
            "--memory-generation=off", "--exit-with-parent",
        ]
    }

    /// SIGTERM，10 秒内没有退出就 SIGKILL；返回时进程已经退出（或 SIGKILL 之后再等了至多 5 秒）。
    static func terminate(_ process: Process) async {
        // 调用方已被取消时 sleep 立即抛错：改为阻塞地等，仍然要等到进程退出。
        func pause() async {
            do { try await Deadline.sleep(seconds: 0.02) } catch { usleep(20_000) }
        }
        guard process.isRunning else { return }
        process.terminate()
        let deadline = Date().addingTimeInterval(10)
        while process.isRunning, Date() < deadline { await pause() }
        guard process.isRunning else { return }
        kill(process.processIdentifier, SIGKILL)
        let killed = Date().addingTimeInterval(5)
        while process.isRunning, Date() < killed { await pause() }
    }

    // MARK: 调用

    func control<Request: SwiftProtobuf.Message, Reply: SwiftProtobuf.Message>(
        _ method: String, _ request: Request, principal: SUTPrincipal? = nil, as _: Reply.Type = Reply.self
    ) async throws -> Reply {
        try await client.unary(Self.control + method, request, as: Reply.self, headers: Self.headers(principal))
    }

    func call<Request: SwiftProtobuf.Message, Reply: SwiftProtobuf.Message>(
        _ procedure: String, _ request: Request, principal: SUTPrincipal? = nil, as _: Reply.Type = Reply.self
    ) async throws -> (reply: Reply, serverMilliseconds: Double?) {
        let (reply, headers) = try await client.unaryWithHeaders(procedure, request, as: Reply.self, headers: Self.headers(principal))
        return (reply, headers["amai-test-server-milliseconds"].flatMap(Double.init))
    }

    /// 用户本人不带请求头（按本地令牌读）；其余主体写主体标识。
    static func header(_ principal: SUTPrincipal?) -> String? {
        guard let principal, principal != .owner else { return nil }
        return principal.identifier
    }

    static func headers(_ principal: SUTPrincipal?) -> [String: String] {
        header(principal).map { ["Amai-Test-Principal": $0] } ?? [:]
    }

    static func isNotFound(_ error: any Error) -> Bool {
        (error as? HubCallError)?.code == .notFound
    }

    // MARK: 值的对应

    static func level(_ level: Amai_V1_PrivacyLevel) -> SUTPrivacyLevel? {
        switch level {
        case .l0: 0
        case .l1: 1
        case .l2: 2
        case .l3: 3
        case .l4: 4
        default: nil
        }
    }

    static func level(_ level: SUTPrivacyLevel?) throws -> Amai_V1_PrivacyLevel {
        switch level {
        case nil: .unspecified
        case 0: .l0
        case 1: .l1
        case 2: .l2
        case 3: .l3
        case 4: .l4
        case let other?: throw SUTError.unsupported("隐私等级 \(other)")
        }
    }

    static func timestamp(_ date: Date) -> Google_Protobuf_Timestamp { Google_Protobuf_Timestamp(date: date) }

    static func scope(_ scope: SUTScope) -> String {
        switch scope {
        case .observation: "observation"
        case .activity: "activity"
        case .memory(let category): "memory:\(category)"
        }
    }

    static func activity(_ a: Amai_V1_ActivityRecord) -> SUTActivity {
        SUTActivity(
            id: a.id, day: a.day, start: a.startTime.date, end: a.endTime.date, title: a.title, summary: a.summary, category: a.category,
            apps: a.apps, confidence: a.hasConfidence ? a.confidence : nil, origin: a.origin, status: a.status, privacyLevel: level(a.privacyLevel)
        )
    }

    static func memory(_ m: Amai_V1_MemoryRecord) -> SUTMemory {
        let status: SUTMemoryStatus = switch m.status {
        case .retired: .retired
        case .merged: .merged
        default: .active
        }
        return SUTMemory(
            id: m.id, category: m.category, section: m.hasSection ? m.section : nil, text: m.text, attributes: m.attributes, sourceDays: m.sourceDays,
            position: Int(m.position), status: status, mergedInto: m.hasMergedInto ? m.mergedInto : nil, origin: m.origin, privacyLevel: level(m.privacyLevel)
        )
    }

    /// 按页读到 offset + limit 条为止（Hub 的分页用不透明的游标，每页至多 500 条），再切出 [offset, offset + limit)。
    static func paged<Item>(limit: Int, offset: Int, page: (_ size: Int32, _ token: String) async throws -> (items: [Item], next: String)) async throws -> [Item] {
        var all: [Item] = []
        var token = ""
        let wanted = offset + limit
        while all.count < wanted {
            let (items, next) = try await page(Int32(min(500, max(1, wanted - all.count))), token)
            all += items
            if next.isEmpty || items.isEmpty { break }
            token = next
        }
        return Array(all.dropFirst(offset).prefix(limit))
    }

    // MARK: A. 生命周期

    public func shutdown() async {
        await nodeTools?.close()
        await client.close()
        await Self.terminate(process)
        HubProcesses.shared.remove(process)
    }

    public func destroyStore() async {
        guard await state.markDestroyed() else { return }
        await shutdown()
        try? FileManager.default.removeItem(at: runtimeDirectory)
        // spec 给了目录时与进程内驱动相同：删掉这个库落盘的全部内容。
        try? FileManager.default.removeItem(at: dataDirectory)
        _ = ownsDirectory
    }

    // MARK: B. 提交批次

    @discardableResult
    public func submitBatch(_ batch: CaptureBatch, path: SUTIngestPath) async throws -> SUTIngestReceipt {
        if let nodeTools { return try await submitSealed(try await nodeTools.seal(batch)) }
        // 封装与进程内驱动是同一份代码（Node 一侧）。进程内的窗口批次路径先入库文字、再在后台队列里封装画面；
        // 经 Hub 时画面要先于引用它的批次上传，所以这里一次连画面一起封装。
        let sealer = Sealer()
        let sealed = path == .windowBatch && spec.storesImages ? sealer.sealWithImages(batch) : sealer.seal(batch)
        let images = sealed.batch.surfaces.compactMap { surface -> SUTSealedBatch.Image? in
            guard case .encoded(let image) = surface.image else { return nil }
            let contentType = switch image.format {
            case .heic: "image/heic"
            case .jpeg: "image/jpeg"
            case .png: "image/png"
            }
            return .init(sha256: image.sha256, contentType: contentType, data: image.data)
        }
        return try await submitSealed(SUTSealedBatch(
            protobuf: sealed.batch.protobuf(), images: images, redactions: sealed.report.redactions, withheldTexts: sealed.report.withheldTexts,
            truncatedAXContents: sealed.report.truncatedAXContents, deferredSurfaces: sealed.report.deferredSurfaces
        ))
    }

    @discardableResult
    public func submitSealed(_ batch: SUTSealedBatch) async throws -> SUTIngestReceipt {
        for image in batch.images { try await upload(image) }
        var record = Amai_V1_StreamRecord()
        record.seq = await state.nextSeq()
        record.batch = try Amai_V1_SealedBatch(serializedBytes: batch.protobuf)
        var request = Amai_V1_SubmitRequest()
        request.streamID = state.streamId
        request.records = [record]
        let response: Amai_V1_SubmitResponse = try await call("amai.v1.IngestService/Submit", request).reply
        guard let result = response.results.first else { throw HubTransportError.malformedResponse("Submit 没有返回结论") }
        switch result.disposition {
        case .stored: await state.add(batch)
        case .duplicate, .droppedTombstone: break
        default:
            throw HubCallError(
                procedure: "amai.v1.IngestService/Submit", httpStatus: 200, code: .other("disposition_\(result.disposition)"),
                message: result.reason + (result.missingBlobs.isEmpty ? "" : "（缺 \(result.missingBlobs.count) 张图像）")
            )
        }
        // 耗时由评测在调用前后量：含封装（与进程内驱动相同）、画面的封装与上传、进程间往返。
        return SUTIngestReceipt()
    }

    private func upload(_ image: SUTSealedBatch.Image) async throws {
        let response = try await client.http(method: "PUT", path: "/v1/blobs/\(image.sha256)", contentType: image.contentType, body: image.data)
        guard response.status == 200 || response.status == 201 else {
            throw HubCallError.decode(procedure: "PUT /v1/blobs", status: response.status, body: response.body)
        }
    }

    public func waitIngestIdle() async {
        _ = try? await control("WaitIngestIdle", Amai_V1_WaitIngestIdleRequest(), as: Amai_V1_WaitIngestIdleResponse.self)
    }

    public func ingestStatistics() async -> SUTIngestStatistics {
        var out = SUTIngestStatistics()
        if let hub = try? await control("GetIngestStatistics", Amai_V1_GetIngestStatisticsRequest(), as: Amai_V1_GetIngestStatisticsResponse.self) {
            out.batches = Int(hub.batches)
            out.observations = Int(hub.observations)
            out.newBlocks = Int(hub.newBlocks)
            out.duplicates = Int(hub.duplicates)
            out.tombstoned = Int(hub.tombstoned)
            out.deferredCompleted = Int(hub.deferredCompleted)
            out.deferredGone = Int(hub.deferredGone)
        }
        let client = await state.client
        out.redactions = client.redactions
        out.withheldTexts = client.withheldTexts
        out.truncatedAXContents = client.truncatedAXContents
        out.deferredObservations = client.deferredSurfaces
        return out
    }

    // MARK: C. 读感知数据

    public func observation(id: String, as principal: SUTPrincipal) async throws -> SUTObservation? {
        var request = Amai_V1_GetObservationRequest()
        request.id = id
        let detail: Amai_V1_ObservationDetail
        do {
            detail = try await call(Self.observations + "GetObservation", request, principal: principal, as: Amai_V1_GetObservationResponse.self).reply.observation
        } catch where Self.isNotFound(error) {
            return nil
        }
        func block(_ b: Amai_V1_ObservationBlock) -> SUTBlock {
            SUTBlock(id: b.id, text: b.text, privacyLevel: Self.level(b.privacyLevel), role: b.hasRole ? b.role : nil)
        }
        return SUTObservation(
            id: detail.id, wallTime: detail.wallTime.date, appName: detail.hasAppName ? detail.appName : nil, bundleId: detail.hasBundleID ? detail.bundleID : nil,
            windowTitle: detail.hasWindowTitle ? detail.windowTitle : nil, appPrivacyLevel: Self.level(detail.appPrivacyLevel),
            titlePrivacyLevel: Self.level(detail.titlePrivacyLevel), isFocused: detail.focused, blocks: detail.blocks.map(block), axBlocks: detail.axBlocks.map(block),
            redactionCount: Int(detail.redactionCount)
        )
    }

    // MARK: D. 概览

    public func overview(_ request: SUTOverviewRequest, as principal: SUTPrincipal) async throws -> SUTOverview {
        var message = Amai_V1_GetOverviewRequest()
        message.fromTime = Self.timestamp(request.from)
        message.toTime = Self.timestamp(request.to)
        message.budgetCharacters = Int32(clamping: request.budgetCharacters)
        message.renderTimeZone = request.renderTimeZone ?? ""
        let reply = try await control("GetOverview", message, principal: principal, as: Amai_V1_GetOverviewResponse.self)
        func excerpt(_ e: Amai_V1_OverviewExcerpt) -> SUTOverview.Excerpt { .init(text: e.text, observationId: e.observationID, isDraft: e.isDraft) }
        return SUTOverview(
            captureCount: Int(reply.captureCount),
            apps: reply.apps.map { .init(appName: $0.hasAppName ? $0.appName : nil, seconds: $0.seconds) },
            segments: reply.segments.map { segment in
                SUTOverview.Segment(
                    observationIds: segment.observationIds, groupedByWindow: segment.groupedByWindow,
                    contexts: segment.contexts.map { .init(appName: $0.hasAppName ? $0.appName : nil, windowTitle: $0.hasWindowTitle ? $0.windowTitle : nil) },
                    contextCount: Int(segment.contextCount), excerpts: segment.excerpts.map(excerpt),
                    windows: segment.windows.map {
                        .init(appName: $0.hasAppName ? $0.appName : nil, windowTitle: $0.hasWindowTitle ? $0.windowTitle : nil,
                              observationIds: $0.observationIds, excerpts: $0.excerpts.map(excerpt))
                    },
                    backgroundWindows: segment.backgroundWindows.map {
                        .init(observationId: $0.observationID, appName: $0.hasAppName ? $0.appName : nil, windowTitle: $0.hasWindowTitle ? $0.windowTitle : nil,
                              excerpt: $0.hasExcerpt ? excerpt($0.excerpt) : nil)
                    }
                )
            },
            rendered: reply.rendered, serverMilliseconds: reply.serverMilliseconds
        )
    }

    // MARK: E. 检索

    public func searchObservations(_ query: SUTObservationQuery, as principal: SUTPrincipal) async throws -> SUTSearchResult {
        var serverMs: Double? = 0
        let hits: [SUTObservationHit] = try await Self.paged(limit: query.limit, offset: query.offset) { size, token in
            var request = Amai_V1_SearchObservationsRequest()
            request.keywords = query.keywords ?? ""
            request.match = query.match == .any ? .any : .all
            request.pageSize = size
            request.pageToken = token
            let (reply, ms) = try await call(Self.observations + "SearchObservations", request, principal: principal, as: Amai_V1_SearchObservationsResponse.self)
            serverMs = ms.flatMap { ms in serverMs.map { $0 + ms } }
            return (reply.hits.map { SUTObservationHit(id: $0.id, firstSeen: $0.firstSeen.date, excerpt: $0.excerpt) }, reply.nextPageToken)
        }
        return SUTSearchResult(hits: hits, serverMilliseconds: serverMs)
    }

    // MARK: F. 记忆生成（TestControlService：GetGenerationDefaults、PlanGeneration、RunGeneration；src/hub/internal/testcontrol/generation.go）

    public func generationDefaults() async -> SUTGenerationDefaults {
        if let reply = try? await control("GetGenerationDefaults", Amai_V1_GetGenerationDefaultsRequest(), as: Amai_V1_GetGenerationDefaultsResponse.self) {
            return SUTGenerationDefaults(dayCloseGrace: reply.dayCloseGraceSeconds)
        }
        // 读不到时用产品 planner 的缺省值（30 分钟）：接口没有失败的出口。之后的 planGeneration 会把 Hub 的错误报出来。
        return SUTGenerationDefaults(dayCloseGrace: 30 * 60)
    }

    public func planGeneration(_ request: SUTGenerationPlanRequest) async throws -> SUTGenerationWindow? {
        var message = Amai_V1_PlanGenerationRequest()
        message.now = Self.timestamp(request.now)
        if let t = request.incrementalCursor { message.incrementalCursor = Self.timestamp(t) }
        if let t = request.dayCloseCursor { message.dayCloseCursor = Self.timestamp(t) }
        message.ingestedUntil = Self.timestamp(request.ingestedUntil)
        if let t = request.nextAfterIncremental { message.nextAfterIncremental = Self.timestamp(t) }
        if let t = request.nextAfterDayClose { message.nextAfterDayClose = Self.timestamp(t) }
        message.timeZone = request.timeZone
        if let span = request.maxIncrementalSpan { message.maxIncrementalSpanSeconds = span }
        let reply = try await control("PlanGeneration", message, as: Amai_V1_PlanGenerationResponse.self)
        guard reply.hasWindow else { return nil }
        return SUTGenerationWindow(mode: reply.window.mode, start: reply.window.startTime.date, end: reply.window.endTime.date)
    }

    /// 与进程内驱动相同：只有 Claude Code 引擎有合格的分类器（同一个记忆模型）。分类器可用时开启，之后每次运行都带 read_classification；
    /// Hub 在第一次运行时写下分类器的云端引擎授权、建一个单独的分类服务（ReadClassificationBench.make 的对应物）。
    public func enableReadClassification(engine: GenerationEngine) async throws -> Bool {
        guard case .claudeCode(let model) = engine else { return false }
        guard try await describeClassifier(model).available else { return false }
        await state.enableReadClassification(model: model)
        return true
    }

    func describeClassifier(_ model: String) async throws -> Amai_V1_DescribeClassifierResponse {
        var request = Amai_V1_DescribeClassifierRequest()
        request.classifierModel = model
        return try await control("DescribeClassifier", request, as: Amai_V1_DescribeClassifierResponse.self)
    }

    public func runGeneration(_ request: SUTGenerationRequest) async -> SUTGenerationRecord {
        var out = SUTGenerationRecord()
        var message = Amai_V1_RunGenerationRequest()
        message.window.mode = request.window.mode
        message.window.startTime = Self.timestamp(request.window.start)
        message.window.endTime = Self.timestamp(request.window.end)
        message.now = Self.timestamp(request.now)
        message.engine = request.engine.label
        message.language = request.language
        message.timeZone = request.timeZone
        message.readClassification = await state.readClassification
        do {
            let record = try await control("RunGeneration", message, as: Amai_V1_RunGenerationResponse.self).record
            out.status = record.status
            out.failure = record.failure.isEmpty ? nil : record.failure
            out.steps = Int(record.steps)
            out.toolCalls = Int(record.toolCalls)
            out.invalidToolCalls = Int(record.invalidToolCalls)
            out.inputTokens = Int(record.inputTokens)
            out.cachedInputTokens = Int(record.cachedInputTokens)
            out.outputTokens = Int(record.outputTokens)
            out.writesAccepted = Int(record.writesAccepted)
            out.writesRejected = Int(record.writesRejected)
            out.rejectReasons = record.rejectReasons.mapValues(Int.init)
            out.error = record.error.isEmpty ? nil : record.error
            out.promptDigest = record.promptDigest.isEmpty ? nil : record.promptDigest
            out.toolsDigest = record.toolsDigest.isEmpty ? nil : record.toolsDigest
            if record.hasAllAttempts {
                let a = record.allAttempts
                out.allAttempts = SUTTokenUsage(
                    inputTokens: Int(a.inputTokens), cachedInputTokens: Int(a.cachedInputTokens), outputTokens: Int(a.outputTokens), modelCalls: Int(a.modelCalls)
                )
            }
        } catch {
            out.error = String(describing: type(of: error)) + ": \(error)"
        }
        return out
    }


    // MARK: G. 读活动、记忆、人物、证据链

    public func searchActivities(_ query: SUTActivityQuery, as principal: SUTPrincipal) async throws -> [SUTActivity] {
        try await Self.paged(limit: query.limit, offset: query.offset) { size, token in
            var request = Amai_V1_SearchActivitiesRequest()
            if let from = query.from { request.fromTime = Self.timestamp(from) }
            if let to = query.to { request.toTime = Self.timestamp(to) }
            request.pageSize = size
            request.pageToken = token
            let reply = try await call("amai.v1.ActivityService/SearchActivities", request, principal: principal, as: Amai_V1_SearchActivitiesResponse.self).reply
            return (reply.activities.map(Self.activity), reply.nextPageToken)
        }
    }

    public func searchMemories(_ query: SUTMemoryQuery, as principal: SUTPrincipal) async throws -> [SUTMemory] {
        try await Self.paged(limit: query.limit, offset: query.offset) { size, token in
            var request = Amai_V1_SearchMemoriesRequest()
            request.statuses = SUTMemoryStatus.allCases.filter(query.statuses.contains).map { status -> Amai_V1_MemoryStatus in
                switch status {
                case .active: .active
                case .retired: .retired
                case .merged: .merged
                }
            }
            request.pageSize = size
            request.pageToken = token
            let reply = try await call("amai.v1.MemoryService/SearchMemories", request, principal: principal, as: Amai_V1_SearchMemoriesResponse.self).reply
            return (reply.memories.map(Self.memory), reply.nextPageToken)
        }
    }

    public func people(as principal: SUTPrincipal) async throws -> [SUTPerson] {
        try await Self.paged(limit: Int.max / 2, offset: 0) { size, token in
            var request = Amai_V1_SearchPeopleRequest()
            request.pageSize = size
            request.pageToken = token
            let reply = try await call("amai.v1.PeopleService/SearchPeople", request, principal: principal, as: Amai_V1_SearchPeopleResponse.self).reply
            return (reply.people.map { SUTPerson(id: $0.id, displayName: $0.displayName, aliases: $0.aliases, attributes: $0.attributes) }, reply.nextPageToken)
        }
    }

    public func memories(ofPerson id: String, as principal: SUTPrincipal) async throws -> [SUTMemory]? {
        var request = Amai_V1_ListPersonMemoriesRequest()
        request.personID = id
        do {
            return try await call("amai.v1.PeopleService/ListPersonMemories", request, principal: principal, as: Amai_V1_ListPersonMemoriesResponse.self)
                .reply.memories.map(Self.memory)
        } catch where Self.isNotFound(error) {
            return nil
        }
    }

    public func evidence(of source: SUTDerivedRef, as principal: SUTPrincipal) async throws -> [SUTEvidenceLink]? {
        var request = Amai_V1_ListEvidenceRequest()
        switch source {
        case .activity(let id): request.source.activityID = id
        case .memory(let id): request.source.memoryID = id
        }
        let reply: Amai_V1_ListEvidenceResponse
        do {
            reply = try await call("amai.v1.EvidenceService/ListEvidence", request, principal: principal, as: Amai_V1_ListEvidenceResponse.self).reply
        } catch where Self.isNotFound(error) {
            return nil
        }
        return try reply.links.map { link in
            let target: SUTEvidenceLink.Target = switch link.target.target {
            case .activityID(let id)?: .activity(id)
            case .observationID(let id)?: .observation(id)
            case .blockID(let id)?: .block(id)
            case nil: throw SUTError.mapping("证据的终点为空")
            }
            let state = switch link.state {
            case .valid: "valid"
            case .sourceDeleted: "source_deleted"
            case .sourceExpired: "source_expired"
            default: "unknown"
            }
            return SUTEvidenceLink(target: target, state: state)
        }
    }

    public func blockEvidence(id: Int64, as principal: SUTPrincipal) async throws -> SUTBlockEvidence? {
        var request = Amai_V1_DescribeEvidenceRequest()
        var target = Amai_V1_EvidenceTarget()
        target.blockID = id
        request.targets = [target]
        let reply: Amai_V1_DescribeEvidenceResponse
        do {
            reply = try await call("amai.v1.EvidenceService/DescribeEvidence", request, principal: principal, as: Amai_V1_DescribeEvidenceResponse.self).reply
        } catch where Self.isNotFound(error) {
            return nil
        }
        guard let item = reply.items.first, case .block(let block)? = item.description_p.description_p else { return nil }
        return SUTBlockEvidence(appName: block.hasAppName ? block.appName : nil, windowTitle: block.hasWindowTitle ? block.windowTitle : nil, text: block.text)
    }

    // MARK: H. 运行的转录与记账

    public func toolCallTranscript() async -> [ToolCallRecord] {
        guard let reply = try? await control("GetToolCallTranscript", Amai_V1_GetToolCallTranscriptRequest(), as: Amai_V1_GetToolCallTranscriptResponse.self) else {
            return []
        }
        return reply.calls.map { ToolCallRecord(run: Int($0.run), tool: $0.tool, arguments: $0.arguments, text: $0.text, isError: $0.isError) }
    }

    public func classificationStatistics() async throws -> [SUTClassificationGroup] {
        try await control("GetClassificationStatistics", Amai_V1_GetClassificationStatisticsRequest(), as: Amai_V1_GetClassificationStatisticsResponse.self)
            .groups.map {
                SUTClassificationGroup(
                    trigger: $0.trigger, events: Int($0.events), failed: Int($0.failed), partial: Int($0.partial), inputTokens: Int($0.inputTokens),
                    cachedInputTokens: Int($0.cachedInputTokens), outputTokens: Int($0.outputTokens)
                )
            }
    }

    public func onDemandClassification(after: Int64, maxLevel: Int) async throws -> SUTOnDemandClassification {
        var request = Amai_V1_GetOnDemandClassificationRequest()
        request.afterEventID = after
        request.maxLevel = Int32(maxLevel)
        let reply = try await control("GetOnDemandClassification", request, as: Amai_V1_GetOnDemandClassificationResponse.self)
        return SUTOnDemandClassification(
            modelCalls: Int(reply.modelCalls),
            events: reply.events.map {
                SUTClassificationEvent(
                    id: $0.id, trigger: $0.trigger, classifier: $0.classifier, contexts: Int($0.contexts), requested: Int($0.requested),
                    classified: Int($0.classified), joined: Int($0.joined), outcome: $0.outcome, milliseconds: Int($0.latencyMilliseconds),
                    inputTokens: Int($0.inputTokens), cachedInputTokens: Int($0.cachedInputTokens), outputTokens: Int($0.outputTokens)
                )
            },
            coverage: reply.coverage.map {
                SUTClassificationCoverage(layer: $0.layer, total: Int($0.total), leveled: Int($0.leveled), withTopics: Int($0.withTopics), settled: Int($0.settled))
            }
        )
    }

    // MARK: I. 助手问答

    /// 经 TestControlService.AskAssistant（src/hub/internal/testcontrol/assistant.go）：与进程内驱动同样的装配（助手主体、新安装的默认授权、
    /// 没有屏幕上下文、固定在请求的"现在"），作答模型由 Hub 构造（Claude Code 的同一个客户端）。助手用不了时抛错（与进程内驱动相同）。
    public func ask(_ request: SUTAskRequest) async throws -> SUTAnswer {
        var message = Amai_V1_AskAssistantRequest()
        message.withMemory = request.withMemory
        message.startsConversation = request.startsConversation
        message.question = request.question
        message.now = Self.timestamp(request.now)
        message.language = request.language
        message.timeZone = request.timeZone
        // 进程内驱动的 ContextBuilder 用评测进程所在机器的时区（TimeZone.current），检索的"一天"用场景的时区。
        message.promptTimeZone = TimeZone.current.identifier
        message.model = request.model.label
        // 与进程内驱动相同的位置：评测的临时目录（不在 Hub 的数据目录里）。
        message.workDirectory = (spec.scratch ?? FileManager.default.temporaryDirectory).appendingPathComponent("qa", isDirectory: true).path
        let reply = try await control("AskAssistant", message, as: Amai_V1_AskAssistantResponse.self)
        var out = SUTAnswer()
        out.answer = reply.answer
        out.error = reply.error.isEmpty ? nil : reply.error
        out.sources = reply.sources.map { SUTMemorySource(file: $0.file, section: $0.hasSection ? $0.section : nil, date: $0.hasDate ? $0.date : nil) }
        out.prompt = reply.prompt
        out.prepareMs = Int(reply.prepareMs)
        out.totalMs = Int(reply.totalMs)
        out.preparationMs = Int(reply.preparationMs)
        out.memoryMs = Int(reply.memoryMs)
        out.firstTextMs = reply.hasFirstTextMs ? Int(reply.firstTextMs) : nil
        return out
    }


    // MARK: J. 授权、等级、摆放、分类

    public func authorizeCloudEngine(_ name: String) async throws {
        var request = Amai_V1_AuthorizeCloudEngineRequest()
        request.name = name
        _ = try await control("AuthorizeCloudEngine", request, as: Amai_V1_AuthorizeCloudEngineResponse.self)
    }

    // MARK: M. 对外 MCP

    /// 经管理端点（与 `amai-hub settings --mcp on`、`amai-hub mcp-token issue` 同一组）打开开关、签发令牌，再经正式的 SetGrant 写授权。
    public func enableExternalMCP(client name: String, grants: [SUTGrant], tokenDirectory: URL) async throws -> SUTExternalMCP {
        func admin(_ method: String, _ path: String, _ body: [String: Any]) async throws -> [String: Any] {
            let data = try JSONSerialization.data(withJSONObject: body)
            let response = try await client.http(method: method, path: path, contentType: "application/json", body: data)
            guard (200..<300).contains(response.status) else {
                throw SUTError.unsupported("\(method) \(path)：HTTP \(response.status)")
            }
            return (try? JSONSerialization.jsonObject(with: response.body) as? [String: Any]) ?? [:]
        }
        _ = try await admin("PATCH", "/v1/admin/host-settings", ["mcp_enabled": true])
        try await configureOnDemandClassification()
        let issued = try await admin("POST", "/v1/admin/mcp-tokens", ["client": name])
        guard let token = issued["token"] as? String, let url = issued["url"] as? String, !token.isEmpty, !url.isEmpty else {
            throw SUTError.unsupported("签发的令牌里没有 token 或 url（Hub 没有开对外 MCP 的监听？）")
        }
        try FileManager.default.createDirectory(at: tokenDirectory, withIntermediateDirectories: true)
        let file = tokenDirectory.appendingPathComponent("\(name).token")
        FileManager.default.createFile(atPath: file.path, contents: Data(token.utf8), attributes: [.posixPermissions: 0o600])
        let principal = SUTPrincipal.external("mcp:\(name)")
        for grant in grants {
            try await setGrant(principal: principal, scope: grant.scope, maxLevel: grant.maxLevel, sensitiveConfirmed: false)
        }
        guard let executable = process.executableURL else { throw SUTError.unsupported("不知道 amai-hub 的路径") }
        return SUTExternalMCP(client: name, principal: principal, executable: executable, arguments: ["mcp", "--url", url, "--token-file", file.path])
    }

    /// 图像不过期。Hub 的保留期限按真实时间算，合成场景的日期是固定的：离现在超过 30 天之后，
    /// 运行时间长于一分钟（保留期限任务的首次等待）的评测会在统计之前丢掉图像。
    private func keepImages() async throws {
        let current = try await call("amai.v1.SettingsService/GetSettings", Amai_V1_GetSettingsRequest(), as: Amai_V1_GetSettingsResponse.self).reply
        var request = Amai_V1_UpdateSettingsRequest()
        request.expectedVersion = current.version
        request.settings = current.settings
        request.settings.clearImageRetentionDays()
        request.updateMask.paths = ["image_retention_days"]
        _ = try await call("amai.v1.SettingsService/UpdateSettings", request, as: Amai_V1_UpdateSettingsResponse.self)
    }

    /// 对外 MCP 的按需分类用 Hub 设置里的记忆模型：开启了读后分类的运行里把它配成同一个，并授权它处理数据。
    /// 记忆生成的开关关着：定时运行不会在问答期间改动记忆。假分类器（没有云端主体）不需要也不能这样配置。
    private func configureOnDemandClassification() async throws {
        guard let model = await state.classifierModel else { return }
        let described = try await describeClassifier(model)
        guard described.available, !described.principalName.isEmpty else { return }
        let current = try await call("amai.v1.SettingsService/GetSettings", Amai_V1_GetSettingsRequest(), as: Amai_V1_GetSettingsResponse.self).reply
        var request = Amai_V1_UpdateSettingsRequest()
        request.expectedVersion = current.version
        request.settings = current.settings
        request.settings.memoryModel.source = .claudeCode
        request.settings.memoryModel.claudeCodeModel = model
        request.settings.memoryGenerationEnabled = false
        request.updateMask.paths = ["memory_model", "memory_generation_enabled"]
        _ = try await call("amai.v1.SettingsService/UpdateSettings", request, as: Amai_V1_UpdateSettingsResponse.self)
        // 记忆生成关着时 Hub 会撤销云端引擎的授权，所以在改完设置之后授权。
        try await authorizeCloudEngine(described.principalName)
    }

    public func classify(for principal: SUTPrincipal, observationIds: [String]) async throws {
        guard let model = await state.classifierModel else { return }
        var request = Amai_V1_ClassifyForReaderRequest()
        request.principal = principal.identifier
        request.classifierModel = model
        request.observationIds = observationIds
        _ = try await control("ClassifyForReader", request, as: Amai_V1_ClassifyForReaderResponse.self)
    }

    public func syncAssistantDefaultGrants() async throws {
        _ = try await control("SyncAssistantDefaultGrants", Amai_V1_SyncAssistantDefaultGrantsRequest(), as: Amai_V1_SyncAssistantDefaultGrantsResponse.self)
    }

    public func setGrant(principal: SUTPrincipal, scope: SUTScope, maxLevel: SUTPrivacyLevel, sensitiveConfirmed: Bool) async throws {
        var request = Amai_V1_SetGrantRequest()
        request.principal = principal.identifier
        request.scope = Self.scope(scope)
        request.maxLevel = try Self.level(maxLevel)
        request.sensitiveConfirmed = sensitiveConfirmed
        _ = try await call("amai.v1.PrivacyService/SetGrant", request, as: Amai_V1_SetGrantResponse.self)
    }

    public func setContextPrivacy(observationId: String, field: String, level: SUTPrivacyLevel?) async throws {
        var request = Amai_V1_SetContextPrivacyRequest()
        request.observationID = observationId
        request.field = switch field {
        case "app": .app
        case "title": .title
        default: throw SUTError.unsupported("字段 \(field)")
        }
        request.level = try Self.level(level)
        _ = try await call(Self.observations + "SetContextPrivacy", request, as: Amai_V1_SetContextPrivacyResponse.self)
    }

    public func setBlockPrivacy(ids: [Int64], level: SUTPrivacyLevel?) async throws {
        var request = Amai_V1_SetBlockPrivacyRequest()
        request.blockIds = ids
        request.level = try Self.level(level)
        _ = try await call(Self.observations + "SetBlockPrivacy", request, as: Amai_V1_SetBlockPrivacyResponse.self)
    }

    public func placeTopics(observationId: String, blocks: [Int64: [String]], app: [String]?, title: [String]?) async throws {
        func topics(_ names: [String]) -> Amai_V1_ContentTopics {
            var out = Amai_V1_ContentTopics()
            out.categories = names
            return out
        }
        var request = Amai_V1_PlaceObservationTopicsRequest()
        request.observationID = observationId
        request.blocks = blocks.sorted { $0.key < $1.key }.map { id, names in
            var block = Amai_V1_BlockTopics()
            block.blockID = id
            block.topics = topics(names)
            return block
        }
        if let app { request.app = topics(app) }
        if let title { request.title = topics(title) }
        _ = try await control("PlaceObservationTopics", request, as: Amai_V1_PlaceObservationTopicsResponse.self)
    }

    public func placeActivity(_ a: SUTActivityPlacement) async throws {
        var request = Amai_V1_PlaceActivityRequest()
        request.day = a.day
        request.startTime = Self.timestamp(a.start)
        request.endTime = Self.timestamp(a.end)
        request.title = a.title
        request.summary = a.summary
        request.category = a.category
        request.apps = a.apps
        if let confidence = a.confidence { request.confidence = confidence }
        request.level = try Self.level(a.level)
        request.rule = a.rule
        let placed = try await control("PlaceActivity", request, as: Amai_V1_PlaceActivityResponse.self)
        guard let topics = a.topics else { return }
        var set = Amai_V1_SetActivityTopicsRequest()
        set.id = placed.id
        set.categories = topics
        _ = try await call("amai.v1.ActivityService/SetActivityTopics", set, as: Amai_V1_SetActivityTopicsResponse.self)
    }

    public func placeMemory(_ m: SUTMemoryPlacement) async throws {
        var request = Amai_V1_PlaceMemoryRequest()
        request.category = m.category
        if let section = m.section { request.section = section }
        request.text = m.text
        request.level = try Self.level(m.level)
        request.rule = m.rule
        _ = try await control("PlaceMemory", request, as: Amai_V1_PlaceMemoryResponse.self)
    }

    public func classifierIdentifier(_ request: SUTClassificationDrainRequest) async -> String? {
        guard let described = try? await describeClassifier(request.classifierModel), described.available else { return nil }
        return described.classifier
    }

    public func drainClassificationQueue(_ request: SUTClassificationDrainRequest) async throws -> SUTClassificationDrainReport {
        var message = Amai_V1_DrainClassificationQueueRequest()
        message.classifierModel = request.classifierModel
        let reply = try await control("DrainClassificationQueue", message, as: Amai_V1_DrainClassificationQueueResponse.self)
        var out = SUTClassificationDrainReport()
        out.classifierCalls = Int(reply.classifierCalls)
        out.failedClassifierCalls = Int(reply.failedClassifierCalls)
        return out
    }

    // MARK: K. 统计与字节

    public func storeStatistics() async throws -> SUTStoreStatistics {
        let reply = try await control("GetStoreStatistics", Amai_V1_GetStoreStatisticsRequest(), as: Amai_V1_GetStoreStatisticsResponse.self)
        var out = SUTStoreStatistics()
        out.blocks = Int(reply.blocks)
        out.blockBytes = reply.blockBytes
        out.axBlockBytes = reply.axBlockBytes
        out.indexBytes = reply.hasIndexBytes ? reply.indexBytes : nil
        out.imageBytes = reply.imageBytes
        out.unclassifiedBlocks = Int(reply.unclassifiedBlocks)
        return out
    }

    public func storeDirectoryBytes() async -> Int64 {
        (try? await control("GetDataDirectoryBytes", Amai_V1_GetDataDirectoryBytesRequest(), as: Amai_V1_GetDataDirectoryBytesResponse.self).bytes) ?? 0
    }

    /// Hub 与评测在同一台机器上：直接读 Hub 的数据目录。与进程内驱动相同，跳过图像文件（压缩过，文字比对查不到图像里的内容）。
    public func storeContains(_ needles: [Data]) async -> [Bool] {
        var bytes = Data()
        let files = (FileManager.default.enumerator(at: dataDirectory, includingPropertiesForKeys: [.isRegularFileKey])?.allObjects as? [URL]) ?? []
        for url in files {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            guard !["heic", "jpg", "jpeg", "png"].contains(url.pathExtension.lowercased()) else { continue }
            bytes.append((try? Data(contentsOf: url)) ?? Data())
        }
        return needles.map { bytes.range(of: $0) != nil }
    }

    public func snapshotDatabase(to file: URL) async throws {
        var request = Amai_V1_SnapshotDatabaseRequest()
        request.path = file.path
        _ = try await control("SnapshotDatabase", request, as: Amai_V1_SnapshotDatabaseResponse.self)
    }

    // MARK: L. 资源

    public func hubProcessIdentifiers() async -> [Int32] { [process.processIdentifier] }

    public func resourceReading() async -> SUTResourceReading? {
        guard let reply = try? await control("GetResourceUsage", Amai_V1_GetResourceUsageRequest(), as: Amai_V1_GetResourceUsageResponse.self) else { return nil }
        // 能耗由评测从外面读（proc_pid_rusage 的 ri_energy_nj），Hub 不另报。
        return SUTResourceReading(cpuSeconds: reply.cpuSeconds, childCpuSeconds: reply.childCpuSeconds, energyJoules: nil)
    }
}

/// 评测进程里还在运行的 Hub 进程。评测进程正常退出时（`exit`）结束它们：别留下孤儿进程。
final class HubProcesses: @unchecked Sendable {
    static let shared = HubProcesses()
    private let lock = NSLock()
    private var running: [ObjectIdentifier: Process] = [:]

    private init() {
        atexit {
            for process in HubProcesses.shared.all() where process.isRunning { kill(process.processIdentifier, SIGTERM) }
        }
    }

    func add(_ process: Process) { lock.withLock { running[ObjectIdentifier(process)] = process } }
    func remove(_ process: Process) { _ = lock.withLock { running.removeValue(forKey: ObjectIdentifier(process)) } }
    func all() -> [Process] { lock.withLock { Array(running.values) } }
}
