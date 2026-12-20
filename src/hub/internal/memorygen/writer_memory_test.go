package memorygen

import (
	"reflect"
	"strings"
	"testing"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
	"github.com/Penrose0v0/Amai/src/hub/internal/toolloop"
)

// 长期记忆的写入校验：create_memory、update_memory、merge_memories、retire_memory。
// 每条规则的接受与拒绝各有用例；被拒绝时数据库没有改动，审计里有一条只含代码的记录。
// 对应 Tests/AmaiMemoryAgentTests/MemoryWriteTests.swift（各测试标注 Swift 的测试名）。

// mwSeedTime 是测试直接写进存储层的数据（用户的活动等）的写入时刻：早于会话的写入时刻（wtAt(130)），
// 与 Swift 里"先准备数据、再开始运行"的先后一致。
var mwSeedTime = wtAt(60)

// mwSeeded：一条已分级的感知数据（两个内容块）。对应 seeded()。
func mwSeeded(t *testing.T) *store.Store {
	t.Helper()
	database := wtOpenStore(t)
	wtObserve(t, database, 10, "obs-adr", []wtLine{
		{"ADR-0014 主数据库选型", wtL1}, {"结论 采用 SQLite 向量检索以后再评估", wtL1},
	}, wtTitle("0014-sqlite-primary-store.md"))
	return database
}

// mwMemory 是 create_memory 的参数。对应 memory(_:category:section:level:evidence:extra:)。
type mwMemoryArgs struct {
	category, section string
	level             int
	evidence          []string
	extra             map[string]any
}

type mwOption func(*mwMemoryArgs)

func mwCategory(category string) mwOption { return func(a *mwMemoryArgs) { a.category = category } }
func mwSection(section string) mwOption   { return func(a *mwMemoryArgs) { a.section = section } }
func mwLevel(level int) mwOption          { return func(a *mwMemoryArgs) { a.level = level } }
func mwEvidence(evidence ...string) mwOption {
	return func(a *mwMemoryArgs) { a.evidence = append([]string{}, evidence...) }
}
func mwExtra(extra map[string]any) mwOption { return func(a *mwMemoryArgs) { a.extra = extra } }

func mwMemory(text string, options ...mwOption) map[string]any {
	args := mwMemoryArgs{category: "work", section: "Amai", level: 1, evidence: []string{"o:obs-adr"}}
	for _, option := range options {
		option(&args)
	}
	return wtMerge(map[string]any{
		"category": args.category, "section": args.section, "text": text, "privacy_level": args.level, "evidence": args.evidence,
	}, args.extra)
}

// mwUserActivity：用户亲手创建的一条活动——Health / Finance 目前唯一认可的"本人原话"来源。对应 userActivity。
func mwUserActivity(t *testing.T, database *store.Store, title, summary string) string {
	t.Helper()
	const minute = 20.0
	outcome, err := database.UpsertActivity(wtCtx, store.ActivityWrite{
		Day: "2026-10-19", Start: wtAt(minute), End: wtAt(minute + 10), Title: title, Summary: summary, Category: "other",
		Privacy: store.FixedPrivacy(domain.PrivacyVerdict{Level: wtL2, Basis: domain.BasisUser}),
	}, nil, domain.AuthorUser(), mwSeedTime)
	if err != nil || outcome.ID == "" {
		t.Fatalf("user activity: %v", err)
	}
	return outcome.ID
}

// mwTargetsOrdered：证据的终点按顺序与 want 完全相同（Swift 的 `links.map(\.target) == [...]`）。
func mwTargetsOrdered(links []store.EvidenceLink, want ...store.EvidenceTarget) bool {
	if len(links) != len(want) {
		return false
	}
	for i := range want {
		if links[i].Target != want[i] {
			return false
		}
	}
	return true
}

// mwTargetSet：证据终点的集合与 want 相同（Swift 的 `Set(links.map(\.target)) == [...]`，不计重复）。
func mwTargetSet(links []store.EvidenceLink, want ...store.EvidenceTarget) bool {
	got := wtTargets(links)
	wanted := map[store.EvidenceTarget]bool{}
	for _, target := range want {
		wanted[target] = true
	}
	return reflect.DeepEqual(got, wanted)
}

func mwRevisions(t *testing.T, database *store.Store, id string) []store.MemoryRevision {
	t.Helper()
	revisions, err := database.MemoryRevisions(wtCtx, wtOwner, id)
	if err != nil {
		t.Fatalf("revisions of %s: %v", id, err)
	}
	return revisions
}

// mwMemoryOrNil 读一条记忆；不存在时为 nil（Swift 的 `store.memory(id:as:)` 可选值）。
func mwMemoryOrNil(t *testing.T, database *store.Store, id string) *store.MemoryRecord {
	t.Helper()
	record, err := database.Memory(wtCtx, wtOwner, id)
	if err != nil {
		t.Fatalf("memory %s: %v", id, err)
	}
	return record
}

// MARK: 新建

// Swift: MemoryWriteTests.swift:createsAMemoryWithEvidence
func TestMemoryWrite_createsAMemoryWithEvidence(t *testing.T) {
	database := mwSeeded(t)
	blocks := wtBlocks(t, database, "obs-adr")
	session := wtNewSession(t, database)
	result := session.call("create_memory", mwMemory("Amai 决定用 SQLite 作为主数据库，向量检索之后再评估",
		mwEvidence("o:obs-adr", wtBlockRef(blocks[1]))))
	session.expectAccepted(result)
	if !wtContains(result.Text, "已新建记忆") {
		t.Errorf("result = %s", result.Text)
	}
	id := wtMemoryID(t, result)

	record := wtMemory(t, database, id)
	if record.Category != "work" || wtDeref(record.Section) != "Amai" {
		t.Errorf("category / section = %s / %s", record.Category, wtDeref(record.Section))
	}
	if record.Text != "Amai 决定用 SQLite 作为主数据库，向量检索之后再评估" {
		t.Errorf("text = %s", record.Text)
	}
	if record.Origin != "agent:"+session.runID {
		t.Errorf("origin = %s", record.Origin)
	}
	if !wtLevelIs(record.PrivacyLevel, domain.Personal) || record.PrivacyBasis == nil || *record.PrivacyBasis != domain.BasisInherited {
		t.Errorf("privacy = %v / %v", record.PrivacyLevel, record.PrivacyBasis)
	}
	if record.IsUserProtected() {
		t.Errorf("an agent memory is user protected")
	}
	links := wtEvidence(t, database, store.MemoryRef(id))
	if !mwTargetsOrdered(links, store.BlockTarget(blocks[1])) {
		t.Errorf("links = %+v", links)
	}
	session.expectAudit(wtWrite("memory", id, "create", true, ""))
}

// Swift: MemoryWriteTests.swift:aMemoryNeedsEvidence
func TestMemoryWrite_aMemoryNeedsEvidence(t *testing.T) {
	database := mwSeeded(t)
	session := wtNewSession(t, database)
	result := session.call("create_memory", mwMemory("Amai 决定用 SQLite 作为主数据库", mwEvidence()))
	session.expectRejected(result, "missing_evidence")
	// 参数里根本没有 evidence：宿主按参数定义拒绝，工具没有执行。
	arguments := wtMerge(mwMemory("Amai 决定用 SQLite 作为主数据库"), map[string]any{"evidence": nil})
	if outcome := session.call("create_memory", arguments).Outcome; outcome != toolloop.OutcomeInvalidArguments {
		t.Errorf("no evidence argument: outcome = %v", outcome)
	}
	if got := wtCount(t, database).memories; got != 0 {
		t.Errorf("memories = %d", got)
	}
}

// 记忆可以引用活动记录；引用的活动必须读得到。
// Swift: MemoryWriteTests.swift:aMemoryCanCiteAnActivity
func TestMemoryWrite_aMemoryCanCiteAnActivity(t *testing.T) {
	database := mwSeeded(t)
	session := wtNewSession(t, database)
	activity := wtActivityID(t, session.call("upsert_activity", map[string]any{
		"start": wtTime(5), "end": wtTime(30), "title": "评审主数据库选型",
		"privacy_level": 1, "evidence": []string{"o:obs-adr"},
	}))
	result := session.call("create_memory", mwMemory("Amai 的主数据库选型已经评审通过", mwEvidence("a:"+activity)))
	session.expectAccepted(result)
	links := wtEvidence(t, database, store.MemoryRef(wtMemoryID(t, result)))
	if !mwTargetsOrdered(links, store.ActivityTarget(activity)) {
		t.Errorf("links = %+v", links)
	}
	missing := session.call("create_memory", mwMemory("另一条没有依据的内容", mwEvidence("a:1F0C3A52-9B7E-4D0A-8F11-2C3D4E5F6071")))
	session.expectRejected(missing, "evidence_not_found")
}

// MARK: 文字

// Swift: MemoryWriteTests.swift:theTextIsChecked
func TestMemoryWrite_theTextIsChecked(t *testing.T) {
	database := mwSeeded(t)
	session := wtNewSession(t, database)
	cases := []struct{ text, code string }{
		{"  \n ", "empty_text"},
		{strings.Repeat("很长的一句话，", 30), "text_too_long"},
		{"服务器的密钥是 sk-ant-api03-abcdefghijklmnopqrstuvwxyz012345", "contains_secret"},
		{"银行卡号 4111 1111 1111 1111 绑定到了账户", "contains_secret"},
		{"含有控制字符\u001B[31m 的文字", "invalid_text"},
	}
	for _, c := range cases {
		session.expectRejected(session.call("create_memory", mwMemory(c.text)), c.code)
	}
	if got := wtCount(t, database).memories; got != 0 {
		t.Errorf("memories = %d", got)
	}
	// 换行只是被压成一行，不算错。
	multiline := session.call("create_memory", mwMemory("Amai 决定用 SQLite\n作为主数据库"))
	session.expectAccepted(multiline)
	if text := wtMemory(t, database, wtMemoryID(t, multiline)).Text; text != "Amai 决定用 SQLite 作为主数据库" {
		t.Errorf("text = %q", text)
	}
}

// Swift: MemoryWriteTests.swift:theTextMustNotCopyTheEvidence
func TestMemoryWrite_theTextMustNotCopyTheEvidence(t *testing.T) {
	database := wtOpenStore(t)
	line := "第一阶段只建立主数据库与 Bridge 骨架，尚未在日常使用的实例上运行，回滚方式是直接删除新库文件"
	wtObserve(t, database, 10, "obs-doc", []wtLine{{line, wtL1}})
	session := wtNewSession(t, database)
	session.expectRejected(session.call("create_memory", mwMemory(line, mwEvidence("o:obs-doc"))), "copies_evidence")
	own := session.call("create_memory", mwMemory("重构的第一阶段只搭好主数据库和 Bridge 的骨架，还没在日常实例上跑过；要回滚时删掉新库即可", mwEvidence("o:obs-doc")))
	session.expectAccepted(own)
	// 短的名称、结论与原文相同是正常的，不算照抄。
	wtObserve(t, database, 12, "obs-short", []wtLine{{"发布日期定在 12 月 1 日", wtL1}})
	session.expectAccepted(session.call("create_memory", mwMemory("发布日期定在 12 月 1 日", mwEvidence("o:obs-short"))))
}

// MARK: 分区与小节

// Swift: MemoryWriteTests.swift:recommendedSectionsAreEnforcedAndLocalized
func TestMemoryWrite_recommendedSectionsAreEnforcedAndLocalized(t *testing.T) {
	database := mwSeeded(t)
	session := wtNewSession(t, database)
	unknown := session.call("create_memory", mwMemory("打算在十二月发布第一个版本", mwCategory("goals"), mwSection("杂项")))
	session.expectRejected(unknown, "unknown_section")
	if !wtContains(unknown.Text, "长期目标") || !wtContains(unknown.Text, "计划") {
		t.Errorf("unknown section text = %s", unknown.Text)
	}
	// 任一语言的名称或键都认；写入的是当前记忆语言的名称。
	english := session.call("create_memory", mwMemory("打算在十二月发布第一个版本", mwCategory("goals"), mwSection("Plans")))
	session.expectAccepted(english)
	if section := wtDeref(wtMemory(t, database, wtMemoryID(t, english)).Section); section != "计划" {
		t.Errorf("section = %s", section)
	}
	// 分区只有六个：别的取值在参数校验时就被拒绝。
	if outcome := session.call("create_memory", mwMemory("随便写点什么", mwCategory("daily"), mwSection("计划"))).Outcome; outcome != toolloop.OutcomeInvalidArguments {
		t.Errorf("daily category: outcome = %v", outcome)
	}

	japanese := wtNewSession(t, database, wtLanguage(LanguageJa))
	localized := japanese.call("create_memory", mwMemory("年内に最初のバージョンを公開することを決めた", mwCategory("goals"), mwSection("决策")))
	japanese.expectAccepted(localized)
	if section := wtDeref(wtMemory(t, database, wtMemoryID(t, localized)).Section); section != "決定" {
		t.Errorf("japanese section = %s", section)
	}
}

// Work 按项目分节：名称与已有项目只差大小写、空格时并入已有项目；一次运行新建的项目数有上限。
// Swift: MemoryWriteTests.swift:workProjectsAreMatchedAndLimited
func TestMemoryWrite_workProjectsAreMatchedAndLimited(t *testing.T) {
	database := mwSeeded(t)
	session := wtNewSession(t, database)
	session.expectAccepted(session.call("create_memory", mwMemory("主数据库采用 SQLite", mwSection("Amai"))))
	same := session.call("create_memory", mwMemory("写入工具全部经过代码校验", mwSection(" amai ")))
	session.expectAccepted(same)
	if section := wtDeref(wtMemory(t, database, wtMemoryID(t, same)).Section); section != "Amai" {
		t.Errorf("section = %s", section)
	}

	session.expectAccepted(session.call("create_memory", mwMemory("评测集的第一版已经整理完", mwSection("MAWS-Eval"))))
	session.expectAccepted(session.call("create_memory", mwMemory("投稿的截止日期是一月十五日", mwSection("论文"))))
	// 这次运行已经新建了三个项目（Amai、MAWS-Eval、论文）。
	fourth := session.call("create_memory", mwMemory("开始调研新的键盘固件", mwSection("键盘")))
	session.expectRejected(fourth, "too_many_new_projects")
	// 已有的项目不受这个上限影响。
	session.expectAccepted(session.call("create_memory", mwMemory("评测集的第二版计划加入日文样本", mwSection("maws-eval"))))

	for _, name := range []string{"", "###", strings.Repeat("很长的项目名", 10), "变更记录"} {
		section := name
		if section == "" {
			section = " "
		}
		invalid := session.call("create_memory", mwMemory("一条内容", mwSection(section)))
		session.expectRejected(invalid, "invalid_project_name")
	}
	// 下一次运行重新计数，已有的项目从数据库里读出来。
	next := wtNewSession(t, database)
	next.expectAccepted(next.call("create_memory", mwMemory("开始调研新的键盘固件", mwSection("键盘"))))
	next.expectAccepted(next.call("create_memory", mwMemory("审稿意见预计十二月返回", mwSection("论文"))))
	if want := map[string]bool{"键盘": true}; !reflect.DeepEqual(next.writer.newProjects, want) {
		t.Errorf("new projects = %v", next.writer.newProjects)
	}
}

// Swift: MemoryWriteTests.swift:eachSectionHasACapacity
func TestMemoryWrite_eachSectionHasACapacity(t *testing.T) {
	database := mwSeeded(t)
	policy := DefaultPolicy()
	policy.MaxItemsPerSection = 2
	session := wtNewSession(t, database, wtPolicy(policy))
	session.expectAccepted(session.call("create_memory", mwMemory("主数据库采用 SQLite")))
	session.expectAccepted(session.call("create_memory", mwMemory("写入工具全部经过代码校验")))
	third := session.call("create_memory", mwMemory("图像按 HEVC 分段保存的方案还在实验"))
	session.expectRejected(third, "section_full")
	if !wtContains(third.Text, "update_memory") {
		t.Errorf("section full text = %s", third.Text)
	}
	// 别的小节不受影响。
	session.expectAccepted(session.call("create_memory", mwMemory("评测集的第一版已经整理完", mwSection("MAWS-Eval"))))
	if got := wtCount(t, database).memories; got != 3 {
		t.Errorf("memories = %d", got)
	}
}

// MARK: 重复

// Swift: MemoryWriteTests.swift:theSameTextIsFoldedIntoTheExistingMemory
func TestMemoryWrite_theSameTextIsFoldedIntoTheExistingMemory(t *testing.T) {
	database := mwSeeded(t)
	wtObserve(t, database, 40, "obs-later", []wtLine{{"主存储 SQLite 已合并", wtL1}})
	session := wtNewSession(t, database)
	first := wtMemoryID(t, session.call("create_memory", mwMemory("Amai 决定用 SQLite 作为主数据库")))
	// 只差标点与大小写：不新建，证据并入已有的那条。
	again := session.call("create_memory", mwMemory("amai 决定用 sqlite 作为主数据库。", mwEvidence("o:obs-later")))
	session.expectAccepted(again)
	if !wtContains(again.Text, "没有新建") || !wtContains(again.Text, "["+first+"]") {
		t.Errorf("result = %s", again.Text)
	}
	if got := wtCount(t, database).memories; got != 1 {
		t.Errorf("memories = %d", got)
	}
	links := wtEvidence(t, database, store.MemoryRef(first))
	if !mwTargetSet(links, store.ObservationTarget("obs-adr"), store.ObservationTarget("obs-later")) {
		t.Errorf("links = %+v", links)
	}
	audit := session.audit()
	if len(audit) == 0 || !wtSameWrite(audit[len(audit)-1], wtWrite("memory", first, "link", true, "")) {
		t.Errorf("audit = %s", wtAuditText(audit))
	}
}

// Swift: MemoryWriteTests.swift:nearDuplicatesAreRejected
func TestMemoryWrite_nearDuplicatesAreRejected(t *testing.T) {
	database := mwSeeded(t)
	session := wtNewSession(t, database)
	first := wtMemoryID(t, session.call("create_memory", mwMemory("用户计划十二月去东京参加学术会议")))
	// 同一分区里几乎相同的一句。
	near := session.call("create_memory", mwMemory("用户计划在十二月去东京参加学术会议"))
	session.expectRejected(near, "near_duplicate")
	if !wtContains(near.Text, "["+first+"]") {
		t.Errorf("near duplicate text = %s", near.Text)
	}
	// 同一句话写进另一个分区。
	elsewhere := session.call("create_memory", mwMemory("用户计划十二月去东京参加学术会议", mwCategory("goals"), mwSection("计划")))
	session.expectRejected(elsewhere, "duplicate_in_other_category")
	if !wtContains(elsewhere.Text, "work") {
		t.Errorf("other category text = %s", elsewhere.Text)
	}
	if got := wtCount(t, database).memories; got != 1 {
		t.Errorf("memories = %d", got)
	}
	// General 是汇总，可以与各分区的内容相近。
	session.expectAccepted(session.call("create_memory", mwMemory("用户计划十二月去东京参加学术会议", mwCategory("general"), mwSection("当前状态"))))
	// 说的是另一件事：照常新建。
	session.expectAccepted(session.call("create_memory", mwMemory("会议论文的终稿要在十一月底前提交")))
}

// MARK: Health / Finance

// Health / Finance 与其他分区同样对待（2026-11-27 确认）：屏幕证据可以用，等级与分区无关，
// 归属看不出的内容不形成记忆。
// Swift: MemoryWriteTests.swift:healthIsJudgedLikeEveryOtherCategory
func TestMemoryWrite_healthIsJudgedLikeEveryOtherCategory(t *testing.T) {
	database := mwSeeded(t)
	wtObserve(t, database, 15, "obs-run", []wtLine{{"今日のランニング 5.2 km 完了", wtL1}, {"睡眠 6 小时 记录", wtL1}},
		wtApp("Health", "com.apple.Health"))
	blocks := wtBlocks(t, database, "obs-run")
	session := wtNewSession(t, database)
	// subject 为空表示不声明归属。
	health := func(text string, level int, evidence []string, subject string) map[string]any {
		var extra map[string]any
		if subject != "" {
			extra = map[string]any{"subject": subject}
		}
		return mwMemory(text, mwCategory("health"), mwSection("健康关注"), mwLevel(level), mwEvidence(evidence...), mwExtra(extra))
	}
	// 屏幕上的证据、L1 的等级：都可以。
	accepted := session.call("create_memory", health("用户开始每天跑步，十月中旬一次约 5 公里", 1, []string{"o:obs-run", wtBlockRef(blocks[0])}, "self"))
	session.expectAccepted(accepted)
	record := wtMemory(t, database, wtMemoryID(t, accepted))
	if record.Category != "health" || !wtLevelIs(record.PrivacyLevel, domain.Personal) {
		t.Errorf("record = %+v", record)
	}
	// 没有声明归属也可以（与其他分区相同）；看不出说的是谁则不写。
	session.expectAccepted(session.call("create_memory", health("用户记录了一晚约六小时的睡眠", 2, []string{wtBlockRef(blocks[1])}, "")))
	before := wtCount(t, database)
	session.expectRejected(session.call("create_memory", health("每天只睡五个小时", 2, []string{wtBlockRef(blocks[1])}, "unclear")), "unclear_subject")
	// 同样的规则也适用于其他分区。
	session.expectRejected(session.call("create_memory", mwMemory("计划十二月投稿", mwExtra(map[string]any{"subject": "unclear"}))), "unclear_subject")
	if wtCount(t, database) != before {
		t.Errorf("a rejected write changed the database")
	}
}

// Swift: MemoryWriteTests.swift:healthConcernsMustNotBeWrittenAsDiagnoses
func TestMemoryWrite_healthConcernsMustNotBeWrittenAsDiagnoses(t *testing.T) {
	database := mwSeeded(t)
	note := mwUserActivity(t, database, "体检", "医生说我被诊断为轻度贫血，需要补铁")
	session := wtNewSession(t, database)
	health := func(section string) map[string]any {
		return mwMemory("用户自述被诊断为轻度贫血，需要补铁", mwCategory("health"), mwSection(section), mwLevel(2),
			mwEvidence("a:"+note), mwExtra(map[string]any{"subject": "self"}))
	}
	concern := session.call("create_memory", health("健康关注"))
	session.expectRejected(concern, "diagnosis_wording")
	if !wtContains(concern.Text, "医学诊断") {
		t.Errorf("diagnosis text = %s", concern.Text)
	}
	session.expectAccepted(session.call("create_memory", health("医学诊断")))
}

// Swift: MemoryWriteTests.swift:financeEntriesNeedAmountCurrencyAndDate
func TestMemoryWrite_financeEntriesNeedAmountCurrencyAndDate(t *testing.T) {
	database := mwSeeded(t)
	note := mwUserActivity(t, database, "记账", "十月的工资到账 12000 元，另外开了一个新的储蓄账户")
	session := wtNewSession(t, database)
	finance := func(text, section string, extra map[string]any) map[string]any {
		return mwMemory(text, mwCategory("finance"), mwSection(section), mwLevel(2), mwEvidence("a:"+note),
			mwExtra(wtMerge(map[string]any{"subject": "self"}, extra)))
	}
	// 提到了金额，但没有币种与日期。
	session.expectRejected(session.call("create_memory", finance("十月的工资到账 12000 元", "收入", nil)), "finance_fields_required")
	session.expectRejected(session.call("create_memory", finance("十月的工资到账 12000 元", "收入", map[string]any{
		"amount": "12000", "currency": "人民币", "date": "2026-10-15", "date_type": "transaction",
	})), "finance_fields_required")
	if got := wtCount(t, database).memories; got != 0 {
		t.Errorf("memories = %d", got)
	}

	accepted := session.call("create_memory", finance("十月的工资到账 12000 元", "收入", map[string]any{
		"amount": "12,000", "currency": "CNY", "date": "2026-10-15", "date_type": "transaction",
	}))
	session.expectAccepted(accepted)
	record := wtMemory(t, database, wtMemoryID(t, accepted))
	if want := map[string]string{"amount": "12000", "cur": "CNY", "txn": "2026-10-15"}; !reflect.DeepEqual(record.Attributes, want) {
		t.Errorf("attributes = %v", record.Attributes)
	}
	// 文字里看得到日期与币种。
	if want := "十月的工资到账 12000 元（交易日 2026-10-15）〔12000 CNY〕"; record.Text != want {
		t.Errorf("text = %s\nwant %s", record.Text, want)
	}
	// 没有提到金额的财务条目不需要这些字段。
	session.expectAccepted(session.call("create_memory", finance("用户自述另外开了一个新的储蓄账户", "资产", nil)))
	// 屏幕上的证据同样可以，等级与分区无关。
	screen := session.call("create_memory", mwMemory("信用卡账单 3000 元", mwCategory("finance"), mwSection("支出"), mwLevel(1),
		mwEvidence("o:obs-adr"), mwExtra(map[string]any{
			"subject": "self", "amount": "3000", "currency": "CNY", "date": "2026-10-15", "date_type": "transaction",
		})))
	session.expectAccepted(screen)
	if level := wtMemory(t, database, wtMemoryID(t, screen)).PrivacyLevel; !wtLevelIs(level, domain.Personal) {
		t.Errorf("level = %v", level)
	}
}

// MARK: Social

// Swift: MemoryWriteTests.swift:socialRecordsFactsNotJudgements
func TestMemoryWrite_socialRecordsFactsNotJudgements(t *testing.T) {
	database := wtOpenStore(t)
	wtObserve(t, database, 10, "obs-chat", []wtLine{{"李雷 周五前把评审意见发给我", wtL2}}, wtApp("Messages", "com.apple.MobileSMS"))
	session := wtNewSession(t, database)
	social := func(text, section string) map[string]any {
		return mwMemory(text, mwCategory("social"), mwSection(section), mwLevel(2), mwEvidence("o:obs-chat"))
	}
	before := wtCount(t, database)
	for _, text := range []string{"李雷性格固执，不太好沟通", "李雷拖着不回复，其实是想让用户知难而退", "李雷似乎对用户的方案很不满", "用户和李雷的关系比较紧张"} {
		rejected := session.call("create_memory", social(text, "关系"))
		session.expectRejected(rejected, "social_inference")
		if wtContains(rejected.Text, "李雷") {
			t.Errorf("the rejection echoes the name: %s", rejected.Text)
		}
	}
	if wtCount(t, database) != before {
		t.Errorf("a rejected write changed the database")
	}
	session.expectAccepted(session.call("create_memory", social("李雷是用户的同事，负责重构方案的评审", "关系")))
	session.expectAccepted(session.call("create_memory", social("李雷答应在周五之前把评审意见发给用户", "约定")))
	// 引述原话不算模型的判断。
	session.expectAccepted(session.call("create_memory", social("李雷在消息里写道“我对进度很不满”，并要求周五前给出新的排期", "重要交流")))
}

// MARK: 修改

// Swift: MemoryWriteTests.swift:updateKeepsTheRevisionAndNeedsEvidenceForNewText
func TestMemoryWrite_updateKeepsTheRevisionAndNeedsEvidenceForNewText(t *testing.T) {
	database := mwSeeded(t)
	wtObserve(t, database, 50, "obs-change", []wtLine{{"向量检索 改为本阶段实现", wtL1}})
	session := wtNewSession(t, database)
	id := wtMemoryID(t, session.call("create_memory", mwMemory("Amai 的向量检索计划以后再评估")))

	noEvidence := session.call("update_memory", map[string]any{"id": id, "privacy_level": 1, "text": "Amai 的向量检索原计划以后再评估，10 月 19 日改为本阶段实现"})
	session.expectRejected(noEvidence, "missing_evidence")
	session.expectRejected(session.call("update_memory", map[string]any{"id": id, "privacy_level": 1}), "nothing_to_change")
	if revisions := mwRevisions(t, database, id); len(revisions) != 0 {
		t.Errorf("revisions = %+v", revisions)
	}

	updated := session.call("update_memory", map[string]any{
		"id": "[" + id + "]", "privacy_level": 1, "evidence": []string{"o:obs-change"},
		"text": "Amai 的向量检索原计划以后再评估，10 月 19 日改为本阶段实现",
	})
	session.expectAccepted(updated)
	if !wtContains(updated.Text, "修改前的版本已保留") {
		t.Errorf("result = %s", updated.Text)
	}
	if text := wtMemory(t, database, id).Text; !wtContains(text, "改为本阶段实现") {
		t.Errorf("text = %s", text)
	}
	revisions := mwRevisions(t, database, id)
	if len(revisions) != 1 || revisions[0].Text != "Amai 的向量检索计划以后再评估" {
		t.Errorf("revisions = %+v", revisions)
	}
	if len(revisions) > 0 && revisions[0].ChangedBy != "agent:"+session.runID {
		t.Errorf("changed by = %s", revisions[0].ChangedBy)
	}

	// 只补充证据：内容不变，不留新的历史版本。
	linked := session.call("update_memory", map[string]any{"id": id, "privacy_level": 1, "evidence": []string{"o:obs-adr"}})
	session.expectAccepted(linked)
	if !wtContains(linked.Text, "补充证据") {
		t.Errorf("result = %s", linked.Text)
	}
	if got := len(mwRevisions(t, database, id)); got != 1 {
		t.Errorf("revisions = %d", got)
	}
	// 换小节。
	session.expectAccepted(session.call("update_memory", map[string]any{"id": id, "privacy_level": 1, "section": "检索"}))
	if section := wtDeref(wtMemory(t, database, id).Section); section != "检索" {
		t.Errorf("section = %s", section)
	}
}

// Swift: MemoryWriteTests.swift:updateAppliesTheSameRulesAsCreate
func TestMemoryWrite_updateAppliesTheSameRulesAsCreate(t *testing.T) {
	database := mwSeeded(t)
	session := wtNewSession(t, database)
	first := wtMemoryID(t, session.call("create_memory", mwMemory("Amai 的主数据库采用 SQLite")))
	second := wtMemoryID(t, session.call("create_memory", mwMemory("写入工具全部经过代码校验")))
	before := wtMemory(t, database, second)
	update := func(text string) map[string]any {
		return map[string]any{"id": second, "privacy_level": 1, "evidence": []string{"o:obs-adr"}, "text": text}
	}

	session.expectRejected(session.call("update_memory", update(strings.Repeat("很长的一句话，", 30))), "text_too_long")
	session.expectRejected(session.call("update_memory", update("令牌 ghp_abcdefghijklmnopqrstuvwxyz0123456789")), "contains_secret")
	// 改成与另一条相同：应当合并。
	duplicate := session.call("update_memory", update("Amai 的主数据库采用 SQLite。"))
	session.expectRejected(duplicate, "near_duplicate")
	if !wtContains(duplicate.Text, "["+first+"]") || !wtContains(duplicate.Text, "merge_memories") {
		t.Errorf("duplicate text = %s", duplicate.Text)
	}
	session.expectRejected(session.call("update_memory", map[string]any{
		"id": "m-00000000", "privacy_level": 1, "text": "不存在的记忆", "evidence": []string{"o:obs-adr"},
	}), "not_found")
	if after := wtMemory(t, database, second); !reflect.DeepEqual(after, before) {
		t.Errorf("memory changed: %+v\nwas %+v", after, before)
	}
	if revisions := mwRevisions(t, database, second); len(revisions) != 0 {
		t.Errorf("revisions = %+v", revisions)
	}
}

// MARK: 合并与撤下

// Swift: MemoryWriteTests.swift:mergeCombinesEvidenceWithinOneSection
func TestMemoryWrite_mergeCombinesEvidenceWithinOneSection(t *testing.T) {
	database := mwSeeded(t)
	wtObserve(t, database, 40, "obs-later", []wtLine{{"主存储 SQLite 已合并", wtL1}})
	session := wtNewSession(t, database)
	keep := wtMemoryID(t, session.call("create_memory", mwMemory("Amai 的主数据库采用 SQLite")))
	other := wtMemoryID(t, session.call("create_memory", mwMemory("主存储的实现已经合并进主干", mwEvidence("o:obs-later"))))
	elsewhere := wtMemoryID(t, session.call("create_memory", mwMemory("评测集的第一版已经整理完", mwSection("MAWS-Eval"))))

	session.expectRejected(session.call("merge_memories", map[string]any{"keep": keep, "merge": []string{elsewhere}}), "merge_different_section")
	session.expectRejected(session.call("merge_memories", map[string]any{"keep": keep, "merge": []string{keep}}), "merge_invalid")
	session.expectRejected(session.call("merge_memories", map[string]any{"keep": keep, "merge": []string{"m-00000000"}}), "not_found")

	merged := session.call("merge_memories", map[string]any{"keep": keep, "merge": []string{other}})
	session.expectAccepted(merged)
	if record := mwMemoryOrNil(t, database, other); record == nil || record.ID != keep {
		t.Errorf("merged memory resolves to %+v, want %s", record, keep)
	}
	links := wtEvidence(t, database, store.MemoryRef(keep))
	if !mwTargetSet(links, store.ObservationTarget("obs-adr"), store.ObservationTarget("obs-later")) {
		t.Errorf("links = %+v", links)
	}
	// 被并入的那条不能再操作，说明里给出去向。
	stale := session.call("update_memory", map[string]any{"id": other, "privacy_level": 1, "section": "别处"})
	session.expectRejected(stale, "merged")
	if !wtContains(stale.Text, "["+keep+"]") {
		t.Errorf("stale text = %s", stale.Text)
	}
}

// Swift: MemoryWriteTests.swift:retireNeedsEvidenceAndKeepsTheRow
func TestMemoryWrite_retireNeedsEvidenceAndKeepsTheRow(t *testing.T) {
	database := mwSeeded(t)
	wtObserve(t, database, 50, "obs-cancel", []wtLine{{"会议取消 改为线上", wtL1}})
	session := wtNewSession(t, database)
	id := wtMemoryID(t, session.call("create_memory", mwMemory("用户计划十二月去东京参加学术会议")))
	session.expectRejected(session.call("retire_memory", map[string]any{"id": id, "evidence": []string{}}), "missing_evidence")
	if status := wtMemory(t, database, id).Status; status != store.MemoryActive {
		t.Errorf("status = %s", status)
	}

	retired := session.call("retire_memory", map[string]any{"id": id, "evidence": []string{"o:obs-cancel"}})
	session.expectAccepted(retired)
	record := wtMemory(t, database, id)
	if record.Status != store.MemoryRetired || record.Text != "用户计划十二月去东京参加学术会议" {
		t.Errorf("record = %+v", record)
	}
	// 撤下的依据留在这条记忆上。
	if links := wtEvidence(t, database, store.MemoryRef(id)); !wtTargets(links)[store.ObservationTarget("obs-cancel")] {
		t.Errorf("links = %+v", links)
	}
	session.expectRejected(session.call("retire_memory", map[string]any{"id": id, "evidence": []string{"o:obs-cancel"}}), "not_active")
	// 默认的检索不再返回它。
	if text := session.call("search_memories", map[string]any{"keywords": "东京"}).Text; !wtContains(text, "没有符合条件") {
		t.Errorf("default search = %s", text)
	}
	if text := session.call("search_memories", map[string]any{"keywords": "东京", "include_retired": true}).Text; !wtContains(text, "已撤下") {
		t.Errorf("search with retired = %s", text)
	}
}

// 防大量丢失：已有 4 条以上时，一次运行撤下 / 合并掉之后剩下的不能少于一半；另有总数的上限。
// Swift: MemoryWriteTests.swift:aRunCannotRemoveMostOfACategory
func TestMemoryWrite_aRunCannotRemoveMostOfACategory(t *testing.T) {
	database := mwSeeded(t)
	setup := wtNewSession(t, database)
	var ids []string
	for _, text := range []string{"主数据库采用 SQLite", "写入工具全部经过代码校验", "图像按 HEVC 分段保存", "隐私等级分为四级", "评测使用合成数据"} {
		ids = append(ids, wtMemoryID(t, setup.call("create_memory", mwMemory(text))))
	}
	session := wtNewSession(t, database)
	session.expectAccepted(session.call("retire_memory", map[string]any{"id": ids[0], "evidence": []string{"o:obs-adr"}}))
	session.expectAccepted(session.call("merge_memories", map[string]any{"keep": ids[1], "merge": []string{ids[2]}}))
	// 五条已经去掉两条；再去掉一条就只剩不到一半。
	third := session.call("retire_memory", map[string]any{"id": ids[3], "evidence": []string{"o:obs-adr"}})
	session.expectRejected(third, "too_many_removals")
	if status := wtMemory(t, database, ids[3]).Status; status != store.MemoryActive {
		t.Errorf("status = %s", status)
	}
	// 上限按运行计：下一次运行重新开始。
	next := wtNewSession(t, database)
	next.expectAccepted(next.call("retire_memory", map[string]any{"id": ids[3], "evidence": []string{"o:obs-adr"}}))

	policy := DefaultPolicy()
	policy.MaxRemovalsPerRun = 1
	policy.LossGuardMinimumItems = 100
	capped := wtNewSession(t, database, wtPolicy(policy))
	capped.expectAccepted(capped.call("retire_memory", map[string]any{"id": ids[4], "evidence": []string{"o:obs-adr"}}))
	capped.expectRejected(capped.call("retire_memory", map[string]any{"id": ids[1], "evidence": []string{"o:obs-adr"}}), "too_many_removals")
}
