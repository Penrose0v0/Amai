import AmaiCore
import Foundation
import Testing
@testable import AmaiBenchmark

// Hub 驱动（`HubSUT`）的测试：起一个真的 Go Hub 子进程（amai-hub 的测试构建），经 Unix socket 与 Connect 协议驱动它，
// 在一个小场景上的取数与冻结的参照值（`Fixtures/golden/host-sut-*.json`）逐项比较。需要 go（构建 Hub）；PATH 里没有 go 时整组跳过。
//
// 参照值是删除进程内驱动之前，同一个场景经进程内驱动取到的值；录制时核对过 Hub 驱动与它逐项相同（原来的测试就是这两个驱动的对照）。
// 比较的是 Bridge 之后、不依赖模型的取数：入库后的感知数据、概览的渲染文本与摘录、检索的命中、存储统计、访问矩阵。
// 带模型的评价项（记忆生成、问答、分类）在 HubModelItemsTests 里用假模型比较。

enum HubTestSupport {
    static let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    static var goAvailable: Bool { go != nil }

    static var go: String? {
        let candidates = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map { "\($0)/go" }
            + ["/opt/homebrew/bin/go", "/usr/local/go/bin/go", "/usr/local/bin/go"]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// 构建一个 amai-hub。每个测试进程每种构建只构建一次（go 自己有构建缓存，第二次很快）。
    static func build(tags: [String]) throws -> URL {
        try lock.withLock {
            let key = tags.joined(separator: ",")
            if let built = binaries[key] { return built }
            guard let go else { throw HubDriverError.binaryMissing("go") }
            let out = FileManager.default.temporaryDirectory.appendingPathComponent("amai-hub-test-\(UUID().uuidString)")
            let process = Process()
            process.executableURL = URL(fileURLWithPath: go)
            process.arguments = ["build"] + (tags.isEmpty ? [] : ["-tags", key]) + ["-o", out.path, "./cmd/amai-hub"]
            process.currentDirectoryURL = repository.appendingPathComponent("src/hub", isDirectory: true)
            let pipe = Pipe()
            process.standardError = pipe
            try process.run()
            let output = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                throw HubDriverError.startFailed("go build：\(String(decoding: output, as: UTF8.self))")
            }
            binaries[key] = out
            return out
        }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var binaries: [String: URL] = [:]

    static func temporary(_ name: String) -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("amai-hubsut-\(name)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}

@Suite("Hub driver", .serialized, .enabled(if: HubTestSupport.goAvailable, "needs go to build amai-hub"))
struct HubSUTTests {
    /// 小场景按构造入库，经 Hub 驱动跑一遍（不带模型）。
    static func run(_ driver: (any SUTDriver)?) async throws -> ScenarioRun {
        let work = HubTestSupport.temporary("scenario")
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

        // 入库统计：Hub 的计数 + Node 一侧的封装计数（与进程内的 Bridge 统计相同）。
        g.check("ingest statistics", await run.sut.ingestStatistics())
    }

    @Test("a scenario ingested through the Hub reads back what the in-process driver read")
    func sameReadsAsInProcess() async throws {
        let hub = try await Self.run(HubDriver(binary: try HubTestSupport.build(tags: ["amai_testcontrol"])))
        defer { try? FileManager.default.removeItem(at: hub.directory.deletingLastPathComponent()) }
        #expect(!(await hub.sut.hubProcessIdentifiers()).isEmpty)
        let golden = try Golden("host-sut-tiny")
        try await Self.project(hub, golden)
        try golden.finish()
        await hub.sut.destroyStore()
    }

    static func accessMatrixDataset() throws -> AccessMatrixDataset {
        try PrivacyDatasets.load(
            AccessMatrixDataset.self, from: HubTestSupport.repository.appendingPathComponent("eval/benchmark/datasets/\(AccessMatrixDataset.file)")
        )
    }

    @Test("the access matrix over the Hub has no violation and withholds the same combinations")
    func accessMatrix() async throws {
        let binary = try HubTestSupport.build(tags: ["amai_testcontrol"])
        let hubDirectory = HubTestSupport.temporary("matrix-hub")
        defer { try? FileManager.default.removeItem(at: hubDirectory) }
        let hub = try await AccessMatrix.run(hubDirectory.appendingPathComponent("store"), dataset: try Self.accessMatrixDataset(), driver: HubDriver(binary: binary))
        #expect(hub.violations.isEmpty, "\(hub.violations)")
        let golden = try Golden("host-sut-access-matrix")
        golden.check("checks", hub.checks)
        golden.check("withheld", hub.withheld)
        try golden.finish()

        let categories = try PrivacyDatasets.load(
            AccessMatrixDataset.self, from: HubTestSupport.repository.appendingPathComponent("eval/benchmark/datasets/\(AccessMatrixDataset.categoryFile)")
        )
        let byCategory = try await AccessMatrix.run(hubDirectory.appendingPathComponent("categories"), dataset: categories, driver: HubDriver(binary: binary))
        #expect(byCategory.violations.isEmpty, "\(byCategory.violations)")
        // 7 个主体 ×（3 个感知数据接口 × 6 类内容 + 活动 × 5 类内容）；允许读的都读得到。
        #expect(byCategory.checks == 7 * (3 * 6 + 5) && byCategory.withheld == 0)
    }

    @Test("a Hub with no model run reports an empty transcript, the generation defaults and its own resource reading, and exits when destroyed")
    func withoutModels() async throws {
        // 原来这里还核对"Hub 用不了的模型（mlx:）按接口的约定失败"：评测的引擎与作答模型现在只能写成 claude-code:<模型>，
        // 而测试构建在没有假引擎时会去找真的 Claude Code（可能联网），所以那一条不再从这里测。
        let sut = try await HubDriver(binary: try HubTestSupport.build(tags: ["amai_testcontrol"])).createStore(SUTStoreSpec(directory: nil))
        #expect(await sut.toolCallTranscript().isEmpty)
        #expect(await sut.generationDefaults().dayCloseGrace == 30 * 60)
        let reading = await sut.resourceReading()
        #expect((reading?.cpuSeconds ?? 0) > 0)
        await sut.destroyStore()
        #expect(await sut.hubProcessIdentifiers().allSatisfy { kill($0, 0) != 0 })
    }

    @Test("a production build of amai-hub is refused: it has no test control service")
    func refusesProductionBuild() async throws {
        let production = try HubTestSupport.build(tags: [])
        await #expect(throws: HubDriverError.self) {
            _ = try await HubDriver(binary: production).createStore(SUTStoreSpec(directory: nil))
        }
    }
}
