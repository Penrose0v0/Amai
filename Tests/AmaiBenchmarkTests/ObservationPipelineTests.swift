import AmaiBenchmark
import AmaiBridge
import AmaiCore
import AmaiPerception
import AmaiStore
import Foundation
import Testing

/// 管线测试：真实的原始缓冲（HEVC 分段 + 事件索引）→ 读取器 → Apple Vision 文字识别 → Bridge → 主数据库 → 检索。
/// 整条链路上没有任何模型：这是"感知数据的持久化不依赖理解能力"的端到端验证。画面全部是合成的。
@Suite struct ObservationPipelineTests {
    static let utc = TimeZone(identifier: "UTC")!
    /// 2026-10-19T03:00:00Z
    static let start = Date(timeIntervalSince1970: 1_792_378_800)
    static let secret = "sk-ant-api03-AbCdEfGhIjKlMnOpQrStUvWxYz0123456789abcd"

    struct FixedClock: AmaiClock {
        let date: Date
        func now() -> Date { date }
        func monotonicNanoseconds() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
    }

    struct Pipeline {
        let root: URL
        let spool: RawSpool
        let frames: FrameStore
        let database: AmaiDatabase
        let feeder: LegacySpoolFeeder

        init(screens: Int) throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("amai-pipeline-\(UUID().uuidString)", isDirectory: true)
            let raw = root.appendingPathComponent("raw", isDirectory: true)
            spool = try RawSpool(root: raw, limits: .default, timeZone: ObservationPipelineTests.utc)
            frames = FrameStore(root: raw, timeZone: ObservationPipelineTests.utc)
            database = try AmaiDatabase(directory: root.appendingPathComponent("store", isDirectory: true))
            var options = LegacySpoolFeeder.Options()
            options.dutyCycle = 1
            options.maxRecognitionsPerRun = max(40, screens)
            feeder = LegacySpoolFeeder(
                dependencies: .init(
                    reader: SpoolReader(spool: spool, timeZone: ObservationPipelineTests.utc),
                    ocr: VisionTextRecognizer(),
                    bridge: ObservationBridge(store: database, origin: LegacySpoolFeeder.origin),
                    store: database,
                    clock: FixedClock(date: ObservationPipelineTests.start.addingTimeInterval(Double(screens) * 10 + 600))
                ),
                options: options
            )
        }

        /// 像采集器那样写入一帧：画面进视频分段，事件进索引。返回事件 id。
        @discardableResult
        func capture(_ spec: ScreenSpec, index: Int, duplicateOf: UUID? = nil) async throws -> UUID {
            let date = ObservationPipelineTests.start.addingTimeInterval(Double(index) * 10)
            let ref = try await frames.append(SyntheticScreen.render(spec), displayId: 1, at: date)
            let event = PerceptionEvent(
                wallTime: date, monoTime: UInt64(index + 1) * 10_000_000_000, source: .screen, kind: .screenFrame,
                payloadRef: ref.segment,
                metadata: PerceptionMetadata(
                    app: spec.app, bundleId: "com.example.\(spec.app.lowercased())", displayId: 1, idleSeconds: 2,
                    duplicateOf: duplicateOf, frameIndex: ref.frameIndex
                )
            )
            try await spool.append(event, payload: nil)
            return event.id
        }
    }

    @Test func screenTextReachesTheStoreWithoutAnyModel() async throws {
        let pipeline = try Pipeline(screens: 3)
        defer { try? FileManager.default.removeItem(at: pipeline.root) }
        let booking = ScreenSpec(app: "Safari", lines: [
            "Hotel booking confirmation",
            "酒店预订确认：东京站前酒店 3 晚",
            "截止日期 11 月 30 日",
            "export ANTHROPIC_API_KEY=\(Self.secret)",
        ], fontSize: 22)
        let notes = ScreenSpec(app: "Notes", lines: ["ミーティングで進捗を報告した", "Refactor plan review on Friday"], fontSize: 22)
        let first = try await pipeline.capture(booking, index: 0)
        try await pipeline.capture(booking, index: 1, duplicateOf: first)
        try await pipeline.capture(notes, index: 2)
        await pipeline.frames.finishSegment()

        let report = await pipeline.feeder.runOnce()
        #expect(report.batches == 3)
        #expect(report.recognized == 2)
        #expect(report.reused == 1)

        func search(_ keywords: String) async throws -> [ObservationHit] {
            var query = ObservationQuery()
            query.keywords = keywords
            return try await pipeline.database.searchObservations(query, as: .owner)
        }
        let hotel = try #require(try await search("东京站前酒店").first)
        #expect(hotel.appName == "Safari")
        #expect(hotel.count == 2)
        #expect(try await search("截止日期").count == 1)
        #expect(try await search("booking confirmation").count == 1)
        #expect(try await search("ミーティング").first?.appName == "Notes")
        #expect(try await search("refactor").first?.appName == "Notes")

        // 屏幕上的密钥经识别后被脱敏；数据库文件里找不到它。
        let detail = try #require(try await pipeline.database.observation(id: first.uuidString, as: .owner))
        #expect(detail.text?.contains(SecretRedactor.placeholder) == true)
        #expect(detail.redactionCount >= 1)
        #expect(detail.blocks.count >= 4)
        #expect(detail.blocks.allSatisfy { $0.box != nil })
        let storeDirectory = pipeline.root.appendingPathComponent("store")
        for url in try FileManager.default.contentsOfDirectory(at: storeDirectory, includingPropertiesForKeys: nil) {
            #expect(try Data(contentsOf: url).range(of: Data(Self.secret.utf8)) == nil, "secret found in \(url.lastPathComponent)")
        }

        // 删除这段时间：原始缓冲与主数据库各自删除，之后的一轮不会把数据写回来。
        try await pipeline.spool.erase(from: Self.start.addingTimeInterval(-1), to: Self.start.addingTimeInterval(15))
        await pipeline.feeder.forget()
        let erased = try await pipeline.database.erase(from: Self.start.addingTimeInterval(-1), to: Self.start.addingTimeInterval(15))
        #expect(erased.observations == 2)
        await pipeline.feeder.runOnce()
        #expect(try await search("东京站前酒店").isEmpty)
        #expect(try await search("ミーティング").count == 1)
    }

    /// 性能测量（不在常规测试里运行）：`AMAI_PERF=1 swift test --filter observationPipelineCost`。
    /// 用文字密集的合成画面测每帧的识别耗时、入库耗时与每条记录占用的空间。
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AMAI_PERF"] == "1"))
    func observationPipelineCost() async throws {
        let count = 40
        let pipeline = try Pipeline(screens: count)
        defer { try? FileManager.default.removeItem(at: pipeline.root) }
        let vocabulary = [
            "func captureFrame(displayId: UInt32) async throws -> CGImage", "感知数据独立于理解：采集、脱敏、存储不依赖任何模型",
            "ミーティングの議事録を共有しました。来週の締め切りは金曜日です", "SELECT rowid FROM text_fts WHERE text_fts MATCH ?",
            "酒店预订确认：东京站前酒店 3 晚，截止日期 11 月 30 日", "refactor-plan.md — P1 主数据库与 Bridge 骨架",
            "The observation store keeps every capture event and deduplicates content", "预算评审会议纪要：下季度的三项重点",
        ]
        var previous: UUID?
        for i in 0..<count {
            // 一半的画面与上一帧相同（真实使用里约 58% 的画面是重复的）。
            let unique = i / 2
            let lines = (0..<34).map { row in "\(unique * 37 + row) " + vocabulary[(unique + row) % vocabulary.count] }
            let spec = ScreenSpec(app: "Editor", lines: lines, theme: unique % 2 == 0 ? .light : .dark, fontSize: 14)
            let id = try await pipeline.capture(spec, index: i, duplicateOf: i % 2 == 1 ? previous : nil)
            previous = id
        }
        await pipeline.frames.finishSegment()

        let ocr = VisionTextRecognizer()
        let reader = SpoolReader(spool: pipeline.spool, timeZone: Self.utc)
        let events = try await reader.events(after: Self.start.addingTimeInterval(-1), until: Self.start.addingTimeInterval(10_000))
        var decodeMs: [Double] = []
        var ocrMs: [Double] = []
        var lineCounts: [Int] = []
        for event in events where event.metadata.duplicateOf == nil {
            var t = DispatchTime.now().uptimeNanoseconds
            guard case .available(let jpeg) = await reader.frame(for: event, maxHeight: 4320) else { continue }
            decodeMs.append(Double(DispatchTime.now().uptimeNanoseconds - t) / 1e6)
            t = DispatchTime.now().uptimeNanoseconds
            let result = try await ocr.recognize(jpeg: jpeg)
            ocrMs.append(Double(DispatchTime.now().uptimeNanoseconds - t) / 1e6)
            lineCounts.append(result.lines.count)
        }
        let started = DispatchTime.now().uptimeNanoseconds
        let report = await pipeline.feeder.runOnce()
        let totalMs = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e6
        let stats = try await pipeline.database.statistics()
        func percentile(_ values: [Double], _ p: Double) -> Double {
            let sorted = values.sorted()
            return sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * p))]
        }
        print("""
            [observation pipeline cost] frames=\(count) unique=\(report.recognized) reused=\(report.reused)
              decode ms p50=\(Int(percentile(decodeMs, 0.5))) p95=\(Int(percentile(decodeMs, 0.95)))
              ocr ms p50=\(Int(percentile(ocrMs, 0.5))) p95=\(Int(percentile(ocrMs, 0.95))) lines/frame=\(lineCounts.reduce(0, +) / max(1, lineCounts.count))
              feeder total ms=\(Int(totalMs)) (decode + ocr + redact + write for \(report.recognized) unique frames)
              contents=\(stats.contents) blocks=\(stats.blocks) block refs=\(stats.blockReferences) block bytes=\(stats.blockBytes)
              index bytes=\(stats.indexBytes ?? -1) file bytes=\(stats.fileBytes ?? -1) unclassified=\(stats.unclassifiedBlocks)
            """)
        #expect(report.batches == count)
    }
}
