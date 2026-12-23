package privacy

import (
	"context"
	"errors"
	"slices"
	"strings"
	"sync"
	"testing"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// 按需判定类别：只为开放了一部分类别的主体做，结果取两种问法的并集，任何一处没有结果时保持未判定。

// wordTopics 按词判断类别的假分类器：每次记下批次的大小；fail 返回真时这一批失败。
type wordTopics struct {
	mu    sync.Mutex
	sizes []int
	fail  func(Batch) bool
}

func (*wordTopics) Identifier() string { return "fake#topics" }

func (w *wordTopics) Classify(_ context.Context, batch Batch) (Result, error) {
	w.mu.Lock()
	defer w.mu.Unlock()
	w.sizes = append(w.sizes, batch.PendingCount())
	if w.fail != nil && w.fail(batch) {
		return Result{}, ErrModel
	}
	of := func(text string) domain.Topics {
		var topics domain.Topics
		for word, name := range map[string]string{"release": "work", "clinic": "health", "rent": "finance"} {
			if strings.Contains(strings.ToLower(text), word) {
				topics |= domain.TopicsOf(name)
			}
		}
		return topics
	}
	result := newResult()
	for _, window := range batch.Windows {
		if window.NeedsApp {
			result.Topics[AppTarget(window.ContextID)] = 0
		}
		if window.NeedsTitle {
			result.Topics[TitleTarget(window.ContextID)] = of(*window.WindowTitle)
		}
		for _, block := range window.Blocks {
			if block.Pending {
				result.Topics[BlockTarget(block.ID)] = of(block.Text)
			}
		}
	}
	return result, nil
}

func (w *wordTopics) calls() int {
	w.mu.Lock()
	defer w.mu.Unlock()
	return len(w.sizes)
}

func topicService(t *testing.T, database *store.Store, levels, topics Classifier) *Service {
	t.Helper()
	service := NewService(database, StoreDerived(database), func(context.Context) Availability {
		return Available(levels, "").WithTopics(topics)
	}, testOptions())
	t.Cleanup(service.Close)
	return service
}

func grantScopes(t *testing.T, database *store.Store, name string, scopes ...domain.AccessScope) domain.Principal {
	t.Helper()
	agent := domain.External(name)
	for _, scope := range scopes {
		if err := database.SetGrant(background, agent, scope, domain.Personal, store.GrantOptions{}, at(0)); err != nil {
			t.Fatal(err)
		}
	}
	return agent
}

func texts(t *testing.T, database *store.Store, reader domain.Principal, id string) []string {
	t.Helper()
	detail, err := database.Observation(background, reader, id)
	if err != nil {
		t.Fatal(err)
	}
	var out []string
	if detail != nil {
		for _, block := range detail.Blocks {
			out = append(out, block.Text)
		}
	}
	return out
}

func TestTopicService_JudgesOnlyWhenItDecidesAccess(t *testing.T) {
	database := openStore(t)
	long := longText(1200, -1) + " clinic " + longText(1200, -1)
	id := ingest(t, database, ingestSpec{title: title("notes"), lines: []string{"release plan", "clinic visit", long}})
	levels, topics := newFake(domain.Personal), &wordTopics{}
	service := topicService(t, database, levels, topics)
	full := grantScopes(t, database, "mcp:full", everyScope()...)
	partial := grantScopes(t, database, "mcp:work", domain.ScopeObservation, domain.ScopeMemory("work"))

	// 六个类别都开放，或者是 Amai 自己：只定级。
	for _, reader := range []domain.Principal{full, {}} {
		if outcome := service.ClassifyObservations(background, []string{id}, "downstream:t", reader, 0); outcome.Outcome != OutcomeOK || topics.calls() != 0 {
			t.Fatalf("%s: %+v, %d topic calls", reader.Identifier(), outcome, topics.calls())
		}
	}
	if got := texts(t, database, full, id); len(got) != 3 {
		t.Fatalf("everything open: %v", got)
	}
	if got := texts(t, database, partial, id); len(got) != 0 {
		t.Fatalf("before topics were judged: %v", got)
	}
	rated := levels.calls()
	outcome := service.ClassifyObservations(background, []string{id}, "downstream:t", partial, 0)
	if outcome.Outcome != OutcomeOK || outcome.Remaining != 0 || topics.calls() == 0 || levels.calls() != rated {
		t.Fatalf("%+v, %d topic calls, %d level calls", outcome, topics.calls(), levels.calls())
	}
	// 长文本中间的一段说到了健康：整块都不可读。
	if got := texts(t, database, partial, id); !slices.Equal(got, []string{"release plan"}) {
		t.Fatalf("with work open: %v", got)
	}
	judged := topics.calls()
	if service.ClassifyObservations(background, []string{id}, "downstream:t", partial, 0); topics.calls() != judged {
		t.Fatal("judged twice")
	}
	// 定级与判定类别各记一条事件，没有事做的请求不记。
	if groups := stats(t, database); len(groups) != 1 || groups[0].Events != 2 {
		t.Fatalf("events: %+v", groups)
	}
}

func TestTopicService_FailuresKeepContentClosed(t *testing.T) {
	database := openStore(t)
	id := ingest(t, database, ingestSpec{lines: []string{"release plan"}})
	partial := grantScopes(t, database, "mcp:work", domain.ScopeObservation, domain.ScopeMemory("work"))
	for name, topics := range map[string]Classifier{"failing": &wordTopics{fail: func(Batch) bool { return true }}, "missing": nil} {
		outcome := topicService(t, database, newFake(domain.Personal), topics).ClassifyObservations(background, []string{id}, "downstream:t", partial, 0)
		if outcome.Outcome == OutcomeOK || outcome.Remaining != 1 || len(texts(t, database, partial, id)) != 0 {
			t.Errorf("%s: %+v, read %v", name, outcome, texts(t, database, partial, id))
		}
	}
	if outcome := topicService(t, database, newFake(domain.Personal), &wordTopics{}).ClassifyObservations(background, []string{id}, "downstream:t", partial, 0); outcome.Outcome != OutcomeOK ||
		len(texts(t, database, partial, id)) != 1 {
		t.Fatalf("a later request: %+v", outcome)
	}
}

// 活动逐句判定；一条活动的几句分在不同批次、其中一批失败时，这条活动保持未判定。
func TestTopicService_ActivitiesAreJudgedSentenceBySentence(t *testing.T) {
	database := openStore(t)
	add := func(summary string, minutes float64) string {
		outcome, err := database.UpsertActivity(background, store.ActivityWrite{
			Day: "2026-10-19", Start: at(minutes * 60), End: at(minutes*60 + 30), Title: "Release", Summary: summary, Category: "work",
			Privacy: store.FixedPrivacy(domain.PrivacyVerdict{Level: domain.Level(domain.Personal), Basis: domain.BasisRule("test")}),
		}, nil, domain.AuthorSystem("test"), at(0))
		if err != nil {
			t.Fatal(err)
		}
		return outcome.ID
	}
	short := add("Planned the release. Went to the clinic. ", 1)
	long := add(strings.Repeat("Release step. ", 45)+"Paid the rent.", 10)
	partial := grantScopes(t, database, "mcp:work", domain.ScopeActivity, domain.ScopeMemory("work"))
	read := func(id string) *store.ActivityRecord {
		record, err := database.Activity(background, partial, id)
		if err != nil {
			t.Fatal(err)
		}
		return record
	}
	targets := []DerivedTarget{{DerivedActivity, short}, {DerivedActivity, long}}
	broken := &wordTopics{fail: func(batch Batch) bool {
		return slices.ContainsFunc(batch.Windows[0].Blocks, func(b Block) bool { return strings.Contains(b.Text, "rent") })
	}}
	outcome := topicService(t, database, newFake(domain.Personal), broken).ClassifyDerived(background, targets, "downstream:t", partial)
	if outcome.Outcome != OutcomePartial || read(long) != nil {
		t.Fatalf("one batch failed: %+v, %+v", outcome, read(long))
	}
	topics := &wordTopics{}
	outcome = topicService(t, database, newFake(domain.Personal), topics).ClassifyDerived(background, targets, "downstream:t", partial)
	if outcome.Outcome != OutcomeOK {
		t.Fatalf("%+v", outcome)
	}
	if size := slices.Max(topics.sizes); size > DefaultServiceOptions().TopicBlocksPerBatch {
		t.Errorf("a batch of %d items", size)
	}
	if got := read(short); got == nil || got.Summary != "Planned the release." {
		t.Errorf("short: %+v", got)
	}
	if got := read(long); got == nil || strings.Contains(got.Summary, "rent") || !strings.Contains(got.Summary, "Release step.") {
		t.Errorf("long: %+v", got)
	}
}

func TestTopicClassifier_TakesTheUnionAndNeedsBothAnswers(t *testing.T) {
	batch := Batch{Windows: []Window{{ContextID: 1, Blocks: []Block{{ID: 1, Text: "a", Pending: true}, {ID: 2, Text: "b", Pending: true}}}}}
	checklist := `{"health":[1,0],"finance":[0,0],"social":[0,1],"goals":[0,0],"work":[0,0],"general":[0,0]}`
	answer := func(listed, checked string) (Result, error) {
		return NewTopicClassifier(scriptedModel(func(request llm.Request) string {
			if strings.Contains(request.System, "Go through the topics one at a time") {
				return checked
			}
			return listed
		})).Classify(background, batch)
	}
	result, err := answer(`{"topics":["work","social"]}`, checklist)
	if err != nil || result.Topics[BlockTarget(1)] != domain.TopicsOf("work", "health") || result.Topics[BlockTarget(2)] != domain.TopicsOf("social") {
		t.Fatalf("union: %+v %v", result.Topics, err)
	}
	if result.Usage.InputTokens != 20 || len(result.Levels) != 0 {
		t.Fatalf("usage %+v, levels %v", result.Usage, result.Levels)
	}
	if _, err := answer(`{"topics":["work"]}`, checklist); !errors.Is(err, ErrLengthMismatch) {
		t.Fatalf("one answer is short: %v", err)
	}
	if _, err := answer(`{"topics":["work","social"]}`, "no"); !errors.Is(err, ErrUnparseable) {
		t.Fatalf("one answer is unreadable: %v", err)
	}
}
