import AmaiAgent
import AmaiCore
import AmaiStore
import Foundation

/// `get_perception_overview`：一段时间的非模型概览（方案 §5.5，E7 的算法 D）。
///
/// 让模型先看到"这段时间大致做了什么、在哪些窗口、新出现了哪些内容"，再按线索去读细节，而不是逐条翻感知数据。
/// 概览按访问主体过滤（存储层负责）；给出的内容块与它所在的感知数据记入这次运行的证据索引，之后可以直接引用 `b:…`。
public enum OverviewTools {
    /// 概览的长度上限（字符），再受单条工具结果的上限约束。
    static let defaultCharacters = 6000

    public static func make(
        database: AmaiDatabase, evidence: RunEvidenceIndex?, readClassifier: RunReadClassifier? = nil, timeZone: TimeZone = .current
    ) throws(ToolDefinitionError) -> [AgentTool] {
        [
            try AgentTool(
                name: "get_perception_overview",
                description: """
                    一段时间的概览：按时间分段，每段给出主要的应用与窗口、活动 / 空闲 / 被隐私设置跳过 / 没有数据的时长，\
                    以及这一段新出现的文字摘录（每行以 b:数字 开头；标〔输入框〕的是输入框里尚未发送的草稿）和可以用 get_observation 读全文的感知数据（o:标识）。\
                    一段里有几个窗口时按窗口分组：先是「窗口 应用「标题」 观测 o:…」，下面是这个窗口的摘录。\
                    b:数字 与 o:标识 就是证据的写法，引用时原样照抄。\
                    先用它了解这段时间，再按线索读细节。只包含你有权读取的内容。
                    """,
                parametersJSON: """
                    {"type":"object","properties":{
                      "from":{"type":"string","maxLength":40,"description":"开始时间。\(ObservationTools.timeDescription)"},
                      "to":{"type":"string","maxLength":40,"description":"结束时间。\(ObservationTools.timeDescription)"},
                      "max_characters":{"type":"integer","minimum":800,"maximum":20000,"description":"概览的长度上限，默认 \(defaultCharacters)。"}
                    },"required":["from","to"]}
                    """,
                access: .read
            ) { arguments, context in
                guard let fromText = arguments.string("from"), let from = ObservationTools.parse(fromText, timeZone: timeZone) else {
                    return .failure("from 不是可识别的时间。\(ObservationTools.timeDescription)", code: "invalid_time")
                }
                guard let toText = arguments.string("to"), let to = ObservationTools.parse(toText, timeZone: timeZone, endOfDay: true) else {
                    return .failure("to 不是可识别的时间。\(ObservationTools.timeDescription)", code: "invalid_time")
                }
                guard to > from else { return .failure("to 必须晚于 from。", code: "invalid_time_range") }
                guard to.timeIntervalSince(from) <= 7 * 86_400 else {
                    return .failure("一次最多看 7 天。把范围缩小后再试。", code: "invalid_time_range")
                }
                let limit = min(arguments.int("max_characters") ?? defaultCharacters, context.resultCharacterBudget - 200)
                let overview: PerceptionOverview
                do {
                    overview = try await database.perceptionOverview(from: from, to: to, budget: .characters(limit), as: context.principal)
                } catch StoreError.accessDenied {
                    return .failure("当前没有读取感知数据的授权。", code: "access_denied")
                }
                var shown: [Int64] = []
                for segment in overview.segments {
                    for excerpt in segment.allExcerpts {
                        await evidence?.note(block: excerpt.blockId, in: excerpt.observationId)
                        shown.append(excerpt.blockId)
                    }
                }
                // 只分类给出的摘录（与它们所在窗口的应用、标题），不分类这段时间的全部内容。
                await readClassifier?.noteRead(blocks: shown)
                return .text(overview.rendered(timeZone: timeZone))
            },
        ]
    }
}
