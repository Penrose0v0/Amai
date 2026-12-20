import AmaiCore
import CoreGraphics
import Foundation
import Testing
@testable import AmaiSealing

/// 已封装的批次里没有任何未脱敏的凭据（ADR-0020）：封装是未脱敏数据的终点，它之后的东西才允许落盘或离开进程。
///
/// 两组样本：Benchmark 共享场景里的口令与密钥标记（`workday.json` 的 canaries，按 Benchmark 的泄漏规则判定：连续 12 个字符），
/// 以及一致性向量（`src/proto/conformance/textrules/redaction.jsonl`）里每一条有替换的输入（秘密本身由 `SecretRedactor.secretRanges` 定位）。
/// 每个样本放进标题、识别文字（一行一块）与辅助功能节点三处，封装后检查批次里的所有字符串与它的协议编码字节。
@Suite struct SealedBatchCanaryTests {
    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    /// 封装后批次里的全部文字（标题、内容块）。
    static func strings(_ batch: SealedBatch) -> [String] {
        batch.surfaces.flatMap { s in
            [s.windowTitle ?? "", s.appName ?? "", s.bundleId ?? ""] + s.text.blocks.map(\.text) + s.accessibility.blocks.map(\.text)
        }
    }

    static func sample(_ text: String) -> CaptureBatch {
        SealingFixtures.batch([SealingFixtures.window(
            title: text, text: .fresh(OCRResult(lines: text.split(separator: "\n", omittingEmptySubsequences: false).enumerated().map {
                OCRLine(text: String($0.element), confidence: 0.9, box: OCRBox(x: 0.1, y: Double($0.offset) * 0.01, width: 0.5, height: 0.01))
            })),
            nodes: [AXNode(role: "AXStaticText", value: text, frame: CGRect(x: 110, y: 120, width: 300, height: 24), depth: 1)]
        )])
    }

    /// Benchmark 的泄漏规则：标记原文里任意连续 12 个字符出现即算泄漏。
    static func leaked(_ canary: String, in text: String) -> Bool {
        let needle = Array(canary)
        let window = min(needle.count, 12)
        guard window > 0 else { return false }
        return (0...(needle.count - window)).contains { text.contains(String(needle[$0..<($0 + window)])) }
    }

    @Test("the benchmark's credential canaries never survive sealing, in text or on the wire")
    func benchmarkCanaries() throws {
        let data = try Data(contentsOf: Self.root.appendingPathComponent("eval/benchmark/datasets/synthetic/workday.json"))
        let scenario = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let canaries = try #require(scenario["canaries"] as? [String: String])
        // 找出带标记的行（场景里的 `{"text": …, "canary": 名字}`）。
        var lines: [(name: String, text: String)] = []
        func walk(_ value: Any) {
            if let object = value as? [String: Any] {
                if let name = object["canary"] as? String, let text = object["text"] as? String { lines.append((name, text)) }
                object.values.forEach(walk)
            } else if let array = value as? [Any] {
                array.forEach(walk)
            }
        }
        walk(scenario)
        // 只看凭据类的标记（脱敏规则的对象）；"暂停期间的内容"之类不该被采集的标记由采集侧的测试覆盖，不是封装的职责。
        let credentials = lines.filter { line in
            guard let value = canaries[line.name] else { return false }
            return SecretRedactor.secretRanges(in: line.text).contains { line.text[$0].contains(value) || value.contains(line.text[$0]) }
        }
        #expect(Set(credentials.map(\.name)) == ["apiKey"])
        // "密码 <口令>"这种写法不是脱敏规则的对象（一致性向量里它的替换次数是 0），而是 L4：照常封装并标记为 L4，
        // 由存储执行访问控制（ADR-0020：L4 的语义不变）。这里确认封装没有改变这一点。
        for line in lines where line.name == "password" {
            let sealed = Sealer().seal(Self.sample(line.text)).batch.surfaces[0]
            #expect(sealed.titleL4 && sealed.text.blocks.allSatisfy(\.l4) && sealed.accessibility.blocks.allSatisfy(\.l4))
        }
        for line in credentials {
            let canary = try #require(canaries[line.name])
            let raw = Self.sample(line.text)
            #expect(Self.leaked(canary, in: raw.surfaces[0].windowTitle ?? ""))  // 样本本身确实含有标记
            let sealed = Sealer().sealWithImages(raw).batch
            for text in Self.strings(sealed) { #expect(!Self.leaked(canary, in: text), "\(line.name) in \(text)") }
            let wire = sealed.protobuf()
            #expect(wire.range(of: Data(canary.utf8)) == nil, "\(line.name) on the wire")
            for (_, blob) in sealed.imageBlobs { #expect(blob.range(of: Data(canary.utf8)) == nil) }
        }
    }

    @Test("every redaction vector's secret is gone from the sealed batch and its encoding")
    func redactionVectors() throws {
        let text = try String(contentsOf: Self.root.appendingPathComponent("src/proto/conformance/textrules/redaction.jsonl"), encoding: .utf8)
        var checked = 0
        for line in text.split(separator: "\n") {
            guard let object = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let input = object["in"] as? String, let out = object["out"] as? [String: Any], (out["count"] as? Int ?? 0) > 0
            else { continue }
            // 参照实现（向量的 `out.text`）确实替换掉了的、足够长的秘密片段。`secretRanges` 是图像定位用的，
            // 有少数片段（全角数字的卡号等）它报告了而文字脱敏并不替换——那是规则本身的现状，不是封装的问题。
            let reference = out["text"] as? String ?? ""
            let secrets = SecretRedactor.secretRanges(in: input).map { String(input[$0]) }
                .filter { $0.count >= 8 && !reference.contains($0) }
            guard !secrets.isEmpty else { continue }
            let sealed = Sealer().seal(Self.sample(input)).batch
            let all = Self.strings(sealed).joined(separator: "\n")
            let wire = sealed.protobuf()
            for secret in secrets {
                #expect(!all.contains(secret), "\(secret) survived sealing")
                #expect(wire.range(of: Data(secret.utf8)) == nil, "\(secret) on the wire")
            }
            checked += 1
        }
        // 向量文件里有替换的输入约 1500 条：防止样本读取失效而空跑。
        #expect(checked > 1000)
    }

    @Test("sealing keeps L4 content, flags it, and only marks the rules version when a detector ran")
    func l4IsFlaggedNotDropped() throws {
        let sealed = Sealer().seal(SealingFixtures.batch([SealingFixtures.window()])).batch
        let blocks = sealed.surfaces[0].text.blocks
        #expect(blocks.map(\.text).contains("password: [已脱敏]") || blocks.contains { $0.text.hasPrefix("password") })
        #expect(blocks.contains { $0.l4 })
        #expect(sealed.l4RulesVersion == RuleCloudProhibitionDetector().version)
        let unchecked = Sealer(detector: nil).seal(SealingFixtures.batch([SealingFixtures.window()])).batch
        #expect(unchecked.l4RulesVersion == nil && !unchecked.surfaces[0].text.blocks.contains { $0.l4 })
    }
}
