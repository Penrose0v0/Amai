import AmaiCore
import AmaiPrivacyEval
import Foundation
import Testing
@testable import AmaiBenchmark

// 被测系统接口自身的测试：接口上的值都能序列化；评测只靠接口就能跑完一个场景并得到与参照相同的结果；
// 接口的值类型与产品类型的对应没有走样。

/// 把每个入参与返回值都做一次 JSON 往返再转交给另一个被测系统：模拟"值要经过线上格式"的第二个驱动。
/// 它不提供事后补做识别（那一步只有进程内驱动能做）。
private struct RoundTripDriver: SUTDriver {
    let name = "round-trip"
    let inner: InProcessDriver

    func createStore(_ spec: SUTStoreSpec) async throws -> any SystemUnderTest {
        RoundTripSUT(inner: try await inner.createStore(try wire(spec)))
    }
}

/// 值经过线上格式再回来。
private func wire<T: Codable>(_ value: T) throws -> T {
    // 包在数组里：顶层是 nil 的可选值也能编码。
    try JSONDecoder().decode([T].self, from: JSONEncoder().encode([value]))[0]
}

private struct RoundTripSUT: SystemUnderTest {
    let inner: any SystemUnderTest

    func destroyStore() async { await inner.destroyStore() }

    // 批次是感知层的输出契约，线上格式是阶段 1 的工作项 1.4：这里原样转交。
    func submitBatch(_ batch: CaptureBatch, path: SUTIngestPath) async throws -> SUTIngestReceipt {
        try wire(try await inner.submitBatch(batch, path: try wire(path)))
    }

    func waitIngestIdle() async { await inner.waitIngestIdle() }
    func ingestStatistics() async -> SUTIngestStatistics { (try? wire(await inner.ingestStatistics())) ?? SUTIngestStatistics() }

    func observation(id: String, as principal: SUTPrincipal) async throws -> SUTObservation? {
        try wire(try await inner.observation(id: id, as: try wire(principal)))
    }

    func overview(_ request: SUTOverviewRequest, as principal: SUTPrincipal) async throws -> SUTOverview {
        try wire(try await inner.overview(try wire(request), as: try wire(principal)))
    }

    func searchObservations(_ query: SUTObservationQuery, as principal: SUTPrincipal) async throws -> SUTSearchResult {
        try wire(try await inner.searchObservations(try wire(query), as: try wire(principal)))
    }

    func generationDefaults() async -> SUTGenerationDefaults {
        let value = await inner.generationDefaults()
        return (try? wire(value)) ?? value
    }

    func planGeneration(_ request: SUTGenerationPlanRequest) async throws -> SUTGenerationWindow? {
        try wire(try await inner.planGeneration(try wire(request)))
    }

    func enableReadClassification(engine: GenerationEngine) async throws -> Bool {
        try await inner.enableReadClassification(engine: try wire(engine))
    }

    func runGeneration(_ request: SUTGenerationRequest) async -> SUTGenerationRecord {
        guard let request = try? wire(request) else { return SUTGenerationRecord() }
        let record = await inner.runGeneration(request)
        return (try? wire(record)) ?? record
    }

    func releaseEngine(_ engine: GenerationEngine) async { await inner.releaseEngine(engine) }

    func searchActivities(_ query: SUTActivityQuery, as principal: SUTPrincipal) async throws -> [SUTActivity] {
        try wire(try await inner.searchActivities(try wire(query), as: try wire(principal)))
    }

    func searchMemories(_ query: SUTMemoryQuery, as principal: SUTPrincipal) async throws -> [SUTMemory] {
        try wire(try await inner.searchMemories(try wire(query), as: try wire(principal)))
    }

    func people(as principal: SUTPrincipal) async throws -> [SUTPerson] { try wire(try await inner.people(as: try wire(principal))) }

    func memories(ofPerson id: String, as principal: SUTPrincipal) async throws -> [SUTMemory]? {
        try wire(try await inner.memories(ofPerson: id, as: try wire(principal)))
    }

    func evidence(of source: SUTDerivedRef, as principal: SUTPrincipal) async throws -> [SUTEvidenceLink]? {
        try wire(try await inner.evidence(of: try wire(source), as: try wire(principal)))
    }

    func blockEvidence(id: Int64, as principal: SUTPrincipal) async throws -> SUTBlockEvidence? {
        try wire(try await inner.blockEvidence(id: id, as: try wire(principal)))
    }

    func toolCallTranscript() async -> [ToolCallRecord] {
        let calls = await inner.toolCallTranscript()
        return (try? wire(calls)) ?? calls
    }

    func classificationStatistics() async throws -> [SUTClassificationGroup] { try wire(try await inner.classificationStatistics()) }

    func ask(_ request: SUTAskRequest) async throws -> SUTAnswer { try wire(try await inner.ask(try wire(request))) }
    func releaseAssistant(model: QAOptions.Model) async { await inner.releaseAssistant(model: model) }

    func authorizeCloudEngine(_ name: String) async throws { try await inner.authorizeCloudEngine(name) }
    func syncAssistantDefaultGrants() async throws { try await inner.syncAssistantDefaultGrants() }

    func setGrant(principal: SUTPrincipal, scope: SUTScope, maxLevel: SUTPrivacyLevel, sensitiveConfirmed: Bool) async throws {
        try await inner.setGrant(principal: try wire(principal), scope: try wire(scope), maxLevel: maxLevel, sensitiveConfirmed: sensitiveConfirmed)
    }

    func setContextPrivacy(observationId: String, field: String, level: SUTPrivacyLevel?) async throws {
        try await inner.setContextPrivacy(observationId: observationId, field: field, level: level)
    }

    func setBlockPrivacy(ids: [Int64], level: SUTPrivacyLevel?) async throws { try await inner.setBlockPrivacy(ids: ids, level: level) }
    func placeActivity(_ activity: SUTActivityPlacement) async throws { try await inner.placeActivity(try wire(activity)) }
    func placeMemory(_ memory: SUTMemoryPlacement) async throws { try await inner.placeMemory(try wire(memory)) }

    func classifierIdentifier(_ request: SUTClassificationDrainRequest) async -> String? {
        guard let request = try? wire(request) else { return nil }
        return await inner.classifierIdentifier(request)
    }

    func drainClassificationQueue(_ request: SUTClassificationDrainRequest) async throws -> SUTClassificationDrainReport {
        try wire(try await inner.drainClassificationQueue(try wire(request)))
    }

    func storeStatistics() async throws -> SUTStoreStatistics { try wire(try await inner.storeStatistics()) }
    func storeDirectoryBytes() async -> Int64 { await inner.storeDirectoryBytes() }
    func storeContains(_ needles: [Data]) async -> [Bool] { await inner.storeContains(needles) }
    func hostProcessIdentifiers() async -> [Int32] { await inner.hostProcessIdentifiers() }
    func resourceReading() async -> SUTResourceReading? { await inner.resourceReading() }
}

@Suite("System-under-test interface", .serialized)
struct SUTInterfaceTests {
    @Test("a scenario driven only through the interface, with every value crossing a JSON boundary, still equals the reference")
    func roundTrip() async throws {
        // 与参照测试的第一段完全相同的运行（按构造入库、脚本化的记忆生成与问答、十五个评价项、访问矩阵），
        // 只是驱动换成"每个值都经过 JSON 往返"的那一个：接口上只要有一个字段没有进入可序列化的值、或往返后变了，这里就对不上。
        let text = try await ReferenceBuilder.tinyDirect(wrap: { RoundTripDriver(inner: $0) })
        try HarnessReferenceTests.expectEqual("tiny-direct", text)
    }

    @Test("the interface's principals and levels name the same things as the store's")
    func mapping() throws {
        let pairs: [(SUTPrincipal, AccessPrincipal)] = [
            (.owner, .owner), (.assistant, .assistant), (.onDevice("amai-bench"), .onDevice("amai-bench")),
            (.cloudEngine("claude-code"), .cloudEngine("claude-code")), (.external("mcp:x"), .external("mcp:x")),
        ]
        for (dto, product) in pairs {
            #expect(InProcessSUT.principal(dto) == product)
            // 越权案例的说明里写的是这个标识：两边必须逐字相同。
            #expect(dto.identifier == product.identifier)
        }
        #expect(InProcessSUT.scope(.observation) == .observation && InProcessSUT.scope(.activity) == .activity && InProcessSUT.scope(.memory("work")) == .memory("work"))
        for level in PrivacyLevel.allCases { #expect(try InProcessSUT.level(level.rawValue) == level) }
        #expect(try InProcessSUT.level(nil) == nil)
        #expect(SUTLevel.l0 == PrivacyLevel.shareable.rawValue && SUTLevel.l4 == PrivacyLevel.cloudProhibited.rawValue)
        #expect(throws: SUTError.self) { try InProcessSUT.level(9) }
    }

    @Test("the privacy classification run through the interface scores the same items as the direct E11 driver")
    func privacyClassification() async throws {
        // 对照：AmaiPrivacyEval 里直接构造 Bridge、数据库与批处理驱动的那一份（改造之前评测调用的就是它）。
        let direct = try await PrivacyClassifierEvaluation.run(classifier: RuleBaselinePrivacyClassifier())
        var driver = InProcessDriver()
        driver.classifierOverride = { RuleBaselinePrivacyClassifier() }
        let sut = try await driver.createStore(SUTStoreSpec(directory: nil, ingestOrigin: "e11"))
        let request = SUTClassificationDrainRequest(classifierModel: "rule")
        #expect(await sut.classifierIdentifier(request) == "rule-baseline-1")
        let viaInterface = try await PrivacyClassRun.run(EmbeddedPrivacyDatasets.privacyClassDev(), sut: sut, request: request)
        func describe(_ items: [PrivacyClassifierEvaluation.Item]) -> [String] {
            items.map { "\($0.kind.rawValue)|\($0.scenario)|\($0.gold)|\($0.predicted.map(String.init) ?? "-")|\($0.window)|\($0.text)" }
        }
        #expect(!direct.items.isEmpty && direct.items.contains { $0.predicted != nil })
        #expect(describe(viaInterface.items) == describe(direct.items))
        #expect(viaInterface.failedBatches == direct.failedBatches)
        // 计分函数是同一个：三项指标的分子分母相同。
        let a = PrivacyClassifierEvaluation.metrics(direct.items), b = PrivacyClassifierEvaluation.metrics(viaInterface.items)
        #expect(a.n == b.n && a.covered == b.covered && a.exact == b.exact && a.under == b.under && a.criticalUnder == b.criticalUnder && a.confusion == b.confusion)
    }
}
