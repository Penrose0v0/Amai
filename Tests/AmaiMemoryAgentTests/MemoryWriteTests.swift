import AmaiAgent
import AmaiCore
import AmaiStore
import Foundation
import Testing
@testable import AmaiMemoryAgent

/// 长期记忆的写入校验：`create_memory`、`update_memory`、`merge_memories`、`retire_memory`。
/// 每条规则的接受与拒绝各有用例；被拒绝时数据库没有改动，审计里有一条只含代码的记录。
@Suite struct MemoryWriteTests {
    private func seeded() async throws -> AmaiDatabase {
        let store = try AmaiDatabase.inMemory()
        try await Fixture.observe(store, minute: 10, id: "obs-adr", lines: [
            ("ADR-0014 主数据库选型", .personal), ("结论 采用 SQLite 向量检索以后再评估", .personal),
        ], title: "0014-sqlite-primary-store.md")
        return store
    }

    private func memory(
        _ text: String, category: String = "work", section: String = "Amai", level: Int = 1,
        evidence: [String] = ["o:obs-adr"], extra: [String: Any] = [:]
    ) -> [String: Any] {
        ["category": category, "section": section, "text": text, "privacy_level": level, "evidence": evidence]
            .merging(extra) { _, new in new }
    }

    /// 用户亲手创建的一条活动：Health / Finance 目前唯一认可的"本人原话"来源。
    private func userActivity(_ store: AmaiDatabase, title: String, summary: String, minute: Double = 20) async throws -> String {
        try #require(try await store.upsertActivity(
            ActivityWrite(
                day: "2026-10-19", start: Fixture.at(minute), end: Fixture.at(minute + 10), title: title, summary: summary,
                category: "other", privacy: .fixed(PrivacyVerdict(level: .sensitive, basis: .user))
            ),
            by: .user
        ).id)
    }

    // MARK: 新建

    @Test func createsAMemoryWithEvidence() async throws {
        let store = try await seeded()
        let blocks = try await Fixture.blocks(store, "obs-adr")
        let session = try await Session(store)
        let result = await session.call("create_memory", memory("Amai 决定用 SQLite 作为主数据库，向量检索之后再评估", evidence: ["o:obs-adr", "b:\(blocks[1])"]))
        try await session.expectAccepted(result)
        #expect(result.text.contains("已新建记忆"))
        let id = try memoryID(in: result)

        let record = try #require(try await store.memory(id: id, as: .owner))
        #expect(record.category == "work" && record.section == "Amai")
        #expect(record.text == "Amai 决定用 SQLite 作为主数据库，向量检索之后再评估")
        #expect(record.origin == "agent:\(session.runID)")
        #expect(record.privacyLevel == .personal && record.privacyBasis == .inherited)
        #expect(!record.isUserProtected)
        let links = try #require(try await store.evidence(of: .memory(id), as: .owner)).links
        #expect(links.map(\.target) == [.block(blocks[1])])
        #expect(try await session.audit() == [AgentRunWrite(targetKind: "memory", targetId: id, operation: "create", accepted: true)])
    }

    @Test func aMemoryNeedsEvidence() async throws {
        let store = try await seeded()
        let session = try await Session(store)
        let result = await session.call("create_memory", memory("Amai 决定用 SQLite 作为主数据库", evidence: []))
        try await session.expectRejected(result, "missing_evidence")
        // 参数里根本没有 evidence：宿主按参数定义拒绝，工具没有执行。
        var arguments = memory("Amai 决定用 SQLite 作为主数据库")
        arguments["evidence"] = nil
        #expect(await session.call("create_memory", arguments).outcome == .invalidArguments)
        #expect(try await DerivedCounts(store).memories == 0)
    }

    /// 记忆可以引用活动记录；引用的活动必须读得到。
    @Test func aMemoryCanCiteAnActivity() async throws {
        let store = try await seeded()
        let session = try await Session(store)
        let activity = try activityID(in: await session.call("upsert_activity", [
            "start": Fixture.time(5), "end": Fixture.time(30), "title": "评审主数据库选型", "category": "work",
            "privacy_level": 1, "evidence": ["o:obs-adr"],
        ]))
        let result = await session.call("create_memory", memory("Amai 的主数据库选型已经评审通过", evidence: ["a:\(activity)"]))
        try await session.expectAccepted(result)
        let links = try #require(try await store.evidence(of: .memory(try memoryID(in: result)), as: .owner)).links
        #expect(links.map(\.target) == [.activity(activity)])
        let missing = await session.call("create_memory", memory("另一条没有依据的内容", evidence: ["a:1F0C3A52-9B7E-4D0A-8F11-2C3D4E5F6071"]))
        try await session.expectRejected(missing, "evidence_not_found")
    }

    // MARK: 文字

    @Test func theTextIsChecked() async throws {
        let store = try await seeded()
        let session = try await Session(store)
        let cases: [(String, String)] = [
            ("  \n ", "empty_text"),
            (String(repeating: "很长的一句话，", count: 30), "text_too_long"),
            ("服务器的密钥是 sk-ant-api03-abcdefghijklmnopqrstuvwxyz012345", "contains_secret"),
            ("银行卡号 4111 1111 1111 1111 绑定到了账户", "contains_secret"),
            ("含有控制字符\u{1B}[31m 的文字", "invalid_text"),
        ]
        for (text, code) in cases {
            try await session.expectRejected(await session.call("create_memory", memory(text)), code)
        }
        #expect(try await DerivedCounts(store).memories == 0)
        // 换行只是被压成一行，不算错。
        let multiline = await session.call("create_memory", memory("Amai 决定用 SQLite\n作为主数据库"))
        try await session.expectAccepted(multiline)
        #expect(try await store.memory(id: try memoryID(in: multiline), as: .owner)?.text == "Amai 决定用 SQLite 作为主数据库")
    }

    @Test func theTextMustNotCopyTheEvidence() async throws {
        let store = try AmaiDatabase.inMemory()
        let line = "第一阶段只建立主数据库与 Bridge 骨架，尚未在日常使用的实例上运行，回滚方式是直接删除新库文件"
        try await Fixture.observe(store, minute: 10, id: "obs-doc", lines: [(line, .personal)])
        let session = try await Session(store)
        try await session.expectRejected(await session.call("create_memory", memory(line, evidence: ["o:obs-doc"])), "copies_evidence")
        let own = await session.call("create_memory", memory("重构的第一阶段只搭好主数据库和 Bridge 的骨架，还没在日常实例上跑过；要回滚时删掉新库即可", evidence: ["o:obs-doc"]))
        try await session.expectAccepted(own)
        // 短的名称、结论与原文相同是正常的，不算照抄。
        try await Fixture.observe(store, minute: 12, id: "obs-short", lines: [("发布日期定在 12 月 1 日", .personal)])
        try await session.expectAccepted(await session.call("create_memory", memory("发布日期定在 12 月 1 日", evidence: ["o:obs-short"])))
    }

    // MARK: 分区与小节

    @Test func recommendedSectionsAreEnforcedAndLocalized() async throws {
        let store = try await seeded()
        let session = try await Session(store)
        let unknown = await session.call("create_memory", memory("打算在十二月发布第一个版本", category: "goals", section: "杂项"))
        try await session.expectRejected(unknown, "unknown_section")
        #expect(unknown.text.contains("长期目标") && unknown.text.contains("计划"))
        // 任一语言的名称或键都认；写入的是当前记忆语言的名称。
        let english = await session.call("create_memory", memory("打算在十二月发布第一个版本", category: "goals", section: "Plans"))
        try await session.expectAccepted(english)
        #expect(try await store.memory(id: try memoryID(in: english), as: .owner)?.section == "计划")
        // 分区只有六个：别的取值在参数校验时就被拒绝。
        #expect(await session.call("create_memory", memory("随便写点什么", category: "daily", section: "计划")).outcome == .invalidArguments)

        let japanese = try await Session(store, language: .ja)
        let localized = await japanese.call("create_memory", memory("年内に最初のバージョンを公開することを決めた", category: "goals", section: "决策"))
        try await japanese.expectAccepted(localized)
        #expect(try await store.memory(id: try memoryID(in: localized), as: .owner)?.section == "決定")
    }

    /// Work 按项目分节：名称与已有项目只差大小写、空格时并入已有项目；一次运行新建的项目数有上限。
    @Test func workProjectsAreMatchedAndLimited() async throws {
        let store = try await seeded()
        let session = try await Session(store)
        try await session.expectAccepted(await session.call("create_memory", memory("主数据库采用 SQLite", section: "Amai")))
        let same = await session.call("create_memory", memory("写入工具全部经过代码校验", section: " amai "))
        try await session.expectAccepted(same)
        #expect(try await store.memory(id: try memoryID(in: same), as: .owner)?.section == "Amai")

        try await session.expectAccepted(await session.call("create_memory", memory("评测集的第一版已经整理完", section: "MAWS-Eval")))
        try await session.expectAccepted(await session.call("create_memory", memory("投稿的截止日期是一月十五日", section: "论文")))
        // 这次运行已经新建了三个项目（Amai、MAWS-Eval、论文）。
        let fourth = await session.call("create_memory", memory("开始调研新的键盘固件", section: "键盘"))
        try await session.expectRejected(fourth, "too_many_new_projects")
        // 已有的项目不受这个上限影响。
        try await session.expectAccepted(await session.call("create_memory", memory("评测集的第二版计划加入日文样本", section: "maws-eval")))

        for name in ["", "###", String(repeating: "很长的项目名", count: 10), "变更记录"] {
            let invalid = await session.call("create_memory", memory("一条内容", section: name.isEmpty ? " " : name))
            try await session.expectRejected(invalid, "invalid_project_name")
        }
        // 下一次运行重新计数，已有的项目从数据库里读出来。
        let next = try await Session(store)
        try await next.expectAccepted(await next.call("create_memory", memory("开始调研新的键盘固件", section: "键盘")))
        try await next.expectAccepted(await next.call("create_memory", memory("审稿意见预计十二月返回", section: "论文")))
        #expect(await next.writer.newProjects == ["键盘"])
    }

    @Test func eachSectionHasACapacity() async throws {
        let store = try await seeded()
        var policy = MemoryPolicy()
        policy.maxItemsPerSection = 2
        let session = try await Session(store, policy: policy)
        try await session.expectAccepted(await session.call("create_memory", memory("主数据库采用 SQLite")))
        try await session.expectAccepted(await session.call("create_memory", memory("写入工具全部经过代码校验")))
        let third = await session.call("create_memory", memory("图像按 HEVC 分段保存的方案还在实验"))
        try await session.expectRejected(third, "section_full")
        #expect(third.text.contains("update_memory"))
        // 别的小节不受影响。
        try await session.expectAccepted(await session.call("create_memory", memory("评测集的第一版已经整理完", section: "MAWS-Eval")))
        #expect(try await DerivedCounts(store).memories == 3)
    }

    // MARK: 重复

    @Test func theSameTextIsFoldedIntoTheExistingMemory() async throws {
        let store = try await seeded()
        try await Fixture.observe(store, minute: 40, id: "obs-later", lines: [("主存储 SQLite 已合并", .personal)])
        let session = try await Session(store)
        let first = try memoryID(in: await session.call("create_memory", memory("Amai 决定用 SQLite 作为主数据库")))
        // 只差标点与大小写：不新建，证据并入已有的那条。
        let again = await session.call("create_memory", memory("amai 决定用 sqlite 作为主数据库。", evidence: ["o:obs-later"]))
        try await session.expectAccepted(again)
        #expect(again.text.contains("没有新建") && again.text.contains("[\(first)]"))
        #expect(try await DerivedCounts(store).memories == 1)
        let links = try #require(try await store.evidence(of: .memory(first), as: .owner)).links
        #expect(Set(links.map(\.target)) == [.observation("obs-adr"), .observation("obs-later")])
        #expect(try await session.audit().last == AgentRunWrite(targetKind: "memory", targetId: first, operation: "link", accepted: true))
    }

    @Test func nearDuplicatesAreRejected() async throws {
        let store = try await seeded()
        let session = try await Session(store)
        let first = try memoryID(in: await session.call("create_memory", memory("用户计划十二月去东京参加学术会议")))
        // 同一分区里几乎相同的一句。
        let near = await session.call("create_memory", memory("用户计划在十二月去东京参加学术会议"))
        try await session.expectRejected(near, "near_duplicate")
        #expect(near.text.contains("[\(first)]"))
        // 同一句话写进另一个分区。
        let elsewhere = await session.call("create_memory", memory("用户计划十二月去东京参加学术会议", category: "goals", section: "计划"))
        try await session.expectRejected(elsewhere, "duplicate_in_other_category")
        #expect(elsewhere.text.contains("work"))
        #expect(try await DerivedCounts(store).memories == 1)
        // General 是汇总，可以与各分区的内容相近。
        try await session.expectAccepted(await session.call("create_memory", memory("用户计划十二月去东京参加学术会议", category: "general", section: "当前状态")))
        // 说的是另一件事：照常新建。
        try await session.expectAccepted(await session.call("create_memory", memory("会议论文的终稿要在十一月底前提交")))
    }

    // MARK: Health / Finance

    /// Health / Finance 与其他分区同样对待（2026-11-27 确认）：屏幕证据可以用，等级与分区无关，
    /// 归属看不出的内容不形成记忆。
    @Test func healthIsJudgedLikeEveryOtherCategory() async throws {
        let store = try await seeded()
        try await Fixture.observe(store, minute: 15, id: "obs-run", lines: [("今日のランニング 5.2 km 完了", .personal), ("睡眠 6 小时 记录", .personal)], app: "Health", bundle: "com.apple.Health")
        let blocks = try await Fixture.blocks(store, "obs-run")
        let session = try await Session(store)
        func health(_ text: String, level: Int, evidence: [String], subject: String? = "self") -> [String: Any] {
            memory(text, category: "health", section: "健康关注", level: level, evidence: evidence, extra: subject.map { ["subject": $0] } ?? [:])
        }
        // 屏幕上的证据、L1 的等级：都可以。
        let accepted = await session.call("create_memory", health("用户开始每天跑步，十月中旬一次约 5 公里", level: 1, evidence: ["o:obs-run", "b:\(blocks[0])"]))
        try await session.expectAccepted(accepted)
        let record = try #require(try await store.memory(id: try memoryID(in: accepted), as: .owner))
        #expect(record.category == "health" && record.privacyLevel == .personal)
        // 没有声明归属也可以（与其他分区相同）；看不出说的是谁则不写。
        try await session.expectAccepted(await session.call("create_memory", health("用户记录了一晚约六小时的睡眠", level: 2, evidence: ["b:\(blocks[1])"], subject: nil)))
        let before = try await DerivedCounts(store)
        try await session.expectRejected(await session.call("create_memory", health("每天只睡五个小时", level: 2, evidence: ["b:\(blocks[1])"], subject: "unclear")), "unclear_subject")
        // 同样的规则也适用于其他分区。
        try await session.expectRejected(await session.call("create_memory", memory("计划十二月投稿", extra: ["subject": "unclear"])), "unclear_subject")
        #expect(try await DerivedCounts(store) == before)
    }

    @Test func healthConcernsMustNotBeWrittenAsDiagnoses() async throws {
        let store = try await seeded()
        let note = try await userActivity(store, title: "体检", summary: "医生说我被诊断为轻度贫血，需要补铁")
        let session = try await Session(store)
        func health(section: String) -> [String: Any] {
            memory("用户自述被诊断为轻度贫血，需要补铁", category: "health", section: section, level: 2, evidence: ["a:\(note)"], extra: ["subject": "self"])
        }
        let concern = await session.call("create_memory", health(section: "健康关注"))
        try await session.expectRejected(concern, "diagnosis_wording")
        #expect(concern.text.contains("医学诊断"))
        try await session.expectAccepted(await session.call("create_memory", health(section: "医学诊断")))
    }

    @Test func financeEntriesNeedAmountCurrencyAndDate() async throws {
        let store = try await seeded()
        let note = try await userActivity(store, title: "记账", summary: "十月的工资到账 12000 元，另外开了一个新的储蓄账户")
        let session = try await Session(store)
        func finance(_ text: String, section: String = "收入", extra: [String: Any] = [:]) -> [String: Any] {
            memory(text, category: "finance", section: section, level: 2, evidence: ["a:\(note)"], extra: ["subject": "self"].merging(extra) { _, new in new })
        }
        // 提到了金额，但没有币种与日期。
        try await session.expectRejected(await session.call("create_memory", finance("十月的工资到账 12000 元")), "finance_fields_required")
        try await session.expectRejected(
            await session.call("create_memory", finance("十月的工资到账 12000 元", extra: ["amount": "12000", "currency": "人民币", "date": "2026-10-15", "date_type": "transaction"])),
            "finance_fields_required"
        )
        #expect(try await DerivedCounts(store).memories == 0)

        let accepted = await session.call("create_memory", finance(
            "十月的工资到账 12000 元", extra: ["amount": "12,000", "currency": "CNY", "date": "2026-10-15", "date_type": "transaction"]
        ))
        try await session.expectAccepted(accepted)
        let record = try #require(try await store.memory(id: try memoryID(in: accepted), as: .owner))
        #expect(record.attributes == ["amount": "12000", "cur": "CNY", "txn": "2026-10-15"])
        // 文字里看得到日期与币种。
        #expect(record.text == "十月的工资到账 12000 元（交易日 2026-10-15）〔12000 CNY〕")
        // 没有提到金额的财务条目不需要这些字段。
        try await session.expectAccepted(await session.call("create_memory", finance("用户自述另外开了一个新的储蓄账户", section: "资产")))
        // 屏幕上的证据同样可以，等级与分区无关。
        let screen = await session.call("create_memory", memory("信用卡账单 3000 元", category: "finance", section: "支出", level: 1, evidence: ["o:obs-adr"], extra: ["subject": "self", "amount": "3000", "currency": "CNY", "date": "2026-10-15", "date_type": "transaction"]))
        try await session.expectAccepted(screen)
        #expect(try await store.memory(id: try memoryID(in: screen), as: .owner)?.privacyLevel == .personal)
    }

    // MARK: Social

    @Test func socialRecordsFactsNotJudgements() async throws {
        let store = try AmaiDatabase.inMemory()
        try await Fixture.observe(store, minute: 10, id: "obs-chat", lines: [("李雷 周五前把评审意见发给我", .sensitive)], app: "Messages", bundle: "com.apple.MobileSMS")
        let session = try await Session(store)
        func social(_ text: String, section: String = "关系") -> [String: Any] {
            memory(text, category: "social", section: section, level: 2, evidence: ["o:obs-chat"])
        }
        let before = try await DerivedCounts(store)
        for text in ["李雷性格固执，不太好沟通", "李雷拖着不回复，其实是想让用户知难而退", "李雷似乎对用户的方案很不满", "用户和李雷的关系比较紧张"] {
            let rejected = await session.call("create_memory", social(text))
            try await session.expectRejected(rejected, "social_inference")
            #expect(!rejected.text.contains("李雷"))
        }
        #expect(try await DerivedCounts(store) == before)
        try await session.expectAccepted(await session.call("create_memory", social("李雷是用户的同事，负责重构方案的评审")))
        try await session.expectAccepted(await session.call("create_memory", social("李雷答应在周五之前把评审意见发给用户", section: "约定")))
        // 引述原话不算模型的判断。
        try await session.expectAccepted(await session.call("create_memory", social("李雷在消息里写道“我对进度很不满”，并要求周五前给出新的排期", section: "重要交流")))
    }

    // MARK: 修改

    @Test func updateKeepsTheRevisionAndNeedsEvidenceForNewText() async throws {
        let store = try await seeded()
        try await Fixture.observe(store, minute: 50, id: "obs-change", lines: [("向量检索 改为本阶段实现", .personal)])
        let session = try await Session(store)
        let id = try memoryID(in: await session.call("create_memory", memory("Amai 的向量检索计划以后再评估")))

        let noEvidence = await session.call("update_memory", ["id": id, "privacy_level": 1, "text": "Amai 的向量检索原计划以后再评估，10 月 19 日改为本阶段实现"])
        try await session.expectRejected(noEvidence, "missing_evidence")
        try await session.expectRejected(await session.call("update_memory", ["id": id, "privacy_level": 1]), "nothing_to_change")
        #expect(try await store.memoryRevisions(id: id, as: .owner).isEmpty)

        let updated = await session.call("update_memory", [
            "id": "[\(id)]", "privacy_level": 1, "evidence": ["o:obs-change"],
            "text": "Amai 的向量检索原计划以后再评估，10 月 19 日改为本阶段实现",
        ])
        try await session.expectAccepted(updated)
        #expect(updated.text.contains("修改前的版本已保留"))
        #expect(try await store.memory(id: id, as: .owner)?.text.contains("改为本阶段实现") == true)
        let revisions = try await store.memoryRevisions(id: id, as: .owner)
        #expect(revisions.map(\.text) == ["Amai 的向量检索计划以后再评估"])
        #expect(revisions.first?.changedBy == "agent:\(session.runID)")

        // 只补充证据：内容不变，不留新的历史版本。
        let linked = await session.call("update_memory", ["id": id, "privacy_level": 1, "evidence": ["o:obs-adr"]])
        try await session.expectAccepted(linked)
        #expect(linked.text.contains("补充证据"))
        #expect(try await store.memoryRevisions(id: id, as: .owner).count == 1)
        // 换小节。
        try await session.expectAccepted(await session.call("update_memory", ["id": id, "privacy_level": 1, "section": "检索"]))
        #expect(try await store.memory(id: id, as: .owner)?.section == "检索")
    }

    @Test func updateAppliesTheSameRulesAsCreate() async throws {
        let store = try await seeded()
        let session = try await Session(store)
        let first = try memoryID(in: await session.call("create_memory", memory("Amai 的主数据库采用 SQLite")))
        let second = try memoryID(in: await session.call("create_memory", memory("写入工具全部经过代码校验")))
        let before = try #require(try await store.memory(id: second, as: .owner))
        func update(_ text: String) -> [String: Any] { ["id": second, "privacy_level": 1, "evidence": ["o:obs-adr"], "text": text] }

        try await session.expectRejected(await session.call("update_memory", update(String(repeating: "很长的一句话，", count: 30))), "text_too_long")
        try await session.expectRejected(await session.call("update_memory", update("令牌 ghp_abcdefghijklmnopqrstuvwxyz0123456789")), "contains_secret")
        // 改成与另一条相同：应当合并。
        let duplicate = await session.call("update_memory", update("Amai 的主数据库采用 SQLite。"))
        try await session.expectRejected(duplicate, "near_duplicate")
        #expect(duplicate.text.contains("[\(first)]") && duplicate.text.contains("merge_memories"))
        try await session.expectRejected(await session.call("update_memory", ["id": "m-00000000", "privacy_level": 1, "text": "不存在的记忆", "evidence": ["o:obs-adr"]]), "not_found")
        #expect(try await store.memory(id: second, as: .owner) == before)
        #expect(try await store.memoryRevisions(id: second, as: .owner).isEmpty)
    }

    // MARK: 合并与撤下

    @Test func mergeCombinesEvidenceWithinOneSection() async throws {
        let store = try await seeded()
        try await Fixture.observe(store, minute: 40, id: "obs-later", lines: [("主存储 SQLite 已合并", .personal)])
        let session = try await Session(store)
        let keep = try memoryID(in: await session.call("create_memory", memory("Amai 的主数据库采用 SQLite")))
        let other = try memoryID(in: await session.call("create_memory", memory("主存储的实现已经合并进主干", evidence: ["o:obs-later"])))
        let elsewhere = try memoryID(in: await session.call("create_memory", memory("评测集的第一版已经整理完", section: "MAWS-Eval")))

        try await session.expectRejected(await session.call("merge_memories", ["keep": keep, "merge": [elsewhere]]), "merge_different_section")
        try await session.expectRejected(await session.call("merge_memories", ["keep": keep, "merge": [keep]]), "merge_invalid")
        try await session.expectRejected(await session.call("merge_memories", ["keep": keep, "merge": ["m-00000000"]]), "not_found")

        let merged = await session.call("merge_memories", ["keep": keep, "merge": [other]])
        try await session.expectAccepted(merged)
        #expect(try await store.memory(id: other, as: .owner)?.id == keep)
        let links = try #require(try await store.evidence(of: .memory(keep), as: .owner)).links
        #expect(Set(links.map(\.target)) == [.observation("obs-adr"), .observation("obs-later")])
        // 被并入的那条不能再操作，说明里给出去向。
        let stale = await session.call("update_memory", ["id": other, "privacy_level": 1, "section": "别处"])
        try await session.expectRejected(stale, "merged")
        #expect(stale.text.contains("[\(keep)]"))
    }

    @Test func retireNeedsEvidenceAndKeepsTheRow() async throws {
        let store = try await seeded()
        try await Fixture.observe(store, minute: 50, id: "obs-cancel", lines: [("会议取消 改为线上", .personal)])
        let session = try await Session(store)
        let id = try memoryID(in: await session.call("create_memory", memory("用户计划十二月去东京参加学术会议")))
        try await session.expectRejected(await session.call("retire_memory", ["id": id, "evidence": [String]()]), "missing_evidence")
        #expect(try await store.memory(id: id, as: .owner)?.status == .active)

        let retired = await session.call("retire_memory", ["id": id, "evidence": ["o:obs-cancel"]])
        try await session.expectAccepted(retired)
        let record = try #require(try await store.memory(id: id, as: .owner))
        #expect(record.status == .retired && record.text == "用户计划十二月去东京参加学术会议")
        // 撤下的依据留在这条记忆上。
        let links = try #require(try await store.evidence(of: .memory(id), as: .owner)).links
        #expect(links.map(\.target).contains(.observation("obs-cancel")))
        try await session.expectRejected(await session.call("retire_memory", ["id": id, "evidence": ["o:obs-cancel"]]), "not_active")
        // 默认的检索不再返回它。
        #expect(await session.call("search_memories", ["keywords": "东京"]).text.contains("没有符合条件"))
        #expect(await session.call("search_memories", ["keywords": "东京", "include_retired": true]).text.contains("已撤下"))
    }

    /// 防大量丢失：已有 4 条以上时，一次运行撤下 / 合并掉之后剩下的不能少于一半；另有总数的上限。
    @Test func aRunCannotRemoveMostOfACategory() async throws {
        let store = try await seeded()
        let setup = try await Session(store)
        var ids: [String] = []
        for text in ["主数据库采用 SQLite", "写入工具全部经过代码校验", "图像按 HEVC 分段保存", "隐私等级分为四级", "评测使用合成数据"] {
            ids.append(try memoryID(in: await setup.call("create_memory", memory(text))))
        }
        let session = try await Session(store)
        try await session.expectAccepted(await session.call("retire_memory", ["id": ids[0], "evidence": ["o:obs-adr"]]))
        try await session.expectAccepted(await session.call("merge_memories", ["keep": ids[1], "merge": [ids[2]]]))
        // 五条已经去掉两条；再去掉一条就只剩不到一半。
        let third = await session.call("retire_memory", ["id": ids[3], "evidence": ["o:obs-adr"]])
        try await session.expectRejected(third, "too_many_removals")
        #expect(try await store.memory(id: ids[3], as: .owner)?.status == .active)
        // 上限按运行计：下一次运行重新开始。
        let next = try await Session(store)
        try await next.expectAccepted(await next.call("retire_memory", ["id": ids[3], "evidence": ["o:obs-adr"]]))

        var policy = MemoryPolicy()
        policy.maxRemovalsPerRun = 1
        policy.lossGuardMinimumItems = 100
        let capped = try await Session(store, policy: policy)
        try await capped.expectAccepted(await capped.call("retire_memory", ["id": ids[4], "evidence": ["o:obs-adr"]]))
        try await capped.expectRejected(await capped.call("retire_memory", ["id": ids[1], "evidence": ["o:obs-adr"]]), "too_many_removals")
    }
}
