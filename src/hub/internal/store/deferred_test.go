package store

import (
	"fmt"
	"testing"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// MARK: DeferredRecognitionStoreTests（DeferredRecognitionStoreTests.swift）
// 事后识别的存储层：待识别的记录、指向同一张画面的更早一条、补上文字、墓碑与删除。

var deferredFrame = Rect{X: 0, Y: 0, Width: 600, Height: 800}

type deferredSpec struct {
	sameAs *string
	title  string
	rawRef string
}

// deferredCapture：一次窗口级采集，一个窗口，文字待事后识别。标识与 Swift 相同："c-<秒>" 与 "o-<秒>"。
func deferredCapture(t float64, mods ...func(*deferredSpec)) SealedBatch {
	spec := deferredSpec{title: "main.swift", rawRef: "2026-10-19/seg_d1.mp4#3"}
	for _, m := range mods {
		m(&spec)
	}
	return SealedBatch{Capture: CaptureWrite{
		ID: fmt.Sprintf("c-%.1f", t), WallTime: at(t), MonoTime: uint64(t*1e9) + 1, TriggerKind: "click", Origin: "batch",
		Observations: []ObservationWrite{{
			ID: fmt.Sprintf("o-%.1f", t), Scope: "window", DisplayID: u32(1), WindowID: u32(7),
			Context:   ContextWrite{AppName: Str("Editor"), BundleID: Str("com.example.editor"), WindowTitle: &spec.title, CloudCheck: "test"},
			IsFocused: true, OCRState: "deferred", RedactionVersion: 2, Frame: &deferredFrame,
			AXBlocks: []BlockWrite{{Kind: "ax_node", Text: fmt.Sprintf("Sidebar outline %.1f", t), CloudCheck: "test"}}, AXState: "fresh",
			Deferred: &DeferredOCRWrite{
				Reason: "deferred", RawRef: spec.rawRef, Region: Box{X: 0, Y: 0, Width: 0.6, Height: 1},
				VisibleParts: []Box{{X: 0, Y: 0, Width: 1, Height: 0.5}}, Coverage: deferredFrame, SameAs: spec.sameAs,
			},
		}},
	}}
}

func sameAs(id string) func(*deferredSpec)  { return func(d *deferredSpec) { d.sameAs = &id } }
func rawRef(ref string) func(*deferredSpec) { return func(d *deferredSpec) { d.rawRef = ref } }
func deferredText(id, line string) DeferredTextWrite {
	return DeferredTextWrite{
		ObservationID: id, OCRState: "fresh",
		Blocks: []BlockWrite{{Text: line, Box: &Box{X: 0.1, Y: 0.1, Width: 0.5, Height: 0.04}, Confidence: f32(0.9), CloudCheck: "test"}},
	}
}

func pendingTasks(t *testing.T, s *Store, now float64) []DeferredRecognitionTask {
	t.Helper()
	tasks, err := s.PendingDeferredRecognitions(ctxBg, owner, at(now), 20)
	noError(t, err)
	return tasks
}

func complete(t *testing.T, s *Store, results ...DeferredTextWrite) DeferredCompletionOutcome {
	t.Helper()
	outcome, err := s.CompleteDeferredRecognition(ctxBg, results, StreamRef{}, at(1000))
	noError(t, err)
	return outcome
}

func taskIDs(tasks []DeferredRecognitionTask) []string {
	out := make([]string, len(tasks))
	for i, task := range tasks {
		out[i] = task.ObservationID
	}
	return out
}

func TestDeferredRecognition_ADeferredObservationKeepsEverythingButTheTextAndQueuesOneRecognition(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, deferredCapture(0))
	mustWrite(t, s, deferredCapture(2, sameAs("o-0.0")))
	mustWrite(t, s, deferredCapture(4, sameAs("o-2.0")))

	detail := requireObservation(t, s, owner, "o-0.0")
	equal(t, "ocr state", detail.OCRState, "deferred")
	equal(t, "blocks", len(detail.Blocks), 0)
	equalSlices(t, "ax texts", blockTexts(detail.AXBlocks), []string{"Sidebar outline 0.0"})
	equal(t, "title", str(detail.WindowTitle), "main.swift")
	equal(t, "frame", *detail.Frame, deferredFrame)
	st := stats(t, s)
	equal(t, "deferred observations", st.DeferredObservations, 3)
	equal(t, "deferred recognitions", st.DeferredRecognitions, 1)
	observations, recognitions, err := s.DeferredRecognitionCounts(ctxBg)
	noError(t, err)
	equal(t, "counts", [2]int{observations, recognitions}, [2]int{3, 1})
	earliest, err := s.EarliestPendingDeferredRecognition(ctxBg)
	noError(t, err)
	equal(t, "earliest pending", *earliest, at(0))

	// 只有一个任务；指向"指向者"的那条被折叠到最早的一条上（链只有一层）。
	tasks := pendingTasks(t, s, 10)
	equal(t, "tasks", len(tasks), 1)
	task := tasks[0]
	equal(t, "task id", task.ObservationID, "o-0.0")
	var targets []string
	for _, target := range task.Targets {
		targets = append(targets, target.ObservationID)
		equal(t, "target title", str(target.WindowTitle), "main.swift")
		equal(t, "target belongs to app", target.ContentBelongsToApp, true)
	}
	equalSlices(t, "targets", targets, []string{"o-0.0", "o-2.0", "o-4.0"})
	equal(t, "raw ref", task.RawRef, "2026-10-19/seg_d1.mp4#3")
	equal(t, "region", task.Region, Box{X: 0, Y: 0, Width: 0.6, Height: 1})
	equalSlices(t, "visible parts", task.VisibleParts, []Box{{X: 0, Y: 0, Width: 1, Height: 0.5}})
	equal(t, "coverage", task.Coverage, deferredFrame)
	equal(t, "frame", task.Frame, deferredFrame)

	// 补上：三条都有了文字，等待结束。
	var results []DeferredTextWrite
	for _, id := range targets {
		results = append(results, deferredText(id, "let inventory = build()"))
	}
	outcome := complete(t, s, results...)
	equal(t, "outcome", [3]int{outcome.Completed, outcome.Gone, outcome.NewBlocks}, [3]int{3, 0, 1})
	for _, id := range targets {
		filled := requireObservation(t, s, owner, id)
		equal(t, "filled state", filled.OCRState, "fresh")
		equalSlices(t, "filled texts", blockTexts(filled.Blocks), []string{"let inventory = build()"})
	}
	total := 0
	for _, hit := range search(t, s, owner, keywords("inventory")) {
		total += hit.Count
	}
	equal(t, "search count", total, 3)
	equal(t, "pending after", len(pendingTasks(t, s, 10)), 0)
	equal(t, "deferred after", stats(t, s).DeferredObservations, 0)

	// 再填一次：已经不在等待中，不改写。
	again := complete(t, s, deferredText("o-0.0", "something else"))
	equal(t, "again", [2]int{again.Completed, again.Gone}, [2]int{0, 1})
	equalSlices(t, "unchanged", blockTexts(requireObservation(t, s, owner, "o-0.0").Blocks), []string{"let inventory = build()"})
}

func TestDeferredRecognition_PointingAtSomethingNoLongerWaitingQueuesItsOwnRecognition(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, deferredCapture(0))
	complete(t, s, deferredText("o-0.0", "done"))
	// 指向的那条已经识别完：这一条自己排队，读自己的那一帧。
	mustWrite(t, s, deferredCapture(2, sameAs("o-0.0"), rawRef("seg#9")))
	// 指向不存在的感知数据（那一批没能入库）也一样。
	mustWrite(t, s, deferredCapture(4, sameAs("never-written"), rawRef("seg#10")))
	tasks := pendingTasks(t, s, 10)
	equalSlices(t, "tasks", taskIDs(tasks), []string{"o-2.0", "o-4.0"})
	equalSlices(t, "raw refs", []string{tasks[0].RawRef, tasks[1].RawRef}, []string{"seg#9", "seg#10"})
}

func TestDeferredRecognition_ErasingTheEarlierObservationLetsTheLaterOnesQueueOnTheirOwnAndNothingComesBack(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, deferredCapture(0, rawRef("seg#1")))
	mustWrite(t, s, deferredCapture(100, sameAs("o-0.0"), rawRef("seg#2")))
	before := pendingTasks(t, s, 200)[0]

	// 用户删除了第一条所在的时间段。
	erase(t, s, -1, 1, 300)
	// 后一条不再指向被删的那条：自己排队、读自己的那一帧。
	after := pendingTasks(t, s, 200)
	equalSlices(t, "tasks after erase", taskIDs(after), []string{"o-100.0"})
	equal(t, "raw ref", after[0].RawRef, "seg#2")

	// 删除之前取出的任务此时才完成：被删的那条不复活，后一条照常填上。
	var results []DeferredTextWrite
	for _, target := range before.Targets {
		results = append(results, deferredText(target.ObservationID, "late result walrus"))
	}
	outcome := complete(t, s, results...)
	equal(t, "outcome", [2]int{outcome.Completed, outcome.Gone}, [2]int{1, 1})
	if observation(t, s, owner, "o-0.0") != nil {
		t.Fatal("an erased observation came back")
	}
	hits := search(t, s, owner, keywords("walrus"))
	equal(t, "hits", len(hits), 1)
	equal(t, "hit", hits[0].ID, "o-100.0")
	equal(t, "captures", stats(t, s).Captures, 1)
}

func TestDeferredRecognition_ATombstonedObservationIsNeverFilled(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, deferredCapture(0))
	// 墓碑在，但行还在（模拟删除与补做交错的极端情况）：这里再挡一次。
	exec(t, s, "INSERT INTO tombstone (start_time, end_time, created_at) VALUES (?, ?, ?)", toUnix(at(-1)), toUnix(at(1)), toUnix(at(5)))
	outcome := complete(t, s, deferredText("o-0.0", "tombstoned text"))
	equal(t, "outcome", [2]int{outcome.Completed, outcome.Gone}, [2]int{0, 1})
	equal(t, "blocks", len(requireObservation(t, s, owner, "o-0.0").Blocks), 0)
	equal(t, "pending", len(pendingTasks(t, s, 10)), 0)
}

func TestDeferredRecognition_PostponedTasksWaitAndFailuresAreRecordedAsSuch(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, deferredCapture(0))
	noError(t, s.PostponeDeferredRecognition(ctxBg, "o-0.0", 1, at(60)))
	equal(t, "pending at 30", len(pendingTasks(t, s, 30)), 0)
	tasks := pendingTasks(t, s, 60)
	equal(t, "pending at 60", len(tasks), 1)
	equal(t, "attempts", tasks[0].Attempts, 1)
	outcome := complete(t, s, DeferredTextWrite{ObservationID: "o-0.0", OCRState: "failed:frame-expired"})
	equal(t, "completed", outcome.Completed, 1)
	detail := requireObservation(t, s, owner, "o-0.0")
	equal(t, "state", detail.OCRState, "failed:frame-expired")
	equal(t, "blocks", len(detail.Blocks), 0)
	equal(t, "ax blocks", len(detail.AXBlocks), 1)
}

func TestDeferredRecognition_RetentionPurgeTakesTheQueueWithIt(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, deferredCapture(0))
	mustWrite(t, s, deferredCapture(10, sameAs("o-0.0")))
	_, err := s.PurgeObservations(ctxBg, at(20))
	noError(t, err)
	equal(t, "deferred", stats(t, s).DeferredObservations, 0)
	equal(t, "pending", len(pendingTasks(t, s, 30)), 0)
}

// 不变式 6：标为待识别却没有补做信息的存成 skipped:deferred。
func TestDeferredRecognition_ADeferredStateWithoutRecognitionInfoIsStoredAsSkipped(t *testing.T) {
	s := openStore(t)
	write := deferredCapture(0)
	write.Capture.Observations[0].Deferred = nil
	mustWrite(t, s, write)
	equal(t, "state", requireObservation(t, s, owner, "o-0.0").OCRState, "skipped:deferred")
	equal(t, "deferred", stats(t, s).DeferredObservations, 0)
}

func TestDeferredRecognition_UnclaimedBlocksAreStillStoredAsL4WhenFilledLater(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, deferredCapture(0))
	complete(t, s, DeferredTextWrite{ObservationID: "o-0.0", OCRState: "fresh", Blocks: []BlockWrite{{Text: "no detector ran on this"}}})
	equalSlices(t, "owner levels", levelsOf(requireObservation(t, s, owner, "o-0.0").Blocks), []int{4})
	equal(t, "engine blocks", len(requireObservation(t, s, domain.OnDevice("memory"), "o-0.0").Blocks), 0)
}

// MARK: Go 新增

// 补写与正常写入一样复检：Node 没标而 Hub 判为 L4 的按 L4 保存。结果声明成 deferred 的按 failed 保存。
func TestDeferredRecognition_CompletionIsRecheckedLikeANormalWrite(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, deferredCapture(0))
	mustWrite(t, s, deferredCapture(50, func(d *deferredSpec) { d.title = "another.swift" }))
	complete(t, s,
		DeferredTextWrite{ObservationID: "o-0.0", OCRState: "fresh", Blocks: []BlockWrite{{Text: "api_key = abc", CloudCheck: "test"}, {Text: "plain line", CloudCheck: "test"}}},
		DeferredTextWrite{ObservationID: "o-50.0", OCRState: "deferred"},
	)
	equalSlices(t, "levels", levelsOf(requireObservation(t, s, owner, "o-0.0").Blocks), []int{4, -1})
	equal(t, "state", requireObservation(t, s, owner, "o-50.0").OCRState, "failed")
}

// 任务里有原始缓冲的引用与全部等级的标题：只给用户本人，引擎与下游都被拒绝。
func TestDeferredRecognition_PendingTasksAreOnlyForTheOwner(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, deferredCapture(0))
	grantFully(t, s, cloud, domain.ScopeObservation, domain.Personal, GrantOptions{})
	for _, principal := range []domain.Principal{cloud, local, domain.Assistant(), {}} {
		_, err := s.PendingDeferredRecognitions(ctxBg, principal, at(10), 20)
		expectError(t, err, domain.ErrAccessDenied)
	}
	// 标题是 L4 时用户本人照常拿得到（补做的 L4 检测要用它）。
	_, err := s.SetContextPrivacy(ctxBg, "o-0.0", ContextTitle, l4, domain.BasisUser, noOpts)
	noError(t, err)
	target := pendingTasks(t, s, 10)[0].Targets[0]
	equal(t, "title", str(target.WindowTitle), "main.swift")
	equal(t, "app", str(target.AppName), "Editor")
}
