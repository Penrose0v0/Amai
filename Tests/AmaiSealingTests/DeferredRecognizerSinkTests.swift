import AmaiCore
import CoreGraphics
import Foundation
import Testing
@testable import AmaiSealing

/// 事后识别在设备侧（1.6）：它与存储之间只经 `RecognitionCompletionSink`，交出去的补写都已封装。全部是替身，不涉及主数据库。
@Suite struct DeferredRecognizerSinkTests {
    actor FakeSink: RecognitionCompletionSink {
        var tasks: [DeferredRecognitionTask]
        private(set) var completions: [RecognitionCompletion] = []
        private(set) var images: [(SealedImage, String)] = []
        private(set) var postponed: [String] = []

        init(tasks: [DeferredRecognitionTask]) { self.tasks = tasks }

        func pendingRecognitions(now: Date, limit: Int) async throws -> [DeferredRecognitionTask] {
            defer { tasks = [] }
            return tasks
        }

        func postponeRecognition(observationId: String, attempts: Int, retryAfter: Date) async throws { postponed.append(observationId) }

        func complete(_ completions: [RecognitionCompletion]) async throws -> DeferredCompletionOutcome {
            self.completions += completions
            var outcome = DeferredCompletionOutcome()
            outcome.completed = completions.count
            return outcome
        }

        func attachImage(_ image: SealedImage, to observationId: String) async throws -> ImageIngestOutcome {
            images.append((image, observationId))
            if case .withheld(let reason) = image { return .withheld(reason) }
            return .stored
        }
    }

    struct Frames: PerceptionReading {
        func events(after: Date, until: Date) async throws -> [PerceptionEvent] { [] }
        func frame(payloadRef: String, frameIndex: Int, maxHeight: Int) async -> FrameAvailability {
            payloadRef == "gone.mp4" ? .expired : .available(SealingFixtures.picture(width: 1280, height: 800))
        }
    }

    struct Recognizer: TextRecognizer {
        func recognize(jpeg: Data) async throws -> OCRResult { SealingFixtures.windowText }
    }

    static func task(_ id: String, rawRef: String, targets: [String]) -> DeferredRecognitionTask {
        DeferredRecognitionTask(
            observationId: id, wallTime: Date(timeIntervalSince1970: 1_792_378_800), reason: "deferred", rawRef: rawRef,
            region: OCRBox(x: 0.1, y: 0.1, width: 0.4, height: 0.4), visibleParts: [], coverage: CGRect(x: 128, y: 80, width: 512, height: 320),
            frame: CGRect(x: 128, y: 80, width: 512, height: 320), attempts: 0,
            targets: targets.map { .init(observationId: $0, wallTime: Date(timeIntervalSince1970: 1_792_378_800), context: PrivacyContext(appName: "Terminal")) }
        )
    }

    @Test("recognized text reaches the sink sealed, with the rules version; images are sealed once and attached to every target")
    func sealedCompletions() async throws {
        let sink = FakeSink(tasks: [Self.task("a", rawRef: "seg.mp4#1", targets: ["a", "b"]), Self.task("c", rawRef: "gone.mp4#2", targets: ["c"])])
        var options = DeferredRecognizer.Options()
        options.dutyCycle = 1
        let recognizer = DeferredRecognizer(
            dependencies: .init(reader: Frames(), ocr: Recognizer(), sink: sink, sealer: Sealer(), storesImages: true), options: options
        )
        let report = await recognizer.runOnce()
        #expect(report.recognized == 1 && report.expired == 1 && report.completed == 3 && report.imagesStored == 2)
        let completions = await sink.completions
        #expect(completions.map(\.surfaceId) == ["a", "b", "c"])
        for completion in completions.prefix(2) {
            #expect(completion.text.state == .fresh && completion.l4RulesVersion == RuleCloudProhibitionDetector().version)
            #expect(!completion.text.blocks.contains { $0.text.contains(SealingFixtures.secret) })
            #expect(completion.text.blocks.contains { $0.l4 })
        }
        #expect(completions[2].text == SealedText(state: .failed, reason: "frame-expired"))
        let images = await sink.images
        #expect(images.map(\.1) == ["a", "b"])
        guard case .encoded(let first) = images[0].0, case .encoded(let second) = images[1].0 else {
            Issue.record("expected encoded images")
            return
        }
        #expect(first == second && first.redactionState == .masked)
    }
}
