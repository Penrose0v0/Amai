package memorygen

import (
	"strings"
	"testing"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
	"github.com/Penrose0v0/Amai/src/hub/internal/toolloop"
)

// 对应 Tests/AmaiMemoryAgentTests/ShortObservationIdTests.swift。
// 感知数据的短标识（完整标识的最短唯一前缀，至少 8 个字符）：概览、检索、证据列表写同一个短标识，
// 读取与引用时与完整标识等价，写下的来源关联是完整标识。数据全部是合成的。

// 两条共享 8 个字符前缀的、一条单独的。
const (
	sidTwinA  = "0A1B2C3D-1111-4000-8000-000000000001"
	sidTwinB  = "0A1B2C3D-2222-4000-8000-000000000002"
	sidSingle = "9F8E7D6C-3333-4000-8000-000000000003"
)

func sidSeeded(t testing.TB) *store.Store {
	t.Helper()
	s := fixtureStore(t)
	fixtureObserve(t, s, 1, sidTwinA, []fixtureLine{{"迁移方案第一节：数据表的拆分顺序", fixtureL1}})
	fixtureObserve(t, s, 2, sidTwinB, []fixtureLine{{"迁移方案第二节：回滚的演练步骤", fixtureL1}})
	fixtureObserve(t, s, 3, sidSingle, []fixtureLine{{"迁移方案第三节：切换当天的检查清单", fixtureL1}})
	return s
}

// ShortObservationIdTests.theShortestUniquePrefixIsUsedAndResolves
func TestShortObservationID_TheShortestUniquePrefixIsUsedAndResolves(t *testing.T) {
	s := sidSeeded(t)
	labels, err := s.ShortObservationIDs(fixtureContext, []string{sidTwinA, sidTwinB, sidSingle, "not-a-row"})
	if err != nil {
		t.Fatal(err)
	}
	for id, want := range map[string]string{sidSingle: "9F8E7D6C", sidTwinA: "0A1B2C3D-1", sidTwinB: "0A1B2C3D-2", "not-a-row": "not-a-row"} {
		if labels[id] != want {
			t.Errorf("label of %s = %q, want %q", id, labels[id], want)
		}
	}
	read := func(raw string) string {
		t.Helper()
		detail, err := s.Observation(fixtureContext, domain.Owner(), raw)
		if err != nil {
			t.Fatalf("observation %s: %v", raw, err)
		}
		if detail == nil {
			return ""
		}
		return detail.ID
	}
	// 短标识、小写、完整标识都读到同一条；不唯一的前缀与太短的前缀读不到。
	for _, raw := range []string{"9F8E7D6C", "9f8e7d6c", sidSingle} {
		if got := read(raw); got != sidSingle {
			t.Errorf("%s resolves to %q", raw, got)
		}
	}
	if got := read("0A1B2C3D-1"); got != sidTwinA {
		t.Errorf("0A1B2C3D-1 resolves to %q", got)
	}
	if got := read("0A1B2C3D"); got != "" {
		t.Errorf("an ambiguous prefix resolves to %q", got)
	}
	if got := read("9F8E7D"); got != "" {
		t.Errorf("a prefix that is too short resolves to %q", got)
	}
}

// ShortObservationIdTests.toolsAgreeOnTheShortFormAndAcceptIt
// 各个工具写同一个短标识；拿短标识读取、引用都可以，写下的来源关联是完整标识。
func TestShortObservationID_ToolsAgreeOnTheShortFormAndAcceptIt(t *testing.T) {
	s := sidSeeded(t)
	session := newTestSession(t, s)
	overview := session.Call("get_perception_overview", map[string]any{"from": fixtureTime(0), "to": fixtureTime(10)})
	search := session.Call("search_observations", map[string]any{"keywords": "迁移方案"})
	if !strings.Contains(overview.Text, "观测 o:0A1B2C3D-1\n") || !strings.Contains(overview.Text, "观测 o:0A1B2C3D-2\n") {
		t.Errorf("overview: %s", overview.Text)
	}
	for _, label := range []string{"9F8E7D6C", "0A1B2C3D-1", "0A1B2C3D-2"} {
		if !strings.Contains(search.Text, "[o:"+label+"]") {
			t.Errorf("search does not list o:%s: %s", label, search.Text)
		}
	}
	for _, text := range []string{overview.Text, search.Text} {
		if strings.Contains(text, sidSingle) || strings.Contains(text, sidTwinA) || strings.Contains(text, sidTwinB) {
			t.Errorf("a full identifier is written out: %s", text)
		}
	}

	read := session.Call("get_observation", map[string]any{"id": "o:9f8e7d6c"})
	if read.Outcome != toolloop.OutcomeOK || !strings.Contains(read.Text, "切换当天的检查清单") {
		t.Errorf("get_observation by short id: %v %s", read.Outcome, read.Text)
	}

	if session.WriteToolsReady() {
		activity := func(evidence ...string) map[string]any {
			return map[string]any{
				"start": fixtureTime(3), "end": fixtureTime(8), "title": "整理迁移方案的切换清单", "privacy_level": 1, "evidence": evidence,
			}
		}
		session.ExpectRejected(session.Call("upsert_activity", activity("o:0A1B2C3D")), "evidence_not_found")
		written := session.Call("upsert_activity", activity("o:9F8E7D6C"))
		session.ExpectAccepted(written)
		id := fixtureActivityID(t, written)
		list, err := s.Evidence(fixtureContext, domain.Owner(), store.ActivityRef(id))
		if err != nil || list == nil {
			t.Fatalf("evidence of %s: %v", id, err)
		}
		if len(list.Links) != 1 || list.Links[0].Target != store.ObservationTarget(sidSingle) {
			t.Errorf("links = %+v, want the full observation id", list.Links)
		}
		evidence := session.Call("get_memory_evidence", map[string]any{"id": "a:" + id})
		if !strings.Contains(evidence.Text, "[o:9F8E7D6C]") {
			t.Errorf("evidence list: %s", evidence.Text)
		}
	}
	session.SkipUnlessWriteToolsReady()
}
