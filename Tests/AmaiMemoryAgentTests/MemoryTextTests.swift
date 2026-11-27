import AmaiCore
import Foundation
import Testing
@testable import AmaiMemoryAgent

@Suite struct EvidenceRefTests {
    @Test func acceptsTheThreeKinds() {
        #expect(EvidenceRef(parsing: "b:123") == .block(123))
        #expect(EvidenceRef(parsing: " [b:7] ") == .block(7))
        #expect(EvidenceRef(parsing: "o:obs-build") == .observation("obs-build"))
        #expect(EvidenceRef(parsing: "o:1F0C3A52-9B7E-4D0A-8F11-2C3D4E5F6071") == .observation("1F0C3A52-9B7E-4D0A-8F11-2C3D4E5F6071"))
        // 活动的标识归一成大写的 UUID：大小写不同的写法指同一条。
        #expect(EvidenceRef(parsing: "a:1f0c3a52-9b7e-4d0a-8f11-2c3d4e5f6071") == .activity("1F0C3A52-9B7E-4D0A-8F11-2C3D4E5F6071"))
        #expect(EvidenceRef.block(5).label == "b:5")
    }

    /// 不改变所指对象的写法差异（本机模型常见）：冒号后的空格、全角冒号、前缀大写、概览里的 `b123`。
    @Test func acceptsHarmlessSpellingVariants() {
        for raw in ["b: 12", "B:12", "b：12", "b12", "[ b:12 ]", "[b: 12]"] {
            #expect(EvidenceRef(parsing: raw) == .block(12), "\(raw)")
        }
        #expect(EvidenceRef(parsing: "O: obs-build") == .observation("obs-build"))
    }

    @Test(arguments: [
        "", "b:", "b:0", "b:-1", "b:+12", "b:12a", "b:１２", "b:1.5", "b:9999999999999999999",
        "123", "b", "b0x1", "x:12", "m:m-1a2b3c4d", "b:1; DROP TABLE block", "b:1 OR 1=1",
        "o:", "o:../../etc/passwd", "o:a b", "o:a'b", "o:a\"b", "o:a\u{0}b", "o:" + String(repeating: "a", count: 65),
        "a:not-a-uuid", "a:", "a:1f0c3a52",
    ])
    func rejectsAnythingElse(_ raw: String) {
        #expect(EvidenceRef(parsing: raw) == nil)
    }
}

@Suite struct MemoryTextTests {
    @Test func flattenMakesOneLine() {
        #expect(MemoryText.flatten("  - 决定用 SQLite\n作为主存储\t  ") == "决定用 SQLite 作为主存储")
        #expect(MemoryText.flatten("\n\n") == "")
    }

    @Test func forbiddenCharacters() {
        #expect(!MemoryText.hasForbiddenCharacters("普通的文字 with emoji 👩‍💻"))
        #expect(MemoryText.hasForbiddenCharacters("含有\u{0}空字符"))
        #expect(MemoryText.hasForbiddenCharacters("响铃\u{7}"))
        // 方向覆盖符可以让显示出来的文字与保存的不一致。
        #expect(MemoryText.hasForbiddenCharacters("abc\u{202E}dcba"))
    }

    @Test func secretsAreDetected() {
        #expect(MemoryText.containsSecret("API key 是 sk-ant-api03-abcdefghijklmnopqrstuvwxyz012345"))
        #expect(!MemoryText.containsSecret("决定把 API key 放进钥匙串"))
    }

    /// 覆盖率与旧实现同样的算法：英文 / 数字连写算一个单位，日期与"用户表示"不算内容。
    @Test func coverageFollowsTheOldDefinition() {
        #expect(MemoryText.coverage(of: "昨晚只睡了四个小时", in: "我昨晚只睡了四个小时，今天很困") == 1)
        #expect(MemoryText.coverage(of: "用户表示昨晚只睡了四个小时", in: "我昨晚只睡了四个小时") == 1)
        #expect(MemoryText.coverage(of: "长期失眠需要就医", in: "我昨晚只睡了四个小时") < 0.2)
        // 一个共同的专名不足以把一句推测带过门槛。
        #expect(MemoryText.coverage(of: "Orbit 项目预算严重超支", in: "今天继续做 Orbit") < 0.4)
    }

    @Test func nearlySameNeedsBothDirections() {
        #expect(MemoryText.nearlySame("计划十二月去东京旅行", "计划十二月去东京旅行。", threshold: 0.8))
        // 一句是另一句的一部分：单向覆盖很高，反向不够。
        #expect(!MemoryText.nearlySame("计划十二月去东京旅行", "计划十二月去东京旅行，住在新宿，预算两万元，已经订好了往返机票", threshold: 0.8))
        #expect(!MemoryText.nearlySame("计划十二月去东京旅行", "决定用 SQLite 作为主存储", threshold: 0.8))
    }

    @Test func verbatimFractionSeesCopiedRuns() {
        let lines = ["重构方案第四节：感知数据独立于理解能力持久化", "迁移分三步进行，每一步都可以单独回滚到旧的结构"]
        // 两行首尾相接抄过来：按单个内容块看各占一半，合起来是全文照抄。
        let copied = "重构方案第四节：感知数据独立于理解能力持久化 迁移分三步进行，每一步都可以单独回滚到旧的结构"
        #expect(MemoryText.verbatimFraction(of: copied, in: lines, runLength: 12) > 0.95)
        let paraphrase = "阅读重构方案的第四节，了解到数据迁移计划拆成三个可以各自回滚的步骤"
        #expect(MemoryText.verbatimFraction(of: paraphrase, in: lines, runLength: 12) < 0.3)
        #expect(MemoryText.verbatimFraction(of: "短", in: lines, runLength: 12) == 0)
        #expect(MemoryText.verbatimFraction(of: copied, in: [], runLength: 12) == 0)
    }

    @Test func socialJudgementsAreFlagged() {
        #expect(MemoryText.socialJudgements(in: "李雷性格固执，很难沟通") == [.personality])
        #expect(MemoryText.socialJudgements(in: "韩梅梅这样做其实是为了讨好经理").contains(.motive))
        #expect(MemoryText.socialJudgements(in: "王经理对用户很不满").contains(.emotion))
        #expect(MemoryText.socialJudgements(in: "用户和导师的关系很紧张") == [.rapport])
        #expect(MemoryText.socialJudgements(in: "Tom is arrogant and clearly dislikes the user") == [.personality, .rapport])
        #expect(MemoryText.socialJudgements(in: "田中さんは不機嫌だった") == [.emotion])
    }

    @Test func socialFactsAndQuotesPass() {
        #expect(MemoryText.socialJudgements(in: "李雷是用户的大学同学，现在在同一个项目组").isEmpty)
        #expect(MemoryText.socialJudgements(in: "与韩梅梅约定 11 月 30 日前交换审稿意见").isEmpty)
        #expect(MemoryText.socialJudgements(in: "Agreed with Tom to review the draft by Friday").isEmpty)
        // 引号里的内容是引述，不算模型的判断。
        #expect(MemoryText.socialJudgements(in: "王经理在邮件里写道“我对这次延期很不满”").isEmpty)
    }

    @Test func financeHelpers() {
        #expect(MemoryText.amount("12,000") == "12000")
        #expect(MemoryText.amount("一万二") == nil)
        #expect(MemoryText.isCurrency("JPY") && !MemoryText.isCurrency("jpy") && !MemoryText.isCurrency("日元"))
        #expect(MemoryText.isDate("2026-10-19") && !MemoryText.isDate("2026/10/19"))
        #expect(MemoryText.matches(MemoryText.moneyPattern, "工资 12000 元"))
        #expect(!MemoryText.matches(MemoryText.moneyPattern, "开了一个新的储蓄账户"))
    }

    @Test func recommendedSectionsMatchAnyLanguageAndTheKey() throws {
        let plans = try #require(MemorySections.goals.first { $0.key == "plans" })
        for raw in ["计划", "Plans", "plans", "計画", " ## 计划 "] { #expect(plans.matches(raw), "\(raw)") }
        #expect(!plans.matches("计划表"))
        #expect(MemorySections.list(for: "work") == nil)
        #expect(MemorySections.names(for: "social", language: .en) == ["Relationships", "Key conversations", "Commitments"])
        // 与存储层的分区清单一致。
        #expect(MemorySections.categories == ["general", "work", "goals", "social", "health", "finance"])
    }
}
