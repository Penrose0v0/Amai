package domain

import (
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"slices"
	"testing"
)

func equalCeilings(t *testing.T, got AssistantAccess, want map[AccessScope]PrivacyLevel) {
	t.Helper()
	if !maps.Equal(got.Ceilings(), want) {
		t.Fatalf("ceilings = %v, want %v", got.Ceilings(), want)
	}
}

// MARK: AssistantAccessTests（AssistantAccessTests.swift）里不涉及数据库的五条

// 旧版勾选的分区开放到 L1，daily 对应活动记录，屏幕历史开放到 L1；不勾的禁止访问。不会出现 L2。
func TestAssistantAccess_LegacyCategoriesMigrateToL1WithoutWidening(t *testing.T) {
	access := MigrateAssistantAccess([]string{"general", "work", "daily", "health", "unknown"})
	equalCeilings(t, access, map[AccessScope]PrivacyLevel{
		ScopeMemory("general"): Personal, ScopeMemory("work"): Personal, ScopeMemory("health"): Personal,
		ScopeActivity: Personal, ScopeObservation: Personal,
	})
	if access.GrantsSensitive() {
		t.Fatal("migration must not grant L2")
	}
	// 旧版一个分区都没勾时整个不检索（连屏幕历史也不读）：迁移后同样什么都不开放。
	equalCeilings(t, MigrateAssistantAccess(nil), map[AccessScope]PrivacyLevel{})
	equalCeilings(t, MigrateAssistantAccess([]string{"unknown"}), map[AccessScope]PrivacyLevel{})
}

func TestAssistantAccess_DefaultsKeepSocialHealthAndFinanceClosed(t *testing.T) {
	access := DefaultAssistantAccess()
	if !slices.Equal(access.GrantedMemoryCategories(), []string{"general", "work", "goals"}) {
		t.Fatalf("categories = %v", access.GrantedMemoryCategories())
	}
	if level, ok := access.Ceiling(ScopeObservation); !access.GrantsActivity() || !ok || level != Personal {
		t.Fatal("activity and observation should be open to L1 by default")
	}
	for _, closed := range []string{"social", "health", "finance"} {
		if _, ok := access.Ceiling(ScopeMemory(closed)); ok {
			t.Fatalf("%s should be closed by default", closed)
		}
	}
}

// 上限最高 L2；不是助手的范围（引擎、不认识的主题）不能设。
func TestAssistantAccess_CeilingsAreClampedAndScopesRestricted(t *testing.T) {
	var access AssistantAccess
	access.Set(ScopeMemory("work"), Level(Restricted))
	access.Set(ScopeMemory("health"), Level(CloudProhibited))
	access.Set(ScopeEngine, Level(Personal))
	access.Set(ScopeMemory("diary"), Level(Personal))
	equalCeilings(t, access, map[AccessScope]PrivacyLevel{ScopeMemory("work"): Sensitive, ScopeMemory("health"): Sensitive})
	access.Set(ScopeMemory("work"), nil)
	equalCeilings(t, access, map[AccessScope]PrivacyLevel{ScopeMemory("health"): Sensitive})
}

func TestAssistantAccess_WideningIsDetectedPerScope(t *testing.T) {
	base := NewAssistantAccess(map[AccessScope]PrivacyLevel{ScopeMemory("work"): Personal})
	cases := []struct {
		ceilings map[AccessScope]PrivacyLevel
		widens   bool
	}{
		{map[AccessScope]PrivacyLevel{ScopeMemory("work"): Sensitive}, true},
		{map[AccessScope]PrivacyLevel{ScopeMemory("work"): Personal, ScopeActivity: Shareable}, true},
		{map[AccessScope]PrivacyLevel{ScopeMemory("work"): Shareable}, false},
		{nil, false},
	}
	for _, c := range cases {
		if got := NewAssistantAccess(c.ceilings).Widens(base); got != c.widens {
			t.Fatalf("%v widens = %v, want %v", c.ceilings, got, c.widens)
		}
	}
}

// 配置里是 {"memory:work": 1, …}；不认识的范围与等级忽略，高于 L2 的按 L2。
func TestAssistantAccess_CodableFormatIsAScopeToLevelMap(t *testing.T) {
	access := NewAssistantAccess(map[AccessScope]PrivacyLevel{ScopeMemory("work"): Personal, ScopeObservation: Shareable})
	data, err := json.Marshal(access)
	if err != nil {
		t.Fatal(err)
	}
	var raw map[string]int
	if err := json.Unmarshal(data, &raw); err != nil || !maps.Equal(raw, map[string]int{"memory:work": 1, "observation": 0}) {
		t.Fatalf("encoded = %s (%v)", data, err)
	}
	var decoded AssistantAccess
	if err := json.Unmarshal([]byte(`{"memory:work":3,"engine":1,"memory:":1,"activity":9,"memory:social":2}`), &decoded); err != nil {
		t.Fatal(err)
	}
	equalCeilings(t, decoded, map[AccessScope]PrivacyLevel{ScopeMemory("work"): Sensitive, ScopeMemory("social"): Sensitive})
	if !decoded.Equal(NewAssistantAccess(decoded.Ceilings())) || decoded.Equal(access) {
		t.Fatal("Equal is wrong")
	}
}

// MARK: 类型本身（对应 AmaiCore/PrivacyLevel.swift）

func TestPrincipal_IdentifiersAndClasses(t *testing.T) {
	cases := []struct {
		principal                 Principal
		identifier                string
		downstream, external, off bool
	}{
		{Owner(), "owner", false, false, false},
		{OnDevice("gemma"), "device:gemma", false, false, false},
		{CloudEngine("claude"), "engine:claude", false, false, true},
		{External("mcp:desktop"), "external:mcp:desktop", true, true, true},
		{Assistant(), "assistant", true, false, true},
	}
	for _, c := range cases {
		p := c.principal
		if p.Identifier() != c.identifier || p.IsDownstream() != c.downstream || p.IsExternal() != c.external ||
			p.SendsDataOffDevice() != c.off || !p.IsValid() {
			t.Fatalf("%s: unexpected classification", c.identifier)
		}
	}
	if !Owner().IsOwner() || External("owner").IsOwner() {
		t.Fatal("IsOwner is wrong")
	}
	// 零值不是任何主体。
	var none Principal
	if none.IsValid() || none.IsOwner() || none.IsDownstream() {
		t.Fatal("the zero principal must not be valid")
	}
	// 可比较：同名同类的主体相等。
	if External("a") != External("a") || External("a") == OnDevice("a") {
		t.Fatal("principals must compare by kind and name")
	}
}

func TestAccessScope_StorageRoundTrip(t *testing.T) {
	for _, scope := range []AccessScope{ScopeObservation, ScopeActivity, ScopeEngine, ScopeMemory("work")} {
		parsed, ok := ParseAccessScope(scope.StorageValue())
		if !ok || parsed != scope {
			t.Fatalf("%q does not round-trip", scope.StorageValue())
		}
	}
	for _, bad := range []string{"", "memory:", "memory", "people", "Observation"} {
		if _, ok := ParseAccessScope(bad); ok {
			t.Fatalf("%q should not parse", bad)
		}
	}
	if category, ok := ScopeMemory("work").MemoryCategory(); !ok || category != "work" {
		t.Fatal("MemoryCategory is wrong")
	}
}

func TestPrivacyLevelAndBasis(t *testing.T) {
	if MaxDelegated != Sensitive || DefaultExternalCeiling != Personal || MaxEngineReadable != Restricted {
		t.Fatal("the level ceilings changed")
	}
	for v := int64(-1); v <= 5; v++ {
		level, ok := LevelFromInt(v)
		if ok != (v >= 0 && v <= 4) || (ok && level.IsSemantic() != (v <= 3)) {
			t.Fatalf("level %d is classified wrongly", v)
		}
	}
	cases := []struct {
		basis             PrivacyBasis
		stored            string
		model, cloudCheck bool
	}{
		{BasisUser, "user", false, false},
		{BasisInherited, "inherited", false, false},
		{BasisAuto("test"), "auto:test", false, false},
		{BasisRule("migration"), "rule:migration", false, false},
		{BasisCloudCheck("rules-2"), "auto:l4-rules-2", false, true},
		{BasisModel("claude#p6"), "auto:llm:claude#p6", true, false},
	}
	for _, c := range cases {
		parsed, ok := ParsePrivacyBasis(c.stored)
		if c.basis.StorageValue() != c.stored || !ok || parsed != c.basis || c.basis.IsModel() != c.model || c.basis.IsCloudCheck() != c.cloudCheck {
			t.Fatalf("basis %q is handled wrongly", c.stored)
		}
	}
	if _, ok := ParsePrivacyBasis("something-else"); ok {
		t.Fatal("an unknown basis parsed")
	}
	if !BasisUser.IsUser() || BasisInherited.IsUser() {
		t.Fatal("IsUser is wrong")
	}
	if v := Verdict(Sensitive, BasisUser); *v.Level != Sensitive || v.Basis != BasisUser {
		t.Fatal("Verdict is wrong")
	}
}

func TestWriteAuthor_StorageValues(t *testing.T) {
	cases := map[string]WriteAuthor{
		"user": AuthorUser(), "agent:run-1": AuthorAgent("run-1"), "import": AuthorImporter(), "rule:idle": AuthorSystem("rule:idle"),
	}
	for want, author := range cases {
		if author.StorageValue() != want || !author.IsValid() {
			t.Fatalf("author %q is stored as %q", want, author.StorageValue())
		}
	}
	if !AuthorUser().IsUser() || AuthorAgent("user").IsUser() || (WriteAuthor{}).IsValid() {
		t.Fatal("author classification is wrong")
	}
}

// 错误按类别匹配，字段可以取出；底层原因不进入文字。
func TestErrors_MatchByKindAndCarryOnlyIdentifiers(t *testing.T) {
	denied := AccessDenied(External("claude"), ScopeObservation.StorageValue())
	wrapped := fmt.Errorf("reading: %w", denied)
	if !errors.Is(wrapped, ErrAccessDenied) || errors.Is(wrapped, ErrInvalidGrant) {
		t.Fatal("errors must match by kind")
	}
	var e *Error
	if !errors.As(wrapped, &e) || e.Principal != "external:claude" || e.Scope != "observation" {
		t.Fatalf("fields = %+v", e)
	}
	cause := errors.New("SQL logic error near secret text")
	unusable := Unusable("open", cause)
	if !errors.Is(unusable, ErrUnusable) || !errors.Is(unusable, cause) || unusable.Error() != "store unusable: open" {
		t.Fatalf("unusable = %v", unusable)
	}
	kinds := []struct {
		err    error
		target error
	}{
		{InvalidGrant("x"), ErrInvalidGrant}, {ResidueNotCleared(), ErrResidueNotCleared}, {UserProtected("m-1", "was edited by the user"), ErrUserProtected},
		{NotFound("memory", "m-1"), ErrNotFound}, {LinkTargetMissing("block", "7"), ErrLinkTargetMissing}, {InvalidWrite("x"), ErrInvalidWrite},
	}
	for _, k := range kinds {
		if !errors.Is(k.err, k.target) || k.err.Error() == "" {
			t.Fatalf("%v does not match its kind", k.err)
		}
	}
}
