package memorygen

import (
	"context"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
	"github.com/Penrose0v0/Amai/src/hub/internal/toolloop"
)

// 无模型的兜底时间线，以及它与记忆生成 Agent 的关系。对应 Tests/AmaiMemoryAgentTests/FallbackTimelineTests.swift（7 个）。
// 全部是合成数据。

// fbSeeded：0–20 分钟在 Xcode 里写代码（每分钟一次，有输入），30–40 分钟空闲，50 分钟一次被隐私设置跳过。
func fbSeeded(t *testing.T) *store.Store {
	t.Helper()
	database := wtOpenStore(t)
	verdict := wtVerdict(wtL1)
	app, bundle, title := "Xcode", "com.apple.dt.Xcode", "Plan.md"
	display, window := uint32(1), uint32(4)
	context := store.ContextWrite{
		AppName: &app, BundleID: &bundle, WindowTitle: &title, AppPrivacy: verdict, TitlePrivacy: verdict, CloudCheck: "test",
	}
	write := func(capture store.CaptureWrite) {
		t.Helper()
		if _, err := database.Write(wtCtx, store.SealedBatch{Capture: capture}); err != nil {
			t.Fatal(err)
		}
	}
	for minute := 0; minute <= 20; minute++ {
		n := strconv.Itoa(minute)
		idle := 2.0
		write(store.CaptureWrite{
			ID: "c-" + n, WallTime: wtAt(float64(minute)), MonoTime: uint64(minute)*60*1e9 + 1, TriggerKind: "click",
			IdleSeconds: &idle, Origin: "test",
			Observations: []store.ObservationWrite{{
				ID: "obs-" + n, Scope: "window", DisplayID: &display, WindowID: &window, Context: context, IsFocused: true,
				Blocks: []store.BlockWrite{{
					Text: "第 " + n + " 行 迁移方案", Box: &store.Box{X: 0.1, Y: 0.1, Width: 0.4, Height: 0.03},
					Privacy: verdict, CloudCheck: "test",
				}},
				OCRState: "fresh", RedactionVersion: 1,
			}},
		})
	}
	for minute := 30; minute <= 40; minute++ {
		n := strconv.Itoa(minute)
		idle := 900.0
		write(store.CaptureWrite{
			ID: "idle-" + n, WallTime: wtAt(float64(minute)), MonoTime: uint64(minute)*60*1e9 + 1, TriggerKind: "timer",
			IdleSeconds: &idle, Origin: "test",
			Observations: []store.ObservationWrite{{
				ID: "obs-idle-" + n, Scope: "window", DisplayID: &display, WindowID: &window, Context: context, IsFocused: true,
				OCRState: "empty", RedactionVersion: 1,
			}},
		})
	}
	reason := "excludedApp"
	write(store.CaptureWrite{
		ID: "skip", WallTime: wtAt(50), MonoTime: 50*60*1e9 + 1, TriggerKind: "timer", SkipReason: &reason, Origin: "test",
	})
	return database
}

func fbTimeline(database *store.Store) FallbackTimeline {
	return FallbackTimeline{
		Store: database, Language: LanguageZhHans, Location: time.UTC, Now: func() time.Time { return wtAt(130) },
	}
}

func fbFill(t *testing.T, database *store.Store, from, to time.Time, origins map[string]bool) FallbackReport {
	t.Helper()
	report, err := fbTimeline(database).Fill(wtCtx, from, to, origins)
	if err != nil {
		t.Fatalf("fill: %v", err)
	}
	return report
}

func fbFirst(activities []store.ActivityRecord, origin string) *store.ActivityRecord {
	for i := range activities {
		if activities[i].Origin == origin {
			return &activities[i]
		}
	}
	return nil
}

// Swift: FallbackTimelineTests.fillsTheTimelineWithoutAModelAndIsIdempotent
func TestFallbackTimeline_fillsTheTimelineWithoutAModelAndIsIdempotent(t *testing.T) {
	database := fbSeeded(t)
	report := fbFill(t, database, wtBase, wtAt(60), nil)
	if report.Created < 2 {
		t.Fatalf("report = %+v", report)
	}
	written := sgActivities(t, database)
	work := fbFirst(written, OverviewPlaceholderOrigin)
	if work == nil || !strings.Contains(work.Title, "Xcode") || !strings.Contains(work.Title, "Plan.md") ||
		!strings.Contains(work.Summary, "未经模型理解") {
		t.Fatalf("work = %+v", work)
	}
	idle := fbFirst(written, IdlePlaceholderOrigin)
	if idle == nil || idle.Title != "离开或空闲" {
		t.Fatalf("idle = %+v", idle)
	}
	for i := range written {
		if !IsPlaceholderActivity(&written[i]) {
			t.Fatalf("not a placeholder: %+v", written[i])
		}
	}
	// 等级从关键证据继承：这一段的感知数据都是 L1。
	if !wtLevelIs(work.PrivacyLevel, domain.Personal) {
		t.Fatalf("level = %v", work.PrivacyLevel)
	}
	// 重复调用不产生新行。
	again := fbFill(t, database, wtBase, wtAt(60), nil)
	if again.Created != 0 || again.Unchanged != report.Created || len(sgActivities(t, database)) != len(written) {
		t.Fatalf("again = %+v", again)
	}
}

// Swift: FallbackTimelineTests.theAgentReplacesPlaceholdersAndCannotCiteThem
func TestFallbackTimeline_theAgentReplacesPlaceholdersAndCannotCiteThem(t *testing.T) {
	database := fbSeeded(t)
	fbFill(t, database, wtBase, wtAt(60), nil)
	placeholder := fbFirst(sgActivities(t, database), OverviewPlaceholderOrigin)
	if placeholder == nil {
		t.Fatal("no placeholder")
	}
	session := wtNewSession(t, database)
	// 占位不是证据。
	session.expectRejected(session.call("create_memory", map[string]any{
		"category": "work", "section": "Amai", "text": "在写迁移方案", "privacy_level": 1, "evidence": []string{"a:" + placeholder.ID},
	}), "evidence_kind_not_allowed")
	// 正式的活动与占位大段重叠也可以写。
	session.expectAccepted(session.call("upsert_activity", map[string]any{
		"start": wtTime(0), "end": wtTime(20), "title": "编写数据迁移方案", "privacy_level": 1, "evidence": []string{"o:obs-3"},
	}))
	// 兜底时间线再跑一次：被正式活动覆盖的段不再写占位。
	if refill := fbFill(t, database, wtBase, wtAt(60), nil); refill.Covered < 1 {
		t.Fatalf("refill = %+v", refill)
	}
}

func fbTask(database *store.Store, executor toolloop.Executor) Task {
	return Task{
		Store: database, Executor: executor, Language: LanguageZhHans, Location: time.UTC, Config: DefaultTaskConfig(),
		Now: func() time.Time { return wtAt(130) }, Logger: wtQuietLogger(),
	}
}

func fbOverviewCall(t *testing.T) toolloop.ScriptedCall {
	return toolloop.Call("get_perception_overview", wtJSON(t, map[string]any{"from": wtTime(0), "to": wtTime(60)}))
}

// Swift: FallbackTimelineTests.aCompletedRunClearsTheCoveredPlaceholdersOnly
func TestFallbackTimeline_aCompletedRunClearsTheCoveredPlaceholdersOnly(t *testing.T) {
	database := fbSeeded(t)
	fbFill(t, database, wtBase, wtAt(60), nil)
	executor := sgActions(
		toolloop.Calls(fbOverviewCall(t)),
		toolloop.Calls(toolloop.Call("upsert_activity", wtJSON(t, map[string]any{
			"start": wtTime(0), "end": wtTime(20), "title": "编写数据迁移方案", "privacy_level": 1, "evidence": []string{"o:obs-3"},
		}))),
		toolloop.FinishWith("写了一条活动。"),
	)
	outcome, err := fbTask(database, executor).Run(wtCtx, Run{Mode: ModeIncremental, Start: wtBase, End: wtAt(60)}, nil)
	if err != nil || outcome.Result.Status() != toolloop.StatusCompleted {
		t.Fatalf("run: %v %s", err, outcome.StatusLabel())
	}
	after := sgActivities(t, database)
	if fbFirst(after, OverviewPlaceholderOrigin) != nil {
		t.Fatalf("the covered overview placeholder is still there")
	}
	// Agent 没有描述的空闲时段保留占位。
	if fbFirst(after, IdlePlaceholderOrigin) == nil {
		t.Fatalf("the idle placeholder was removed")
	}
	found := false
	for _, activity := range after {
		found = found || activity.Title == "编写数据迁移方案"
	}
	if !found {
		t.Fatalf("the agent's activity is missing")
	}
}

// 没有跑过兜底时间线时，Agent 正常完成的运行也会把空闲与隐私暂停的时段写下（规则活动，不调用模型），但不写活动段的占位。
// Swift: FallbackTimelineTests.aCompletedRunWritesIdleAndPrivacyGapsByRule
func TestFallbackTimeline_aCompletedRunWritesIdleAndPrivacyGapsByRule(t *testing.T) {
	database := fbSeeded(t)
	executor := sgScripted(func(_ context.Context, round int, _ []toolloop.Invocation) toolloop.Action {
		if round == 0 {
			return toolloop.Calls(fbOverviewCall(t))
		}
		return toolloop.FinishWith("没有写活动。")
	})
	run := Run{Mode: ModeIncremental, Start: wtBase, End: wtAt(60)}
	if outcome, err := fbTask(database, executor).Run(wtCtx, run, nil); err != nil || outcome.Result.Status() != toolloop.StatusCompleted {
		t.Fatalf("run: %v %s", err, outcome.StatusLabel())
	}
	after := sgActivities(t, database)
	idle := fbFirst(after, IdlePlaceholderOrigin)
	if idle == nil || idle.Category != "idle" || fbFirst(after, PrivacyPlaceholderOrigin) == nil || fbFirst(after, OverviewPlaceholderOrigin) != nil {
		t.Fatalf("after = %+v", after)
	}
	// 重跑同一段不重复写。
	if _, err := fbTask(database, executor).Run(wtCtx, run, nil); err != nil {
		t.Fatal(err)
	}
	if len(sgActivities(t, database)) != len(after) {
		t.Fatalf("rerunning wrote more placeholders")
	}
}

// 暂停按原因命名；一次次增量运行接续写下的暂停并成一条，而不是每 20 分钟一条。
// Swift: FallbackTimelineTests.consecutivePausedSlicesMergeIntoOneEntry
func TestFallbackTimeline_consecutivePausedSlicesMergeIntoOneEntry(t *testing.T) {
	clock := newSGClock(wtAt(41))
	database := sgPausedStore(t, clock)
	fbFill(t, database, wtBase, wtAt(20.5), RuleOrigins)
	fbFill(t, database, wtAt(20.5), wtAt(40.5), RuleOrigins)
	written := sgActivities(t, database)
	if len(written) != 1 {
		t.Fatalf("written = %+v", written)
	}
	paused := written[0]
	if paused.Title != "已暂停记录" || !paused.Start.Equal(wtBase) || paused.End.Before(wtAt(40)) {
		t.Fatalf("paused = %+v", paused)
	}
}

// 空闲占位让给正式活动：重叠的部分切掉，不再与活动重叠几分钟。
// Swift: FallbackTimelineTests.idlePlaceholdersAreTrimmedAroundFormalActivities
func TestFallbackTimeline_idlePlaceholdersAreTrimmedAroundFormalActivities(t *testing.T) {
	database := fbSeeded(t)
	if _, err := database.UpsertActivity(wtCtx, store.ActivityWrite{
		Day: activityDay(wtAt(25), time.UTC), Start: wtAt(25), End: wtAt(34), Title: "看视频", Category: "other",
		Status: store.ActivityClosed, Privacy: store.InheritedPrivacy(store.PrivacyFloor{}),
	}, nil, domain.AuthorUser(), wtAt(130)); err != nil {
		t.Fatal(err)
	}
	fbFill(t, database, wtBase, wtAt(60), RuleOrigins)
	var idle []store.ActivityRecord
	for _, activity := range sgActivities(t, database) {
		if activity.Origin == IdlePlaceholderOrigin {
			idle = append(idle, activity)
		}
	}
	if len(idle) == 0 {
		t.Fatalf("no idle placeholder")
	}
	for _, activity := range idle {
		if activity.Start.Before(wtAt(34)) {
			t.Fatalf("idle placeholder overlaps the activity: %+v", activity)
		}
	}
}

// Swift: FallbackTimelineTests.aUserEditedPlaceholderBelongsToTheUser
func TestFallbackTimeline_aUserEditedPlaceholderBelongsToTheUser(t *testing.T) {
	database := fbSeeded(t)
	fbFill(t, database, wtBase, wtAt(60), nil)
	placeholder := fbFirst(sgActivities(t, database), OverviewPlaceholderOrigin)
	if placeholder == nil {
		t.Fatal("no placeholder")
	}
	id := placeholder.ID
	if _, err := database.UpsertActivity(wtCtx, store.ActivityWrite{
		ID: &id, Day: placeholder.Day, Start: placeholder.Start, End: placeholder.End, Title: "写论文的迁移章节",
		Category: "work", Status: store.ActivityClosed, Privacy: store.InheritedPrivacy(store.PrivacyFloor{}),
	}, nil, domain.AuthorUser(), wtAt(130)); err != nil {
		t.Fatal(err)
	}
	edited := wtActivity(t, database, id)
	if IsPlaceholderActivity(edited) {
		t.Fatalf("a user-edited placeholder is still a placeholder")
	}
	// 再跑兜底时间线：用户改过的不删，也不在同一段再写一条占位。
	if refill := fbFill(t, database, wtBase, wtAt(60), nil); refill.Removed != 0 {
		t.Fatalf("refill = %+v", refill)
	}
	if wtActivity(t, database, id).Title != "写论文的迁移章节" {
		t.Fatalf("the user's title changed")
	}
}

// 几台设备：活动段各写各的，可以重叠；只要有一台在用就不是"离开或空闲"，两台都空闲的时间只写一次。
func TestFallbackTimeline_severalDevices(t *testing.T) {
	database := fbSeeded(t) // Hub 自己的设备：0–20 分钟写代码，30–40 空闲，50 跳过一次
	if err := database.RegisterDevice(wtCtx, store.Device{ID: "air", Name: "air", Platform: "macos", Roles: []string{"sensor"}}, wtBase); err != nil {
		t.Fatal(err)
	}
	app, bundle, title := "Safari", "com.apple.Safari", "酒店预订"
	verdict := wtVerdict(wtL1)
	for minute := 5; minute <= 45; minute++ {
		n := strconv.Itoa(minute)
		idle := 2.0
		if minute >= 35 { // 35 分钟起也没有人用
			idle = 900
		}
		if _, err := database.Write(wtCtx, store.SealedBatch{
			Stream: store.StreamRef{DeviceID: "air", StreamID: "s", Seq: int64(minute)},
			Capture: store.CaptureWrite{
				ID: "air-" + n, WallTime: wtAt(float64(minute) + 0.25), MonoTime: uint64(minute)*60*1e9 + 1, TriggerKind: "timer", IdleSeconds: &idle, Origin: "test",
				Observations: []store.ObservationWrite{{
					ID: "obs-air-" + n, Scope: "window", IsFocused: true, OCRState: "fresh", RedactionVersion: 1,
					Context: store.ContextWrite{AppName: &app, BundleID: &bundle, WindowTitle: &title, AppPrivacy: verdict, TitlePrivacy: verdict, CloudCheck: "test"},
					Blocks:  []store.BlockWrite{{Text: "第 " + n + " 间 海景房", Privacy: verdict, CloudCheck: "test"}},
				}},
			},
		}); err != nil {
			t.Fatal(err)
		}
	}
	fbFill(t, database, wtBase, wtAt(60), nil)
	written := sgActivities(t, database)
	var work, idle []store.ActivityRecord
	for _, activity := range written {
		switch activity.Origin {
		case OverviewPlaceholderOrigin:
			work = append(work, activity)
		case IdlePlaceholderOrigin:
			idle = append(idle, activity)
		}
	}
	covered := map[string]time.Duration{}
	for _, activity := range work {
		if len(activity.Apps) != 1 { // 一条只来自一台设备
			t.Fatalf("apps = %v", activity.Apps)
		}
		covered[activity.Apps[0]] += activity.End.Sub(activity.Start)
	}
	// 两台各自完整，时间照实重叠。
	if covered["com.apple.dt.Xcode"] < 19*time.Minute || covered[bundle] < 29*time.Minute {
		t.Fatalf("covered = %v", covered)
	}
	// Air 用到 35 分钟：Hub 那台 30–35 的空闲不算。两台空闲的并集只写一条；40 分钟起 Hub 那台是隐私跳过，写跳过、不写空闲。
	if len(idle) != 1 || !idle[0].Start.Equal(wtAt(35.25)) || !idle[0].End.Equal(wtAt(40)) {
		t.Fatalf("idle = %+v", idle)
	}
	if skipped := fbFirst(written, PrivacyPlaceholderOrigin); skipped == nil || skipped.Start.Before(wtAt(40)) {
		t.Fatalf("skipped = %+v", skipped)
	}
	before := len(written)
	if again := fbFill(t, database, wtBase, wtAt(60), nil); again.Created != 0 || len(sgActivities(t, database)) != before {
		t.Fatalf("again = %+v", again)
	}
}
