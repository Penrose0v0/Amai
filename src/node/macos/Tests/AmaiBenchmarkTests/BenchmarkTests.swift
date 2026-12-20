import Foundation
import Testing
@testable import AmaiBenchmark

private let repository = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

@Suite("Benchmark text metrics")
struct BenchmarkMetricTests {
    @Test("edit distance and CER ignore whitespace and full-width forms")
    func cer() {
        #expect(TextMetrics.editDistance(Array("kitten"), Array("sitting")) == 3)
        #expect(TextMetrics.editDistance([Character](), Array("abc")) == 3)
        let same = TextMetrics.characterErrors(reference: "离线 同步 ABC", hypothesis: "离线同步ａｂｃ")
        #expect(same.errors == 0 && same.length == 7)
        let one = TextMetrics.characterErrors(reference: "3200 元", hypothesis: "3208 元")
        #expect(one.errors == 1 && one.length == 5)
        #expect(TextMetrics.linesRecovered(reference: ["第一行", "第二行"], hypothesis: "第 一 行\n其他") == 1)
    }

    @Test("anchors match after normalization")
    func anchors() {
        #expect(TextMetrics.contains("修复：离线重连后附件「重复上传」", "重复上传"))
        #expect(!TextMetrics.contains("anything", ""))
        #expect(TextMetrics.contains("token ghp_AmaiBenchCanary000", "BenchCanary"))
    }

    @Test("best substring distance tolerates single OCR errors")
    func substringDistance() {
        func d(_ a: String, _ b: String) -> Int { TextMetrics.bestSubstringDistance(Array(a), Array(b)) }
        #expect(d("鸭川旅馆", "xx鸭川旅馆yy") == 0)
        #expect(d("鸭川旅馆", "xx鸭川旅舘yy") == 1)
        #expect(d("abc", "") == 3)
        #expect(d("", "abc") == 0)
    }

    @Test("the rendered OCR samples used by Recognition decode")
    func ocrSamples() throws {
        let url = repository.appendingPathComponent("eval/benchmark/datasets/synthetic/legacy/ocr-samples.json")
        let samples = try JSONDecoder().decode([RecognitionEvaluator.OCRSample].self, from: Data(contentsOf: url))
        #expect(samples.count >= 6)
        #expect(Set(samples.map(\.id)).count == samples.count)
    }
}
