import AmaiCore
import AmaiMemory
import SwiftUI

/// 六个记忆主题各自的 L0–L3 例子（`PrivacyTopicExamples`，与分类的提示词同一份）。引导、助手设置与外部 Agent 的授权共用。
/// 例子按界面语言显示；主题不决定等级，这一点写在说明里。
public struct PrivacyTopicExamplesView: View {
    /// 只显示这些主题；nil 为全部六个。
    let topics: [String]
    /// 高于这个等级的例子标上"读不到"（助手、外部 Agent 的上限最高 L2）；nil 不标。
    let readableUpTo: PrivacyLevel?
    @Environment(\.locale) private var locale

    public init(topics: [String]? = nil, readableUpTo: PrivacyLevel? = .sensitive) {
        self.topics = topics ?? PrivacyTopicExamples.topics
        self.readableUpTo = readableUpTo
    }

    private var language: MemoryLanguage { MemoryLanguage(languageTag: locale.identifier) ?? .zhHans }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("同一个主题里，内容透露到什么程度决定等级，主题本身不决定等级。L0 里关于某个人的信息，都有明确的公开依据或经你确认可以公开。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(topics, id: \.self) { topic in
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: Self.topicName(topic)).font(.callout.weight(.semibold))
                    // 等级一列按最宽的标签对齐，标签不换行（英文的 "L3 Restricted" 比中文长得多）。
                    Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 4) {
                        ForEach(0..<4, id: \.self) { raw in
                            if let level = PrivacyLevel(rawValue: raw), let example = PrivacyTopicExamples.example(topic: topic, level: level) {
                                row(level, example.text(language))
                            }
                        }
                    }
                }
            }
        }
    }

    private func row(_ level: PrivacyLevel, _ text: String) -> some View {
        GridRow(alignment: .firstTextBaseline) {
            PrivacyLevelBadge(level: level)
                .fixedSize()
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: text)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                if let readableUpTo, level > readableUpTo {
                    Text("助手和外部 Agent 读不到")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    static func topicName(_ topic: String) -> String {
        MemoryCategory(rawValue: topic)?.localizedName ?? topic
    }
}
