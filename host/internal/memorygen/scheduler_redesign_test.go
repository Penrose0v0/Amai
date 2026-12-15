package memorygen

import (
	"context"
	"errors"
	"sync/atomic"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/host/internal/agent"
	"github.com/Penrose0v0/Amai/host/internal/store"
)

// 调度里按 Host–Client 架构重新设计的部分：晚到数据的补做、持久化的退避、多设备的入库水位、互斥、
// "能否做重活"的提示、系统睡眠的检测。Swift 没有对应的测试（Swift 没有这些情形，或者它们在进程内）。

// rgLate 写一条晚到的感知数据（时间早于增量游标）。
func rgLate(t *testing.T, database *store.Store, minute float64, id string) {
	t.Helper()
	wtObserve(t, database, minute, id, []wtLine{{"晚到的一行 迁移方案", wtL1}}, wtTitle("Plan.md"))
}

func rgPending(t *testing.T, database *store.Store) []store.PendingRegeneration {
	t.Helper()
	pending, err := database.PendingRegenerations(wtCtx)
	if err != nil {
		t.Fatal(err)
	}
	return pending
}

// rgCaughtUp：0–40 分钟的数据，增量游标在 38 分（第一次运行之后）。
func rgCaughtUp(t *testing.T, dir string, clock *sgClock) *store.Store {
	t.Helper()
	database := sgOpenStore(t, dir, clock)
	sgSeed(t, database)
	var runs atomic.Int64
	sgExpectTick(t, sgScheduler(t, database, clock, sgAgent(sgFinishing(t, &runs))).RunOnce(wtCtx), sgAgentRun("completed", true))
	return database
}

// 晚到的数据：范围在一次覆盖它的运行成功之后才移除；运行进行中、失败之后都还在；重启（新的 Scheduler、重新打开的数据库）之后仍在。
func TestRegeneration_pendingRangesSurviveUntilACoveringRunSucceeds(t *testing.T) {
	clock := newSGClock(wtAt(41))
	dir := t.TempDir()
	database := rgCaughtUp(t, dir, clock)
	rgLate(t, database, 15.5, "late-1")
	pending := rgPending(t, database)
	if len(pending) != 1 || !pending[0].Start.Equal(wtAt(15.5)) || pending[0].Reason != store.PendingReasonLateCapture {
		t.Fatalf("pending = %+v", pending)
	}

	// 补做运行失败：范围保留，进入退避。运行进行中范围也一直在。
	clock.Set(wtAt(42))
	var during atomic.Int64
	failing := sgScripted(func(_ context.Context, round int, _ []agent.Invocation) agent.Action {
		during.Store(int64(len(rgPending(t, database))))
		return agent.Calls(agent.Call("delete_everything"), agent.Call("delete_everything"), agent.Call("delete_everything"))
	})
	scheduler := sgScheduler(t, database, clock, sgAgent(failing))
	tick := scheduler.RunOnce(wtCtx)
	if tick.Kind != TickAgentRun || !tick.Regeneration || tick.Advanced || tick.Mode != ModeIncremental {
		t.Fatalf("tick = %+v", tick)
	}
	if during.Load() != 1 || len(rgPending(t, database)) != 1 {
		t.Fatalf("the range was removed before the run succeeded")
	}
	if run := sgLatestRun(t, database); !run.RangeStart.Equal(wtAt(15.5)) || !run.RangeEnd.Equal(wtAt(38)) {
		t.Fatalf("regeneration range = %v – %v", run.RangeStart, run.RangeEnd)
	}
	if cursor := sgCursor(t, database, IncrementalCursor); !sgTimeEqual(cursor, wtAt(38)) {
		t.Fatalf("a regeneration moved the cursor: %v", cursor)
	}

	// 重启：关掉数据库，重新打开，新的 Scheduler。范围与退避都还在。
	if err := database.Close(); err != nil {
		t.Fatal(err)
	}
	database = sgOpenStore(t, dir, clock)
	if len(rgPending(t, database)) != 1 {
		t.Fatalf("the range did not survive a restart")
	}
	var runs atomic.Int64
	restarted := sgScheduler(t, database, clock, sgAgent(sgFinishing(t, &runs)))
	if tick := restarted.RunOnce(wtCtx); tick.Kind != TickBackingOff || !tick.Until.Equal(wtAt(42).Add(30*time.Minute)) {
		t.Fatalf("tick after restart = %+v", tick)
	}
	if status := restarted.Status(); status.ConsecutiveFailures != 1 || status.LastFailureKind != FailureIncomplete || status.PendingRegenerations != 1 {
		t.Fatalf("status after restart = %+v", status)
	}
	if runs.Load() != 0 {
		t.Fatalf("ran during the back-off")
	}

	// 退避期满：先跑游标之后的新数据（与 Swift 相同的判断），再补做；补做成功之后范围移除。
	clock.Set(wtAt(73))
	sgExpectTick(t, restarted.RunOnce(wtCtx), sgAgentRun("completed", true))
	if len(rgPending(t, database)) != 1 {
		t.Fatalf("a normal run removed the range")
	}
	tick = restarted.RunOnce(wtCtx)
	if tick.Kind != TickAgentRun || !tick.Regeneration || !tick.Advanced {
		t.Fatalf("tick = %+v", tick)
	}
	if pending := rgPending(t, database); len(pending) != 0 {
		t.Fatalf("pending = %+v", pending)
	}
	if backoff, _ := database.GenerationBackoff(wtCtx); backoff != nil {
		t.Fatalf("the back-off was not cleared: %+v", backoff)
	}
	if status := restarted.Status(); status.ConsecutiveFailures != 0 || status.LastFailureKind != "" {
		t.Fatalf("status = %+v", status)
	}
	sgExpectTick(t, restarted.RunOnce(wtCtx), Tick{Kind: TickIdle})
}

// 开关关闭：范围只累积、对外可见，不运行。
func TestRegeneration_switchedOffRangesOnlyAccumulate(t *testing.T) {
	clock := newSGClock(wtAt(41))
	database := rgCaughtUp(t, t.TempDir(), clock)
	rgLate(t, database, 10, "late-a")
	rgLate(t, database, 25, "late-b")
	clock.Set(wtAt(42))
	var runs atomic.Int64
	scheduler := sgScheduler(t, database, clock, sgAgent(sgFinishing(t, &runs)), sgOptions(func(o *SchedulerOptions) {
		o.ProvisionalLateDataRegeneration = false
	}))
	sgExpectTick(t, scheduler.RunOnce(wtCtx), Tick{Kind: TickIdle})
	if runs.Load() != 0 {
		t.Fatalf("ran a regeneration while switched off")
	}
	visible, err := scheduler.PendingRegenerations(wtCtx)
	if err != nil || len(visible) != 2 || scheduler.Status().PendingRegenerations != 2 {
		t.Fatalf("pending = %+v, status = %+v, %v", visible, scheduler.Status(), err)
	}
	// 兜底时间线也不补做。
	fallback := sgScheduler(t, database, clock, func() Engine { return FallbackEngine("no model") })
	fallback.RunOnce(wtCtx)
	if len(rgPending(t, database)) != 2 {
		t.Fatalf("the fallback timeline touched the ranges")
	}
}

// 补做的那一天已经做过日终：补做成功之后记下"重新做日终"，按现有的日终运行重跑，成功之后移除；日终游标不动。
func TestRegeneration_aClosedDayIsClosedAgainAfterItsLateDataIsRegenerated(t *testing.T) {
	clock := newSGClock(wtAt(41))
	database := rgCaughtUp(t, t.TempDir(), clock)
	var runs atomic.Int64
	scheduler := sgScheduler(t, database, clock, sgAgent(sgFinishing(t, &runs)))
	clock.Set(wtBase.Add(22 * time.Hour))
	sgExpectTick(t, scheduler.RunOnce(wtCtx), sgAgentRun("completed", true))
	sgExpectTick(t, scheduler.RunOnce(wtCtx), sgTick(TickAgentRun, ModeDayClose, "completed", true))
	dayStart := startOfDay(wtBase, time.UTC)
	dayEnd := dayStart.Add(24 * time.Hour)

	rgLate(t, database, 15, "late-day")
	// 补做运行在晚到的数据收到之后才开始（同一时刻收到的数据不算被这次运行读到）。
	clock.Set(clock.Now().Add(time.Minute))
	tick := scheduler.RunOnce(wtCtx)
	if tick.Kind != TickAgentRun || tick.Mode != ModeIncremental || !tick.Regeneration || !tick.Advanced {
		t.Fatalf("tick = %+v", tick)
	}
	pending := rgPending(t, database)
	if len(pending) != 1 || pending[0].Reason != store.PendingReasonDayClose || !pending[0].Start.Equal(dayStart) || !pending[0].End.Equal(dayEnd) {
		t.Fatalf("pending = %+v", pending)
	}
	tick = scheduler.RunOnce(wtCtx)
	if tick.Kind != TickAgentRun || tick.Mode != ModeDayClose || !tick.Regeneration || !tick.Advanced {
		t.Fatalf("tick = %+v", tick)
	}
	if run := sgLatestRun(t, database); run.Mode != "day_close" || !run.RangeStart.Equal(dayStart) || !run.RangeEnd.Equal(dayEnd) {
		t.Fatalf("run = %+v", run)
	}
	if len(rgPending(t, database)) != 0 {
		t.Fatalf("pending = %+v", rgPending(t, database))
	}
	if cursor := sgCursor(t, database, DayCloseCursor); !sgTimeEqual(cursor, dayEnd) {
		t.Fatalf("day-close cursor = %v", cursor)
	}
	sgExpectTick(t, scheduler.RunOnce(wtCtx), Tick{Kind: TickIdle})
}

// chooseRegeneration 的边界：正常的计划优先；不越过增量游标与入库水位；不跨本地日；日终要等那一天的晚到数据补完。
func TestRegeneration_chooseRespectsCursorWatermarkAndDays(t *testing.T) {
	config := DefaultPlannerConfig()
	now := wtAt(24*60 + 120)
	late := func(minute float64) store.PendingRegeneration {
		return store.PendingRegeneration{Start: wtAt(minute), End: wtAt(minute), Reason: store.PendingReasonLateCapture, DeviceID: "phone"}
	}
	day := store.PendingRegeneration{Start: wtAt(-180), End: wtAt(-180 + 24*60), Reason: store.PendingReasonDayClose}
	planned := &Run{Mode: ModeIncremental, Start: now, End: now}
	if got := chooseRegeneration(planned, []store.PendingRegeneration{late(10)}, now, now, now, config, time.UTC); got != nil {
		t.Fatalf("a regeneration pre-empted the plan: %+v", got)
	}
	// 至多两小时。
	got := chooseRegeneration(nil, []store.PendingRegeneration{late(10)}, now, now, now, config, time.UTC)
	if got == nil || !got.run.Start.Equal(wtAt(10)) || !got.run.End.Equal(wtAt(130)) || got.dayClose {
		t.Fatalf("got = %+v", got)
	}
	// 不跨本地日（UTC 的这一天在 21:00 结束，即基准之后 21 小时）。
	got = chooseRegeneration(nil, []store.PendingRegeneration{late(20 * 60)}, now, now, now, config, time.UTC)
	if got == nil || !got.run.End.Equal(wtAt(21*60)) {
		t.Fatalf("got = %+v", got)
	}
	// 不越过增量游标与入库水位。
	got = chooseRegeneration(nil, []store.PendingRegeneration{late(10)}, now, wtAt(30), now, config, time.UTC)
	if got == nil || !got.run.End.Equal(wtAt(30)) {
		t.Fatalf("got = %+v", got)
	}
	if got = chooseRegeneration(nil, []store.PendingRegeneration{late(10)}, now, now, wtAt(5), config, time.UTC); got != nil {
		t.Fatalf("ran past the watermark: %+v", got)
	}
	// 那一天还有晚到数据，而且现在不能补（水位挡住）：日终等着。
	if got = chooseRegeneration(nil, []store.PendingRegeneration{late(10), day}, now, now, wtAt(5), config, time.UTC); got != nil {
		t.Fatalf("got = %+v", got)
	}
	got = chooseRegeneration(nil, []store.PendingRegeneration{day}, now, now, now, config, time.UTC)
	if got == nil || !got.dayClose || got.run.Mode != ModeDayClose || !got.run.Start.Equal(day.Start) {
		t.Fatalf("got = %+v", got)
	}
	// 那一天还没过宽限期：不做。
	if got = chooseRegeneration(nil, []store.PendingRegeneration{day}, day.End.Add(10*time.Minute), now, now, config, time.UTC); got != nil {
		t.Fatalf("got = %+v", got)
	}
}

// MARK: 退避

// 退避写进数据库：重启（新的 Scheduler）之后仍然有效；期满之后的一次成功清掉它。
func TestBackoff_survivesARestartAndClearsOnSuccess(t *testing.T) {
	clock := newSGClock(wtAt(41))
	database := sgSeeded(t, clock)
	sgExpectTick(t, sgScheduler(t, database, clock, sgAgent(sgFailing())).RunOnce(wtCtx), sgAgentRun("failed", false))
	backoff, err := database.GenerationBackoff(wtCtx)
	if err != nil || backoff == nil || !backoff.Until.Equal(wtAt(71)) || backoff.ConsecutiveFailures != 1 || backoff.LastFailureKind != "incomplete" {
		t.Fatalf("backoff = %+v, %v", backoff, err)
	}
	var runs atomic.Int64
	restarted := sgScheduler(t, database, clock, sgAgent(sgFinishing(t, &runs)))
	clock.Set(wtAt(70))
	if tick := restarted.RunOnce(wtCtx); tick.Kind != TickBackingOff {
		t.Fatalf("tick = %+v", tick)
	}
	// 第二次失败：计数累加（固定 30 分钟，不递增）。
	clock.Set(wtAt(71))
	sgExpectTick(t, sgScheduler(t, database, clock, sgAgent(sgFailing())).RunOnce(wtCtx), sgAgentRun("failed", false))
	if backoff, _ := database.GenerationBackoff(wtCtx); backoff == nil || backoff.ConsecutiveFailures != 2 || !backoff.Until.Equal(wtAt(101)) {
		t.Fatalf("backoff = %+v", backoff)
	}
	clock.Set(wtAt(101))
	sgExpectTick(t, restarted.RunOnce(wtCtx), sgAgentRun("completed", true))
	if backoff, _ := database.GenerationBackoff(wtCtx); backoff != nil {
		t.Fatalf("backoff = %+v", backoff)
	}
}

// MARK: 互斥

func TestScheduler_onlyOneAgentRunAtATime(t *testing.T) {
	clock := newSGClock(wtAt(41))
	database := sgSeeded(t, clock)
	started := make(chan struct{}, 4)
	release := make(chan struct{})
	blocking := sgScripted(func(ctx context.Context, round int, _ []agent.Invocation) agent.Action {
		if round == 0 {
			started <- struct{}{}
			select {
			case <-release:
			case <-ctx.Done():
			}
			return agent.Calls(sgOverviewCall(t))
		}
		return agent.FinishWith("done")
	})
	scheduler := sgScheduler(t, database, clock, sgAgent(blocking))

	// 定时运行进行中："识别人物"返回 busy。
	done := make(chan Tick, 1)
	go func() { done <- scheduler.RunOnce(wtCtx) }()
	<-started
	if got := scheduler.IdentifyPeople(wtCtx); got.Kind != PeopleBusy {
		t.Fatalf("identification = %+v", got)
	}
	release <- struct{}{}
	sgExpectTick(t, <-done, sgAgentRun("completed", true))

	// "识别人物"进行中：定时运行推迟。
	clock.Set(wtAt(70))
	identified := make(chan PeopleIdentification, 1)
	go func() { identified <- scheduler.IdentifyPeople(wtCtx) }()
	<-started
	sgExpectTick(t, scheduler.RunOnce(wtCtx), Tick{Kind: TickDeferred})
	release <- struct{}{}
	if got := <-identified; got.Kind != PeopleFinished {
		t.Fatalf("identification = %+v", got)
	}
	// "识别人物"不动游标；之后定时运行照常。
	if cursor := sgCursor(t, database, IncrementalCursor); !sgTimeEqual(cursor, wtAt(38)) {
		t.Fatalf("cursor = %v", cursor)
	}
	go func() { done <- scheduler.RunOnce(wtCtx) }()
	<-started
	release <- struct{}{}
	sgExpectTick(t, <-done, sgAgentRun("completed", true))
}

// "识别人物"是用户明确要求的操作：不受 ShouldRun、退避与系统睡眠的限制。
func TestScheduler_identificationIgnoresTheHeavyWorkGateAndBackOff(t *testing.T) {
	clock := newSGClock(wtAt(41))
	database := sgSeeded(t, clock)
	if _, err := database.RecordGenerationFailure(wtCtx, wtAt(100), "incomplete", clock.Now()); err != nil {
		t.Fatal(err)
	}
	scheduler := sgScheduler(t, database, clock, sgAgent(sgActions(agent.FinishWith("done"))),
		sgShouldRun(func() bool { return false }))
	if got := scheduler.IdentifyPeople(wtCtx); got.Kind != PeopleFinished || got.Completed {
		t.Fatalf("identification = %+v", got)
	}
}

// MARK: 入库水位

func TestWatermark_computeFromDeviceStates(t *testing.T) {
	now := wtAt(600)
	at := func(minute float64) *time.Time { v := wtAt(minute); return &v }
	wait := 10 * time.Minute
	cases := []struct {
		name    string
		devices []store.DeviceIngestState
		want    time.Time
		active  int
	}{
		{"no devices", nil, now, 0},
		// 不经发件流的本机设备（Swift 时代的数据、同进程写入）：与 Swift 相同，水位是"现在"。
		{"local only", []store.DeviceIngestState{{DeviceID: "local"}}, now, 0},
		{"one active device", []store.DeviceIngestState{{DeviceID: "mac", Streams: 1, ConfirmedThrough: at(598), LastConfirmedAt: at(599)}}, wtAt(598), 1},
		{"two devices, the slower holds", []store.DeviceIngestState{
			{DeviceID: "mac", Streams: 1, ConfirmedThrough: at(599), LastConfirmedAt: at(599)},
			{DeviceID: "phone", Streams: 2, ConfirmedThrough: at(595), LastConfirmedAt: at(596)},
		}, wtAt(595), 2},
		// 超过等待上限没有消息：不再等它。
		{"offline device", []store.DeviceIngestState{
			{DeviceID: "mac", Streams: 1, ConfirmedThrough: at(599), LastConfirmedAt: at(599)},
			{DeviceID: "phone", Streams: 1, ConfirmedThrough: at(300), LastConfirmedAt: at(589)},
		}, wtAt(599), 1},
		// 仍在补传、但落后太多：只等到"现在 − 等待上限"。
		{"backlog", []store.DeviceIngestState{{DeviceID: "phone", Streams: 1, ConfirmedThrough: at(100), LastConfirmedAt: at(599)}}, wtAt(590), 1},
		// 活跃、但水位以内还没有带时间的记录：同样按"现在 − 等待上限"。
		{"nothing confirmed yet", []store.DeviceIngestState{{DeviceID: "phone", Streams: 1, LastConfirmedAt: at(599)}}, wtAt(590), 1},
		{"revoked", []store.DeviceIngestState{{DeviceID: "old", Revoked: true, Streams: 1, ConfirmedThrough: at(10), LastConfirmedAt: at(599)}}, now, 0},
	}
	for _, c := range cases {
		got := ComputeIngestWatermark(now, c.devices, wait)
		if !got.Until.Equal(c.want) || got.ActiveDevices != c.active {
			t.Errorf("%s: watermark = %v (%d active), want %v (%d)", c.name, got.Until, got.ActiveDevices, c.want, c.active)
		}
	}
	if got := ComputeIngestWatermark(now, []store.DeviceIngestState{{DeviceID: "phone", Streams: 1, ConfirmedThrough: at(0), LastConfirmedAt: at(599)}}, 0); !got.Until.Equal(now.Add(-DefaultOfflineDeviceWait)) {
		t.Errorf("default wait: %v", got.Until)
	}
}

// wmWrite 经设备的发件流写一条采集。
func wmWrite(t *testing.T, database *store.Store, device string, seq int64, minute float64, received time.Time) {
	t.Helper()
	id := device + "-" + time.Duration(seq).String()
	if _, err := database.Write(wtCtx, store.SealedBatch{
		Capture: store.CaptureWrite{
			ID: id, WallTime: wtAt(minute), MonoTime: uint64(seq), TriggerKind: "timer", Origin: "batch",
			Observations: []store.ObservationWrite{{
				ID: "obs-" + id, Scope: "window", IsFocused: true, OCRState: "fresh", RedactionVersion: 1,
				Context: store.ContextWrite{CloudCheck: "test"},
				Blocks:  []store.BlockWrite{{Text: "第 " + id + " 行 迁移方案", Privacy: wtVerdict(wtL1), CloudCheck: "test"}},
			}},
		},
		Stream:     store.StreamRef{DeviceID: device, StreamID: device + "-stream", Seq: seq},
		ReceivedAt: received,
	}); err != nil {
		t.Fatalf("write %s: %v", id, err)
	}
}

// 多设备：调度器的入库水位由存储层各设备的发件流状态得出（没有注入 IngestedUntil）；离线设备不无限拖住水位。
func TestWatermark_multipleDevicesHoldTheScheduleUntilTheWaitLimit(t *testing.T) {
	clock := newSGClock(wtAt(41))
	database := sgOpenStore(t, t.TempDir(), clock)
	for _, device := range []string{"mac", "phone"} {
		if err := database.RegisterDevice(wtCtx, store.Device{ID: device, Name: device, Platform: "test", Roles: []string{"sensor"}}, clock.Now()); err != nil {
			t.Fatal(err)
		}
	}
	// mac 一直在上报到 40 分；phone 只到 35 分，最后一次是 39 分收到的（还在等待上限之内）。
	for minute := 0; minute <= 40; minute++ {
		wmWrite(t, database, "mac", int64(minute+1), float64(minute), wtAt(float64(minute)))
	}
	for minute := 0; minute <= 35; minute++ {
		wmWrite(t, database, "phone", int64(minute+1), float64(minute)+0.5, wtAt(39))
	}
	watermarkAt := func(now time.Time) IngestWatermark {
		t.Helper()
		watermark, err := StoreIngestWatermark(wtCtx, database, now, DefaultOfflineDeviceWait)
		if err != nil {
			t.Fatal(err)
		}
		return watermark
	}
	if watermark := watermarkAt(clock.Now()); !watermark.Until.Equal(wtAt(35.5)) || len(watermark.HeldBy) != 2 || watermark.ActiveDevices != 2 {
		t.Fatalf("watermark = %+v", watermark)
	}

	var runs atomic.Int64
	scheduler := sgScheduler(t, database, clock, sgAgent(sgFinishing(t, &runs)), sgDeps(func(d *SchedulerDependencies) {
		d.IngestedUntil = nil
	}))
	// 水位停在 phone 已确认到的 35.5 分：这一段到那里为止（不是 Swift 单机时的"现在 − 3 分钟"）。
	sgExpectTick(t, scheduler.RunOnce(wtCtx), sgAgentRun("completed", true))
	if cursor := sgCursor(t, database, IncrementalCursor); !sgTimeEqual(cursor, wtAt(35.5)) {
		t.Fatalf("cursor = %v", cursor)
	}
	// phone 超过等待上限没有消息：不再等它，水位是 mac 已确认到的时间。
	if watermark := watermarkAt(wtAt(50)); !watermark.Until.Equal(wtAt(40)) || len(watermark.HeldBy) != 1 || watermark.HeldBy[0] != "mac" {
		t.Fatalf("watermark = %+v", watermark)
	}
	// 两台都不再上报：水位回到"现在"，剩下的数据照常处理。
	clock.Set(wtAt(61))
	if watermark := watermarkAt(clock.Now()); !watermark.Until.Equal(wtAt(61)) || watermark.ActiveDevices != 0 {
		t.Fatalf("watermark = %+v", watermark)
	}
	sgExpectTick(t, scheduler.RunOnce(wtCtx), sgAgentRun("completed", true))
	if cursor := sgCursor(t, database, IncrementalCursor); !sgTimeEqual(cursor, wtAt(58)) {
		t.Fatalf("cursor = %v", cursor)
	}
	// phone 回来补传：落在游标之前的是晚到的数据，记入待补做。
	wmWrite(t, database, "phone", 37, 20, wtAt(61))
	if pending := rgPending(t, database); len(pending) != 1 || pending[0].DeviceID != "phone" || !pending[0].Start.Equal(wtAt(20)) {
		t.Fatalf("pending = %+v", pending)
	}
}

// MARK: 能否做重活

type ghSource struct {
	active bool
	err    error
}

func (s ghSource) InteractiveRecentlyActive(context.Context) (bool, error) { return s.active, s.err }

func TestHeavyWorkGate_signalsAndTheirAbsence(t *testing.T) {
	now := wtAt(0)
	yes, no := true, false
	clock := func() time.Time { return now }
	hint := func(power, assistant *bool, age time.Duration) RuntimeHints {
		box := &RuntimeHintBox{}
		box.Set(RuntimeHint{HeavyWorkAllowed: power, AssistantRecentlyActive: assistant, ReportedAt: now.Add(-age)})
		return box
	}
	cases := []struct {
		name string
		gate HeavyWorkGate
		want bool
	}{
		{"no signals", HeavyWorkGate{}, true},
		{"power saver", HeavyWorkGate{Hints: hint(&no, nil, 0), Now: clock}, false},
		{"power fine", HeavyWorkGate{Hints: hint(&yes, &no, 0), Now: clock}, true},
		{"assistant in use", HeavyWorkGate{Hints: hint(&yes, &yes, 0), Now: clock}, false},
		{"stale hint", HeavyWorkGate{Hints: hint(&no, &yes, 3*time.Minute), Now: clock}, true},
		{"unknown fields", HeavyWorkGate{Hints: hint(nil, nil, 0), Now: clock}, true},
		{"inference busy", HeavyWorkGate{InteractiveInference: InteractiveInference(ghSource{active: true}, 0)}, false},
		{"inference unreachable", HeavyWorkGate{InteractiveInference: InteractiveInference(ghSource{err: errors.New("down")}, 0)}, true},
		{"always allow", HeavyWorkGate{AlwaysAllow: true, Hints: hint(&no, &yes, 0), Now: clock}, true},
		{"cleared", HeavyWorkGate{Hints: func() RuntimeHints { b := hint(&no, nil, 0).(*RuntimeHintBox); b.Clear(); return b }(), Now: clock}, true},
	}
	for _, c := range cases {
		if got := c.gate.Allowed(wtCtx); got != c.want {
			t.Errorf("%s: allowed = %v, want %v", c.name, got, c.want)
		}
	}
}

// MARK: 系统睡眠

func TestSleepMeter_wallMinusAwakeTime(t *testing.T) {
	wall := wtAt(0)
	var awake time.Duration
	meter := NewSleepMeterWithClocks(func() time.Time { return wall }, func() time.Duration { return awake })
	if meter.Asleep() != 0 {
		t.Fatal("the first reading is not zero")
	}
	// 醒着走了一分钟。
	wall, awake = wall.Add(time.Minute), awake+time.Minute
	if meter.Asleep() != 0 {
		t.Fatal("awake time counted as sleep")
	}
	// 睡了 15 分钟（墙钟走、单调钟不走），醒来又走了 1 分钟。
	wall, awake = wall.Add(16*time.Minute), awake+time.Minute
	if got := meter.Asleep(); got != 15*time.Minute {
		t.Fatalf("asleep = %v", got)
	}
	// NTP 的慢速校正（千分之一以内）不计。
	wall, awake = wall.Add(10*time.Minute+500*time.Millisecond), awake+10*time.Minute
	if got := meter.Asleep(); got != 15*time.Minute {
		t.Fatalf("slew counted: %v", got)
	}
	// 墙钟往回拨：累计不减少。
	wall, awake = wall.Add(-time.Hour), awake+time.Minute
	if got := meter.Asleep(); got != 15*time.Minute {
		t.Fatalf("asleep decreased: %v", got)
	}
	// 系统的时钟：连读两次，没有睡眠。
	system := NewSleepMeter()
	system.Asleep()
	if got := system.Asleep(); got != 0 {
		t.Fatalf("system meter = %v", got)
	}
}
