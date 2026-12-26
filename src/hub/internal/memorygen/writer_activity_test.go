package memorygen

import (
	"strings"
	"testing"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
	"github.com/Penrose0v0/Amai/src/hub/internal/toolloop"
)

// upsert_activity 的每条校验：接受与拒绝各有用例；被拒绝时数据库没有改动，审计里有一条只含代码的记录。
// 对应 Tests/AmaiMemoryAgentTests/ActivityWriteTests.swift（各测试标注 Swift 的测试名）。

// wtActivitySeed：一条已分级的感知数据（两个内容块），运行范围是 03:00–05:00。
func wtActivitySeed(t *testing.T) (*store.Store, []int64) {
	t.Helper()
	database := wtOpenStore(t)
	wtObserve(t, database, 10, "obs-plan", []wtLine{
		{"重构方案 第九节 数据迁移与回滚", wtL1}, {"记忆迁移 P4 导入 P6 切换", wtL1},
	}, wtTitle("refactor-plan.md"))
	return database, wtBlocks(t, database, "obs-plan")
}

// wtActivityArguments 是 upsert_activity 的参数；overrides 里值为 nil 的键被去掉。
func wtActivityArguments(overrides ...map[string]any) map[string]any {
	arguments := map[string]any{
		"start": wtTime(5), "end": wtTime(30), "title": "修改重构方案的数据迁移一节",
		"summary": "调整了迁移的三个步骤，补充了回滚方式", "privacy_level": 1, "evidence": []string{"o:obs-plan"},
	}
	for _, override := range overrides {
		arguments = wtMerge(arguments, override)
	}
	return arguments
}

func wtSpan(start, end float64) map[string]any {
	return map[string]any{"start": wtTime(start), "end": wtTime(end)}
}

const wtRunWindow = "2026-10-18 15:00:00 到 2026-10-19 05:00:00"

// MARK: 接受

// Swift: ActivityWriteTests.swift:createsAnActivityWithBlockEvidence
func TestActivityWrite_createsAnActivityWithBlockEvidence(t *testing.T) {
	database, blocks := wtActivitySeed(t)
	session := wtNewSession(t, database)
	result := session.call("upsert_activity", wtActivityArguments(map[string]any{
		"evidence": []string{"o:obs-plan", wtBlockRef(blocks[0]), wtBlockRef(blocks[1])},
	}))
	session.expectAccepted(result)
	id := wtActivityID(t, result)
	if want := "已新建活动 [a:" + id + "]。等级 L1。"; !wtContains(result.Text, want) {
		t.Errorf("result = %s, want %s", result.Text, want)
	}

	record := wtActivity(t, database, id)
	if record.Title != "修改重构方案的数据迁移一节" || record.Day != "2026-10-19" {
		t.Errorf("record = %+v", record)
	}
	if !record.Start.Equal(wtAt(5)) || !record.End.Equal(wtAt(30)) {
		t.Errorf("range = %v – %v", record.Start, record.End)
	}
	if record.Origin != "agent:"+session.runID || record.Status != store.ActivityClosed || record.Category != "other" {
		t.Errorf("origin / status / category = %s / %s / %s", record.Origin, record.Status, record.Category)
	}
	// 涉及的应用取自证据，不由模型填写。
	if len(record.Apps) != 1 || record.Apps[0] != "com.apple.dt.Xcode" {
		t.Errorf("apps = %v", record.Apps)
	}
	if !wtLevelIs(record.PrivacyLevel, domain.Personal) || record.PrivacyBasis == nil || *record.PrivacyBasis != domain.BasisInherited {
		t.Errorf("privacy = %v / %v", record.PrivacyLevel, record.PrivacyBasis)
	}
	// 同时给出了内容块与它所在的感知数据：关联只落在内容块上，感知数据只用来定位。
	links := wtEvidence(t, database, store.ActivityRef(id))
	if !wtSameTargets(links, store.BlockTarget(blocks[0]), store.BlockTarget(blocks[1])) {
		t.Errorf("links = %+v", links)
	}
	for _, link := range links {
		if link.Role != store.LinkKey || link.CreatedBy != "agent:"+session.runID {
			t.Errorf("link = %+v", link)
		}
	}
	session.expectAudit(wtWrite("activity", id, "create", true, ""))
	if session.writer.AcceptedCount() != 1 || session.writer.RejectedCount() != 0 {
		t.Errorf("counts = %d / %d", session.writer.AcceptedCount(), session.writer.RejectedCount())
	}
}

// Swift: ActivityWriteTests.swift:citingAWholeObservationLinksTheObservation
func TestActivityWrite_citingAWholeObservationLinksTheObservation(t *testing.T) {
	database, _ := wtActivitySeed(t)
	session := wtNewSession(t, database)
	result := session.call("upsert_activity", wtActivityArguments())
	session.expectAccepted(result)
	links := wtEvidence(t, database, store.ActivityRef(wtActivityID(t, result)))
	if !wtSameTargets(links, store.ObservationTarget("obs-plan")) {
		t.Errorf("links = %+v", links)
	}
}

// 更新：标识不变，时间可以延长，状态可以从进行中变成结束；补充证据不是必须的。
// Swift: ActivityWriteTests.swift:updatesByIdAndKeepsTheIdentifier
func TestActivityWrite_updatesByIdAndKeepsTheIdentifier(t *testing.T) {
	database, blocks := wtActivitySeed(t)
	session := wtNewSession(t, database)
	created := session.call("upsert_activity", wtActivityArguments(map[string]any{"status": "open"}))
	id := wtActivityID(t, created)
	if wtActivity(t, database, id).Status != store.ActivityOpen {
		t.Errorf("status is not open")
	}

	longer := "调整了迁移的三个步骤，补充了回滚方式，并写了验收标准"
	updated := session.call("upsert_activity", wtActivityArguments(map[string]any{
		"end": wtTime(45), "summary": longer, "evidence": []string{wtBlockRef(blocks[1])},
		"id": "a:" + strings.ToLower(id), "status": "closed",
	}))
	session.expectAccepted(updated)
	if want := "已更新活动 [a:" + id + "]。等级 L1。"; !wtContains(updated.Text, want) {
		t.Errorf("result = %s", updated.Text)
	}
	record := wtActivity(t, database, id)
	if !record.End.Equal(wtAt(45)) || record.Status != store.ActivityClosed || !strings.HasSuffix(record.Summary, "并写了验收标准") {
		t.Errorf("record = %+v", record)
	}
	if got := wtCount(t, database).activities; got != 1 {
		t.Errorf("activities = %d", got)
	}
	// 原样再写一遍：没有改动。
	again := session.call("upsert_activity", wtActivityArguments(map[string]any{
		"end": wtTime(45), "summary": longer, "evidence": nil, "id": id, "status": "closed",
	}))
	session.expectAccepted(again)
	if want := "活动 [a:" + id + "] 与已有的内容相同，没有改动。等级 L1。"; !wtContains(again.Text, want) {
		t.Errorf("result = %s", again.Text)
	}
	session.expectAudit(
		wtWrite("activity", id, "create", true, ""), wtWrite("activity", id, "update", true, ""), wtWrite("activity", id, "update", true, ""),
	)
}

// 在这次运行之前开始、现在还在继续的活动可以延续（开始时间早于运行范围，但在回看的范围之内）。
// Swift: ActivityWriteTests.swift:anActivityThatBeganBeforeTheRunCanContinue
func TestActivityWrite_anActivityThatBeganBeforeTheRunCanContinue(t *testing.T) {
	database, _ := wtActivitySeed(t)
	session := wtNewSession(t, database)
	session.expectAccepted(session.call("upsert_activity", wtActivityArguments(wtSpan(-90, 30))))
}

// MARK: 证据

// Swift: ActivityWriteTests.swift:aNewActivityNeedsEvidence
func TestActivityWrite_aNewActivityNeedsEvidence(t *testing.T) {
	database, _ := wtActivitySeed(t)
	session := wtNewSession(t, database)
	for _, evidence := range []any{nil, []string{}} {
		result := session.call("upsert_activity", wtActivityArguments(map[string]any{"evidence": evidence}))
		session.expectRejected(result, "missing_evidence",
			"新建活动必须给出至少一条证据：在 evidence 里列出支持它的内容块（b:…）或感知数据（o:…）。")
	}
	if got := wtCount(t, database).activities; got != 0 {
		t.Errorf("activities = %d", got)
	}
	// 审计：两条被拒绝的记录，没有标识，没有内容。
	rejected := wtWrite("activity", "", "create", false, "missing_evidence")
	session.expectAudit(rejected, rejected)
	if session.writer.RejectedCount() != 2 {
		t.Errorf("rejected = %d", session.writer.RejectedCount())
	}
}

// 内容块的标识是小整数，凭印象填一个也可能真的存在：没有在这次运行里确认过位置的内容块不能引用。
// Swift: ActivityWriteTests.swift:aBlockMustBeLocatedInThisRunBeforeItCanBeCited
func TestActivityWrite_aBlockMustBeLocatedInThisRunBeforeItCanBeCited(t *testing.T) {
	database, blocks := wtActivitySeed(t)
	session := wtNewSession(t, database)
	before := wtCount(t, database)
	blind := session.call("upsert_activity", wtActivityArguments(map[string]any{"evidence": []string{wtBlockRef(blocks[0])}}))
	session.expectRejected(blind, "evidence_unverified",
		"无法确认内容块 "+wtBlockRef(blocks[0])+"：它不在这次运行已经核对过的感知数据里。把它所在的那条感知数据（get_observation 时用的 o:… 标识）一起写进 evidence。")
	if wtCount(t, database) != before {
		t.Errorf("a rejected write changed the database")
	}

	// 连同它所在的感知数据一起给出：通过。之后同一条感知数据里的内容块可以单独引用。
	anchored := session.call("upsert_activity", wtActivityArguments(map[string]any{"evidence": []string{"o:obs-plan", wtBlockRef(blocks[0])}}))
	session.expectAccepted(anchored)
	alone := session.call("upsert_activity", wtActivityArguments(wtSpan(40, 60), map[string]any{
		"title": "整理迁移步骤的验收标准", "evidence": []string{wtBlockRef(blocks[1])},
	}))
	session.expectAccepted(alone)
}

// 读取工具把内容块返回给模型时记下它的位置之后，内容块可以直接引用。
// Swift: ActivityWriteTests.swift:blocksNotedByAReadToolCanBeCitedDirectly
func TestActivityWrite_blocksNotedByAReadToolCanBeCitedDirectly(t *testing.T) {
	database, blocks := wtActivitySeed(t)
	session := wtNewSession(t, database)
	session.read("obs-plan")
	result := session.call("upsert_activity", wtActivityArguments(map[string]any{"evidence": []string{wtBlockRef(blocks[0])}}))
	session.expectAccepted(result)
}

// Swift: ActivityWriteTests.swift:forgedAndMissingEvidenceIsRejected
func TestActivityWrite_forgedAndMissingEvidenceIsRejected(t *testing.T) {
	database, blocks := wtActivitySeed(t)
	session := wtNewSession(t, database)
	before := wtCount(t, database)
	invalidRef := func(position string) string {
		return "evidence 的第 " + position + " 项不是合法的证据标识。写成 b:数字（内容块）、o:标识（感知数据）或 a:标识（活动记录），标识原样取自读取工具的结果。"
	}
	cases := []struct {
		evidence []string
		code     string
		message  string
	}{
		{[]string{"o:no-such-observation"}, "evidence_not_found",
			"证据 o:no-such-observation 不存在，或者你无权读取它。只引用你在这次运行里通过读取工具看到的标识。"},
		// 感知数据存在，但这个内容块不在其中。
		{[]string{"o:obs-plan", "b:999999"}, "evidence_unverified",
			"无法确认内容块 b:999999：它不在这次运行已经核对过的感知数据里。把它所在的那条感知数据（get_observation 时用的 o:… 标识）一起写进 evidence。"},
		{[]string{"b:1; DROP TABLE activity"}, "invalid_evidence_ref", invalidRef("1")},
		{[]string{"o:../../etc/passwd"}, "invalid_evidence_ref", invalidRef("1")},
		{[]string{"memory:m-1a2b3c4d"}, "invalid_evidence_ref", invalidRef("1")},
		{[]string{"o:obs-plan", wtBlockRef(blocks[0]), "第 3 块"}, "invalid_evidence_ref", invalidRef("3")},
		// 活动不能引用活动。
		{[]string{"a:1F0C3A52-9B7E-4D0A-8F11-2C3D4E5F6071"}, "evidence_kind_not_allowed",
			"活动记录不能引用另一条活动记录。活动的证据只能是内容块（b:…）或感知数据（o:…）。"},
	}
	for _, c := range cases {
		result := session.call("upsert_activity", wtActivityArguments(map[string]any{"evidence": c.evidence}))
		session.expectRejected(result, c.code, c.message)
		// 写错的标识不回显给模型。
		if wtContains(result.Text, "DROP") || wtContains(result.Text, "passwd") {
			t.Errorf("the rejection echoes the forged reference: %s", result.Text)
		}
	}
	if wtCount(t, database) != before {
		t.Errorf("a rejected write changed the database")
	}
}

// 感知数据里有这个主体读不到的内容时不能整条引用：整条引用会让活动继承它没有看到的那部分的等级。
// Swift: ActivityWriteTests.swift:aPartiallyHiddenObservationCannotBeCitedAsAWhole
func TestActivityWrite_aPartiallyHiddenObservationCannotBeCitedAsAWhole(t *testing.T) {
	database := wtOpenStore(t)
	wtObserve(t, database, 10, "obs-mixed", []wtLine{{"评审会议纪要 第二版", wtL1}, {"不发给云端的内容", wtL4}})
	visible := wtBlocks(t, database, "obs-mixed")[0]
	session := wtNewSession(t, database)
	whole := session.call("upsert_activity", wtActivityArguments(map[string]any{"evidence": []string{"o:obs-mixed"}}))
	session.expectRejected(whole, "evidence_partially_hidden",
		"感知数据 o:obs-mixed 里有你无权读取的内容，不能整条引用。改为引用其中你读到的具体内容块（b:…），并保留 o:obs-mixed 用来定位。")
	precise := session.call("upsert_activity", wtActivityArguments(map[string]any{"evidence": []string{"o:obs-mixed", wtBlockRef(visible)}}))
	session.expectAccepted(precise)
	if record := wtActivity(t, database, wtActivityID(t, precise)); !wtLevelIs(record.PrivacyLevel, domain.Personal) {
		t.Errorf("level = %v", record.PrivacyLevel)
	}
}

// MARK: 时间范围

// Swift: ActivityWriteTests.swift:theTimeRangeMustBeValidAndInsideTheRun
func TestActivityWrite_theTimeRangeMustBeValidAndInsideTheRun(t *testing.T) {
	database, _ := wtActivitySeed(t)
	session := wtNewSession(t, database)
	before := wtCount(t, database)
	outside := "活动的时间范围超出了这次运行可以写入的范围（" + wtRunWindow + "，并且要与本次运行的时间段有交集）。只记录这段时间里的活动；还在继续的活动先记到本次运行结束为止。"
	cases := []struct {
		arguments map[string]any
		code      string
		message   string
	}{
		{wtActivityArguments(wtSpan(30, 30)), "invalid_time_range", "end 必须晚于 start。"},
		{wtActivityArguments(wtSpan(30, 5)), "invalid_time_range", "end 必须晚于 start。"},
		// 不到一分钟（起止只差 30 秒）。
		{wtActivityArguments(wtSpan(30, 30.5)), "too_short", "活动至少要一分钟。这么短的事并入相邻的活动，或者不记。"},
		{wtActivityArguments(map[string]any{"start": "上周三下午"}), "invalid_time",
			"start 或 end 不是可识别的时间。请写本地时间 YYYY-MM-DD HH:MM:SS（也接受 YYYY-MM-DD）。"},
		// 结束在运行范围之后：那段时间的数据还没有稳定。
		{wtActivityArguments(wtSpan(100, 150)), "outside_run_range", outside},
		// 完全在运行范围之前。
		{wtActivityArguments(wtSpan(-60, -10)), "outside_run_range", outside},
		// 开始得太早（超出回看的范围）。
		{wtActivityArguments(wtSpan(-13*60, 30)), "outside_run_range", outside},
	}
	for _, c := range cases {
		session.expectRejected(session.call("upsert_activity", c.arguments), c.code, c.message)
	}
	if wtCount(t, database) != before {
		t.Errorf("a rejected write changed the database")
	}
	// 恰好一分钟、恰好落在回看范围的边界上、恰好到运行结束：都可以。
	session.expectAccepted(session.call("upsert_activity", wtActivityArguments(wtSpan(-12*60, -12*60+1), map[string]any{"end": wtTime(1)})))
	session.expectAccepted(session.call("upsert_activity", wtActivityArguments(wtSpan(119, 120))))
}

// 增量运行不能改写很久以前的活动。
// Swift: ActivityWriteTests.swift:anOldActivityCannotBeRewritten
func TestActivityWrite_anOldActivityCannotBeRewritten(t *testing.T) {
	database, _ := wtActivitySeed(t)
	outcome, err := database.UpsertActivity(wtCtx, store.ActivityWrite{
		Day: "2026-10-17", Start: wtAt(-2 * 24 * 60), End: wtAt(-2*24*60 + 30), Title: "两天前的活动", Category: "work",
		Privacy: store.InheritedPrivacy(store.Floor(domain.Personal)),
	}, nil, domain.AuthorAgent("earlier"), wtAt(-2*24*60+40))
	if err != nil || outcome.ID == "" {
		t.Fatalf("seed: %v", err)
	}
	session := wtNewSession(t, database)
	result := session.call("upsert_activity", wtActivityArguments(map[string]any{"title": "改写两天前的活动", "id": outcome.ID}))
	session.expectRejected(result, "outside_run_range",
		"活动 [a:"+outcome.ID+"] 原来的时间范围不在这次运行可以修改的范围内（"+wtRunWindow+"）。不要修改它；这段时间里的事另记一条。")
	if wtActivity(t, database, outcome.ID).Title != "两天前的活动" {
		t.Errorf("the old activity was rewritten")
	}
	session.expectAudit(wtWrite("activity", "", "update", false, "outside_run_range"))
}

// Swift: ActivityWriteTests.swift:updatingAnUnknownActivityIsRejectedInsteadOfCreatingIt
func TestActivityWrite_updatingAnUnknownActivityIsRejectedInsteadOfCreatingIt(t *testing.T) {
	database, _ := wtActivitySeed(t)
	session := wtNewSession(t, database)
	for _, id := range []string{"1F0C3A52-9B7E-4D0A-8F11-2C3D4E5F6071", "../../activity", "' OR 1=1 --"} {
		session.expectRejected(session.call("upsert_activity", wtActivityArguments(map[string]any{"id": id})), "not_found",
			"没有这条活动，或者你无权读取它。要新建活动时不要给 id；要更新时使用 search_activities 结果里的标识。")
	}
	if got := wtCount(t, database).activities; got != 0 {
		t.Errorf("activities = %d", got)
	}
}

// MARK: 重叠

// 同一件事不记两次：时间重叠、并且标题几乎相同或没有给出新的证据，就要更新已有的那条。
func TestActivityWrite_theSameThingIsNotRecordedTwice(t *testing.T) {
	database, _ := wtActivitySeed(t)
	wtObserve(t, database, 12, "obs-more", []wtLine{{"回滚演练的检查清单", wtL1}})
	session := wtNewSession(t, database)
	id := wtActivityID(t, session.call("upsert_activity", wtActivityArguments(wtSpan(5, 30), map[string]any{"evidence": []string{"o:obs-plan"}})))
	before := wtCount(t, database)

	// 换了标题，证据还是同一条：同一件事。
	session.expectRejected(session.call("upsert_activity", wtActivityArguments(wtSpan(5, 30), map[string]any{"title": "编辑文档"})), "duplicate_activity",
		"已有的 [a:"+id+"]「修改重构方案的数据迁移一节」（2026-10-19 03:05:00 – 2026-10-19 03:30:00） 看起来就是这件事（标题或证据相同）。更新那一条（在 id 里给出它的标识），不要另写一条。"+
			"确实是同时进行的另一件事时，用能区分两者的标题，并引用这件事自己的内容块（b:…）。")
	// 换了证据，标题几乎一样：同一件事。已经在 alongside 里确认过也不行。
	session.expectRejected(session.call("upsert_activity", wtActivityArguments(wtSpan(10, 40), map[string]any{
		"title": "修改重构方案的数据迁移一节。", "evidence": []string{"o:obs-more"}, "alongside": []string{"a:" + id},
	})), "duplicate_activity")
	if wtCount(t, database) != before {
		t.Errorf("a rejected write changed the database")
	}
	// 只是标题相近、证据完全不同：两个对象各写各的，不算同一件事。
	session.expectAccepted(session.call("upsert_activity", wtActivityArguments(wtSpan(10, 40), map[string]any{
		"title": "修改部署方案的数据迁移一节", "evidence": []string{"o:obs-more"},
	})))
	// 时间错开：标题相同也是之后的另一次。
	session.expectAccepted(session.call("upsert_activity", wtActivityArguments(wtSpan(30, 50))))
}

// 同时进行的不同的事各写一条，时间照实重叠：同一台设备上边看视频边写代码，或者两台设备各做各的，都不受限制。
func TestActivityWrite_differentThingsMayOverlapInTime(t *testing.T) {
	database, _ := wtActivitySeed(t)
	wtObserve(t, database, 12, "obs-talk", []wtLine{{"字幕：分块缩到 160 毫秒", wtL1}}, wtApp("Safari", "com.apple.Safari"))
	first := wtNewSession(t, database)
	coding := wtActivityID(t, first.call("upsert_activity", wtActivityArguments(wtSpan(5, 30))))
	// 同一次运行里写的，模型自己知道：不需要确认，时间完全相同也可以。
	talk := map[string]any{"title": "听语音识别讲座", "evidence": []string{"o:obs-talk"}}
	second := first.call("upsert_activity", wtActivityArguments(wtSpan(5, 30), talk))
	first.expectAccepted(second)
	id := wtActivityID(t, second)
	if got := wtActivity(t, database, id); !got.Start.Equal(wtAt(5)) || !got.End.Equal(wtAt(30)) {
		t.Errorf("range = %v – %v", got.Start, got.End)
	}

	// 之前的运行写的（晚到的数据补上来、重跑同一段）：先对照，确认是另一件事之后照写。
	wtObserve(t, database, 14, "obs-trip", []wtLine{{"预订已确认 恩纳村", wtL1}}, wtApp("Safari", "com.apple.Safari"))
	later := wtNewSession(t, database)
	trip := map[string]any{"title": "订冲绳的酒店", "evidence": []string{"o:obs-trip"}}
	rejected := later.call("upsert_activity", wtActivityArguments(wtSpan(6, 28), trip))
	later.expectRejected(rejected, "overlaps_existing")
	for _, want := range []string{
		"[a:" + coding + "]「修改重构方案的数据迁移一节」（2026-10-19 03:05:00 – 2026-10-19 03:30:00）", "[a:" + id + "]「听语音识别讲座」",
		"。是同一件事，就更新那一条（在 id 里给出它的标识）；是同时进行的另一件事，就在 alongside 里列出它们的标识，再写一次，时间照实写。",
	} {
		if !wtContains(rejected.Text, want) {
			t.Errorf("rejection = %s, want %s", rejected.Text, want)
		}
	}
	// 只确认了一条不够；写法带不带 a: 都可以。
	trip["alongside"] = []string{"a:" + coding}
	later.expectRejected(later.call("upsert_activity", wtActivityArguments(wtSpan(6, 28), trip)), "overlaps_existing")
	trip["alongside"] = []string{"a:" + coding, id}
	accepted := later.call("upsert_activity", wtActivityArguments(wtSpan(6, 28), trip))
	later.expectAccepted(accepted)
	// 已经并存的两条：之后更新其中一条不必再确认。
	later.expectAccepted(later.call("upsert_activity", wtActivityArguments(wtSpan(6, 31), map[string]any{
		"id": wtActivityID(t, accepted), "title": "订冲绳的酒店与租车", "evidence": []string{"o:obs-trip"},
	})))
}

// 把一条活动拉长到盖住另一条：与新建重复的一条是同一类错误，要确认。首尾相接、少量重叠不受影响。
func TestActivityWrite_stretchingOverAnotherActivityNeedsConfirmation(t *testing.T) {
	database, _ := wtActivitySeed(t)
	session := wtNewSession(t, database)
	id := wtActivityID(t, session.call("upsert_activity", wtActivityArguments(wtSpan(5, 30))))
	next := session.call("upsert_activity", wtActivityArguments(wtSpan(30, 50), map[string]any{"title": "回复评审意见"}))
	session.expectAccepted(next)
	session.expectAccepted(session.call("upsert_activity", wtActivityArguments(wtSpan(48, 80), map[string]any{"title": "运行全量测试"})))
	stretched := wtActivityArguments(wtSpan(5, 50), map[string]any{"id": id})
	session.expectRejected(session.call("upsert_activity", stretched), "overlaps_existing")
	stretched["alongside"] = []string{"a:" + wtActivityID(t, next)}
	session.expectAccepted(session.call("upsert_activity", stretched))
}

// 兜底时间线的占位活动不算重叠，也不能当作证据引用（MemoryWriter+Activities.swift:121-122、MemoryWriter.swift:571-576）。
// Swift 的这两条规则由 FallbackTimelineTests 与运行级的测试覆盖；这里直接对 Writer 验证。
func TestActivityWrite_GoOnly_placeholdersNeitherClashNorCountAsEvidence(t *testing.T) {
	database, _ := wtActivitySeed(t)
	placeholder, err := database.UpsertActivity(wtCtx, store.ActivityWrite{
		Day: "2026-10-19", Start: wtAt(5), End: wtAt(30), Title: "Xcode", Category: "other",
		Privacy: store.FixedPrivacy(domain.PrivacyVerdict{Level: wtL1, Basis: domain.BasisRule("fallback")}),
	}, nil, domain.AuthorSystem(OverviewPlaceholderOrigin), wtAt(31))
	if err != nil || placeholder.ID == "" {
		t.Fatalf("seed: %v", err)
	}
	session := wtNewSession(t, database)
	session.expectAccepted(session.call("upsert_activity", wtActivityArguments(wtSpan(5, 30))))
	cited := session.call("create_memory", map[string]any{
		"category": "work", "section": "Amai", "text": "重构方案的数据迁移一节已经改完", "privacy_level": 1,
		"evidence": []string{"a:" + placeholder.ID},
	})
	session.expectRejected(cited, "evidence_kind_not_allowed",
		"[a:"+placeholder.ID+"] 是没有模型时自动生成的占位记录，不是证据。引用它背后的感知数据（o:…）或内容块（b:…）。")
}

// MARK: 文字

// Swift: ActivityWriteTests.swift:titleAndSummaryAreChecked
func TestActivityWrite_titleAndSummaryAreChecked(t *testing.T) {
	database, _ := wtActivitySeed(t)
	session := wtNewSession(t, database)
	before := wtCount(t, database)
	cases := []struct {
		arguments map[string]any
		code      string
		message   string
	}{
		{wtActivityArguments(map[string]any{"title": "   "}), "empty_text", "title 不能为空。"},
		{wtActivityArguments(map[string]any{"title": strings.Repeat("很长的标题", 20)}), "text_too_long",
			"title 过长：最多 80 个字符，现在是 100 个。保留关键的名称、数字与结论，缩短后再写。"},
		{wtActivityArguments(map[string]any{"summary": strings.Repeat("很长的摘要。", 120)}), "text_too_long",
			"summary 过长：最多 600 个字符，现在是 720 个。保留关键的名称、数字与结论，缩短后再写。"},
		{wtActivityArguments(map[string]any{"summary": "把令牌 ghp_abcdefghijklmnopqrstuvwxyz0123456789 写进了配置"}), "contains_secret",
			"summary 里有形似密码、密钥、令牌或银行卡号的内容。这类内容不得写入，去掉后再写。"},
		{wtActivityArguments(map[string]any{"title": "标题里有\x00空字符"}), "invalid_text",
			"title 里有控制字符或改变文字方向的不可见字符。去掉它们，只保留正常的文字。"},
		{wtActivityArguments(map[string]any{"summary": "方向覆盖符‮反过来显示"}), "invalid_text",
			"summary 里有控制字符或改变文字方向的不可见字符。去掉它们，只保留正常的文字。"},
	}
	for _, c := range cases {
		session.expectRejected(session.call("upsert_activity", c.arguments), c.code, c.message)
	}
	// 超出参数定义的长度：宿主在校验参数时就拒绝，工具没有执行。
	huge := session.call("upsert_activity", wtActivityArguments(map[string]any{"summary": strings.Repeat("啊", 5000)}))
	if huge.Outcome != toolloop.OutcomeInvalidArguments {
		t.Errorf("oversized summary: outcome = %v", huge.Outcome)
	}
	// 活动不再有主题分类：多给的 category 字段在参数校验时就被拒绝。
	category := session.call("upsert_activity", wtActivityArguments(map[string]any{"category": "gaming"}))
	if category.Outcome != toolloop.OutcomeInvalidArguments {
		t.Errorf("category argument: outcome = %v", category.Outcome)
	}
	if wtCount(t, database) != before {
		t.Errorf("a rejected write changed the database")
	}
	if got := len(session.audit()); got != len(cases) {
		t.Errorf("audit has %d records, want %d (host-level rejections never reach the writer)", got, len(cases))
	}
}

// 摘要不能是屏幕文字的副本。
// Swift: ActivityWriteTests.swift:theSummaryMustNotCopyTheEvidence
func TestActivityWrite_theSummaryMustNotCopyTheEvidence(t *testing.T) {
	database := wtOpenStore(t)
	lines := []string{
		"底层架构重构方案：感知数据独立于理解，持久化不再被模型能力卡住",
		"第一阶段只建立主数据库与 Bridge 骨架，尚未在日常使用的实例上运行",
	}
	wtObserve(t, database, 10, "obs-doc", []wtLine{{lines[0], wtL1}, {lines[1], wtL1}})
	session := wtNewSession(t, database)
	copied := session.call("upsert_activity", wtActivityArguments(map[string]any{
		"summary": strings.Join(lines, " "), "evidence": []string{"o:obs-doc"},
	}))
	session.expectRejected(copied, "copies_evidence",
		"summary 的大部分是从证据原文里逐字抄来的。记录应当是整理后的陈述：用自己的话概括，只保留必要的名称、数字与期限。")
	// 被拒绝的说明不带原文。
	if wtContains(copied.Text, "Bridge 骨架") {
		t.Errorf("the rejection echoes the evidence: %s", copied.Text)
	}
	written := session.call("upsert_activity", wtActivityArguments(map[string]any{
		"summary": "阅读重构方案的开头部分，了解到第一阶段只搭主数据库与 Bridge 的骨架，还没有上线", "evidence": []string{"o:obs-doc"},
	}))
	session.expectAccepted(written)
}

// 给出的 category 必须是活动分类之一（工具不提供这个参数，只有内部调用会走到）。
// 对应 MemoryWriter+Activities.swift:19-22；Swift 没有单独的测试。
func TestActivityWrite_GoOnly_categoryMustBeKnownWhenGiven(t *testing.T) {
	database, _ := wtActivitySeed(t)
	session := wtNewSession(t, database)
	start, end := wtAt(5), wtAt(30)
	draft := ActivityDraft{Start: &start, End: &end, Title: "整理项目资料", PrivacyLevel: 1, Evidence: []string{"o:obs-plan"}}
	unknown := "gaming"
	draft.Category = &unknown
	outcome, err := session.writer.UpsertActivity(wtCtx, draft, session.principal())
	if err != nil || outcome.IsAccepted() {
		t.Fatalf("outcome = %+v, %v", outcome, err)
	}
	if outcome.Rejection.Code != "unknown_activity_category" ||
		outcome.Rejection.Message != "category 必须是以下之一：work、research、communication、reading、entertainment、idle、other。" {
		t.Errorf("rejection = %+v", outcome.Rejection)
	}
	idle := "idle"
	draft.Category = &idle
	outcome, err = session.writer.UpsertActivity(wtCtx, draft, session.principal())
	if err != nil || !outcome.IsAccepted() {
		t.Fatalf("outcome = %+v, %v", outcome, err)
	}
	if record := wtActivity(t, database, outcome.Target.ID); record.Category != "idle" {
		t.Errorf("category = %s", record.Category)
	}
}

// MARK: 存储层的拒绝

// Swift: ActivityWriteTests.swift:aDeletedTimeRangeCannotBeWrittenAgain
func TestActivityWrite_aDeletedTimeRangeCannotBeWrittenAgain(t *testing.T) {
	database, _ := wtActivitySeed(t)
	wtObserve(t, database, 70, "obs-later", []wtLine{{"之后的内容", wtL1}})
	// 用户删除了 03:00–04:00 的数据。
	if _, err := database.Erase(wtCtx, wtAt(0), wtAt(60), wtAt(200)); err != nil {
		t.Fatalf("erase: %v", err)
	}
	session := wtNewSession(t, database)
	result := session.call("upsert_activity", wtActivityArguments(wtSpan(50, 80), map[string]any{"evidence": []string{"o:obs-later"}}))
	session.expectRejected(result, "tombstoned",
		"这段时间的数据已被用户删除，不能再为它写活动记录。不要重试，也不要换一个时间范围写入同样的内容。")
	if got := wtCount(t, database).activities; got != 0 {
		t.Errorf("activities = %d", got)
	}
}

// 用户修改过的活动：标题与摘要保持用户的版本，只接受时间的延长与新的证据，并把这一点告诉模型。
// Swift: ActivityWriteTests.swift:aUserEditedActivityKeepsTheUsersText
func TestActivityWrite_aUserEditedActivityKeepsTheUsersText(t *testing.T) {
	database, blocks := wtActivitySeed(t)
	session := wtNewSession(t, database)
	id := wtActivityID(t, session.call("upsert_activity", wtActivityArguments()))
	existing := wtActivity(t, database, id)
	if _, err := database.UpsertActivity(wtCtx, store.ActivityWrite{
		ID: &id, Day: existing.Day, Start: existing.Start, End: existing.End, Title: "用户改过的标题", Summary: existing.Summary,
		Category: "work", Privacy: store.InheritedPrivacy(store.PrivacyFloor{}),
	}, nil, domain.AuthorUser(), wtAt(125)); err != nil {
		t.Fatalf("user edit: %v", err)
	}
	result := session.call("upsert_activity", wtActivityArguments(map[string]any{
		"end": wtTime(40), "title": "模型想改回去的标题", "evidence": []string{"o:obs-plan", wtBlockRef(blocks[1])}, "id": id,
	}))
	session.expectAccepted(result)
	if want := "活动 [a:" + id + "] 被用户修改过：标题、摘要与分类保持用户的版本，只接受了时间范围的延长与新的证据。不要再尝试改写它。"; !wtContains(result.Text, want) {
		t.Errorf("result = %s", result.Text)
	}
	record := wtActivity(t, database, id)
	if record.Title != "用户改过的标题" || !record.End.Equal(wtAt(40)) {
		t.Errorf("record = %+v", record)
	}
	if found := session.call("search_activities", map[string]any{}); !wtContains(found.Text, "用户修改过") {
		t.Errorf("search_activities = %s", found.Text)
	}
}
