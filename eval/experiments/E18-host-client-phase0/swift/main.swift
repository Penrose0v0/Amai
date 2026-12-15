// E18 参考输出生成器：从标准输入逐行读 JSON 字符串，输出现有 Swift 实现（AmaiCore）的结果（JSON Lines）。
// 用 swiftc 直接编译 Sources/AmaiCore 的副本，不改动也不链接正式包。见 ../build-swift.sh。
import Foundation

let mode = CommandLine.arguments.dropFirst().first ?? ""
let encoder = JSONEncoder()
encoder.outputFormatting = [.withoutEscapingSlashes]
let detector = RuleCloudProhibitionDetector()
var out = FileHandle.standardOutput
while let line = readLine(strippingNewline: true) {
    guard let data = line.data(using: .utf8), let text = try? JSONDecoder().decode(String.self, from: data) else {
        print("null"); continue
    }
    switch mode {
    case "terms":
        struct R: Encodable { let index: [String]; let phrases: [[String]]; let query: [String] }
        let r = R(index: SearchTerms.indexTerms(text), phrases: SearchTerms.queryPhrases(text), query: SearchTerms.queryTerms(text))
        print(String(data: try! encoder.encode(r), encoding: .utf8)!)
    case "redact":
        struct R: Encodable { let text: String; let count: Int; let l4: Bool; let mask: [Int] }
        let (t, c) = SecretRedactor.redact(text)
        // L4 检测与 Bridge 一致：对脱敏后的文字做。
        let l4 = detector.isCloudProhibited(text: t, in: PrivacyContext())
        let lines = text.components(separatedBy: "\n")
        let mask = SecretRedactor.linesToMask(lines).sorted()
        print(String(data: try! encoder.encode(R(text: t, count: c, l4: l4, mask: mask)), encoding: .utf8)!)
    default:
        FileHandle.standardError.write("usage: e18ref terms|redact < inputs.jsonl\n".data(using: .utf8)!); exit(2)
    }
}
