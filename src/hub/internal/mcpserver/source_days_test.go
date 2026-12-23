package mcpserver

import (
	"encoding/json"
	"fmt"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// 来源日期：记忆生成只写来源关联，日期由关键证据推出；谁读得到记忆，谁就读得到它的来源日期（与导入的记忆相同）。

const dayLength = 24 * time.Hour

func activityOn(t *testing.T, s *store.Store, day string, offset time.Duration, privacy store.DerivedPrivacy) string {
	t.Helper()
	outcome, err := s.UpsertActivity(ctxBg, store.ActivityWrite{
		Day: day, Start: base.Add(offset), End: base.Add(offset + time.Minute), Title: "Entry", Summary: "entry", Category: "work", Privacy: privacy,
	}, nil, domain.AuthorSystem("legacy:extraction"), base)
	noError(t, err)
	return outcome.ID
}

// generatedMemory 与记忆生成写入的一样：有证据，没有 SourceDays。
func generatedMemory(t *testing.T, s *store.Store, text string, at time.Time, links ...store.LinkWrite) string {
	t.Helper()
	created, err := s.CreateMemory(ctxBg, store.MemoryWrite{Category: "work", Text: text, Privacy: declared(domain.Personal)},
		links, domain.AuthorAgent("test"), at)
	noError(t, err)
	return created.ID
}

type datedMemory struct {
	Sources []string
	Date    string
}

// readSources 经 get_memory 与 search_memory 读同一条记忆，核对两处一致。
func readSources(t *testing.T, f *fixture, client, id string) datedMemory {
	t.Helper()
	session := f.client(client)
	var category struct {
		Sections []struct {
			Entries []struct {
				ID      string
				Sources []string
			}
		}
	}
	noError(t, json.Unmarshal([]byte(call(t, session, "get_memory", map[string]any{"category": "work"}).text), &category))
	var search struct {
		Results []struct {
			ID      string
			Sources []string
			Date    string
		}
	}
	noError(t, json.Unmarshal([]byte(call(t, session, "search_memory", map[string]any{"query": "datedwordx", "limit": 50}).text), &search))
	var found *datedMemory
	for _, r := range search.Results {
		if r.ID == id {
			found = &datedMemory{Sources: r.Sources, Date: r.Date}
		}
	}
	for _, section := range category.Sections {
		for _, entry := range section.Entries {
			if entry.ID == id && found != nil {
				expect(t, entry.Sources != nil && jsonString(entry.Sources) == jsonString(found.Sources),
					"get_memory %v, search_memory %v", entry.Sources, found.Sources)
				return *found
			}
		}
	}
	t.Fatalf("memory %s is missing: %s", id, jsonString(search))
	return datedMemory{}
}

func expectSources(t *testing.T, what string, got datedMemory, days ...string) {
	t.Helper()
	last := ""
	if len(days) > 0 {
		last = days[len(days)-1]
	}
	expect(t, jsonString(got.Sources) == jsonString(nonNil(days)) && got.Date == last, "%s: %+v, want %v", what, got, days)
}

func TestSourceDays_ComeFromKeyEvidence(t *testing.T) {
	onBothSearchPaths(t, func(t *testing.T, s *store.Store, options fixtureOptions) {
		// 感知数据按主时区换算：base 之后 12 小时在 UTC 是同一天或次日，在这里早 10 小时。
		options.location = time.FixedZone("test", -10*3600)
		l1 := domain.Level(domain.Personal)
		local := func(at time.Time) string { return at.In(options.location).Format("2006-01-02") }

		writeObservation(t, s, "obs-1", 3*dayLength, l1, []store.BlockWrite{block("openline", l1)}, nil)
		writeObservation(t, s, "obs-2", 5*dayLength, l1, []store.BlockWrite{block("blockline", l1)}, nil)
		observationDay, blockDay := local(base.Add(3*dayLength)), local(base.Add(5*dayLength))
		activity := activityOn(t, s, "2026-10-12", 0, fixed(domain.Personal))
		cited := generatedMemory(t, s, "datedwordx cited", base.Add(6*dayLength), store.KeyLink(store.ActivityTarget(activity)),
			store.KeyLink(store.ObservationTarget("obs-1")), store.KeyLink(store.BlockTarget(ownerBlock(t, s, "obs-2", "blockline"))))
		// 同一个内容块之后又出现：日期仍是引用它时的那一次。
		original := must[*store.ObservationDetail](t)(s.Observation(ctxBg, domain.Owner(), "obs-2"))
		repeated := store.ObservationWrite{
			ID: "obs-3", Scope: "display",
			Context: store.ContextWrite{
				AppName: store.Str("App obs-2"), BundleID: store.Str("test.obs-2"), WindowTitle: store.Str("titlewordobs-2"),
				AppPrivacy: verdict(domain.Personal), TitlePrivacy: verdict(domain.Personal), CloudCheck: "test",
			},
			Blocks: []store.BlockWrite{block("blockline", l1)}, OCRState: "fresh", RedactionVersion: 1,
		}
		_, err := s.Write(ctxBg, store.SealedBatch{Capture: store.CaptureWrite{
			ID: "cap-obs-3", WallTime: base.Add(8 * dayLength), MonoTime: 1, TriggerKind: "click", Origin: "test",
			Observations: []store.ObservationWrite{repeated},
		}})
		noError(t, err)
		expect(t, ownerBlock(t, s, "obs-3", "blockline") == original.Blocks[0].ID, "the block was not reused")
		imported := writeMemory(t, s, "work", "datedwordx imported", fixed(domain.Personal), store.KeyLink(store.ActivityTarget(activity)))
		created, err := s.CreateMemory(ctxBg, store.MemoryWrite{Category: "work", Text: "datedwordx user", Privacy: fixed(domain.Personal)},
			nil, domain.AuthorUser(), base)
		noError(t, err)

		f := newFixture(t, s, options)
		for _, scope := range []domain.AccessScope{domain.ScopeMemory("work"), domain.ScopeActivity, domain.ScopeObservation} {
			f.grant("all", scope, domain.Personal)
		}
		f.grant("memoryonly", domain.ScopeMemory("work"), domain.Personal)
		days := []string{"2026-10-12", observationDay, blockDay}
		for _, client := range []string{"all", "memoryonly"} {
			expectSources(t, client, readSources(t, f, client, cited), days...)
			// 自带的日期照旧给出；证据的日期并入。
			expectSources(t, client+": imported", readSources(t, f, client, imported), "2026-10-12", testDay)
			expectSources(t, client+": entered by the user", readSources(t, f, client, created.ID))
		}
		// 日期不带出证据本身：没有授权的那几层，get_evidence 仍然什么都不列。
		expect(t, len(evidenceOf(t, f.client("memoryonly"), "memory", cited)) == 0, "evidence without a grant")

		// 覆盖范围里看不到的内容不改变任何返回：那天有内容这件事也不说。
		writeObservation(t, s, "obs-closed", 9*dayLength, nil, []store.BlockWrite{block("closedline", nil)}, nil)
		var hidden []store.LinkWrite
		for i, privacy := range []store.DerivedPrivacy{store.InheritedPrivacy(store.PrivacyFloor{}), fixed(domain.Sensitive), fixed(domain.Restricted)} {
			target := activityOn(t, s, fmt.Sprintf("2026-10-0%d", i+1), time.Duration(i+1)*time.Hour, privacy)
			hidden = append(hidden, store.LinkWrite{Target: store.ActivityTarget(target), Role: store.LinkCoverage})
		}
		hidden = append(hidden, store.LinkWrite{Target: store.ObservationTarget("obs-closed"), Role: store.LinkCoverage},
			store.LinkWrite{Target: store.BlockTarget(ownerBlock(t, s, "obs-closed", "closedline")), Role: store.LinkCoverage})
		must[int](t)(s.AddLinks(ctxBg, store.MemoryRef(cited), hidden, domain.AuthorAgent("test"), base))
		expectSources(t, "hidden coverage", readSources(t, f, "all", cited), days...)

		// 关键证据的等级超过上限、而用户把记忆调低了：记忆可读，那份证据的日期不给。
		sensitive := activityOn(t, s, "2026-10-09", 5*time.Hour, fixed(domain.Restricted))
		lowered := generatedMemory(t, s, "datedwordx lowered", base, store.KeyLink(store.ActivityTarget(activity)), store.KeyLink(store.ActivityTarget(sensitive)))
		noError(t, s.SetMemoryPrivacy(ctxBg, lowered, domain.Personal))
		expectSources(t, "lowered by the user", readSources(t, f, "all", lowered), "2026-10-12")

		// 用户改写之后证据还在，日期也在；用户删除那天的内容之后，日期随之消失。
		text := "datedwordx edited"
		must[bool](t)(s.UpdateMemory(ctxBg, cited, store.MemoryChange{Text: &text}, nil, domain.AuthorUser(), base.Add(7*dayLength)))
		expectSources(t, "edited by the user", readSources(t, f, "all", cited), days...)
		must[bool](t)(s.DeleteActivity(ctxBg, activity, domain.AuthorUser()))
		expectSources(t, "activity deleted", readSources(t, f, "all", cited), observationDay, blockDay)
	})
}
