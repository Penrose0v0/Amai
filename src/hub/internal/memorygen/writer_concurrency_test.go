package memorygen

import (
	"context"
	"errors"
	"fmt"
	"sync"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
	"github.com/Penrose0v0/Amai/src/hub/internal/toolloop"
)

// 写入的串行化、取消与并发上限。
// 前四个对应 Tests/AmaiMemoryAgentTests/MemoryGenerationTaskTests.swift 的 MemoryWriterConcurrencyTests；
// 其余（TestWriterConcurrency_*）是 Go 侧新增的：证明"查重 → 写入 → 记账"不依赖调用方串行——
// 多个 goroutine 同时调用同一个 Writer（以及同一个数据库上的两个 Writer）时，不会写出重复，也不会突破一次运行的上限。
// 用 `go test -race` 运行。

func wcSeeded(t *testing.T) *store.Store {
	t.Helper()
	database := wtOpenStore(t)
	wtObserve(t, database, 10, "obs-adr", []wtLine{{"ADR-0014 主数据库选型", wtL1}})
	return database
}

func wcDraft(text string) MemoryDraft {
	return MemoryDraft{Category: "work", Section: "Amai", Text: text, PrivacyLevel: 1, Evidence: []string{"o:obs-adr"}}
}

// wcRun 同时发起 n 次写入（用一个闸门让它们尽量同时开始），收集结果。任何一次返回错误都让测试失败。
func wcRun(t *testing.T, n int, write func(index int) (WriteOutcome, error)) []WriteOutcome {
	t.Helper()
	outcomes := make([]WriteOutcome, n)
	errs := make([]error, n)
	start := make(chan struct{})
	var group sync.WaitGroup
	for index := 0; index < n; index++ {
		group.Add(1)
		go func(index int) {
			defer group.Done()
			<-start
			outcomes[index], errs[index] = write(index)
		}(index)
	}
	close(start)
	group.Wait()
	for index, err := range errs {
		if err != nil {
			t.Fatalf("write %d: %v", index, err)
		}
	}
	return outcomes
}

// wcTally 按结果分类计数：接受的按操作（create / link / update / retire），拒绝的按代码。
func wcTally(outcomes []WriteOutcome) map[string]int {
	tally := map[string]int{}
	for _, outcome := range outcomes {
		if outcome.IsAccepted() {
			tally["accepted:"+outcome.Target.Operation]++
		} else {
			tally[outcome.Rejection.Code]++
		}
	}
	return tally
}

func wcExpectTally(t *testing.T, outcomes []WriteOutcome, want map[string]int) {
	t.Helper()
	got := wcTally(outcomes)
	if fmt.Sprint(got) != fmt.Sprint(want) {
		t.Errorf("outcomes = %v, want %v", got, want)
	}
}

// 每次进入校验的写入在审计表里恰好一条。
func wcExpectAuditCount(t *testing.T, session *wtSession, want int) {
	t.Helper()
	if audit := session.audit(); len(audit) != want {
		t.Errorf("audit rows = %d, want %d: %s", len(audit), want, wtAuditText(audit))
	}
}

// 提交点之前被取消：什么都不写，审计记为 cancelled。
// Swift: MemoryGenerationTaskTests.swift:MemoryWriterConcurrencyTests.aWriteCancelledBeforeTheCommitPointLeavesNothing
func TestMemoryWriterConcurrency_aWriteCancelledBeforeTheCommitPointLeavesNothing(t *testing.T) {
	database := wcSeeded(t)
	session := wtNewSession(t, database)
	draft := wcDraft("Amai 的主数据库采用 SQLite")
	ctx, cancel := context.WithCancel(wtCtx)
	cancel()
	if _, err := session.writer.CreateMemory(ctx, draft, session.principal()); !errors.Is(err, context.Canceled) {
		t.Fatalf("err = %v, want context.Canceled", err)
	}
	if counts := wtCount(t, database); counts.memories != 0 {
		t.Errorf("memories = %d", counts.memories)
	}
	session.expectAudit(wtWrite("memory", "", "create", false, "cancelled"))
	// 之后的写入不受影响。
	outcome, err := session.writer.CreateMemory(wtCtx, draft, session.principal())
	if err != nil || !outcome.IsAccepted() {
		t.Fatalf("later write = %+v, %v", outcome, err)
	}
}

// 同时发起的写入一个一个进行："先查重、再写入"不会交错，同样的内容只会有一条。
// Swift: MemoryGenerationTaskTests.swift:MemoryWriterConcurrencyTests.concurrentWritesAreSerialized
func TestMemoryWriterConcurrency_concurrentWritesAreSerialized(t *testing.T) {
	database := wcSeeded(t)
	session := wtNewSession(t, database)
	draft := wcDraft("Amai 的主数据库采用 SQLite")
	outcomes := wcRun(t, 24, func(index int) (WriteOutcome, error) {
		if index < 12 {
			return session.writer.CreateMemory(wtCtx, draft, session.principal())
		}
		start, end := wtAt(5), wtAt(30)
		category := "work"
		return session.writer.UpsertActivity(wtCtx, ActivityDraft{
			Start: &start, End: &end, Title: fmt.Sprintf("评审主数据库选型 %d", index), Category: &category,
			PrivacyLevel: 1, Evidence: []string{"o:obs-adr"},
		}, session.principal())
	})
	if len(outcomes) != 24 {
		t.Fatalf("outcomes = %d", len(outcomes))
	}
	counts := wtCount(t, database)
	if counts.memories != 1 || counts.activities != 1 {
		t.Errorf("counts = %+v", counts)
	}
	audit := session.audit()
	if len(audit) != 24 {
		t.Fatalf("audit = %d rows", len(audit))
	}
	created, linked, overlaps := 0, 0, 0
	for _, write := range audit {
		switch {
		case write.Operation == "create" && write.Accepted:
			created++
		case write.Operation == "link" && write.Accepted:
			linked++
		case wtDeref(write.RejectReason) == "duplicate_activity":
			overlaps++
		}
	}
	if created != 2 || linked != 11 || overlaps != 11 {
		t.Errorf("created=%d linked=%d overlaps=%d", created, linked, overlaps)
	}
	session.writer.Quiesce()
}

// 过了提交点之后被取消（宿主的超时正好落在这里）：写入照样完成，审计记为接受，调用方拿到的也是"已写入"。
// Swift: MemoryGenerationTaskTests.swift:MemoryWriterConcurrencyTests.aWriteCancelledAfterTheCommitPointStillCompletes
func TestMemoryWriterConcurrency_aWriteCancelledAfterTheCommitPointStillCompletes(t *testing.T) {
	database := wcSeeded(t)
	session := wtNewSession(t, database)
	draft := wcDraft("Amai 的主数据库采用 SQLite")
	ctx, cancel := context.WithCancel(wtCtx)
	defer cancel()
	session.writer.setAfterCommitPoint(cancel)
	outcome, err := session.writer.CreateMemory(ctx, draft, session.principal())
	if err != nil || !outcome.IsAccepted() {
		t.Fatalf("outcome = %+v, %v", outcome, err)
	}
	// 取消确实发生了，只是没有打断已经过了提交点的写入。
	if ctx.Err() == nil {
		t.Error("the context was not cancelled")
	}
	written, err := database.SearchMemories(wtCtx, wtOwner, store.NewMemoryQuery())
	if err != nil || len(written) != 1 || written[0].Text != draft.Text {
		t.Fatalf("written = %+v, %v", written, err)
	}
	session.expectAudit(wtWrite("memory", written[0].ID, "create", true, ""))
}

// 工具超时：宿主立即返回"超时，结果未知"，处理函数被取消。无论取消落在提交点之前还是之后，
// 数据库里的结果与审计表都一致：要么写入了并记为接受，要么没有写入并记为 cancelled；每次调用恰好一条审计。
// Swift: MemoryGenerationTaskTests.swift:MemoryWriterConcurrencyTests.aTimedOutWriteIsEitherFullyAppliedOrNotAtAllAndTheAuditSaysWhich
func TestMemoryWriterConcurrency_aTimedOutWriteIsEitherFullyAppliedOrNotAtAllAndTheAuditSaysWhich(t *testing.T) {
	for _, timeout := range []time.Duration{100 * time.Microsecond, 400 * time.Microsecond, time.Millisecond, 2 * time.Millisecond, 4 * time.Millisecond} {
		t.Run(timeout.String(), func(t *testing.T) {
			database := wcSeeded(t)
			session := wtNewSession(t, database)
			// 三十条互不相似的内容（不会互相判成重复）。
			subjects := []string{"主数据库", "图像存储", "隐私分级", "全文检索", "评测集", "权限弹窗", "窗口清单", "音频采集", "键鼠事件", "导出格式"}
			verbs := []string{"改用新的方案", "推迟到下个阶段", "已经合并进主干"}
			calls := make([]toolloop.ScriptedCall, 30)
			for i := range calls {
				calls[i] = toolloop.Call("create_memory", wtJSON(t, map[string]any{
					"category": "work", "section": "Amai", "text": subjects[i%10] + verbs[i/10], "privacy_level": 1, "evidence": []string{"o:obs-adr"},
				}))
			}
			executor := toolloop.NewScriptedExecutor(session.executorConfig(), func(_ context.Context, round int, _ []toolloop.Invocation) toolloop.Action {
				if round == 0 {
					return toolloop.Calls(calls...)
				}
				return toolloop.FinishWith("done")
			})
			budgets := toolloop.NewBudgets(4, 100_000, 30*time.Second)
			budgets.MaxToolCalls = 200
			budgets.ToolCallTimeout = timeout
			result := executor.Run(wtCtx, toolloop.RunRequest{Tools: session.catalog, Budgets: budgets, Hooks: toolloop.RunHooks{Logger: wtQuietLogger()}}, nil)
			// 宿主不等超时的处理函数返回：最后几次调用的处理函数可能还没有走到 Writer。等它们都留下审计记录。
			audit := session.audit()
			for i := 0; i < 400 && len(audit) < len(calls); i++ {
				time.Sleep(5 * time.Millisecond)
				session.writer.Quiesce()
				audit = session.audit()
			}
			if len(audit) != len(calls) {
				t.Fatalf("audit = %d rows", len(audit))
			}
			accepted := map[string]bool{}
			for _, write := range audit {
				if write.Accepted {
					accepted[wtDeref(write.TargetID)] = true
				} else if wtDeref(write.RejectReason) != "cancelled" {
					t.Errorf("unexpected audit row %s", wtAuditText([]store.AgentRunWrite{write}))
				}
			}
			written, err := database.SearchMemories(wtCtx, wtOwner, store.NewMemoryQuery())
			if err != nil {
				t.Fatal(err)
			}
			if len(written) != len(accepted) {
				t.Errorf("written = %d, accepted = %d", len(written), len(accepted))
			}
			for _, record := range written {
				if !accepted[record.ID] {
					t.Errorf("%s written but not audited as accepted", record.ID)
				}
			}
			// 宿主的记录里超时的调用记为 timeout（结果未知）；它认为写入成功的，一定真的写入了。
			host := result.Record.Writes
			if len(host) != len(calls) {
				t.Errorf("host writes = %d", len(host))
			}
			hostAccepted := 0
			for _, write := range host {
				if write.Accepted {
					hostAccepted++
				}
			}
			if hostAccepted > len(written) {
				t.Errorf("host accepted %d > written %d", hostAccepted, len(written))
			}
		})
	}
}

// MARK: - Go 侧新增：并发下的查重与上限

// 近似重复（规范化后不同、互相覆盖 ≥ 0.8）的内容同时写入：只新建一条，其余全部 near_duplicate。
func TestWriterConcurrency_nearDuplicatesWrittenConcurrentlyYieldOneMemory(t *testing.T) {
	database := wcSeeded(t)
	session := wtNewSession(t, database)
	base := "Amai 的主数据库采用 SQLite 向量检索以后再评估是否引入"
	suffixes := []string{"一", "二", "三", "四", "五", "六", "七", "八"}
	for i := range suffixes {
		for j := range suffixes {
			if i != j && !NearlySameText(base+suffixes[i], base+suffixes[j], DefaultPolicy().DuplicateCoverage) {
				t.Fatalf("fixture: %d and %d are not nearly the same", i, j)
			}
		}
	}
	outcomes := wcRun(t, len(suffixes), func(index int) (WriteOutcome, error) {
		return session.writer.CreateMemory(wtCtx, wcDraft(base+suffixes[index]), session.principal())
	})
	wcExpectTally(t, outcomes, map[string]int{"accepted:create": 1, "near_duplicate": len(suffixes) - 1})
	if counts := wtCount(t, database); counts.memories != 1 {
		t.Errorf("memories = %d", counts.memories)
	}
	wcExpectAuditCount(t, session, len(suffixes))
}

// 同一个数据库上的两个 Writer（两次运行）同时写近似重复的内容：数据库级的锁让查重看得到对方已提交的那条。
func TestWriterConcurrency_twoWritersOnOneDatabaseDoNotInterleave(t *testing.T) {
	database := wcSeeded(t)
	first := wtNewSession(t, database)
	second := wtNewSession(t, database)
	base := "Amai 的主数据库采用 SQLite 向量检索以后再评估是否引入"
	suffixes := []string{"一", "二", "三", "四", "五", "六", "七", "八", "九", "十"}
	outcomes := wcRun(t, len(suffixes), func(index int) (WriteOutcome, error) {
		session := first
		if index%2 == 1 {
			session = second
		}
		return session.writer.CreateMemory(wtCtx, wcDraft(base+suffixes[index]), session.principal())
	})
	wcExpectTally(t, outcomes, map[string]int{"accepted:create": 1, "near_duplicate": len(suffixes) - 1})
	if counts := wtCount(t, database); counts.memories != 1 {
		t.Errorf("memories = %d", counts.memories)
	}
	wcExpectAuditCount(t, first, len(suffixes)/2)
	wcExpectAuditCount(t, second, len(suffixes)/2)
}

// 时间范围相同、说的是同一件事的活动同时写入：只新建一条，其余 duplicate_activity。
func TestWriterConcurrency_overlappingActivitiesYieldOneActivity(t *testing.T) {
	database := wcSeeded(t)
	session := wtNewSession(t, database)
	outcomes := wcRun(t, 10, func(index int) (WriteOutcome, error) {
		start, end := wtAt(float64(5+index)), wtAt(float64(40+index))
		return session.writer.UpsertActivity(wtCtx, ActivityDraft{
			Start: &start, End: &end, Title: fmt.Sprintf("评审主数据库选型 %d", index), PrivacyLevel: 1, Evidence: []string{"o:obs-adr"},
		}, session.principal())
	})
	wcExpectTally(t, outcomes, map[string]int{"accepted:create": 1, "duplicate_activity": 9})
	if counts := wtCount(t, database); counts.activities != 1 {
		t.Errorf("activities = %d", counts.activities)
	}
	wcExpectAuditCount(t, session, 10)
}

func wcPerson(name string) PersonDraft {
	return PersonDraft{
		Name: name, Relationship: "同事", Connection: "interaction", PrivacyLevel: 1, Evidence: []string{"o:obs-adr"},
	}
}

// 同名的人物同时新建：只建一份，其余 possible_duplicate（同名而未表态）。
func TestWriterConcurrency_namesakesCreatedConcurrentlyYieldOnePerson(t *testing.T) {
	database := wcSeeded(t)
	session := wtNewSession(t, database, wtMode(ModeDayClose))
	outcomes := wcRun(t, 6, func(int) (WriteOutcome, error) {
		return session.writer.CreatePerson(wtCtx, wcPerson("王磊"), session.principal())
	})
	wcExpectTally(t, outcomes, map[string]int{"accepted:create": 1, "possible_duplicate": 5})
	if counts := wtCount(t, database); counts.people != 1 {
		t.Errorf("people = %d", counts.people)
	}
	wcExpectAuditCount(t, session, 6)
}

// 一次运行新建人物的上限：并发也不会超过。
func TestWriterConcurrency_newPeopleLimitHoldsUnderConcurrency(t *testing.T) {
	database := wcSeeded(t)
	policy := DefaultPolicy()
	policy.MaxNewPeoplePerRun = 2
	session := wtNewSession(t, database, wtMode(ModeDayClose), wtPolicy(policy))
	names := []string{"王磊", "李娜", "张伟", "刘洋", "陈静", "杨帆"}
	outcomes := wcRun(t, len(names), func(index int) (WriteOutcome, error) {
		return session.writer.CreatePerson(wtCtx, wcPerson(names[index]), session.principal())
	})
	wcExpectTally(t, outcomes, map[string]int{"accepted:create": 2, "too_many_new_people": 4})
	if counts := wtCount(t, database); counts.people != 2 {
		t.Errorf("people = %d", counts.people)
	}
	wcExpectAuditCount(t, session, len(names))
}

// 一次运行新建 Work 项目的上限（默认 3）：并发也不会超过。
func TestWriterConcurrency_newProjectLimitHoldsUnderConcurrency(t *testing.T) {
	database := wcSeeded(t)
	session := wtNewSession(t, database)
	subjects := []string{"主数据库", "图像存储", "隐私分级", "全文检索", "评测集", "权限弹窗", "窗口清单", "音频采集"}
	outcomes := wcRun(t, len(subjects), func(index int) (WriteOutcome, error) {
		draft := wcDraft(subjects[index] + "改用新的方案")
		draft.Section = "项目" + subjects[index]
		return session.writer.CreateMemory(wtCtx, draft, session.principal())
	})
	policy := DefaultPolicy()
	wcExpectTally(t, outcomes, map[string]int{
		"accepted:create": policy.MaxNewProjectsPerRun, "too_many_new_projects": len(subjects) - policy.MaxNewProjectsPerRun,
	})
	if counts := wtCount(t, database); counts.memories != policy.MaxNewProjectsPerRun {
		t.Errorf("memories = %d", counts.memories)
	}
	wcExpectAuditCount(t, session, len(subjects))
}

// wcSeedMemories 写入 n 条互不相似的 Work 记忆（之前的运行写的）。
func wcSeedMemories(t *testing.T, database *store.Store, n int) []string {
	t.Helper()
	subjects := []string{"主数据库", "图像存储", "隐私分级", "全文检索", "评测集", "权限弹窗", "窗口清单", "音频采集", "键鼠事件", "导出格式"}
	ids := make([]string, n)
	for i := range ids {
		section := "Amai"
		creation, err := database.CreateMemory(wtCtx, store.MemoryWrite{
			Category: "work", Section: &section, Text: subjects[i] + "推迟到下个阶段",
			Privacy: store.InheritedPrivacy(store.Floor(domain.Personal)),
		}, nil, domain.AuthorAgent("earlier"), wtAt(60))
		if err != nil {
			t.Fatalf("seed memory: %v", err)
		}
		ids[i] = creation.ID
	}
	return ids
}

// 一次运行撤下 / 合并的绝对上限：并发撤下也不会超过。
func TestWriterConcurrency_removalLimitHoldsUnderConcurrency(t *testing.T) {
	database := wcSeeded(t)
	ids := wcSeedMemories(t, database, 10)
	policy := DefaultPolicy()
	policy.MaxRemovalsPerRun = 3
	session := wtNewSession(t, database, wtPolicy(policy))
	outcomes := wcRun(t, 8, func(index int) (WriteOutcome, error) {
		return session.writer.RetireMemory(wtCtx, ids[index], []string{"o:obs-adr"}, session.principal())
	})
	wcExpectTally(t, outcomes, map[string]int{"accepted:retire": 3, "too_many_removals": 5})
	wcExpectAuditCount(t, session, 8)
}

// 按分区的比例（剩下的不少于一半）：并发撤下也不会突破。基数 6 → 最多撤下 3 条。
func TestWriterConcurrency_lossGuardHoldsUnderConcurrency(t *testing.T) {
	database := wcSeeded(t)
	ids := wcSeedMemories(t, database, 6)
	session := wtNewSession(t, database)
	outcomes := wcRun(t, len(ids), func(index int) (WriteOutcome, error) {
		return session.writer.RetireMemory(wtCtx, ids[index], []string{"o:obs-adr"}, session.principal())
	})
	wcExpectTally(t, outcomes, map[string]int{"accepted:retire": 3, "too_many_removals": 3})
	statistics, err := database.DerivedStatistics(wtCtx)
	if err != nil {
		t.Fatal(err)
	}
	if active := statistics.ActiveMemoriesByCategory["work"]; active != 3 {
		t.Errorf("active work memories = %d", active)
	}
	wcExpectAuditCount(t, session, len(ids))
}
