import AmaiCore
import AmaiPerception
import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import Testing
@testable import AmaiBenchmark

// 评价另一个进程里的 Node（docs/benchmark.md §7.13）：协议的两边对得上，画面逐字节送到，那个进程出了任何问题评测都很快得到
// 说得清楚的错误，不会卡住。被测的 Node 用它自带的假实现（`bench-node --fake`），不识别文字。

enum NodeProbeSupport {
    /// 构建好的 amai-node-probe：环境变量 AMAI_NODE_PROBE_BIN，或 src/node 下 cargo 缺省的输出位置。
    static var binary: URL? {
        let target = HubTestSupport.repository.appendingPathComponent("src/node/target", isDirectory: true)
        let candidates = [ProcessInfo.processInfo.environment["AMAI_NODE_PROBE_BIN"].map(URL.init(fileURLWithPath:))]
            + ["release", "debug"].map { target.appendingPathComponent("\($0)/amai-node-probe") }
        return candidates.compactMap { $0 }.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    static func fake() throws -> NodeProgram {
        var program = NodeProgram(binary: try #require(binary))
        program.arguments = ["bench-node", "--fake"]
        return program
    }

    static func digest(_ data: some DataProtocol) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
}

// MARK: - 出了问题的进程

@Suite("Node process: whatever goes wrong becomes a clear error")
struct NodeProcessFailureTests {
    /// 一段 shell 冒充 Node。`says` 是它先写到标准输出的消息。
    static func program(_ script: String, says messages: [String] = [], silenceLimit: TimeInterval = 20) throws -> NodeProgram {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("amai-node-frames-\(UUID().uuidString)")
        var frames = Data()
        for message in messages {
            for count in [message.utf8.count, 0] { withUnsafeBytes(of: UInt32(count).littleEndian) { frames.append(contentsOf: $0) } }
            frames.append(contentsOf: message.utf8)
        }
        try frames.write(to: file)
        var program = NodeProgram(binary: URL(fileURLWithPath: "/bin/sh"))
        // 先删再写：评测读到不对的内容会立即结束它，写完之后不一定还有机会删。
        program.arguments = ["-c", "exec 3<\"$0\"; rm \"$0\"; cat <&3; \(script)", file.path]
        program.silenceLimit = silenceLimit
        return program
    }

    static let ready = #"{"type":"ready","protocol":1,"version":"0","isDebug":false}"#

    /// 应当得到的错误说明，以及它来得有多快。
    static func failure(_ body: () async throws -> Void) async throws -> String {
        let started = Date()
        let error = await #expect(throws: NodeProcessError.self) { try await body() }
        #expect(Date().timeIntervalSince(started) < 15, "it must not hang")
        return "\(try #require(error))"
    }

    @Test("a missing binary, a crash, an early exit, stray output and another protocol version are told apart")
    func launching() async throws {
        let missing = try await Self.failure { _ = try await NodeProcess.launch(NodeProgram(binary: URL(fileURLWithPath: "/nonexistent/probe"))) }
        #expect(missing.contains("/nonexistent/probe"))
        let cases: [(script: String, says: [String], expected: [String])] = [
            ("echo no display >&2; exit 3", [], ["退出码 3", "no display"]),
            ("kill -9 $$", [], ["被信号 9 结束"]),
            ("echo 'hello from another program'; exec sleep 60", [], ["协议之外的内容"]),
            // 头说有 64 字节，后面只来了几个。
            (#"printf '\100\000\000\000\000\000\000\000{"type"'"#, [], ["在中途断了"]),
            ("exec sleep 60", [#"{"type":"started"}"#], ["第一条消息不是 ready"]),
            ("exec sleep 60", [#"{"type":"ready","protocol":99,"version":"9","isDebug":false}"#], ["协议版本是 99"]),
            ("exec sleep 60", [#"{"type":"surprise"}"#], ["不认识的消息 surprise"]),
        ]
        for (script, says, expected) in cases {
            let message = try await Self.failure { _ = try await NodeProcess.launch(try Self.program(script, says: says)) }
            for part in expected { #expect(message.contains(part), "\(script) → \(message)") }
        }
    }

    @Test("a process that stops answering is ended after the silence limit")
    func silence() async throws {
        let node = try await NodeProcess.launch(try Self.program("echo stuck in a loop >&2; exec sleep 60", says: [Self.ready], silenceLimit: 0.3))
        // 没有在等它的时候不计时：评测自己画一张很大的画面，不算它没有动静。
        try await Task.sleep(for: .seconds(0.6))
        #expect(kill(node.pid, 0) == 0)
        let message = try await Self.failure { _ = try await node.perform("beat", NodeProtocol.Nothing()) }
        #expect(message.contains("没有动静") && message.contains("stuck in a loop"), "\(message)")
        #expect(kill(node.pid, 0) != 0, "the process is gone")
    }

    @Test("an exit in the middle of a command, and an error the process reports itself, end the command")
    func midway() async throws {
        let crashing = try await NodeProcess.launch(try Self.program("head -c 8 >/dev/null; echo overflow >&2; exit 101", says: [Self.ready]))
        let crash = try await Self.failure { _ = try await crashing.perform("beat", NodeProtocol.Nothing()) }
        #expect(crash.contains("退出码 101") && crash.contains("overflow"), "\(crash)")
        // 之后的命令也立即失败，而不是等一个不会来的回答。
        _ = try await Self.failure { _ = try await crashing.perform("beat", NodeProtocol.Nothing()) }

        let failing = try await NodeProcess.launch(try Self.program("exec sleep 60", says: [Self.ready, #"{"type":"failed","message":"no scenario is running"}"#]))
        #expect(try await Self.failure { _ = try await failing.perform("beat", NodeProtocol.Nothing()) }.contains("no scenario is running"))
        await failing.close(grace: 0.2)
        #expect(kill(failing.pid, 0) != 0, "sleep ignores the end of its input and is ended")
    }

    @Test("a large answer to a process that no longer reads does not block or kill the evaluation")
    func writingToTheDead() async throws {
        let node = try await NodeProcess.launch(try Self.program("exec 0<&-; sleep 0.3; exit 4", says: [Self.ready]))
        let message = try await Self.failure { _ = try await node.perform("recognize", NodeProtocol.Nothing(), body: Data(count: 32 << 20)) }
        #expect(message.contains("退出码 4"), "\(message)")
    }
}

// MARK: - 画面

@Suite("Pictures for the node process")
struct NodePictureTests {
    /// 每个像素都不同的一张图，与场景渲染用的格式相同（RGBX，行尾有填充）。
    static func picture(width: Int, height: Int, seed: UInt8) throws -> (image: CGImage, bgra: Data) {
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4 + 64,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        let base = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        var bgra = Data()
        for y in 0..<height {
            for x in 0..<width {
                let (r, g, b) = (UInt8(truncatingIfNeeded: x &* 7 &+ y) ^ seed, UInt8(truncatingIfNeeded: y &* 5), UInt8(truncatingIfNeeded: x ^ y))
                let pixel = base + y * context.bytesPerRow + x * 4
                (pixel[0], pixel[1], pixel[2], pixel[3]) = (r, g, b, 255)
                bgra.append(contentsOf: [b, g, r, 255])
            }
        }
        return (try #require(context.makeImage()), bgra)
    }

    @Test("every pixel arrives as drawn, one picture after another, also from a cut-out")
    func exact() throws {
        let (first, firstBytes) = try Self.picture(width: 61, height: 37, seed: 0), (second, secondBytes) = try Self.picture(width: 20, height: 90, seed: 0xA5)
        let (shapes, pixels) = try BGRA.pack([first, second])
        #expect(shapes.map(\.stride) == [244, 80] && shapes.map(\.height) == [37, 90])
        #expect(pixels == firstBytes + secondBytes)

        let cut = try #require(first.cropping(to: CGRect(x: 11, y: 5, width: 30, height: 20)))
        let rows = (5..<25).map { firstBytes[($0 * 61 + 11) * 4 ..< ($0 * 61 + 41) * 4] }
        #expect(try BGRA.pack([cut]).pixels == Data(rows.joined()))
        #expect(try BGRA.pack([]).pixels.isEmpty)
    }
}

// MARK: - 与真实的可执行文件

@Suite("Node process: both sides of the protocol", .enabled(if: NodeProbeSupport.binary != nil, "needs a built amai-node-probe (AMAI_NODE_PROBE_BIN)"))
struct NodeProcessProtocolTests {
    /// 按同样的规则推进场景，记下每次采集时屏幕应当是什么样子。
    final class Witness: ScenarioDriven, @unchecked Sendable {
        let world: ScenarioWorld
        var screens: [Int: [String]] = [:]
        init(_ world: ScenarioWorld) { self.world = world }

        func setUserPaused(_ paused: Bool) {}
        func appActivated(pid: Int32) {}
        func focusedWindowChanged(windowId: UInt32, pid: Int32) {}
        func capturePausedPlaceholder() {}
        func step() async throws {
            guard !world.isCaptureBlocked, !world.isSecureInputActive() else { return }
            let frames = try await world.captureAll(excludingBundleIds: [], targetHeight: 1080, frontmostPid: nil).frames
            var rest = try BGRA.pack(frames.map(\.image)).pixels[...]
            screens[world.milliseconds] = frames.map {
                let count = $0.image.width * 4 * $0.image.height
                defer { rest = rest.dropFirst(count) }
                return "\($0.image.width)x\($0.image.height) \(NodeProbeSupport.digest(rest.prefix(count)))"
            }
        }
    }

    actor Received {
        var batches: [SUTSealedBatch] = []
        func add(_ batch: SUTSealedBatch) { batches.append(batch) }
    }

    static func hub(onSealed: (@Sendable (SUTSealedBatch) async throws -> SUTIngestReceipt)?) async throws -> RoundTripSUT {
        let hub = HubDriver(binary: try HubTestSupport.build(tags: ["amai_testcontrol"]))
        var sut = RoundTripSUT(inner: try await hub.createStore(SUTStoreSpec(directory: nil, storesImages: true)))
        sut.onSealed = onSealed
        return sut
    }

    @Test("a scenario reaches the node as the harness shows it, and what the node makes of it comes back",
          .enabled(if: HubTestSupport.goAvailable, "needs go to build amai-hub"))
    func scenario() async throws {
        let received = Received(), scenario = ScenarioTests.tiny()
        let sut = try await Self.hub { await received.add($0); return SUTIngestReceipt() }
        let work = HubTestSupport.temporary("node-process")
        defer { try? FileManager.default.removeItem(at: work) }
        let session = try await NodeProcessSession(scenario, node: try NodeProbeSupport.fake(), sut: sut, work: work)
        let trace = try await session.finish()
        await sut.destroyStore()
        #expect(kill(session.pid, 0) != 0, "the node leaves when the scenario is over")

        let driver = ScenarioDriver(scenario, interval: 10), witness = Witness(driver.world)
        try await driver.advance(to: ScenarioTimeline.range(scenario).end.addingTimeInterval(1), witness)

        // 每一批都是同一时刻的场景：画面逐字节相同，窗口、应用与控件树是那一刻的。
        let start = ScenarioTimeline.range(scenario).start
        let captured = trace.batches.filter { $0.skipReason == nil }
        #expect(captured.count > 10)
        for batch in captured {
            let ms = Int((batch.time.timeIntervalSince(start) * 1000).rounded())
            #expect(batch.surfaces.filter { $0.scope == "display" }.flatMap(\.ocrLines) == witness.screens[ms], "at \(ms) ms")
        }
        let last = try #require(captured.last)
        #expect(last.surfaces.compactMap(\.title).contains("林晓") && last.surfaces.compactMap(\.bundleId).contains("com.tencent.xinWeChat"))
        #expect(captured.contains { $0.surfaces.contains { $0.axNodes.contains { $0.role == "AXCell" && $0.text == "林晓说:周四下午三点评审 Atlas 的同步方案" } } })
        #expect(captured.contains { $0.surfaces.contains { $0.axNodes.contains { $0.focused && $0.text == "周四不行，我要去大阪" } } })
        #expect(Set(trace.batches.compactMap(\.skipReason)) == ["userPaused"])

        // 封装好的一批：protobuf 与图像各自完整（假的 Node 把第一块屏幕的全部像素当作图像送回来）。
        let batches = await received.batches
        #expect(batches.count == trace.batches.count)
        for (batch, record) in zip(batches, trace.batches) {
            let copy = try JSONDecoder().decode(NodeProtocol.Record.self, from: batch.protobuf)
            #expect(copy.id == record.id && copy.surfaces.map(\.id) == record.surfaces.map(\.observationId))
            #expect((batch.redactions, batch.withheldTexts, batch.truncatedAXContents, batch.deferredSurfaces) == (1, 2, 3, 4))
            #expect(batch.images.count == (record.skipReason == nil ? 1 : 0))
            for image in batch.images {
                #expect(NodeProbeSupport.digest(image.data) == image.sha256)
                #expect(record.surfaces[0].ocrLines[0].hasSuffix(image.sha256))
            }
        }
        #expect(trace.windowStats.batches == trace.batches.count && trace.windowStats.sinkFailures == 0)
        #expect(trace.ticks.count { $0.outcome == "captured" } == captured.count)
        #expect(trace.triggerSignals["windowFocus", default: 0] > 0 && trace.harnessSeconds > 0 && !trace.recognitionMilliseconds.isEmpty)
        #expect(trace.accessibilityReads["chat", default: 0] > 0)
    }

    @Test("a batch the hub refuses is counted, and a node that dies ends the scenario",
          .enabled(if: HubTestSupport.goAvailable, "needs go to build amai-hub"))
    func trouble() async throws {
        let sut = try await Self.hub(onSealed: nil), scenario = ScenarioTests.tiny()
        let start = ScenarioTimeline.range(scenario).start
        let work = HubTestSupport.temporary("node-process")
        defer { try? FileManager.default.removeItem(at: work) }
        // 假的 Node 给出的不是 protobuf，Hub 不收：采集照常继续，只记下次数。
        let refused = try await NodeProcessSession(scenario, node: try NodeProbeSupport.fake(), sut: sut, work: work, storesImages: false)
        let trace = try await refused.finish()
        #expect(trace.batches.isEmpty && trace.windowStats.sinkFailures == trace.windowStats.batches && trace.windowStats.batches > 0)

        let dying = try await NodeProcessSession(scenario, node: try NodeProbeSupport.fake(), sut: sut, work: work, storesImages: false)
        try await dying.advance(to: start.addingTimeInterval(20))
        kill(dying.pid, SIGKILL)
        let message = try await NodeProcessFailureTests.failure { try await dying.advance(to: start.addingTimeInterval(60)) }
        #expect(message.contains("被信号 9 结束"), "\(message)")
        await sut.destroyStore()
    }

    @Test("constructed batches, redaction and rendered samples reach the node on their own")
    func tools() async throws {
        let tools = NodeTools(try NodeProbeSupport.fake())
        let nodes = [AXNode(role: "AXWindow", title: "标题", depth: 0), AXNode(role: "AXTextArea", value: "草稿", depth: 2, isFocused: true)]
        func surface(_ text: TextExtraction) -> CapturedSurface {
            CapturedSurface(
                id: UUID(), scope: .window, displayId: 1, windowId: 7, appName: "微信", bundleId: "com.tencent.xinWeChat", windowTitle: "林晓", isFocused: true, text: text,
                window: WindowSurface(pid: 9, frame: CGRect(x: 1, y: 2, width: 3, height: 4), zOrder: 0, visibleRegion: [], visibleFraction: 1, imageState: .unchanged),
                accessibility: .reused(AXSnapshot(nodes: nodes, elapsedMs: 4))
            )
        }
        let line = OCRLine(text: "一行 \"引号\" \\ \u{1F600}", confidence: 0.98, box: OCRBox(x: 0.1, y: 0.2, width: 0.3, height: 0.4))
        let time = Date(timeIntervalSince1970: 1_766_700_000.123)
        let batch = CaptureBatch(id: CaptureBatch.makeId(at: time), wallTime: time, monoTime: 42, trigger: CaptureTrigger(.appSwitch), idleSeconds: 1,
                                 surfaces: [surface(.fresh(OCRResult(lines: [line]))), surface(.skipped("excluded"))])
        let sealed = try await tools.seal(batch)
        let record = BatchRecord(try JSONDecoder().decode(NodeProtocol.Record.self, from: sealed.protobuf), ingestMs: 0)
        #expect(record.id == batch.id.uuidString && record.trigger == "appSwitch" && abs(record.time.timeIntervalSince(time)) < 0.0005)
        for (seen, sent) in zip(record.surfaces, batch.surfaces.map(SurfaceRecord.init)) {
            #expect((seen.observationId, seen.windowId, seen.app, seen.bundleId, seen.title) == (sent.observationId, sent.windowId, sent.app, sent.bundleId, sent.title))
            #expect((seen.ocrState, seen.ocrLines, seen.axState, seen.focused) == (sent.ocrState, sent.ocrLines, sent.axState, sent.focused))
            #expect(seen.axNodes.map { "\($0)" } == sent.axNodes.map { "\($0)" })
        }

        // 消息里没有的内容不会悄悄丢掉。
        let failed = CaptureBatch(id: UUID(), wallTime: time, monoTime: 43, trigger: CaptureTrigger(.timer), surfaces: [surface(.failed)])
        await #expect(throws: SUTError.self) { _ = try await tools.seal(failed) }

        #expect(try await tools.redact(["一", "二"]).texts == ["一", "二"])
        let jpeg = Data((0..<100_000).map { UInt8(truncatingIfNeeded: $0) })
        #expect(try await tools.recognize(jpeg: jpeg).text == NodeProbeSupport.digest(jpeg))
        await tools.close()
    }
}

// MARK: - 评测的其余部分

@Suite("Node process: resources and stress experiments")
struct NodeProcessMeasurementTests {
    @Test("a stage measured on the node reads that process and nothing of the evaluation's")
    func reading() async throws {
        let pid = try SUTInterfaceTests.busyProcess()
        defer { kill(pid, SIGKILL) }
        let meter = ResourceMeter("perception", node: pid)
        // 评测自己这时也占着内存与 CPU。
        let ballast = Data(repeating: 1, count: 64 << 20)
        try await Task.sleep(for: .milliseconds(500))
        let stage = meter.stop()
        #expect(ballast.count > 0 && stage.cpuSeconds > 0.2)
        #expect(stage.peakFootprintMB > 0 && stage.peakFootprintMB < 32, "\(stage.peakFootprintMB) MB is not that of a tiny program")
        #expect(stage.childCpuSeconds == 0 && stage.gpuSeconds == nil)
    }

    @Test("a run takes the perception stage's resources from the node and says so",
          .enabled(if: NodeProbeSupport.binary != nil && HubTestSupport.goAvailable, "needs a built amai-node-probe (AMAI_NODE_PROBE_BIN) and go"))
    func run() async throws {
        var driver = HubDriver(binary: try HubTestSupport.build(tags: ["amai_testcontrol"]))
        driver.node = try NodeProbeSupport.fake()
        let work = HubTestSupport.temporary("node-process")
        defer { try? FileManager.default.removeItem(at: work) }
        var options = RunOptions()
        options.driver = driver
        let run = try await ScenarioRunner.run(ScenarioTests.tiny(), datasetId: "tiny", options: options, work: work)
        await run.sut.destroyStore()
        let stage = try #require(run.resources.first { $0.stage == "perception+bridge+store" })
        #expect(stage.cpuSeconds > 0 && stage.gpuSeconds == nil && stage.childCpuSeconds == 0 && stage.hub != nil)
        // 假的 Node 给出的批次 Hub 不收：写进说明，而不是当作一次正常的运行。
        #expect(run.notes.contains { $0.contains("入库失败 \(run.trace.windowStats.batches)") })

        var bench = ReferenceBuilder.options()
        bench.driver = driver
        let ctx = EvalContext(runs: [run], options: bench)
        EfficiencyEvaluator.compute(ctx)
        let cpu = try #require(ctx.measurements.first { $0.metric == MetricCatalog.cpuSeconds.id && $0.variant == "阶段=perception+bridge+store" })
        #expect(cpu.conditions?.contains("感知在独立的 Node 进程") == true && cpu.note?.contains("经管道送来合成画面") == true)
        let client = try #require(ctx.measurements.first { $0.variant == "阶段=perception+bridge+store；进程=Client" })
        #expect(client.note?.hasPrefix("Node 进程") == true)
        let overview = try #require(ctx.measurements.first { $0.variant == "阶段=overview；进程=Client" })
        #expect(overview.note?.hasPrefix("评测进程自己") == true)
    }

    @Test("the stress experiments evaluate the same node, in their own process",
          .enabled(if: BenchExecutable.url != nil && HubTestSupport.goAvailable, "needs a built amai-bench and go"))
    func stress() async throws {
        var options = StressWorkerTests.options(), driver = HubDriver(binary: try HubTestSupport.build(tags: ["amai_testcontrol"]))
        driver.node = NodeProgram(binary: URL(fileURLWithPath: "/nonexistent/amai-node-probe"))
        options.driver = driver
        defer { options.cleanup() }
        let ctx = EvalContext(runs: [], options: options)
        await StressIsolation.run(ctx, worker: StressWorker(executable: try #require(BenchExecutable.url)))
        #expect(!ctx.errors.isEmpty && ctx.errors.allSatisfy { $0.contains("/nonexistent/amai-node-probe") }, "\(ctx.errors)")
    }
}
