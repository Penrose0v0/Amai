package privacy

import (
	"context"
	"fmt"
	"slices"
	"strings"
	"sync"
	"testing"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// 长文本分段定级（ADR-0024）：等级必须来自全文，而不是提示词里放得下的开头。

const secretMark = "诊断结果"

// longText 是 length 个字符的普通文字，secretAt 处（非负时）写着敏感内容。
func longText(length, secretAt int) string {
	text := []rune(strings.Repeat("会议纪要与普通的工作内容，", length/13+1))[:length]
	if secretAt >= 0 {
		copy(text[secretAt:], []rune(secretMark))
	}
	return string(text)
}

// readingClassifier 只按它在提示词里真正看得到的文字定级（经正式的渲染）：看到敏感内容给 L2，否则给 L0。
func readingClassifier(t testing.TB) *fakeClassifier {
	fake := newFake(domain.Shareable)
	fake.answer = func(batch Batch) (Result, error) {
		rendered := RenderOrdered(batch, nil, DefaultOrderedOptions().MaxCharactersPerBlock, false)
		result := newResult()
		lines := strings.Split(rendered.Text, "\n")
		for i, target := range rendered.Targets {
			prefix := fmt.Sprintf("%d. ", i+1)
			at := slices.IndexFunc(lines, func(line string) bool { return strings.HasPrefix(line, prefix) })
			if at < 0 {
				t.Errorf("item %d is not in the prompt", i+1)
				continue
			}
			result.Levels[target] = domain.Shareable
			if strings.Contains(lines[at], secretMark) {
				result.Levels[target] = domain.Sensitive
			}
		}
		return result, nil
	}
	return fake
}

func TestSegmentText_CoversEverythingWithoutTruncation(t *testing.T) {
	if segmentText(longText(maxItemCharacters, -1), maxItemCharacters, segmentOverlap) != nil {
		t.Fatal("a text at the limit was split")
	}
	for _, text := range []string{
		longText(maxItemCharacters+1, -1), longText(550, -1), longText(551, -1), longText(10_000, -1),
		strings.Repeat("👨‍👩‍👧‍👦e\u0301", 400), strings.Repeat("行\r\n", 400), strings.Repeat("🇯🇵", 700),
	} {
		segments := segmentText(text, maxItemCharacters, segmentOverlap)
		rebuilt := segments[0]
		for i, segment := range segments {
			if strings.HasSuffix(cleanText(segment, maxItemCharacters), "…") {
				t.Fatalf("segment %d is still truncated in the prompt", i)
			}
			if i > 0 {
				overlap := characterPrefix(segment, segmentOverlap)
				if !strings.HasSuffix(rebuilt, overlap) {
					t.Fatalf("segment %d does not overlap the previous one", i)
				}
				rebuilt += strings.TrimPrefix(segment, overlap)
			}
		}
		if rebuilt != flattenText(text) {
			t.Fatalf("the segments do not add up to the text (%d segments)", len(segments))
		}
	}
}

// 敏感内容在开头、300 字符前后、段的边界上、结尾：整块都得到 L2，下游读不到；没有敏感内容的长文本照常开放。
func TestService_ALongBlockIsRatedByAllOfItsText(t *testing.T) {
	for _, secretAt := range []int{-1, 0, 296, 298, 300, 540, 548, 1_000, 9_996} {
		t.Run(fmt.Sprint(secretAt), func(t *testing.T) {
			database := openStore(t)
			long := longText(10_000, secretAt)
			id := ingest(t, database, ingestSpec{title: title("notes"), lines: []string{"第一行", long, "最后一行"}})
			outcome := newService(t, database, readingClassifier(t), "", testOptions()).
				ClassifyObservations(background, []string{id}, "downstream:t", domain.Principal{}, 0)
			if outcome.Outcome != OutcomeOK {
				t.Fatalf("outcome = %+v", outcome)
			}
			want := 0
			if secretAt >= 0 {
				want = 2
			}
			levels := levelsOf(t, database, id)
			if levels[long] != want || levels["第一行"] != 0 || levels["最后一行"] != 0 {
				t.Fatalf("long = %d, want %d; neighbours = %d, %d", levels[long], want, levels["第一行"], levels["最后一行"])
			}
			agent := domain.External("mcp:x")
			for _, scope := range everyScope() {
				if err := database.SetGrant(background, agent, scope, domain.Personal, store.GrantOptions{}, at(0)); err != nil {
					t.Fatal(err)
				}
			}
			readable := false
			for _, block := range observation(t, database, agent, id).Blocks {
				readable = readable || block.Text == long
			}
			if readable != (secretAt < 0) {
				t.Fatalf("readable by an L1 agent = %v", readable)
			}
		})
	}
}

// 窗口标题与派生数据（记忆、活动、笔记）走同一条规则。
func TestService_LongTitlesAndDerivedTextAreRatedByAllOfTheirText(t *testing.T) {
	database := openStore(t)
	id := ingest(t, database, ingestSpec{title: title(longText(700, 690)), lines: []string{"普通的一行"}})
	newService(t, database, readingClassifier(t), "", testOptions()).ClassifyObservations(background, []string{id}, "downstream:t", domain.Principal{}, 0)
	detail := observation(t, database, domain.Owner(), id)
	if levelValue(detail.TitlePrivacyLevel) != 2 || levelValue(detail.AppPrivacyLevel) != 0 || !allLevels(t, database, id, 0) {
		t.Fatalf("title = %d, app = %d", levelValue(detail.TitlePrivacyLevel), levelValue(detail.AppPrivacyLevel))
	}

	create := func(text string) string {
		created, err := database.CreateMemory(background, store.MemoryWrite{
			Category: "work", Text: text, Privacy: store.InheritedPrivacy(store.PrivacyFloor{}),
		}, nil, domain.AuthorImporter(), at(0))
		if err != nil {
			t.Fatal(err)
		}
		return created.ID
	}
	want := map[string]int{create(longText(900, 880)): 2, create(longText(900, -1)): 0, create("短的一条"): 0}
	service := NewService(database, StoreDerived(database), func(context.Context) Availability { return Available(readingClassifier(t), "") }, testOptions())
	t.Cleanup(service.Close)
	var targets []DerivedTarget
	for id := range want {
		targets = append(targets, DerivedTarget{Kind: DerivedMemory, ID: id})
	}
	if outcome := service.ClassifyDerived(background, targets, "downstream:t", domain.Principal{}); outcome.Outcome != OutcomeOK {
		t.Fatalf("outcome = %+v", outcome)
	}
	for id, level := range want {
		record, err := database.Memory(background, domain.Owner(), id)
		if err != nil || record == nil || levelValue(record.PrivacyLevel) != level {
			t.Fatalf("memory = %+v (%v), want level %d", record, err, level)
		}
	}
}

// 有一段没有结果（那一批失败、或模型漏了它）：整块保持未分类，不按已有的几段交付；别的条目照常写回，下次再分。
func TestService_ALongBlockWithAMissingSegmentStaysUnclassified(t *testing.T) {
	for _, mode := range []string{"batch fails", "item missing"} {
		t.Run(mode, func(t *testing.T) {
			database := openStore(t)
			long := longText(2_000, 1_990)
			id := ingest(t, database, ingestSpec{title: title("notes"), lines: []string{"第一行", long}})
			fake := readingClassifier(t)
			reading := fake.answer
			var mu sync.Mutex
			broken := true
			fake.answer = func(batch Batch) (Result, error) {
				mu.Lock()
				defer mu.Unlock()
				result, err := reading(batch)
				for target, level := range result.Levels {
					if broken && level == domain.Sensitive {
						if mode == "batch fails" {
							return Result{}, ErrTimedOut
						}
						delete(result.Levels, target)
					}
				}
				return result, err
			}
			options := testOptions()
			options.BlocksPerBatch = 3
			service := newService(t, database, fake, "", options)
			first := service.ClassifyObservations(background, []string{id}, "downstream:t", domain.Principal{}, 0)
			if levels := levelsOf(t, database, id); levels[long] != -1 || levels["第一行"] != 0 || first.Outcome == OutcomeOK {
				t.Fatalf("levels = %d, %d; outcome = %+v", levels[long], levels["第一行"], first)
			}
			mu.Lock()
			broken = false
			mu.Unlock()
			if again := service.ClassifyObservations(background, []string{id}, "downstream:t", domain.Principal{}, 0); again.Outcome != OutcomeOK || levelsOf(t, database, id)[long] != 2 {
				t.Fatalf("again = %+v", again)
			}
		})
	}
}

// 分段不会让一次请求没有上限：放不下的块留到下次，每次至少分好一个，最终全部分完。
func TestService_SegmentsStayWithinTheBudgetAndMakeProgress(t *testing.T) {
	database := openStore(t)
	var lines []string
	for i := range 4 {
		lines = append(lines, fmt.Sprintf("%d", i)+longText(5_000, -1))
	}
	id := ingest(t, database, ingestSpec{title: title("notes"), lines: lines})
	fake := newFake(domain.Personal)
	options := testOptions()
	options.MaxPendingBlocksPerContext = 5
	service := newService(t, database, fake, "", options)
	for round := 1; round <= len(lines); round++ {
		service.ClassifyObservations(background, []string{id}, "downstream:t", domain.Principal{}, 0)
		done := 0
		for _, level := range levelsOf(t, database, id) {
			if level == 1 {
				done++
			}
		}
		if done != round {
			t.Fatalf("round %d classified %d blocks", round, done)
		}
	}
	for _, batch := range fake.seen() {
		if n := len(batch.Windows[0].PendingBlockIDs()); n > options.BlocksPerBatch {
			t.Fatalf("a batch has %d items", n)
		}
	}
}
