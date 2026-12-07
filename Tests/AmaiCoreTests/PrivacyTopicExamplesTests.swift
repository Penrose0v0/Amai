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
}
