package privacy

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"log/slog"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// 按需分类。对应 Tests/AmaiPrivacyTests/OnDemandClassificationTests.swift 的两个测试组，以及
// PrivacyClassificationTests.swift 里可以经按需分类表达的部分；另有 Hub 只有一个服务实例之后的并发合并测试。
// 数据全部是合成的。

// overlapClassifier 记录同时进行的批次数：第一批进行期间是否有别的批次开始。
type overlapClassifier struct {
	mu            sync.Mutex
	active, calls int
	firstRanAlone bool
}

func (o *overlapClassifier) Identifier() string { return "overlap" }

func (o *overlapClassifier) Classify(_ context.Context, batch Batch) (Result, error) {
	o.mu.Lock()
	o.calls++
	o.active++
	isFirst := o.calls == 1
	if o.calls == 2 && o.active > 1 {
		o.firstRanAlone = false
	}
	o.mu.Unlock()
	if isFirst {
		time.Sleep(150 * time.Millisecond)
	} else {
		time.Sleep(20 * time.Millisecond)
	}
	o.mu.Lock()
	o.active--
	o.mu.Unlock()
	return constantResult(batch, domain.Personal), nil
}

func longPage(count int) []string {
	lines := make([]string, count)
	for i := range lines {
		lines[i] = fmt.Sprintf("line %d of a long page", i)
	}
	return lines
}

// 记忆生成读到的数据：有多个批次时先单独做第一批（写下系统提示的缓存），其余的再并发；下游请求照旧并发。
func TestService_BackgroundRequestsWarmTheCacheWithTheFirstBatch(t *testing.T) {
	for trigger, alone := range map[string]bool{"memory-agent:overview": true, "downstream:search_observations": false} {
		database := openStore(t)
		id := ingest(t, database, ingestSpec{title: title("notes"), lines: longPage(100)})
		overlap := &overlapClassifier{firstRanAlone: true}
		service := newService(t, database, overlap, "", testOptions())
		outcome := service.ClassifyObservations(background, []string{id}, trigger, domain.Principal{}, 0)
		if overlap.calls != 3 {
			t.Fatalf("%s: %d calls", trigger, overlap.calls)
		}
		if overlap.firstRanAlone != alone {
			t.Fatalf("%s: the first batch ran alone = %v", trigger, overlap.firstRanAlone)
		}
		if outcome.Outcome != OutcomeOK || outcome.Requested != 102 || outcome.Classified != 102 {
			t.Fatalf("%s: outcome = %+v", trigger, outcome)
		}
	}
}

// 下游关键词检索前要分的块：命中关键词、还没有等级的块，加上同一份内容里相邻的块；分好之后不再返回。
func TestService_PendingBlocksMatchingFindsTheHitAndItsNeighbours(t *testing.T) {
	database := openStore(t)
	lines := make([]string, 10)
	for i := range lines {
		lines[i] = fmt.Sprintf("line %d of the meeting notes", i)
	}
	lines[5] = "Zephyr rollout checklist"
	a := ingest(t, database, ingestSpec{title: title("notes"), lines: lines})
	ingest(t, database, ingestSpec{title: title("other window"), lines: []string{"Zephyr in another window"}, at: 60})
	matching := func(keywords string, neighbors int) []int64 {
		ids, err := database.PendingBlocksMatching(background, domain.Principal{}, keywords, []string{a}, neighbors, 100)
		if err != nil {
			t.Fatal(err)
		}
		return ids
	}
	hit := matching("Zephyr", 0)
	around := matching("Zephyr", 2)
	if len(hit) != 1 || len(around) != 5 || around[len(around)-1]-around[0] != 4 {
		t.Fatalf("hit = %v, around = %v", hit, around)
	}
	if len(matching("nothing-like-this", 2)) != 0 {
		t.Fatal("an unrelated keyword matched")
	}
	outcome := newService(t, database, newFake(domain.Personal), "", testOptions()).ClassifyBlocks(background, around, "test", domain.Principal{})
	if outcome.Outcome != OutcomeOK {
		t.Fatalf("outcome = %+v", outcome)
	}
	if left := matching("Zephyr", 2); len(left) != 0 {
		t.Fatalf("still pending: %v", left)
	}
}

func TestService_ACloudClassifierIsNotCalledWithoutTheUsersAuthorization(t *testing.T) {
	database := openStore(t)
	id := ingest(t, database, ingestSpec{title: title("plan"), lines: []string{"周五之前把报告发给王老师"}})
	fake := newFake(domain.Personal)
	outcome := newService(t, database, fake, "fake-cloud", testOptions()).
		ClassifyObservations(background, []string{id}, "downstream:get_observation", domain.External("mcp:x"), 0)
	if fake.calls() != 0 {
		t.Fatalf("the classifier was called %d times", fake.calls())
	}
	if outcome.Outcome != OutcomeUnauthorized || outcome.Remaining != 1 {
		t.Fatalf("outcome = %+v", outcome)
	}
	if !allLevels(t, database, id, -1) {
		t.Fatal("something was classified")
	}
	if groups := stats(t, database); len(groups) != 1 || groups[0].Skipped != 1 {
		t.Fatalf("stats = %+v", groups)
	}
}

func TestService_AuthorizedClassificationWritesBackAndIsRecorded(t *testing.T) {
	database := openStore(t)
	authorize(t, database, "fake-cloud")
	id := ingest(t, database, ingestSpec{title: title("plan"), lines: []string{"周五之前把报告发给王老师", "设置"}})
	fake := newFake(domain.Personal)
	service := newService(t, database, fake, "fake-cloud", testOptions())
	outcome := service.ClassifyObservations(background, []string{id}, "downstream:get_observation", domain.External("mcp:x"), 0)
	if fake.calls() != 1 {
		t.Fatalf("calls = %d", fake.calls())
	}
	// 2 块 + 应用 + 标题
	if outcome.Outcome != OutcomeOK || outcome.Remaining != 0 || outcome.Classified != 4 || outcome.Requested != 4 || outcome.Contexts != 1 {
		t.Fatalf("outcome = %+v", outcome)
	}
	detail := observation(t, database, domain.Owner(), id)
	for _, block := range detail.Blocks {
		if levelValue(block.PrivacyLevel) != 1 || block.PrivacyBasis == nil || *block.PrivacyBasis != domain.BasisModel("fake-cloud") {
			t.Fatalf("block = %+v", block)
		}
	}
	if levelValue(detail.AppPrivacyLevel) != 1 || levelValue(detail.TitlePrivacyLevel) != 1 {
		t.Fatal("the app or the title was not classified")
	}
	groups := stats(t, database)
	if len(groups) != 1 || groups[0].Trigger != "downstream" || groups[0].Events != 1 || groups[0].Failed != 0 ||
		groups[0].InputTokens != 100 || groups[0].OutputTokens != 10 || groups[0].Requested != 4 || groups[0].Classified != 4 {
		t.Fatalf("stats = %+v", groups)
	}
	// 第二次：没有未分类的内容，不调用，也不记事件。
	again := service.ClassifyObservations(background, []string{id}, "downstream:get_observation", domain.Principal{}, 0)
	if fake.calls() != 1 || again.Contexts != 0 || again.Outcome != OutcomeOK {
		t.Fatalf("calls = %d, outcome = %+v", fake.calls(), again)
	}
	if groups := stats(t, database); groups[0].Events != 1 {
		t.Fatalf("an empty request was recorded: %+v", groups)
	}
}

func TestService_ConcurrentRequestsForTheSameDataShareOneClassification(t *testing.T) {
	database := openStore(t)
	authorize(t, database, "fake-cloud")
	id := ingest(t, database, ingestSpec{title: title("plan"), lines: []string{"周五之前把报告发给王老师"}})
	fake := newFake(domain.Personal)
	fake.delay = 300 * time.Millisecond
	service := newService(t, database, fake, "fake-cloud", testOptions())
	outcomes := make([]Outcome, 2)
	var wait sync.WaitGroup
	for i, trigger := range []string{"downstream:search_observations", "downstream:get_observation"} {
		wait.Add(1)
		go func() {
			defer wait.Done()
			outcomes[i] = service.ClassifyObservations(background, []string{id}, trigger, domain.Principal{}, 0)
		}()
	}
	wait.Wait()
	if fake.calls() != 1 {
		t.Fatalf("the model was called %d times", fake.calls())
	}
	if outcomes[0].Outcome != OutcomeOK || outcomes[1].Outcome != OutcomeOK || outcomes[0].Joined+outcomes[1].Joined != 1 {
		t.Fatalf("outcomes = %+v", outcomes)
	}
}

// Hub 只有一个服务实例：三种入口（记忆生成的读取、概览的摘录、下游的检索）同时命中同一批内容时，模型只被调用一次，
// 各个请求都等到同一个结果；写回的等级与单独请求时相同。
func TestService_AllEntryPointsMergeIntoOneClassification(t *testing.T) {
	database := openStore(t)
	authorize(t, database, "fake-cloud")
	first := ingest(t, database, ingestSpec{title: title("plan"), lines: []string{"周五之前把报告发给王老师", "设置"}})
	second := ingest(t, database, ingestSpec{title: title("other"), lines: []string{"另一个窗口的一行"}, at: 30})
	blocks := observation(t, database, domain.Owner(), first).Blocks
	fake := newFake(domain.Personal)
	fake.delay = time.Second // 全量并行加 -race 时 200ms 内不一定所有请求都到达
	service := newService(t, database, fake, "fake-cloud", testOptions())

	const requests = 24
	outcomes := make([]Outcome, requests)
	var wait sync.WaitGroup
	// 第一个请求先登记，其余的在它进行期间到达。
	wait.Add(1)
	go func() {
		defer wait.Done()
		outcomes[0] = service.ClassifyObservations(background, []string{first, second}, "memory-agent:read", domain.Principal{}, 0)
	}()
	time.Sleep(50 * time.Millisecond)
	for i := 1; i < requests; i++ {
		wait.Add(1)
		go func() {
			defer wait.Done()
			switch i % 3 {
			case 0:
				outcomes[i] = service.ClassifyObservations(background, []string{first}, "downstream:get_observation", domain.External("mcp:x"), 0)
			case 1:
				outcomes[i] = service.ClassifyBlocks(background, []int64{blocks[0].ID}, "memory-agent:overview", domain.Principal{})
			default:
				outcomes[i] = service.ClassifyObservations(background, []string{second, first}, "assistant:recall", domain.Assistant(), 40)
			}
		}()
	}
	wait.Wait()
	// 两个上下文各一批，只做了一遍。
	if fake.calls() != 2 {
		t.Fatalf("the model was called %d times for two contexts", fake.calls())
	}
	joined := 0
	for i, outcome := range outcomes {
		if outcome.Outcome != OutcomeOK || outcome.Remaining != 0 {
			t.Fatalf("request %d: %+v", i, outcome)
		}
		joined += outcome.Joined
	}
	if outcomes[0].Joined != 0 || outcomes[0].Classified != 7 || joined < requests-1 {
		t.Fatalf("first = %+v, joined in total = %d", outcomes[0], joined)
	}
	if !allLevels(t, database, first, 1) || !allLevels(t, database, second, 1) {
		t.Fatal("not everything was classified")
	}
	groups := stats(t, database)
	events := 0
	for _, group := range groups {
		events += group.Events
	}
	if events != requests {
		t.Fatalf("%d events for %d requests: %+v", events, requests, groups)
	}
	// 之后再来的请求：没有未分类的内容，不调用。
	if again := service.ClassifyObservations(background, []string{first, second}, "downstream:t", domain.Principal{}, 0); again.Contexts != 0 || fake.calls() != 2 {
		t.Fatalf("again = %+v, calls = %d", again, fake.calls())
	}
}

// 范围不同的两个请求命中同一个上下文：后来的等前一个，它要的块若不在前一个的范围里，这次不交付（记为 partial），
// 下一次请求再分——与 Swift 相同，不为合并而扩大或改变分类的范围。
func TestService_AJoinedRequestDoesNotWidenTheScope(t *testing.T) {
	database := openStore(t)
	id := ingest(t, database, ingestSpec{title: title("notes"), lines: []string{"给出的摘录", "没有给出的一行"}})
	shown := observation(t, database, domain.Owner(), id).Blocks[0].ID
	fake := newFake(domain.Personal)
	fake.delay = 200 * time.Millisecond
	service := newService(t, database, fake, "", testOptions())
	var wait sync.WaitGroup
	var narrow, wide Outcome
	wait.Add(2)
	go func() {
		defer wait.Done()
		narrow = service.ClassifyBlocks(background, []int64{shown}, "memory-agent:overview", domain.Principal{})
	}()
	go func() {
		defer wait.Done()
		time.Sleep(50 * time.Millisecond)
		wide = service.ClassifyObservations(background, []string{id}, "downstream:get_observation", domain.Principal{}, 0)
	}()
	wait.Wait()
	if narrow.Outcome != OutcomeOK || wide.Joined != 1 || wide.Outcome != OutcomePartial && wide.Outcome != OutcomeFailed || wide.Remaining != 1 {
		t.Fatalf("narrow = %+v, wide = %+v", narrow, wide)
	}
	if levels := levelsOf(t, database, id); levels["给出的摘录"] != 1 || levels["没有给出的一行"] != -1 {
		t.Fatalf("levels = %v", levels)
	}
	if again := service.ClassifyObservations(background, []string{id}, "downstream:get_observation", domain.Principal{}, 0); again.Outcome != OutcomeOK || !allLevels(t, database, id, 1) {
		t.Fatalf("again = %+v", again)
	}
}

func TestService_FailuresTimeoutsAndMissingItemsLeaveTheDataUnclassified(t *testing.T) {
	database := openStore(t)
	authorize(t, database, "fake-cloud")
	failing := ingest(t, database, ingestSpec{title: title("a"), lines: []string{"第一行"}})
	broken := newFake(domain.Personal)
	broken.fails = true
	failed := newService(t, database, broken, "fake-cloud", testOptions()).ClassifyObservations(background, []string{failing}, "downstream:t", domain.Principal{}, 0)
	if failed.Outcome != OutcomeFailed || failed.Remaining != 1 {
		t.Fatalf("failed = %+v", failed)
	}

	quick := testOptions()
	quick.BatchTimeout = 100 * time.Millisecond
	slow := ingest(t, database, ingestSpec{title: title("b"), lines: []string{"第二行"}, at: 10})
	hanging := newFake(domain.Personal)
	hanging.delay = 2 * time.Second
	started := time.Now()
	timedOut := newService(t, database, hanging, "fake-cloud", quick).ClassifyObservations(background, []string{slow}, "downstream:t", domain.Principal{}, 0)
	if timedOut.Outcome != OutcomeFailed || time.Since(started) > time.Second {
		t.Fatalf("timed out = %+v after %s", timedOut, time.Since(started))
	}
	if !allLevels(t, database, slow, -1) {
		t.Fatal("a timed-out batch was written")
	}

	partial := ingest(t, database, ingestSpec{title: title("c"), lines: []string{"第三行"}, at: 20})
	dropping := newFake(domain.Personal)
	dropping.dropsBlocks = true
	incomplete := newService(t, database, dropping, "fake-cloud", testOptions()).ClassifyObservations(background, []string{partial}, "downstream:t", domain.Principal{}, 0)
	if incomplete.Outcome != OutcomeFailed && incomplete.Outcome != OutcomePartial {
		t.Fatalf("incomplete = %+v", incomplete)
	}
	if !allLevels(t, database, partial, -1) {
		t.Fatal("a block the classifier skipped got a level")
	}
	// 下游即使有授权，也读不到未分类的那一行。
	client := domain.External("mcp:x")
	if err := database.SetGrant(background, client, domain.ScopeObservation, domain.Personal, store.GrantOptions{}, at(0)); err != nil {
		t.Fatal(err)
	}
	if external := observation(t, database, client, partial); external != nil && len(external.Blocks) != 0 {
		t.Fatalf("a downstream agent read %d unclassified blocks", len(external.Blocks))
	}
	// 失败的种类进了事件记录（只有种类）。
	var kinds []string
	for _, group := range stats(t, database) {
		kinds = append(kinds, fmt.Sprintf("%s failed=%d partial=%d", group.Trigger, group.Failed, group.Partial))
	}
	if len(kinds) != 1 || !strings.HasPrefix(kinds[0], "downstream failed=") {
		t.Fatalf("stats = %v", kinds)
	}
}

// 概览的摘录：只分类给出的那几个块（与所在窗口的应用、标题），同一窗口里没给出的块保持未分类。
func TestService_BlocksClassifiesOnlyTheGivenBlocks(t *testing.T) {
	database := openStore(t)
	authorize(t, database, "fake-cloud")
	id := ingest(t, database, ingestSpec{title: title("notes"), lines: []string{"给出的摘录", "没有给出的一行"}, at: 60})
	shown := observation(t, database, domain.Owner(), id).Blocks[0]
	if shown.Text != "给出的摘录" {
		t.Fatalf("first block = %q", shown.Text)
	}
	outcome := newService(t, database, newFake(domain.Personal), "fake-cloud", testOptions()).ClassifyBlocks(background, []int64{shown.ID}, "memory-agent:overview", domain.Principal{})
	if outcome.Outcome != OutcomeOK || outcome.Contexts != 1 {
		t.Fatalf("outcome = %+v", outcome)
	}
	if levels := levelsOf(t, database, id); levels["给出的摘录"] != 1 || levels["没有给出的一行"] != -1 {
		t.Fatalf("levels = %v", levels)
	}
	if groups := stats(t, database); len(groups) != 1 || groups[0].Trigger != "memory-agent:overview" {
		t.Fatalf("stats = %+v", groups)
	}
	// 已分类的不重复分类。
	again := newFake(domain.Personal)
	repeated := newService(t, database, again, "fake-cloud", testOptions()).ClassifyBlocks(background, []int64{shown.ID}, "memory-agent:overview", domain.Principal{})
	if again.calls() != 0 || repeated.Contexts != 0 {
		t.Fatalf("calls = %d, repeated = %+v", again.calls(), repeated)
	}
}

// 个数不符时对半拆开重试一次：分好的写回，记为 ok。
func TestService_AMiscountedBatchIsSplitAndRetriedOnce(t *testing.T) {
	database := openStore(t)
	authorize(t, database, "fake-cloud")
	lines := make([]string, 12)
	for i := range lines {
		lines[i] = fmt.Sprintf("第 %d 行", i+1)
	}
	id := ingest(t, database, ingestSpec{title: title("notes"), lines: lines, at: 60})
	fake := newFake(domain.Personal)
	fake.miscountsAbove = 8
	outcome := newService(t, database, fake, "fake-cloud", testOptions()).ClassifyObservations(background, []string{id}, "memory-agent:read", domain.Principal{}, 0)
	if fake.calls() != 3 || outcome.Outcome != OutcomeOK {
		t.Fatalf("calls = %d, outcome = %+v", fake.calls(), outcome)
	}
	if !allLevels(t, database, id, 1) {
		t.Fatalf("levels = %v", levelsOf(t, database, id))
	}
	// 只重试一层；待分类的块太少（对半不足 4 块）时不拆。
	small := ingest(t, database, ingestSpec{title: title("small"), lines: lines[:6], at: 120})
	stubborn := newFake(domain.Personal)
	stubborn.miscountsAbove = 1
	failed := newService(t, database, stubborn, "fake-cloud", testOptions()).ClassifyObservations(background, []string{small}, "memory-agent:read", domain.Principal{}, 0)
	if stubborn.calls() != 1 || failed.Outcome != OutcomeFailed {
		t.Fatalf("calls = %d, outcome = %+v", stubborn.calls(), failed)
	}
}

func TestService_ALocalClassifierNeedsNoAuthorization(t *testing.T) {
	database := openStore(t)
	id := ingest(t, database, ingestSpec{title: title("plan"), lines: []string{"本机分类"}})
	fake := newFake(domain.Personal)
	outcome := newService(t, database, fake, "", testOptions()).ClassifyObservations(background, []string{id}, "downstream:t", domain.Principal{}, 0)
	if fake.calls() != 1 || outcome.Outcome != OutcomeOK {
		t.Fatalf("calls = %d, outcome = %+v", fake.calls(), outcome)
	}
}

func TestService_WithoutAClassifierNothingIsCalledAndTheReasonIsRecorded(t *testing.T) {
	database := openStore(t)
	id := ingest(t, database, ingestSpec{title: title("plan"), lines: []string{"没有分类器"}})
	service := NewService(database, nil, func(context.Context) Availability { return Unavailable(ReasonNotConfigured) }, testOptions())
	defer service.Close()
	outcome := service.ClassifyObservations(background, []string{id}, "downstream:t", domain.Principal{}, 0)
	if outcome.Outcome != OutcomeUnavailable || outcome.Remaining != 1 {
		t.Fatalf("outcome = %+v", outcome)
	}
	if groups := stats(t, database); len(groups) != 1 || groups[0].Skipped != 1 {
		t.Fatalf("stats = %+v", groups)
	}
}

// L4 与用户设定的内容不进入分类器的输入。对应 l4AndUserSetContentNeverEnterTheClassifierInput（经按需分类）。
func TestService_L4AndUserSetContentNeverEnterTheClassifierInput(t *testing.T) {
	database := openStore(t)
	id := ingest(t, database, ingestSpec{title: title("plan"), lines: []string{"普通的一行", "数据库密码：hunter2", "另一行"}})
	var userBlock store.ObservationBlock
	for _, block := range observation(t, database, domain.Owner(), id).Blocks {
		if block.Text == "另一行" {
			userBlock = block
		}
	}
	if _, err := database.SetBlockPrivacy(background, []int64{userBlock.ID}, domain.Level(domain.Shareable), domain.BasisUser, store.PrivacyWriteOptions{}); err != nil {
		t.Fatal(err)
	}
	// 密码管理器里的窗口：标题也是 L4，内容整块 L4。
	vault := ingest(t, database, ingestSpec{app: "1Password", bundle: "com.1password.1password", title: title("Vault"), lines: []string{"GitHub"}, at: 10})

	fake := newFake(domain.Personal)
	outcome := newService(t, database, fake, "", testOptions()).ClassifyObservations(background, []string{id, vault}, "memory-agent:read", domain.Principal{}, 0)
	if outcome.Outcome != OutcomeOK {
		t.Fatalf("outcome = %+v", outcome)
	}
	var texts, titles []string
	var pending []int64
	for _, batch := range fake.seen() {
		for _, window := range batch.Windows {
			if window.WindowTitle != nil {
				titles = append(titles, *window.WindowTitle)
			}
			pending = append(pending, window.PendingBlockIDs()...)
			for _, block := range window.Blocks {
				texts = append(texts, block.Text)
			}
		}
	}
	joined := strings.Join(texts, "\n")
	if !strings.Contains(joined, "普通的一行") || strings.Contains(joined, "hunter2") || strings.Contains(joined, "GitHub") {
		t.Fatalf("classifier input = %q", texts)
	}
	for _, seen := range titles {
		if seen == "Vault" {
			t.Fatal("an L4 title was given to the classifier")
		}
	}
	// 用户设定的块不在待分类之列，也不被改写。
	for _, block := range pending {
		if block == userBlock.ID {
			t.Fatal("a user-set block was pending")
		}
	}
	levels := levelsOf(t, database, id)
	if levels["另一行"] != 0 || levels["数据库密码：hunter2"] != 4 || levels["普通的一行"] != 1 {
		t.Fatalf("levels = %v", levels)
	}
	detail := observation(t, database, domain.Owner(), id)
	if levelValue(detail.AppPrivacyLevel) != 1 || levelValue(detail.TitlePrivacyLevel) != 1 {
		t.Fatal("the app or the title was not classified")
	}
	// 1Password 的应用字段（"用了这个应用"）不属于 L4 检测的对象，进入分类；标题与内容不进入。
	status, err := database.PrivacyClassificationStatus(background, at(0), 4)
	if err != nil || status.PendingBlocks != 0 || status.PendingFields != 0 {
		t.Fatalf("status = %+v, err = %v", status, err)
	}
}

// 分类失败不影响写入；引擎照常能读未分类的内容，下游读不到。对应 classificationFailureDoesNotAffectIngestOrEngineReads。
func TestService_ClassificationFailureDoesNotAffectIngestOrEngineReads(t *testing.T) {
	database := openStore(t)
	first := ingest(t, database, ingestSpec{title: title("plan"), lines: []string{"会议纪要：分类器上线"}})
	broken := newFake(domain.Personal)
	broken.answer = func(Batch) (Result, error) { return Result{}, errors.New("屏幕上的内容不该出现在这里") }
	outcome := newService(t, database, broken, "", testOptions()).ClassifyObservations(background, []string{first}, "memory-agent:read", domain.Principal{}, 0)
	if outcome.Outcome != OutcomeFailed {
		t.Fatalf("outcome = %+v", outcome)
	}
	later := ingest(t, database, ingestSpec{title: title("other"), lines: []string{"第二个窗口"}, at: 30})
	engine := domain.OnDevice("engine")
	query := store.NewObservationQuery()
	query.Keywords = "分类器"
	if hits, err := database.SearchObservations(background, engine, query); err != nil || len(hits) != 1 {
		t.Fatalf("engine search: %d hits, %v", len(hits), err)
	}
	if detail := observation(t, database, engine, later); detail == nil || len(detail.Blocks) != 1 {
		t.Fatal("the engine cannot read unclassified content")
	}
	client := domain.External("mcp")
	if err := database.SetGrant(background, client, domain.ScopeObservation, domain.Personal, store.GrantOptions{}, at(0)); err != nil {
		t.Fatal(err)
	}
	if hits, err := database.SearchObservations(background, client, query); err != nil || len(hits) != 0 {
		t.Fatalf("downstream search: %d hits, %v", len(hits), err)
	}
}

// 请求的等待上限：到时不再等，进行中的分类继续，结果之后照常写回。
func TestService_TheRequestTimeoutStopsWaitingButNotTheWork(t *testing.T) {
	database := openStore(t)
	id := ingest(t, database, ingestSpec{title: title("plan"), lines: []string{"慢慢分类的一行"}})
	fake := newFake(domain.Personal)
	fake.delay = 400 * time.Millisecond
	options := testOptions()
	options.RequestTimeout = 80 * time.Millisecond
	service := newService(t, database, fake, "", options)
	started := time.Now()
	outcome := service.ClassifyObservations(background, []string{id}, "assistant:recall", domain.Assistant(), 0)
	if elapsed := time.Since(started); elapsed > 300*time.Millisecond {
		t.Fatalf("the request waited %s", elapsed)
	}
	if outcome.Outcome != OutcomeFailed || outcome.Remaining != 1 {
		t.Fatalf("outcome = %+v", outcome)
	}
	// 此时再来的请求加入正在进行的那一次，不另外调用模型。
	second := service.ClassifyObservations(background, []string{id}, "assistant:recall", domain.Assistant(), 0)
	if second.Joined != 1 || fake.calls() != 1 {
		t.Fatalf("second = %+v, calls = %d", second, fake.calls())
	}
	deadline := time.Now().Add(3 * time.Second)
	for !allLevels(t, database, id, 1) {
		if time.Now().After(deadline) {
			t.Fatal("the background classification was never written")
		}
		time.Sleep(20 * time.Millisecond)
	}
	// 调用方取消同样只是不再等。
	other := ingest(t, database, ingestSpec{title: title("other"), lines: []string{"另一行"}, at: 30})
	ctx, cancel := context.WithCancel(background)
	cancel()
	options.RequestTimeout = time.Minute
	cancelled := newService(t, database, fake, "", options).ClassifyObservations(ctx, []string{other}, "downstream:t", domain.Principal{}, 0)
	if cancelled.Outcome != OutcomeFailed {
		t.Fatalf("cancelled = %+v", cancelled)
	}
}

// 取消全部进行中的分类（删除数据之前）：被取消的批次不写入。
func TestService_CancelAllStopsWorkWithoutWriting(t *testing.T) {
	database := openStore(t)
	id := ingest(t, database, ingestSpec{title: title("plan"), lines: []string{"将被取消"}})
	fake := newFake(domain.Personal)
	fake.delay = 2 * time.Second
	// 不理会取消的分类器：结果回来之后也不写。
	stubborn := newFake(domain.Personal)
	stubborn.answer = func(batch Batch) (Result, error) {
		time.Sleep(300 * time.Millisecond)
		return constantResult(batch, domain.Personal), nil
	}
	for _, classifier := range []*fakeClassifier{fake, stubborn} {
		service := newService(t, database, classifier, "", testOptions())
		done := make(chan Outcome, 1)
		go func() {
			done <- service.ClassifyObservations(background, []string{id}, "memory-agent:read", domain.Principal{}, 0)
		}()
		deadline := time.Now().Add(2 * time.Second)
		for classifier.calls() == 0 && time.Now().Before(deadline) {
			time.Sleep(5 * time.Millisecond)
		}
		service.CancelAll()
		select {
		case outcome := <-done:
			if outcome.Outcome != OutcomeFailed || outcome.Remaining != 1 {
				t.Fatalf("outcome = %+v", outcome)
			}
		case <-time.After(3 * time.Second):
			t.Fatal("the request did not return after CancelAll")
		}
		service.Close()
		if !allLevels(t, database, id, -1) {
			t.Fatal("a cancelled batch was written")
		}
	}
}

// 存储出错：请求以 failed 结束并记下原因的种类。
func TestService_AStoreFailureIsRecorded(t *testing.T) {
	database := openStore(t)
	failing := &failingStore{Store: database}
	service := NewService(failing, nil, func(context.Context) Availability { return Available(newFake(domain.Personal), "") }, testOptions())
	defer service.Close()
	outcome := service.ClassifyObservations(background, []string{"x"}, "downstream:t", domain.Principal{}, 0)
	if outcome.Outcome != OutcomeFailed || outcome.Contexts != 0 {
		t.Fatalf("outcome = %+v", outcome)
	}
	if groups := stats(t, database); len(groups) != 1 || groups[0].Failed != 1 {
		t.Fatalf("stats = %+v", groups)
	}
}

type failingStore struct{ *store.Store }

func (f *failingStore) UnclassifiedContextIDsForObservations(context.Context, []string) ([]int64, error) {
	return nil, errors.New("database is locked: 屏幕上的内容")
}

// 一次请求最多处理 MaxContexts 个上下文；每个上下文最多 pendingBlocksPerContext 个块，其余的下次再分（记为 partial）。
func TestService_LimitsOnContextsAndBlocks(t *testing.T) {
	database := openStore(t)
	var ids []string
	for i := range 3 {
		ids = append(ids, ingest(t, database, ingestSpec{title: title(fmt.Sprintf("w%d", i)), lines: []string{fmt.Sprintf("窗口 %d 的一行", i)}, at: float64(i * 10)}))
	}
	options := testOptions()
	options.MaxContexts = 2
	fake := newFake(domain.Personal)
	outcome := newService(t, database, fake, "", options).ClassifyObservations(background, ids, "downstream:t", domain.Principal{}, 0)
	if outcome.Contexts != 2 || fake.calls() != 2 || outcome.Outcome != OutcomeOK {
		t.Fatalf("outcome = %+v, calls = %d", outcome, fake.calls())
	}

	page := ingest(t, database, ingestSpec{title: title("long"), lines: longPage(30), at: 100})
	limited := newFake(domain.Personal)
	partial := newService(t, database, limited, "", testOptions()).ClassifyObservations(background, []string{page}, "downstream:search_observations", domain.Principal{}, 10)
	// 10 块 + 应用 + 标题
	if partial.Outcome != OutcomePartial || partial.Requested != 12 || partial.Classified != 12 || partial.Remaining != 1 {
		t.Fatalf("partial = %+v", partial)
	}
	classified := 0
	for _, level := range levelsOf(t, database, page) {
		if level == 1 {
			classified++
		}
	}
	if classified != 10 {
		t.Fatalf("%d blocks classified", classified)
	}
}

// 日志里只有数量与结果，不含任何内容、标题或标识。
func TestService_LogsCarryNoContent(t *testing.T) {
	var buffer bytes.Buffer
	options := testOptions()
	options.Logger = slog.New(slog.NewTextHandler(&buffer, &slog.HandlerOptions{Level: slog.LevelDebug}))
	database := openStore(t)
	secretLine, secretTitle := "体检血压 150/95，开始服用降压药", "医院预约 - 王芳"
	id := ingest(t, database, ingestSpec{title: title(secretTitle), lines: []string{secretLine, "第二行内容"}})
	broken := newFake(domain.Personal)
	broken.dropsBlocks = true
	newService(t, database, broken, "", options).ClassifyObservations(background, []string{id}, "downstream:get_observation", domain.External("mcp:x"), 0)
	failing := newFake(domain.Personal)
	failing.answer = func(Batch) (Result, error) { return Result{}, errors.New(secretLine) }
	newService(t, database, failing, "", options).ClassifyObservations(background, []string{id}, "downstream:get_observation", domain.External("mcp:x"), 0)
	derived := newDerivedStore()
	derived.add(DerivedTarget{DerivedMemory, "m1"}, secretLine, "memory · health / "+secretTitle)
	failingDerived := newFake(domain.Personal)
	failingDerived.fails = true
	service := NewService(database, derived, func(context.Context) Availability { return Available(failingDerived, "") }, options)
	service.ClassifyDerived(background, []DerivedTarget{{DerivedMemory, "m1"}}, "downstream:search_memory", domain.External("mcp:x"))
	service.Close()

	logged := buffer.String()
	if logged == "" {
		t.Fatal("nothing was logged")
	}
	for _, secret := range []string{secretLine, secretTitle, "体检", "第二行", "王芳", id, "mcp:x", "get_observation"} {
		if strings.Contains(logged, secret) {
			t.Fatalf("the log contains %q:\n%s", secret, logged)
		}
	}
	// 事件记录里也只有种类。
	rows := 0
	for _, group := range stats(t, database) {
		rows += group.Events
	}
	if rows != 3 {
		t.Fatalf("%d events", rows)
	}
}
