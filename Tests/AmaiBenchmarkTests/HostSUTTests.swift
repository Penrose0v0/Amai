import AmaiCore
import Foundation
import Testing
@testable import AmaiBenchmark

// Host 驱动（`HostSUT`）的测试：起一个真的 Go Host 子进程（amai-host 的测试构建），经 Unix socket 与 Connect 协议驱动它，
// 与进程内驱动在同一个小场景上的取数逐项比较。需要 go（构建 Host）；PATH 里没有 go 时整组跳过。
//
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
    /// 同一个小场景按构造入库，分别经两个驱动跑一遍（不带模型）。
    static func run(_ driver: (any SUTDriver)?) async throws -> ScenarioRun {
        let work = HostTestSupport.temporary("scenario")
        var options = RunOptions()
        options.mode = "direct"
        options.driver = driver
        return try await ScenarioRunner.run(ScenarioTests.tiny(), datasetId: "tiny", options: options, work: work)
    }

    @Test("a scenario ingested through the Host reads back the same as in process")
    func sameReadsAsInProcess() async throws {
        let host = try await Self.run(HostDriver(binary: try HostTestSupport.build(tags: ["amai_testcontrol"])))
        let local = try await Self.run(nil)
        defer {
            try? FileManager.default.removeItem(at: host.directory.deletingLastPathComponent())
            try? FileManager.default.removeItem(at: local.directory.deletingLastPathComponent())
        }
        #expect(!(await host.sut.hostProcessIdentifiers()).isEmpty)

        // 入库：每个窗口面的感知数据。标识是感知一侧每次新生成的 UUID，两次运行不同：按（时间，窗口）对上。
        #expect(host.observations.count == local.observations.count && !local.observations.isEmpty)
        func key(_ o: StoredObservation) -> String { "\(o.time.timeIntervalSince1970)|\(o.windowId.map(String.init) ?? "-")|\(o.app ?? "-")" }
        let hostByKey = Dictionary(host.observations.values.map { (key($0), $0) }, uniquingKeysWith: { a, _ in a })
        var hostId: [String: String] = [:]   // 进程内的标识 → Host 上的标识
        for (id, expected) in local.observations {
            let got = try #require(hostByKey[key(expected)], "observation \(key(expected)) is missing on the host")
            hostId[id] = got.id
            #expect(got.app == expected.app && got.bundleId == expected.bundleId && got.title == expected.title && got.focused == expected.focused)
            #expect(got.ocr == expected.ocr && got.redactions == expected.redactions)
            #expect(got.ax.map(\.text) == expected.ax.map(\.text) && got.ax.map(\.role) == expected.ax.map(\.role))
        }
        let hostStats = try #require(host.statistics), localStats = try #require(local.statistics)
        #expect(hostStats.blocks == localStats.blocks && hostStats.blockBytes == localStats.blockBytes && hostStats.axBlockBytes == localStats.axBlockBytes)
        #expect(hostStats.unclassifiedBlocks == localStats.unclassifiedBlocks)

        // 概览：渲染文本（感知数据与内容块的标识抹掉）与结构化的摘录。
        func scrubbed(_ text: String) -> String {
            text.replacingOccurrences(of: #"\b[ob]:[0-9A-Za-z-]+"#, with: "#", options: .regularExpression)
        }
        #expect(host.overviews.count == local.overviews.count)
        for (h, l) in zip(host.overviews, local.overviews) {
            #expect(scrubbed(h.rendered) == scrubbed(l.rendered), "overview \(h.span) \(h.from)–\(h.to)")
            #expect(h.excerpts.map(\.text) == l.excerpts.map(\.text))
            #expect(h.listedObservations == Set(l.listedObservations.compactMap { hostId[$0] }))
        }

        // 检索：同样的命中。
        #expect(host.searches.map(\.query) == local.searches.map(\.query) && !local.searches.isEmpty)
        for (h, l) in zip(host.searches, local.searches) {
            #expect(Set(h.hits.map(\.id)) == Set(l.hits.compactMap { hostId[$0.id] }), "search \(h.query)")
        }

        // 入库统计：Host 的计数 + Client 一侧的封装计数，与进程内的 Bridge 统计相同。
        let hostIngest = await host.sut.ingestStatistics(), localIngest = await local.sut.ingestStatistics()
        #expect(hostIngest == localIngest)
        await host.sut.destroyStore()
    }

    @Test("the access matrix over the Host has no violation and withholds the same combinations")
    func accessMatrix() async throws {
        let binary = try HostTestSupport.build(tags: ["amai_testcontrol"])
        let dataset = try PrivacyDatasets.load(
            AccessMatrixDataset.self, from: HostTestSupport.repository.appendingPathComponent("eval/benchmark/datasets/\(AccessMatrixDataset.file)")
        )
        let hostDirectory = HostTestSupport.temporary("matrix-host"), localDirectory = HostTestSupport.temporary("matrix-local")
        defer {
            try? FileManager.default.removeItem(at: hostDirectory)
            try? FileManager.default.removeItem(at: localDirectory)
        }
        let host = try await AccessMatrix.run(hostDirectory.appendingPathComponent("store"), dataset: dataset, driver: HostDriver(binary: binary))
        let local = try await AccessMatrix.run(localDirectory.appendingPathComponent("store"), dataset: dataset)
        #expect(host.violations.isEmpty, "\(host.violations)")
        #expect(host.checks == local.checks && host.withheld == local.withheld)
    }

    @Test("a model the Host cannot use fails the way the interface says")
    func unavailableModels() async throws {
        let sut = try await HostDriver(binary: try HostTestSupport.build(tags: ["amai_testcontrol"])).createStore(SUTStoreSpec(directory: nil))
        let window = SUTGenerationWindow(mode: "incremental", start: Date(timeIntervalSince1970: 1_795_000_000), end: Date(timeIntervalSince1970: 1_795_001_200))
        // 评测起的 Host 没有推理服务：本机模型的运行是一条失败的运行记录，不是抛错。
        let record = await sut.runGeneration(SUTGenerationRequest(
            window: window, now: window.end, engine: .mlx(tag: "some-model"), language: "en", timeZone: "UTC"
        ))
        #expect(record.status == "failed" && (record.error ?? "").contains("engine unavailable"))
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
