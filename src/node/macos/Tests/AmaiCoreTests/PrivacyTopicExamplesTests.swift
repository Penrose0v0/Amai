import Foundation
import Testing
@testable import AmaiCore

/// 六个记忆主题的 L0–L3 例子：每个主题、每个等级、每种语言都有，且只到 L3。
@Suite("Privacy topic examples")
struct PrivacyTopicExamplesTests {
    @Test func everyTopicHasAnExampleForEverySemanticLevelInEveryLanguage() {
        #expect(PrivacyTopicExamples.topics == ["general", "work", "goals", "social", "health", "finance"])
        for topic in PrivacyTopicExamples.topics {
            for raw in PrivacyLevel.semanticLevels {
                let example = PrivacyTopicExamples.example(topic: topic, level: PrivacyLevel(rawValue: raw)!)
                #expect(example != nil, "\(topic) L\(raw)")
                for language in MemoryLanguage.allCases {
                    #expect(!(example?.text(language).isEmpty ?? true), "\(topic) L\(raw) \(language)")
                }
            }
            #expect(PrivacyTopicExamples.example(topic: topic, level: .cloudProhibited) == nil)
        }
        #expect(PrivacyTopicExamples.example(topic: "daily", level: .personal) == nil)
    }

    /// 界面里的等级说明与 Hub 的提示词用同一份例子：Hub（`src/hub/internal/privacy`、`src/hub/internal/memorygen`）与
    /// `src/hub/testdata/spec/privacy/strings.json` 的冻结向量逐字比较，这里把界面的表也对上同一份文件，两边就不会各改各的。
    @Test func theTableEqualsTheSharedSpecification() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("src/hub/testdata/spec/privacy/strings.json"))
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["topics"] as? [String] == PrivacyTopicExamples.topics)
        let examples = try #require(json["examples"] as? [String: [[String: String]]])
        #expect(Set(examples.keys) == Set(PrivacyTopicExamples.topics))
        for topic in PrivacyTopicExamples.topics {
            let spec = try #require(examples[topic])
            #expect(spec.count == PrivacyLevel.semanticLevels.count, "\(topic)")
            for (raw, expected) in zip(PrivacyLevel.semanticLevels, spec) {
                let example = PrivacyTopicExamples.example(topic: topic, level: PrivacyLevel(rawValue: raw)!)
                #expect(example?.zh == expected["zh"], "\(topic) L\(raw) zh")
                #expect(example?.en == expected["en"], "\(topic) L\(raw) en")
                #expect(example?.ja == expected["ja"], "\(topic) L\(raw) ja")
            }
        }
    }
}
