package store

import (
	"bytes"
	"context"
	"fmt"
	"log/slog"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/textrules"
)

// 派生数据一侧的事务故障注入、并发、日志无内容、标识查重、导出台账，以及删除后文件里不留残留。

// derivedCrashStore：两条感知数据、一条活动（关键证据是第一条感知数据）、三条记忆（一条引用活动与内容块）、
// 一条笔记、一份人物档案（来源与关联都有）、一次运行。标识固定，便于各个用例引用。
type derivedCrashFixture struct {
	s                      *Store
	activity               string
	memory, other, spare   string
	person, secondPerson   string
	note, secondNote       string
	blocks                 []int64
	proposal               int64
	mergeRecord            int64
	mergedPerson, keptLate string
}

func derivedCrashStore(t *testing.T) derivedCrashFixture {
	t.Helper()
	s := openStore(t)
	mustWrite(t, s, capture(0, withText("第一行\n第二行"), withLevels(l1, l1), withAppLevel(l0)))
	mustWrite(t, s, capture(100, withText("别的内容"), withLevels(l1), withApp("Notes", "com.apple.Notes"), withAppLevel(l0)))
	f := derivedCrashFixture{s: s, blocks: blockIDsOf(t, s, "o-c-0.0")}
	f.activity = addActivity(t, s, activityWrite(0, actID("11111111-2222-3333-4444-555555555555")),
		[]LinkWrite{KeyLink(ObservationTarget("o-c-0.0"))}, agent)
	f.memory = addMemory(t, s, memoryWrite("由活动得出的记忆 crashcanary"),
		[]LinkWrite{KeyLink(ActivityTarget(f.activity)), CoverageLink(BlockTarget(f.blocks[0]))}, agent)
	f.other = addMemory(t, s, memoryWrite("另一条记忆", memSection("项目")), []LinkWrite{KeyLink(BlockTarget(f.blocks[1]))}, agent)
	f.spare = addMemory(t, s, memoryWrite("第三条记忆", memSection("项目")), nil, agent)
	var err error
	f.note, err = s.CreateNote(ctxBg, CategoryNotes("work"), "手写的笔记", nil, NoteAuthorUser, at(1))
	noError(t, err)
	f.secondNote, err = s.CreateNote(ctxBg, DayNotes("2026-10-19"), "另一条笔记", nil, NoteAuthorUser, at(1))
	noError(t, err)
	person, err := s.CreatePerson(ctxBg, PersonWrite{DisplayName: "陈晓", Aliases: []string{"Chen"}, Privacy: inherited(l1)},
		[]EvidenceTarget{ObservationTarget("o-c-0.0")}, []string{f.memory}, agent, at(2))
	noError(t, err)
	f.person = person.ID
	second, err := s.CreatePerson(ctxBg, PersonWrite{DisplayName: "陈小", Privacy: inherited(l1)}, nil, nil, agent, at(3))
	noError(t, err)
	f.secondPerson = second.ID
	proposal, err := s.ProposePersonMerge(ctxBg, f.person, f.secondPerson, Str("名字相近"), agent, at(4))
	noError(t, err)
	f.proposal = proposal.ID
	// 另一对已经合并的档案：用来撤销。
	kept, err := s.CreatePerson(ctxBg, PersonWrite{DisplayName: "林溪", Privacy: inherited(l1)}, nil, nil, agent, at(5))
	noError(t, err)
	merged, err := s.CreatePerson(ctxBg, PersonWrite{DisplayName: "小林", Privacy: inherited(l1)}, nil, nil, agent, at(6))
	noError(t, err)
	record, err := s.MergePeople(ctxBg, kept.ID, merged.ID, user, nil, at(7))
	noError(t, err)
	f.mergeRecord, f.mergedPerson, f.keptLate = record.ID, merged.ID, kept.ID
	noError(t, s.BeginRun(ctxBg, AgentRunStart{ID: "run-1", Mode: "incremental", Executor: "test"}, at(8)))
	return f
}

// 派生数据的每个多步写事务：中途失败之后数据库的全部内容与之前逐行相同，排除故障之后同一个操作照常成功。
func TestDerivedCrashSafety_AFailureInsideAnyDerivedWriteLeavesTheDatabaseUnchanged(t *testing.T) {
	cases := []struct {
		name      string
		failpoint string
		operation func(f derivedCrashFixture) error
	}{
		{"activity: row and index written but not its links and level", "activity.after-insert", func(f derivedCrashFixture) error {
			_, err := f.s.UpsertActivity(ctxBg, activityWrite(2000, actTitle("新的活动")), []LinkWrite{KeyLink(ObservationTarget("o-c-100.0"))}, agent, at(10))
			return err
		}},
		{"activity: fields rewritten but not its links and level", "activity.after-update", func(f derivedCrashFixture) error {
			_, err := f.s.UpsertActivity(ctxBg, activityWrite(0, actID(f.activity), actTitle("改写的标题"), actPrivacy(inherited(l2))),
				[]LinkWrite{KeyLink(ObservationTarget("o-c-100.0"))}, agent, at(10))
			return err
		}},
		{"activity: deleted with its links invalidated but not committed", "activity.before-delete-commit", func(f derivedCrashFixture) error {
			_, err := f.s.DeleteActivity(ctxBg, f.activity, agent)
			return err
		}},
		{"activity privacy: level set but not propagated", "activity-privacy.before-propagate", func(f derivedCrashFixture) error {
			return f.s.SetActivityPrivacy(ctxBg, f.activity, domain.Restricted)
		}},
		{"memory: row and index written but not its links and level", "memory.after-insert", func(f derivedCrashFixture) error {
			_, err := f.s.CreateMemory(ctxBg, memoryWrite("新的记忆"), []LinkWrite{KeyLink(ActivityTarget(f.activity))}, agent, at(10))
			return err
		}},
		{"memory: rewritten with a revision but not its links and level", "memory.after-update", func(f derivedCrashFixture) error {
			_, err := f.s.UpdateMemory(ctxBg, f.memory, MemoryChange{Text: Str("改写的记忆"), Floor: Floor(domain.Sensitive)},
				[]LinkWrite{KeyLink(BlockTarget(f.blocks[1]))}, agent, at(10))
			return err
		}},
		{"memory: revision written but not retired", "memory.retire-after-revision", func(f derivedCrashFixture) error {
			_, err := f.s.RetireMemory(ctxBg, f.memory, agent, at(10))
			return err
		}},
		{"memory: deleted with its person sources invalidated but not committed", "memory.before-delete-commit", func(f derivedCrashFixture) error {
			_, err := f.s.DeleteMemory(ctxBg, f.memory, user)
			return err
		}},
		{"memory: reorder half applied", "memory.reorder-after-first", func(f derivedCrashFixture) error {
			return f.s.ReorderMemories(ctxBg, "work", Str("项目"), []string{f.spare, f.other}, user)
		}},
		{"memory: first of two merged", "memory.merge-after-first", func(f derivedCrashFixture) error {
			return f.s.MergeMemories(ctxBg, f.memory, []string{f.other, f.spare}, agent, at(10))
		}},
		{"links: inserted but the level not refreshed", "links.after-insert", func(f derivedCrashFixture) error {
			_, err := f.s.AddLinks(ctxBg, MemoryRef(f.spare), []LinkWrite{KeyLink(ObservationTarget("o-c-100.0"))}, agent, at(10))
			return err
		}},
		{"block privacy: evidence raised but derived levels not yet propagated", "derived.before-propagate", func(f derivedCrashFixture) error {
			_, err := f.s.SetBlockPrivacy(ctxBg, f.blocks, l3, domain.BasisUser, noOpts)
			return err
		}},
		{"on-demand classification: first of several applied", "derived-classification.after-first", func(f derivedCrashFixture) error {
			_, err := f.s.ApplyDerivedClassification(ctxBg, map[DerivedClassificationTarget]domain.PrivacyLevel{
				ClassifyNote(f.note): domain.Personal, ClassifyNote(f.secondNote): domain.Sensitive,
			}, domain.BasisModel("test"))
			return err
		}},
		{"erase: activities in the range deleted but dependents not yet cleaned", "erase.after-activities-in-range", func(f derivedCrashFixture) error {
			_, err := f.s.Erase(ctxBg, at(-1), at(700), at(5000))
			return err
		}},
		{"erase: derived data cleaned but not committed", "erase.after-derived", func(f derivedCrashFixture) error {
			_, err := f.s.Erase(ctxBg, at(-1), at(700), at(5000))
			return err
		}},
		{"person: row written but not its sources, links and index", "person.after-insert", func(f derivedCrashFixture) error {
			_, err := f.s.CreatePerson(ctxBg, PersonWrite{DisplayName: "周远", Privacy: inherited(l1)},
				[]EvidenceTarget{ObservationTarget("o-c-100.0")}, []string{f.other}, agent, at(10))
			return err
		}},
		{"person: revision written but the profile not yet changed", "person.update-after-revision", func(f derivedCrashFixture) error {
			_, err := f.s.UpdatePerson(ctxBg, f.person, PersonChange{DisplayName: Str("陈晓明"), Floor: Floor(domain.Sensitive)}, nil, agent, at(10))
			return err
		}},
		{"person: name tombstones written but the profile not yet deleted", "person.delete-after-tombstones", func(f derivedCrashFixture) error {
			_, err := f.s.DeletePerson(ctxBg, f.person, user, at(10))
			return err
		}},
		{"person: link rows removed but the rejection not yet recorded", "person.unlink-after-delete", func(f derivedCrashFixture) error {
			_, err := f.s.UnlinkPersonMemory(ctxBg, f.person, f.memory, user, at(10))
			return err
		}},
		{"person merge: status changed but the record not yet written", "person.merge-after-status", func(f derivedCrashFixture) error {
			_, err := f.s.MergePeople(ctxBg, f.person, f.secondPerson, user, &f.proposal, at(10))
			return err
		}},
		{"person merge undo: profile restored but the record not yet updated", "person.undo-after-status", func(f derivedCrashFixture) error {
			return f.s.UndoPersonMerge(ctxBg, f.mergeRecord, at(10))
		}},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			f := derivedCrashStore(t)
			s := f.s
			before := fingerprint(t, s)
			hitsBefore := len(searchMemories(t, s, owner, func(q *MemoryQuery) { q.Keywords = "crashcanary" }))
			equal(t, "fixture is searchable", hitsBefore, 1)
			reached := false
			s.failpoint = func(point string) error {
				if point == c.failpoint {
					reached = true
					return errInjected
				}
				return nil
			}
			expectError(t, c.operation(f), errInjected)
			if !reached {
				t.Fatalf("failpoint %s was never reached", c.failpoint)
			}
			if after := fingerprint(t, s); after != before {
				t.Fatal("the database changed although the transaction failed")
			}
			// 全文索引也回到原样：按内容能回答的查询来比较。
			equal(t, "memory search", len(searchMemories(t, s, owner, func(q *MemoryQuery) { q.Keywords = "crashcanary" })), hitsBefore)
			equal(t, "activity search", len(searchActivities(t, s, owner, func(q *ActivityQuery) { q.Keywords = "存储层" })), 1)
			people, err := s.SearchPeople(ctxBg, owner, PersonQuery{Keywords: "陈晓", Limit: 10})
			noError(t, err)
			equal(t, "person search", len(people), 1)
			// 同一个操作在故障排除之后照常成功：失败没有留下挡路的半成品。
			s.failpoint = nil
			noError(t, c.operation(f))
			problems, err := s.IntegrityProblems(ctxBg)
			noError(t, err)
			if len(problems) != 0 {
				t.Fatalf("integrity problems: %v", problems)
			}
		})
	}
}

// 写操作的 ctx 已经取消：派生数据什么都不写。
func TestDerivedCrashSafety_ACancelledContextWritesNothing(t *testing.T) {
	f := derivedCrashStore(t)
	before := fingerprint(t, f.s)
	cancelled, cancel := context.WithCancel(ctxBg)
	cancel()
	if _, err := f.s.CreateMemory(cancelled, memoryWrite("不该写入"), nil, agent, at(10)); err == nil {
		t.Fatal("a memory write with a cancelled context succeeded")
	}
	if _, err := f.s.UpsertActivity(cancelled, activityWrite(5000), nil, agent, at(10)); err == nil {
		t.Fatal("an activity write with a cancelled context succeeded")
	}
	equal(t, "unchanged", fingerprint(t, f.s), before)
}

// 并发：多个写入方同时创建文字相同的记忆、同时提出同一对合并建议、同时开始同一次运行——
// 查重与写入在同一个写事务里，所以各自只留下一行；读取方同时检索。开竞态检测运行。
func TestDerivedConcurrency_DuplicateChecksHoldUnderConcurrentWriters(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, capture(0, withText("并发的证据"), withLevels(l1), withAppLevel(l0)))
	grant(t, s, downstream, domain.ScopeMemory("work"), domain.Personal, GrantOptions{})
	a, err := s.CreatePerson(ctxBg, PersonWrite{DisplayName: "甲", Privacy: inherited(l1)}, nil, nil, agent, at(0))
	noError(t, err)
	b, err := s.CreatePerson(ctxBg, PersonWrite{DisplayName: "乙", Privacy: inherited(l1)}, nil, nil, agent, at(0))
	noError(t, err)
	const writers, texts = 8, 12
	activityID := "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"
	var wg sync.WaitGroup
	errs := make(chan error, writers*texts*4+64)
	created := make(chan MemoryCreation, writers*texts)
	runsStarted := make(chan bool, writers)
	proposals := make(chan int64, writers)
	activityKinds := make(chan ActivityOutcomeKind, writers)
	for w := 0; w < writers; w++ {
		wg.Add(1)
		go func(w int) {
			defer wg.Done()
			author := domain.AuthorAgent(fmt.Sprintf("run-%d", w))
			for i := 0; i < texts; i++ {
				creation, err := s.CreateMemory(ctxBg, memoryWrite(fmt.Sprintf("并发创建的记忆 %d concurrentmemory", i)),
					[]LinkWrite{KeyLink(ObservationTarget("o-c-0.0"))}, author, at(float64(i)))
				if err != nil {
					errs <- err
					return
				}
				created <- creation
			}
			err := s.BeginRun(ctxBg, AgentRunStart{ID: "shared-run", Mode: "incremental", Executor: "test"}, at(0))
			runsStarted <- err == nil
			if err != nil && !isInvalidWrite(err) {
				errs <- err
			}
			proposal, err := s.ProposePersonMerge(ctxBg, a.ID, b.ID, nil, author, at(0))
			if err != nil {
				errs <- err
				return
			}
			proposals <- proposal.ID
			outcome, err := s.UpsertActivity(ctxBg, activityWrite(0, actID(activityID)), nil, author, at(0))
			if err != nil {
				errs <- err
				return
			}
			activityKinds <- outcome.Kind
		}(w)
	}
	for r := 0; r < 4; r++ {
		wg.Add(1)
		go func(r int) {
			defer wg.Done()
			principal := owner
			if r%2 == 1 {
				principal = downstream
			}
			for i := 0; i < 30; i++ {
				q := NewMemoryQuery()
				q.Keywords = "concurrentmemory"
				if _, err := s.SearchMemories(ctxBg, principal, q); err != nil {
					errs <- err
					return
				}
				if _, err := s.DerivedStatistics(ctxBg); err != nil {
					errs <- err
					return
				}
				if _, err := s.PeopleOverview(ctxBg, owner); err != nil {
					errs <- err
					return
				}
			}
		}(r)
	}
	wg.Wait()
	close(errs)
	close(created)
	close(runsStarted)
	close(proposals)
	close(activityKinds)
	for err := range errs {
		t.Fatalf("concurrent operation failed: %v", err)
	}
	fresh := 0
	for creation := range created {
		if !creation.AlreadyExisted {
			fresh++
		}
	}
	equal(t, "memories created", fresh, texts)
	equal(t, "memory rows", rowCount(t, s, "memory"), texts)
	equal(t, "distinct texts", count(t, s, "SELECT COUNT(DISTINCT text) FROM memory"), texts)
	equal(t, "index rows", rowCount(t, s, "memory_fts"), texts)
	started := 0
	for ok := range runsStarted {
		if ok {
			started++
		}
	}
	equal(t, "runs started", started, 1)
	ids := map[int64]bool{}
	for id := range proposals {
		ids[id] = true
	}
	equal(t, "distinct proposals", len(ids), 1)
	equal(t, "proposal rows", rowCount(t, s, "person_merge"), 1)
	createdActivities := 0
	for kind := range activityKinds {
		if kind == ActivityCreated {
			createdActivities++
		}
	}
	equal(t, "activities created", createdActivities, 1)
	equal(t, "activity rows", rowCount(t, s, "activity"), 1)
	problems, err := s.IntegrityProblems(ctxBg)
	noError(t, err)
	equal(t, "integrity problems", len(problems), 0)
}

func isInvalidWrite(err error) bool {
	var se *domain.Error
	return asDomainError(err, &se) && se.Kind == domain.KindInvalidWrite
}

func asDomainError(err error, target **domain.Error) bool {
	for err != nil {
		if se, ok := err.(*domain.Error); ok {
			*target = se
			return true
		}
		unwrapper, ok := err.(interface{ Unwrap() error })
		if !ok {
			return false
		}
		err = unwrapper.Unwrap()
	}
	return false
}

// 记忆标识是 m- 加 8 位十六进制；与已有的行相撞时重新生成（查重在写入的同一个事务里）。
func TestMemoryIdentifier_CollisionsAreRegenerated(t *testing.T) {
	s := openStore(t)
	original := randomUint32
	t.Cleanup(func() { randomUint32 = original })
	sequence := []uint32{0xdeadbeef, 0xdeadbeef, 0xdeadbeef, 0x0000002a}
	calls := 0
	randomUint32 = func() (uint32, error) {
		value := sequence[min(calls, len(sequence)-1)]
		calls++
		return value, nil
	}
	first := addMemory(t, s, memoryWrite("第一条"), nil, agent)
	equal(t, "first id", first, "m-deadbeef")
	second := addMemory(t, s, memoryWrite("第二条"), nil, agent)
	equal(t, "second id", second, "m-0000002a")
	equal(t, "random draws", calls, 4)
	note, err := s.CreateNote(ctxBg, CategoryNotes("work"), "笔记", nil, NoteAuthorUser, at(0))
	noError(t, err)
	equal(t, "note id", note, "n-0000002a")
}

// 日志里不出现内容：做一遍派生数据的各种操作（包括被拒绝的与触发日志的），日志里没有任何标题、正文、名称、理由与属性值。
func TestDerivedLogging_NeverContainsContent(t *testing.T) {
	var buffer bytes.Buffer
	var mu sync.Mutex
	options := testOptions()
	options.Logger = slog.New(slog.NewTextHandler(&lockedWriter{w: &buffer, mu: &mu}, &slog.HandlerOptions{Level: slog.LevelDebug}))
	s, err := Open(ctxBg, t.TempDir(), options)
	noError(t, err)
	t.Cleanup(func() { _ = s.Close() })
	secrets := []string{"logcanarytitle", "logcanarysummary", "logcanarymemory", "logcanarynote", "logcanaryperson", "logcanaryreason",
		"logcanaryattribute", "logcanaryscreen", "logcanarysection"}
	mustWrite(t, s, capture(0, withText("屏幕上的 logcanaryscreen"), withLevels(l1), withAppLevel(l0)))
	block := blockIDsOf(t, s, "o-c-0.0")[0]
	activity := addActivity(t, s, activityWrite(0, actTitle("标题 logcanarytitle"), actSummary("摘要 logcanarysummary"), actPrivacy(inherited(nil))),
		[]LinkWrite{KeyLink(ObservationTarget("o-c-0.0"))}, agent)
	memory := addMemory(t, s, memoryWrite("记忆 logcanarymemory", memSection("小节 logcanarysection"), memPrivacy(inherited(nil)),
		memAttributes(map[string]string{"k": "logcanaryattribute"})), []LinkWrite{KeyLink(ActivityTarget(activity))}, agent)
	_, err = s.CreateNote(ctxBg, CategoryNotes("work"), "笔记 logcanarynote", nil, NoteAuthorUser, at(1))
	noError(t, err)
	person, err := s.CreatePerson(ctxBg, PersonWrite{DisplayName: "logcanaryperson", Attributes: map[string]string{"note": "logcanaryattribute"}, Privacy: inherited(l1)},
		[]EvidenceTarget{BlockTarget(block)}, []string{memory}, agent, at(2))
	noError(t, err)
	other, err := s.CreatePerson(ctxBg, PersonWrite{DisplayName: "别人", Privacy: inherited(l1)}, nil, nil, agent, at(3))
	noError(t, err)
	_, err = s.ProposePersonMerge(ctxBg, person.ID, other.ID, Str("理由 logcanaryreason"), agent, at(4))
	noError(t, err)
	// 被拒绝的写入：错误的文字里也没有内容。
	noError(t, s.ConfirmMemory(ctxBg, memory, at(5)))
	_, protectedErr := s.UpdateMemory(ctxBg, memory, MemoryChange{Text: Str("改写 logcanarymemory2")}, nil, agent, at(6))
	expectError(t, protectedErr, domain.ErrUserProtected)
	_, invalidErr := s.CreateMemory(ctxBg, memoryWrite("含 NUL \x00 logcanarymemory"), nil, agent, at(6))
	expectError(t, invalidErr, domain.ErrInvalidWrite)
	_, missingErr := s.AddLinks(ctxBg, MemoryRef(memory), []LinkWrite{KeyLink(ObservationTarget("o-logcanarymissing"))}, agent, at(6))
	expectError(t, missingErr, domain.ErrLinkTargetMissing)
	for _, e := range []error{protectedErr, invalidErr} {
		for _, secret := range secrets {
			if strings.Contains(e.Error(), secret) {
				t.Fatalf("error text contains content %q: %v", secret, e)
			}
		}
	}
	// 触发日志的路径：成批重算、用户删除连带清理、到期清理。
	_, err = s.SetBlockPrivacy(ctxBg, []int64{block}, l2, domain.BasisUser, PrivacyWriteOptions{SkipPropagation: true})
	noError(t, err)
	changed, err := s.RecalculateInheritedPrivacy(ctxBg)
	noError(t, err)
	if changed == 0 {
		t.Fatal("recalculation changed nothing: the logging path was not exercised")
	}
	_, err = s.PurgeObservations(ctxBg, at(-100))
	noError(t, err)
	outcome := erase(t, s, -1, 700, 5000)
	if outcome.Derived.DeletedActivities == 0 {
		t.Fatal("erase deleted no derived data: the logging path was not exercised")
	}
	_, err = s.DeletePerson(ctxBg, other.ID, user, at(7))
	noError(t, err)
	mu.Lock()
	logged := buffer.String()
	mu.Unlock()
	if logged == "" {
		t.Fatal("nothing was logged: the test does not exercise any logging path")
	}
	for _, secret := range secrets {
		if strings.Contains(logged, secret) {
			t.Fatalf("log contains content %q:\n%s", secret, logged)
		}
	}
}

type lockedWriter struct {
	w  *bytes.Buffer
	mu *sync.Mutex
}

func (l *lockedWriter) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.w.Write(p)
}

// rawFilesContain 在数据库目录的全部文件（主文件、WAL、共享内存文件、墓碑日志）的原始字节里找这段字节。
func rawFilesContain(t *testing.T, dir string, needle string) (string, bool) {
	t.Helper()
	entries, err := os.ReadDir(dir)
	noError(t, err)
	for _, e := range entries {
		if e.IsDir() {
			continue
		}
		data, err := os.ReadFile(filepath.Join(dir, e.Name()))
		noError(t, err)
		if bytes.Contains(data, []byte(needle)) {
			return e.Name(), true
		}
	}
	return "", false
}

// 连续删除几十条派生数据（每条各自删除，一条一个事务）之后，扫描数据库文件与 WAL 的原始字节：
// 被删内容的原文与它在全文索引里的分词都不出现。全文索引的清理是重建（delete-all 加重新索引），不是 optimize。
func TestDerivedScrub_DozensOfDeletesLeaveNeitherTextNorIndexTermsInTheFiles(t *testing.T) {
	s := openStore(t)
	dir := s.Directory()
	const n = 40
	type victim struct {
		memory, activity, person, note string
		needles                        []string
	}
	// 留下来的数据：与被删的共享常用词，索引不会因为删空而整体消失。
	keeper := addMemory(t, s, memoryWrite("保留下来的记忆 keeperword 共同的词"), nil, agent)
	addActivity(t, s, activityWrite(90000, actTitle("保留下来的活动 keeperword"), actSummary("共同的词")), nil, agent)
	_, err := s.CreatePerson(ctxBg, PersonWrite{DisplayName: "保留的人 keeperword", Privacy: inherited(l1)}, nil, nil, agent, at(0))
	noError(t, err)
	var victims []victim
	for i := 0; i < n; i++ {
		v := victim{}
		memoryWord, summaryWord := fmt.Sprintf("zqmemory%dxk", i), fmt.Sprintf("zqsummary%dxk", i)
		titleWord, personWord, noteWord := fmt.Sprintf("zqtitle%dxk", i), fmt.Sprintf("zqperson%dxk", i), fmt.Sprintf("zqnote%dxk", i)
		// 汉字部分每条不同：两字一组的分词（"甲乙"之类）也要从索引里消失。
		han := string([]rune{rune(0x4E00 + 2000 + i*3), rune(0x4E00 + 2001 + i*3), rune(0x4E00 + 2002 + i*3)})
		memoryText := "共同的词 " + memoryWord + " " + han
		v.memory = addMemory(t, s, memoryWrite(memoryText, memSection("小节"+memoryWord)), nil, user)
		v.activity = addActivity(t, s, activityWrite(float64(1000*i), actTitle("共同的词 "+titleWord), actSummary(summaryWord+" "+han)), nil, user)
		person, err := s.CreatePerson(ctxBg, PersonWrite{DisplayName: personWord, Aliases: []string{"别名" + personWord},
			Attributes: map[string]string{"note": "属性" + personWord}, Privacy: inherited(l1)}, nil, []string{v.memory}, user, at(0))
		noError(t, err)
		v.person = person.ID
		v.note, err = s.CreateNote(ctxBg, CategoryNotes("work"), "笔记正文 "+noteWord, nil, NoteAuthorUser, at(0))
		noError(t, err)
		v.needles = []string{memoryWord, summaryWord, titleWord, personWord, noteWord, han}
		// 索引里的分词（小写的词、汉字的两字一组）也算：它们是从内容派生出来的。
		for _, term := range textrules.IndexTerms(memoryText + " " + summaryWord + " " + titleWord + " " + personWord) {
			if strings.HasPrefix(term, "zq") || strings.ContainsAny(term, han) {
				v.needles = append(v.needles, term)
			}
		}
		victims = append(victims, v)
	}
	// 写入之后内容确实在文件里（否则下面的"不出现"没有意义）。
	if _, found := rawFilesContain(t, dir, victims[0].needles[0]); !found {
		t.Fatal("the content is not in the files before deletion: the scan proves nothing")
	}
	for _, v := range victims {
		deleted, err := s.DeletePerson(ctxBg, v.person, user, at(1))
		noError(t, err)
		equal(t, "person deleted", deleted, true)
		deleted, err = s.DeleteMemory(ctxBg, v.memory, user)
		noError(t, err)
		equal(t, "memory deleted", deleted, true)
		deleted, err = s.DeleteActivity(ctxBg, v.activity, user)
		noError(t, err)
		equal(t, "activity deleted", deleted, true)
		deleted, err = s.DeleteNote(ctxBg, v.note, NoteAuthorUser)
		noError(t, err)
		equal(t, "note deleted", deleted, true)
	}
	for _, v := range victims {
		for _, needle := range v.needles {
			if file, found := rawFilesContain(t, dir, needle); found {
				t.Fatalf("deleted content %q is still in %s", needle, file)
			}
		}
	}
	// 留下来的数据照常检索得到，索引与数据一致。
	equal(t, "keeper memory", len(searchMemories(t, s, owner, func(q *MemoryQuery) { q.Keywords = "keeperword" })), 1)
	equal(t, "keeper activity", len(searchActivities(t, s, owner, func(q *ActivityQuery) { q.Keywords = "keeperword" })), 1)
	people, err := s.SearchPeople(ctxBg, owner, PersonQuery{Keywords: "keeperword", Limit: 10})
	noError(t, err)
	equal(t, "keeper person", len(people), 1)
	equal(t, "memory index rows", rowCount(t, s, "memory_fts"), 1)
	equal(t, "activity index rows", rowCount(t, s, "activity_fts"), 1)
	equal(t, "person index rows", rowCount(t, s, "person_fts"), 1)
	requireMemory(t, s, owner, keeper)
	problems, err := s.IntegrityProblems(ctxBg)
	noError(t, err)
	equal(t, "integrity problems", len(problems), 0)
}

// 导出台账：按（目标，路径）记下上次导出的内容哈希；目标各自独立；读取只给用户本人。
func TestExportLedger_RemembersWhatWasWrittenPerTargetAndPath(t *testing.T) {
	s := openStore(t)
	hash, err := s.ExportHash(ctxBg, owner, "/exports/a", "work.md")
	noError(t, err)
	if hash != nil {
		t.Fatalf("hash before any export = %q", *hash)
	}
	noError(t, s.SetExportHash(ctxBg, "/exports/a", "work.md", "aa11", at(0)))
	noError(t, s.SetExportHash(ctxBg, "/exports/a", "daily/2026-10-19.md", "bb22", at(0)))
	noError(t, s.SetExportHash(ctxBg, "device:phone", "work.md", "cc33", at(0)))
	noError(t, s.SetExportHash(ctxBg, "/exports/a", "work.md", "dd44", at(10)))
	hash, err = s.ExportHash(ctxBg, owner, "/exports/a", "work.md")
	noError(t, err)
	equal(t, "replaced hash", *hash, "dd44")
	hash, err = s.ExportHash(ctxBg, owner, "device:phone", "work.md")
	noError(t, err)
	equal(t, "other target", *hash, "cc33")
	paths, err := s.ExportedPaths(ctxBg, owner, "/exports/a")
	noError(t, err)
	equalSlices(t, "paths", paths, []string{"daily/2026-10-19.md", "work.md"})
	equal(t, "rows", rowCount(t, s, "export_file"), 3)
	equal(t, "exported_at follows the last export", count(t, s, "SELECT COUNT(*) FROM export_file WHERE path = 'work.md' AND root = '/exports/a' AND exported_at = ?", toUnix(at(10))), 1)
	_, err = s.ExportHash(ctxBg, downstream, "/exports/a", "work.md")
	expectDenied(t, err, "external:claude", "export_file")
	_, err = s.ExportedPaths(ctxBg, local, "/exports/a")
	expectDenied(t, err, "device:gemma", "export_file")
	// 导入一侧的两张表只随基线存在，这里不写。
	equal(t, "import_file", rowCount(t, s, "import_file"), 0)
	equal(t, "import_record", rowCount(t, s, "import_record"), 0)
}
