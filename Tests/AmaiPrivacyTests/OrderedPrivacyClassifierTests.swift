import AmaiBridge
@testable import AmaiPrivacy
import AmaiCore
import AmaiPrivacyEval
import AmaiStore
import Foundation
import Testing

/// p4 标准、按顺序输出与分层二元分类（E11 第二轮）。数据全部是合成的。
struct OrderedPrivacyClassifierTests {
    typealias Scripted = PrivacyClassificationTests.ScriptedChatModel

    static let window = PrivacyClassificationWindow(
        contextId: 7, observationId: "o", appName: "WeChat", bundleId: "com.tencent.xinWeChat", windowTitle: "妈妈",
        needsApp: true, needsTitle: false, contentBelongsToApp: true,
        blocks: [
            .init(id: 100, kind: "ocr_line", text: "已分类的上下文", pending: false),
            .init(id: 101, kind: "ocr_line", text: "妈妈：你爸这周复查，血糖有点高", pending: true),
            .init(id: 102, kind: "ocr_line", text: "我：好的", pending: true),
            .init(id: 103, kind: "ocr_line", text: "发送", pending: true),
        ]
    )
    static let batch = PrivacyClassificationBatch(windows: [window])

    @Test func itemsAreNumberedInOrderAndContextIsNot() {
        let rendered = OrderedPrivacyPrompt.render(Self.batch, maxCharacters: 300)
        #expect(rendered.targets == [.app(context: 7), .block(101), .block(102), .block(103)])
        #expect(rendered.text.contains("1. [app] WeChat (com.tencent.xinWeChat)"))
        #expect(rendered.text.contains("- title: 妈妈"))
        #expect(rendered.text.contains("- 已分类的上下文"))
        #expect(rendered.text.contains("2. 妈妈：你爸这周复查") && rendered.text.contains("4. 发送"))
        #expect(rendered.text.contains("Numbered items to rate: 4."))
        // 数据库标识不出现在提示里。
        #expect(!rendered.text.contains("101"))
    }

    @Test func parsingRejectsAnyLengthMismatchOrBadValueInsteadOfGuessing() throws {
        #expect(try OrderedPrivacyPrompt.parse(#"{"levels":[1,2,1,0]}"#, count: 4, values: 0...3) == [1, 2, 1, 0])
        #expect(try OrderedPrivacyPrompt.parse("```json\n{\"levels\":[1,2,1,0]}\n```", count: 4, values: 0...3) == [1, 2, 1, 0])
        #expect(throws: PrivacyClassificationError.lengthMismatch) { try OrderedPrivacyPrompt.parse(#"{"levels":[1,2,1]}"#, count: 4, values: 0...3) }
        #expect(throws: PrivacyClassificationError.lengthMismatch) { try OrderedPrivacyPrompt.parse(#"{"levels":[1,2,1,0,0]}"#, count: 4, values: 0...3) }
        #expect(throws: PrivacyClassificationError.invalidValue) { try OrderedPrivacyPrompt.parse(#"{"levels":[1,2,1,4]}"#, count: 4, values: 0...3) }
        #expect(throws: PrivacyClassificationError.invalidValue) { try OrderedPrivacyPrompt.parse(#"{"levels":[1,2,1,"0"]}"#, count: 4, values: 0...3) }
        #expect(throws: PrivacyClassificationError.unparseable) { try OrderedPrivacyPrompt.parse("levels: 1, 2, 1, 0", count: 4, values: 0...3) }
        #expect(throws: PrivacyClassificationError.unparseable) { try OrderedPrivacyPrompt.parse(#"Sure: {"levels":[1,2,1,0]}"#, count: 4, values: 0...3) }
        // 开头是完整的 JSON 对象时，其后多出的文字忽略（重复一遍、多余的 ```）。
        #expect(try OrderedPrivacyPrompt.parse("{\"levels\":[1,2,1,0]}```", count: 4, values: 0...3) == [1, 2, 1, 0])
        #expect(try OrderedPrivacyPrompt.parse("{\"levels\":[1,2,1,0]}\n```json\n{\"levels\":[0,0,0,0]}\n```", count: 4, values: 0...3) == [1, 2, 1, 0])
        // 二元问题只认 true / false。
        #expect(try OrderedPrivacyPrompt.parseBinary(#"{"answers":[true,false]}"#, count: 2) == [true, false])
        #expect(throws: PrivacyClassificationError.invalidValue) { try OrderedPrivacyPrompt.parseBinary(#"{"answers":[1,0]}"#, count: 2) }
        #expect(throws: PrivacyClassificationError.lengthMismatch) { try OrderedPrivacyPrompt.parseBinary(#"{"answers":[true]}"#, count: 2) }
    }

    /// p6：按合理可预见的伤害定级，公开与否不改变等级；身份默认 1；普通身体状态与医疗信息分开；标题等没有"最高 1"的限制；
    /// 六个主题的例子进入提示词。
    @Test func standardP6RatesByHarmAndCarriesTopicExamples() {
        let text = PrivacyStandard.definitions.joined(separator: "\n")
        #expect(PrivacyStandard.version == "p6")
        #expect(PrivacyStandard.level0.hasPrefix("0 Low: disclosing it could not reasonably harm anyone."))
        #expect(PrivacyStandard.level1.hasPrefix("1 Moderate:") && PrivacyStandard.level2.hasPrefix("2 High:") && PrivacyStandard.level3.hasPrefix("3 Very high:"))
        #expect(text.contains("Whether information is public or published does not change its level"))
        #expect(!text.contains("clear public basis") && !text.contains("may be public"))
        #expect(text.contains("specific organization, lab or team"))
        #expect(text.contains("with no cap") && !text.contains("it is at most 1"))
        #expect(text.contains("a search for a depression self-test is 2") && text.contains("a dating app is 1"))
        #expect(text.contains("a specific body state without a medical context"))
        for topic in ["General", "Work", "Goals", "Social", "Health", "Finance"] {
            #expect(text.contains("- \(topic): 0 "), "\(topic)")
        }
        #expect(text.contains(PrivacyTopicExamples.example(topic: "health", level: .sensitive)!.en))
        // 四种提示词都用同一份定义。
        #expect(OrderedPrivacyClassifier.directSystem().contains("Examples by memory topic"))
        #expect(OrderedPrivacyClassifier.sensitiveSystem().contains("Examples by memory topic"))
    }

    @Test func directOrderedClassificationMapsValuesToTargets() async throws {
        let classifier = OrderedPrivacyClassifier(model: Scripted { _ in #"{"levels":[1,2,1,0]}"# }, mode: .direct)
        let result = try await classifier.classify(Self.batch)
        #expect(result.levels == [.app(context: 7): .personal, .block(101): .sensitive, .block(102): .personal, .block(103): .shareable])
        #expect(classifier.identifier == "scripted#p6-ordered")
        // 用量里的缓存命中也带出来（之前漏了，分类记录里一直是 0）。
        #expect(result.usage == ChatUsage(inputTokens: 10, outputTokens: 5, cachedInputTokens: 4))
    }

    @Test func hierarchicalAsksSensitivityFirstThenSplitsEachGroup() async throws {
        final class Calls: @unchecked Sendable {
            let lock = NSLock()
            var users: [String] = []
            var systems: [String] = []
        }
        let calls = Calls()
        let model = Scripted { request in
            let user = request.messages.last?.text ?? ""
            calls.lock.withLock { calls.users.append(user); calls.systems.append(request.system) }
            if request.system.contains("would it be level 2 or 3") { return #"{"answers":[false,true,false,false]}"# }  // 只有第 2 项敏感
            if request.system.contains("is it level 1 rather than 0") { return #"{"answers":[true,true,false]}"# }      // app、"好的"、"发送"
            return #"{"answers":[false]}"#                                                                               // 血糖：L2 而不是 L3
        }
        let result = try await OrderedPrivacyClassifier(model: model, mode: .hierarchical).classify(Self.batch)
        #expect(result.levels == [.app(context: 7): .personal, .block(101): .sensitive, .block(102): .personal, .block(103): .shareable])
        #expect(calls.users.count == 3)
        // 第二步只给那一组编号，其余作为上下文。
        let high = try #require(calls.users.last)
        #expect(high.contains("1. 妈妈：你爸这周复查") && high.contains("- 我：好的") && high.contains("Numbered items to rate: 1."))
        #expect(calls.systems.allSatisfy { !$0.contains("at least 2") })
    }

    @Test func aFormatErrorInAnyStepFailsTheWholeBatch() async throws {
        let model = Scripted { request in
            request.system.contains("would it be level 2 or 3") ? #"{"answers":[false,true,false,false]}"# : #"{"answers":[true]}"#
        }
        await #expect(throws: PrivacyClassificationError.lengthMismatch) {
            try await OrderedPrivacyClassifier(model: model, mode: .hierarchical).classify(Self.batch)
        }
    }

    @Test func theP4StandardHasNoCategoryRulesAndLetsAmaiReadL3() {
        let system = (PrivacyStandard.definitions).joined(separator: "\n")
        #expect(!system.contains("at least 2"))
        #expect(!system.contains("only the user may see"))
        #expect(system.contains("Amai itself can read every level"))
        #expect(!system.contains("confided") && !system.contains("shares privately"))
        #expect(PrivacyClassificationPrompt.system(includeReasons: false, version: PrivacyStandard.version).contains("Copy each ref"))
    }

    @Test func testGoldIsReadFromCSVAndTheSplitIsByWindow() {
        let csv = """
            window_title,item,level
            妈妈,app,1
            妈妈,"妈妈：你爸这周复查，医生说血糖还是有点高",2
            妈妈,"我：好的",
            "FW: 合同修订版（请查收）","合作期限由一年延长为两年，费用不变",2
            """
        let gold = PrivacyClassifierEvaluation.loadGold(csv: csv)
        #expect(gold["妈妈"]?["app"] == 1)
        #expect(gold["妈妈"]?["妈妈：你爸这周复查，医生说血糖还是有点高"] == 2)
        #expect(gold["妈妈"]?["我：好的"] == nil)
        #expect(gold["FW: 合同修订版（请查收）"]?["合作期限由一年延长为两年，费用不变"] == 2)
        let dev = PrivacyClassDataset.windows(split: .dev), test = PrivacyClassDataset.windows(split: .test)
        #expect(test.count == PrivacyClassDataset.testWindowTitles.count)
        #expect(dev.count + test.count == PrivacyClassDataset.windows().count)
        #expect(Set(dev.compactMap(\.title)).isDisjoint(with: PrivacyClassDataset.testWindowTitles))
    }

    /// 给用户盲标的模板（labeling/test-set.csv）与测试集的条目一一对应：填好的等级能落到正确的条目上。
    @Test func theLabelingTemplateCoversExactlyTheTestItems() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("eval/experiments/E11-privacy-classifier/labeling/test-set.csv")
        let csv = try String(contentsOf: url, encoding: .utf8)
        var keys = Set<String>()
        for line in csv.split(whereSeparator: \.isNewline).dropFirst() {
            let fields = PrivacyClassifierEvaluation.parseCSVLineForTesting(String(line))
            keys.insert(fields[0] + "\u{1}" + fields[1])
        }
        var expected = Set<String>()
        for window in PrivacyClassDataset.windows(split: .test) {
            let title = window.title ?? ""
            expected.insert(title + "\u{1}app")
            if window.titleGold != nil { expected.insert(title + "\u{1}title") }
            for line in window.lines where line.gold != 4 { expected.insert(title + "\u{1}" + line.text) }
        }
        #expect(keys == expected)
        #expect(keys.count == 57)
    }
}
