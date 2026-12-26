import Foundation
import Testing

@testable import AmaiCore

/// L4 规则的应用名单：与 Hub、其他平台的 Node 读同一份向量（`src/proto/conformance/textrules/l4apps.json`）。
@Suite("L4 rules: password and key managers")
struct CloudProhibitionRulesTests {
    private struct Vectors: Decodable {
        struct Case: Decodable {
            let app_id: String
            let additional_apps: [String]?
            let l4: Bool
        }
        let version: String
        let apps: [String]
        let cases: [Case]
    }

    private static func vectors() throws -> Vectors {
        // Tests/AmaiCoreTests/<这个文件> → src/node/macos → 仓库根目录。
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { root.deleteLastPathComponent() }
        return try JSONDecoder().decode(
            Vectors.self, from: Data(contentsOf: root.appendingPathComponent("src/proto/conformance/textrules/l4apps.json")))
    }

    @Test("the version and the app list are the shared ones")
    func sharedList() throws {
        let vectors = try Self.vectors()
        #expect(RuleCloudProhibitionDetector().version == vectors.version)
        #expect(RuleCloudProhibitionDetector.localOnlyApps == vectors.apps)
    }

    @Test("every shared case gets the shared verdict")
    func sharedCases() throws {
        let cases = try Self.vectors().cases
        #expect(cases.count >= 30)
        for item in cases {
            let detector = RuleCloudProhibitionDetector(additionalApps: item.additional_apps ?? [])
            let context = PrivacyContext(bundleId: item.app_id.isEmpty ? nil : item.app_id)
            #expect(detector.isCloudProhibited(text: "plain text", in: context) == item.l4, "\(item.app_id) \(item.additional_apps ?? [])")
        }
        // 文字部分不看应用。
        #expect(RuleCloudProhibitionDetector().isCloudProhibited(text: "密码：hunter2", in: PrivacyContext(bundleId: "com.apple.Terminal")))
    }
}
