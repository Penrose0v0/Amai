import AmaiCore
import Foundation
import Testing
@testable import AmaiBenchmark

// Host 驱动（`HostSUT`）的测试：起一个真的 Go Host 子进程（amai-host 的测试构建），经 Unix socket 与 Connect 协议驱动它，
// 在一个小场景上的取数与冻结的参照值（`Fixtures/golden/host-sut-*.json`）逐项比较。需要 go（构建 Host）；PATH 里没有 go 时整组跳过。
//
// 参照值是删除进程内驱动之前，同一个场景经进程内驱动取到的值；录制时核对过 Host 驱动与它逐项相同（原来的测试就是这两个驱动的对照）。
// 比较的是 Bridge 之后、不依赖模型的取数：入库后的感知数据、概览的渲染文本与摘录、检索的命中、存储统计、访问矩阵。
// 带模型的评价项（记忆生成、问答、分类）在 HostModelItemsTests 里用假模型比较；这里只测模型不可用时按接口的约定失败。

enum HostTestSupport {
    static let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    static var goAvailable: Bool { go != nil }

    static var go: String? {
        let candidates = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map { "\($0)/go" }
            + ["/opt/homebrew/bin/go", "/usr/local/go/bin/go", "/usr/local/bin/go"]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// 构建一个 amai-host。每个测试进程每种构建只构建一次（go 自己有构建缓存，第二次很快）。
    static func build(tags: [String]) throws -> URL {
        try lock.withLock {
            let key = tags.joined(separator: ",")
            if let built = binaries[key] { return built }
            guard let go else { throw HostDriverError.binaryMissing("go") }
            let out = FileManager.default.temporaryDirectory.appendingPathComponent("amai-host-test-\(UUID().uuidString)")
            let process = Process()
            process.executableURL = URL(fileURLWithPath: go)
            process.arguments = ["build"] + (tags.isEmpty ? [] : ["-tags", key]) + ["-o", out.path, "./cmd/amai-host"]
            process.currentDirectoryURL = repository.appendingPathComponent("host", isDirectory: true)
            let pipe = Pipe()
            process.standardError = pipe
            try process.run()
            let output = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                throw HostDriverError.startFailed("go build：\(String(decoding: output, as: UTF8.self))")
            }
            binaries[key] = out
            return out
        }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var binaries: [String: URL] = [:]

    static func temporary(_ name: String) -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("amai-hostsut-\(name)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}

@Suite("Host driver", .serialized, .enabled(if: HostTestSupport.goAvailable, "needs go to build amai-host"))
struct HostSUTTests {
    /// 小场景按构造入库，经 Host 驱动跑一遍（不带模型）。
    static func run(_ driver: (any SUTDriver)?) async throws -> ScenarioRun {
        let work = HostTestSupport.temporary("scenario")
        var options = RunOptions()
        options.mode = "direct"
        options.driver = driver
        return try await ScenarioRunner.run(ScenarioTests.tiny(), datasetId: "tiny", options: options, work: work)
    }

    /// 一次运行里与驱动无关的取数。感知数据的标识是感知一侧每次新生成的 UUID：换成（时间，窗口，应用）。
    static func project(_ run: ScenarioRun, _ g: Golden) async throws {
        func key(_ o: StoredObservation) -> String { "\(o.time.timeIntervalSince1970)|\(o.windowId.map(String.init) ?? "-")|\(o.app ?? "-")" }
        var keys: [String: String] = [:]
        for o in run.observations.values { keys[o.id] = key(o) }
        func keyed(_ id: String) -> String { keys[id] ?? keys.first { $0.key.lowercased().hasPrefix(id.lowercased()) }?.value ?? "?\(id)" }

        // 入库：每个窗口面的感知数据。
        #expect(!run.observations.isEmpty)
        g.check("observations", run.observations.values.sorted { key($0) < key($1) }.map { o -> [String: Any] in
            [
                "key": key(o), "app": o.app as Any, "bundleId": o.bundleId as Any, "title": o.title as Any, "focused": o.focused, "ocr": o.ocr,
                "redactions": o.redactions, "axText": o.ax.map(\.text), "axRole": o.ax.map { $0.role ?? "-" },
            ]
        })
        let stats = try #require(run.statistics)
        g.check("statistics", [
            "blocks": stats.blocks, "blockBytes": stats.blockBytes, "axBlockBytes": stats.axBlockBytes, "unclassifiedBlocks": stats.unclassifiedBlocks,
        ] as [String: Any])

        // 概览：渲染文本（感知数据与内容块的标识抹掉）、结构化的摘录、列出的感知数据。
        func scrubbed(_ text: String) -> String {
            text.replacingOccurrences(of: #"\b[ob]:[0-9A-Za-z-]+"#, with: "#", options: .regularExpression)
        }
        g.check("overviews", run.overviews.map { v -> [String: Any] in
            [
                "span": "\(v.span)", "from": v.from, "to": v.to, "rendered": scrubbed(v.rendered), "excerpts": v.excerpts.map(\.text),
                "listed": v.listedObservations.map(keyed).sorted(),
            ]
        })

        // 检索：同样的命中。
        #expect(!run.searches.isEmpty)
        g.check("searches", run.searches.map { s -> [String: Any] in ["query": s.query, "hits": s.hits.map { keyed($0.id) }.sorted()] })

        // 入库统计：Host 的计数 + Client 一侧的封装计数（与进程内的 Bridge 统计相同）。
        g.check("ingest statistics", await run.sut.ingestStatistics())
    }

    @Test("a scenario ingested through the Host reads back what the in-process driver read")
    func sameReadsAsInProcess() async throws {
        let host = try await Self.run(HostDriver(binary: try HostTestSupport.build(tags: ["amai_testcontrol"])))
        defer { try? FileManager.default.removeItem(at: host.directory.deletingLastPathComponent()) }
        #expect(!(await host.sut.hostProcessIdentifiers()).isEmpty)
        let golden = try Golden("host-sut-tiny")
        try await Self.project(host, golden)
        try golden.finish()
        await host.sut.destroyStore()
    }

    static func accessMatrixDataset() throws -> AccessMatrixDataset {
        try PrivacyDatasets.load(
            AccessMatrixDataset.self, from: HostTestSupport.repository.appendingPathComponent("eval/benchmark/datasets/\(AccessMatrixDataset.file)")
        )
    }

    @Test("the access matrix over the Host has no violation and withholds the same combinations")
    func accessMatrix() async throws {
        let binary = try HostTestSupport.build(tags: ["amai_testcontrol"])
        let hostDirectory = HostTestSupport.temporary("matrix-host")
        defer { try? FileManager.default.removeItem(at: hostDirectory) }
        let host = try await AccessMatrix.run(hostDirectory.appendingPathComponent("store"), dataset: try Self.accessMatrixDataset(), driver: HostDriver(binary: binary))
        #expect(host.violations.isEmpty, "\(host.violations)")
        let golden = try Golden("host-sut-access-matrix")
        golden.check("checks", host.checks)
        golden.check("withheld", host.withheld)
        try golden.finish()
    }

    @Test("a model the Host cannot use fails the way the interface says")
    func unavailableModels() async throws {
        let sut = try await HostDriver(binary: try HostTestSupport.build(tags: ["amai_testcontrol"])).createStore(SUTStoreSpec(directory: nil))
        let window = SUTGenerationWindow(mode: "incremental", start: Date(timeIntervalSince1970: 1_795_000_000), end: Date(timeIntervalSince1970: 1_795_001_200))
        // 内置的本机模型已经移除，Hub 不认 `mlx:` 引擎：这是一条失败的运行记录，不是抛错。
        let record = await sut.runGeneration(SUTGenerationRequest(
            window: window, now: window.end, engine: .mlx(tag: "some-model"), language: "en", timeZone: "UTC"
        ))
        #expect(record.status == "failed" && !(record.error ?? "").isEmpty)
        #expect(await sut.toolCallTranscript().isEmpty)
        #expect(await sut.generationDefaults().dayCloseGrace == 30 * 60)
        await #expect(throws: (any Error).self) {
            _ = try await sut.ask(SUTAskRequest(withMemory: true, startsConversation: true, question: "q", now: window.end, language: "English", timeZone: "UTC", model: .mlx("x")))
        }
        let reading = await sut.resourceReading()
        #expect((reading?.cpuSeconds ?? 0) > 0)
        await sut.destroyStore()
        #expect(await sut.hostProcessIdentifiers().allSatisfy { kill($0, 0) != 0 })
    }

    @Test("a production build of amai-host is refused: it has no test control service")
    func refusesProductionBuild() async throws {
        let production = try HostTestSupport.build(tags: [])
        await #expect(throws: HostDriverError.self) {
            _ = try await HostDriver(binary: production).createStore(SUTStoreSpec(directory: nil))
        }
    }
}
