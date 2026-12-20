package memorygen

import (
	"encoding/json"
	"os"
	"path/filepath"
	"reflect"
	"sort"
	"strings"
	"testing"
)

// vecTextOut 是 text.jsonl 里一条输入的全部结果。flatten / framed / lower / clean 与输入逐标量相同时向量里省略。
type vecTextOut struct {
	Flatten   *string  `json:"flatten"`
	Framed    *string  `json:"framed"`
	Lower     *string  `json:"lower"`
	Clean     *string  `json:"clean"`
	Compact   string   `json:"compact"`
	Normalize string   `json:"normalize"`
	Units     []string `json:"units"`
	Flags     []string `json:"flags"`
	Amount    *string  `json:"amount"`
	Social    []string `json:"social"`
	Sections  []string `json:"sections"`
	Count     int      `json:"count"`
	Cuts      [][2]int `json:"cuts"`
	Excerpt   string   `json:"excerpt"`
}

func vecOr(value *string, fallback string) string {
	if value == nil {
		return fallback
	}
	return *value
}

// TestVectorsText：MemoryText 与 MemorySections 的单参数函数，对 testdata/spec/memorygen/text.jsonl 的每条输入逐值比较。
//
// 一条输入同时核对：flatten、hasForbiddenCharacters、containsSecret、normalize、units、framingPattern 的替换结果、
// lowercased()、去空白转小写（verbatimFraction 的规范化）、诊断与金额模式、amount、isCurrency、isDate、isAttributeKey、
// socialJudgements、MemorySections.clean、Section.matches、text.count、prefix(n) 与 ToolText.excerpt。
func TestVectorsText(t *testing.T) {
	type row struct {
		In  string     `json:"in"`
		Out vecTextOut `json:"out"`
	}
	type sectionRef struct {
		label   string
		section Section
	}
	var sections []sectionRef
	for _, category := range MemoryCategories {
		for _, s := range SectionsFor(category) {
			sections = append(sections, sectionRef{category + "/" + s.Key, s})
		}
	}
	failures := vecFailures{t: t}
	lines := vecLines(t, "text.jsonl")
	for _, line := range lines {
		var r row
		vecDecode(t, line, &r)
		in, want := r.In, r.Out
		check := func(name string, got, expected any) {
			if !reflect.DeepEqual(got, expected) {
				failures.add("%s(%q) = %#v, want %#v", name, in, got, expected)
			}
		}
		check("flatten", FlattenText(in), vecOr(want.Flatten, in))
		check("framed", stripFraming(in), vecOr(want.Framed, in))
		check("lower", swiftLowercased(in), vecOr(want.Lower, in))
		check("clean", CleanSectionName(in), vecOr(want.Clean, in))
		check("compact", strings.Join(compactCharacters(in), ""), want.Compact)
		check("normalize", NormalizeText(in), want.Normalize)
		units := textUnits(in)
		if units == nil {
			units = []string{}
		}
		check("units", units, want.Units)

		flags := []string{}
		for _, flag := range []struct {
			name string
			on   bool
		}{
			{"forbidden", HasForbiddenCharacters(in)},
			{"secret", ContainsSecret(in)},
			{"diagnosis", HasDiagnosisWording(in)},
			{"money", MentionsMoney(in)},
			{"currency", IsCurrencyCode(in)},
			{"date", IsDateText(in)},
			{"key", IsAttributeKey(in)},
		} {
			if flag.on {
				flags = append(flags, flag.name)
			}
		}
		check("flags", flags, want.Flags)

		var amount *string
		if cleaned, ok := ParseAmount(in); ok {
			amount = &cleaned
		}
		if (amount == nil) != (want.Amount == nil) || (amount != nil && *amount != *want.Amount) {
			failures.add("amount(%q) = %v, want %v", in, vecOr(amount, "<nil>"), vecOr(want.Amount, "<nil>"))
		}

		social := []string{}
		for _, judgement := range SocialJudgements(in) {
			social = append(social, string(judgement))
		}
		check("social", social, want.Social)

		matched := []string{}
		for _, s := range sections {
			if s.section.Matches(in) {
				matched = append(matched, s.label)
			}
		}
		check("sections", matched, want.Sections)

		check("count", CharacterCount(in), want.Count)
		for _, cut := range want.Cuts {
			if got := len(characterPrefix(in, cut[0])); got != cut[1] {
				failures.add("prefix(%q, %d) is %d bytes, want %d", in, cut[0], got, cut[1])
			}
		}
		check("excerpt", excerpt(in, 8), want.Excerpt)
	}
	failures.done(len(lines))
	t.Logf("text: %d inputs", len(lines))
}

// TestVectorsTextPairs：两段文字之间的度量（coverage、nearlySame、verbatimFraction），testdata/spec/memorygen/pairs.jsonl。
func TestVectorsTextPairs(t *testing.T) {
	type row struct {
		A          *string    `json:"a"`
		B          string     `json:"b"`
		Coverage   [2]float64 `json:"coverage"`
		NearlySame [3]bool    `json:"nearlySame"`
		Verbatim   [4]float64 `json:"verbatim"`
		// 多段证据原文：文字与每段原文都写成 [片段, 次数] 的序列。
		Text      [][2]any   `json:"text"`
		Sources   [][][2]any `json:"sources"`
		RunLength int        `json:"runLength"`
		Out       float64    `json:"out"`
	}
	expand := func(parts [][2]any) string {
		var b strings.Builder
		for _, part := range parts {
			b.WriteString(strings.Repeat(part[0].(string), int(part[1].(float64))))
		}
		return b.String()
	}
	failures := vecFailures{t: t}
	lines := vecLines(t, "pairs.jsonl")
	pairs, multi := 0, 0
	for _, line := range lines {
		var r row
		vecDecode(t, line, &r)
		if r.A == nil {
			multi++
			text := expand(r.Text)
			sources := make([]string, len(r.Sources))
			for i, source := range r.Sources {
				sources[i] = expand(source)
			}
			if got := VerbatimFraction(text, sources, r.RunLength); got != r.Out {
				failures.add("VerbatimFraction(%s) = %v, want %v", line, got, r.Out)
			}
			continue
		}
		pairs++
		a, b := *r.A, r.B
		if got := [2]float64{TextCoverage(a, b), TextCoverage(b, a)}; got != r.Coverage {
			failures.add("coverage(%q, %q) = %v, want %v", a, b, got, r.Coverage)
		}
		if got := [3]bool{NearlySameText(a, b, 0.8), NearlySameText(a, b, 0.5), NearlySameText(a, b, 1)}; got != r.NearlySame {
			failures.add("nearlySame(%q, %q) = %v, want %v", a, b, got, r.NearlySame)
		}
		got := [4]float64{
			VerbatimFraction(a, []string{b}, 12), VerbatimFraction(a, []string{b}, 3),
			VerbatimFraction(b, []string{a}, 1), VerbatimFraction(a, []string{b}, 0),
		}
		if got != r.Verbatim {
			failures.add("verbatimFraction(%q, %q) = %v, want %v", a, b, got, r.Verbatim)
		}
	}
	failures.done(len(lines))
	if pairs < 3000 || multi < 20 {
		t.Fatalf("unexpected vector counts: %d pairs, %d multi-source", pairs, multi)
	}
	t.Logf("pairs: %d pairs, %d multi-source verbatim cases", pairs, multi)
}

// TestVectorsPage：ToolText.page（列表分页的排版与"怎么继续"的提示），testdata/spec/memorygen/page.jsonl。
func TestVectorsPage(t *testing.T) {
	type row struct {
		Entries []string `json:"entries"`
		Offset  int      `json:"offset"`
		Limit   int      `json:"limit"`
		Budget  int      `json:"budget"`
		Text    string   `json:"text"`
		Shown   int      `json:"shown"`
	}
	failures := vecFailures{t: t}
	lines := vecLines(t, "page.jsonl")
	for _, line := range lines {
		var r row
		vecDecode(t, line, &r)
		text, shown := page(r.Entries, r.Offset, r.Limit, r.Budget)
		if text != r.Text || shown != r.Shown {
			failures.add("page(%q, offset %d, limit %d, budget %d) = (%q, %d), want (%q, %d)",
				r.Entries, r.Offset, r.Limit, r.Budget, text, shown, r.Text, r.Shown)
		}
	}
	failures.done(len(lines))
	t.Logf("page: %d cases", len(lines))
}

// TestVectorsPolicy：MemoryPolicy() 的全部默认值、计划的默认配置、小节表与各个固定取值，testdata/spec/memorygen/policy.json。
func TestVectorsPolicy(t *testing.T) {
	raw, err := os.ReadFile(filepath.Join(vecDirectory, "policy.json"))
	if err != nil {
		t.Fatal(err)
	}
	var reference struct {
		Policy   map[string]any `json:"policy"`
		Planner  map[string]any `json:"planner"`
		Sections map[string][]struct {
			Key      string            `json:"key"`
			Names    map[string]string `json:"names"`
			AllNames []string          `json:"allNames"`
		} `json:"sections"`
		Names                  map[string]map[string][]string `json:"names"`
		Categories             []string                       `json:"categories"`
		TopicalCategories      []string                       `json:"topicalCategories"`
		HistoryNames           []string                       `json:"historyNames"`
		VerbatimSourceBudget   int                            `json:"verbatimSourceBudget"`
		MaxObservationIDLength int                            `json:"maxObservationIdLength"`
		SocialJudgements       []string                       `json:"socialJudgements"`
		Modes                  []string                       `json:"modes"`
		Languages              []string                       `json:"languages"`
		DefaultCharacters      int                            `json:"defaultCharacters"`
		EvidencePageSize       int                            `json:"evidencePageSize"`
	}
	if err := json.Unmarshal(raw, &reference); err != nil {
		t.Fatal(err)
	}
	// 参照里的每一项都要在下面核对：生成器多输出一项时这里失败。
	var topLevel map[string]json.RawMessage
	if err := json.Unmarshal(raw, &topLevel); err != nil {
		t.Fatal(err)
	}
	if len(topLevel) != 14 {
		t.Errorf("policy.json has %d top-level keys, the test checks 14", len(topLevel))
	}
	// OverviewTools.defaultCharacters（OverviewTools.swift:12）与 MemoryTools.evidencePageSize（MemoryTools.swift:274）。
	if overviewDefaultCharacters != reference.DefaultCharacters {
		t.Errorf("overviewDefaultCharacters = %d, want %d", overviewDefaultCharacters, reference.DefaultCharacters)
	}
	if evidencePageSize != reference.EvidencePageSize {
		t.Errorf("evidencePageSize = %d, want %d", evidencePageSize, reference.EvidencePageSize)
	}

	// 每个 Swift 属性都要在这里有对应的 Go 值：Swift 多出一个属性时这个测试失败。
	policy := DefaultPolicy()
	got := map[string]any{
		"maxMemoryTextLength":       float64(policy.MaxMemoryTextLength),
		"maxItemsPerSection":        float64(policy.MaxItemsPerSection),
		"maxNewProjectsPerRun":      float64(policy.MaxNewProjectsPerRun),
		"maxProjectNameLength":      float64(policy.MaxProjectNameLength),
		"minRetainedFraction":       policy.MinRetainedFraction,
		"lossGuardMinimumItems":     float64(policy.LossGuardMinimumItems),
		"duplicateCoverage":         policy.DuplicateCoverage,
		"maxRemovalsPerRun":         float64(policy.MaxRemovalsPerRun),
		"maxActivityTitleLength":    float64(policy.MaxActivityTitleLength),
		"maxActivitySummaryLength":  float64(policy.MaxActivitySummaryLength),
		"activityLookback":          policy.ActivityLookback.Seconds(),
		"activityOverlapFraction":   policy.ActivityOverlapFraction,
		"verbatimRunLength":         float64(policy.VerbatimRunLength),
		"verbatimFraction":          policy.VerbatimFraction,
		"verbatimMinimumLength":     float64(policy.VerbatimMinimumLength),
		"declarableLevels":          []any{float64(policy.MinDeclarableLevel), float64(policy.MaxDeclarableLevel)},
		"maxClassificationsPerCall": float64(policy.MaxClassificationsPerCall),
		"maxPersonNameLength":       float64(policy.MaxPersonNameLength),
		"maxPersonAliasesPerCall":   float64(policy.MaxPersonAliasesPerCall),
		"maxPersonAttributeLength":  float64(policy.MaxPersonAttributeLength),
		"maxNewPeoplePerRun":        float64(policy.MaxNewPeoplePerRun),
		"maxMergeReasonLength":      float64(policy.MaxMergeReasonLength),
		"maxPersonLinksPerCall":     float64(policy.MaxPersonLinksPerCall),
	}
	if !reflect.DeepEqual(got, reference.Policy) {
		t.Errorf("DefaultPolicy:\n got %v\nwant %v", got, reference.Policy)
	}
	if reflect.TypeOf(policy).NumField() != len(reference.Policy)+1 {
		// declarableLevels 在 Go 里拆成两个字段。
		t.Errorf("Policy has %d fields, Swift MemoryPolicy has %d properties", reflect.TypeOf(policy).NumField(), len(reference.Policy))
	}
	config := DefaultPlannerConfig()
	planner := map[string]any{
		"incrementalInterval": config.IncrementalInterval.Seconds(),
		"settleDelay":         config.SettleDelay.Seconds(),
		"maxIncrementalSpan":  config.MaxIncrementalSpan.Seconds(),
		"dayCloseGrace":       config.DayCloseGrace.Seconds(),
	}
	if reflect.TypeOf(config).NumField() != len(reference.Planner) {
		t.Errorf("PlannerConfig has %d fields, Swift Configuration has %d properties", reflect.TypeOf(config).NumField(), len(reference.Planner))
	}
	if !reflect.DeepEqual(planner, reference.Planner) {
		t.Errorf("DefaultPlannerConfig:\n got %v\nwant %v", planner, reference.Planner)
	}

	if !reflect.DeepEqual(MemoryCategories, reference.Categories) {
		t.Errorf("MemoryCategories = %v, want %v", MemoryCategories, reference.Categories)
	}
	keys := func(set map[string]bool) []string {
		var result []string
		for key, on := range set {
			if on {
				result = append(result, key)
			}
		}
		sort.Strings(result)
		return result
	}
	// Swift 的 sorted() 按 Unicode 标量比较，与 sort.Strings 对 UTF-8 的字节序一致。
	if got := keys(topicalCategories); !reflect.DeepEqual(got, reference.TopicalCategories) {
		t.Errorf("topicalCategories = %v, want %v", got, reference.TopicalCategories)
	}
	if got := keys(historySectionNames); !reflect.DeepEqual(got, reference.HistoryNames) {
		t.Errorf("historySectionNames = %v, want %v", got, reference.HistoryNames)
	}
	if verbatimSourceBudget != reference.VerbatimSourceBudget {
		t.Errorf("verbatimSourceBudget = %d, want %d", verbatimSourceBudget, reference.VerbatimSourceBudget)
	}
	if maxObservationIDLength != reference.MaxObservationIDLength {
		t.Errorf("maxObservationIDLength = %d, want %d", maxObservationIDLength, reference.MaxObservationIDLength)
	}
	judgements := []string{string(JudgementPersonality), string(JudgementMotive), string(JudgementEmotion), string(JudgementRapport)}
	if !reflect.DeepEqual(judgements, reference.SocialJudgements) {
		t.Errorf("social judgements = %v, want %v", judgements, reference.SocialJudgements)
	}
	var modes, languages []string
	for _, mode := range Modes {
		modes = append(modes, string(mode))
	}
	for _, language := range Languages {
		languages = append(languages, string(language))
	}
	if !reflect.DeepEqual(modes, reference.Modes) || !reflect.DeepEqual(languages, reference.Languages) {
		t.Errorf("modes %v languages %v, want %v %v", modes, languages, reference.Modes, reference.Languages)
	}

	for category, want := range reference.Sections {
		sections := SectionsFor(category)
		if len(sections) != len(want) {
			t.Errorf("SectionsFor(%s) has %d sections, want %d", category, len(sections), len(want))
			continue
		}
		for i, section := range sections {
			if section.Key != want[i].Key {
				t.Errorf("%s[%d].Key = %q, want %q", category, i, section.Key, want[i].Key)
			}
			for _, language := range Languages {
				if got := section.Name(language); got != want[i].Names[string(language)] {
					t.Errorf("%s/%s name(%s) = %q, want %q", category, section.Key, language, got, want[i].Names[string(language)])
				}
			}
			if got := section.AllNames(); !reflect.DeepEqual(got, want[i].AllNames) {
				t.Errorf("%s/%s AllNames = %v, want %v", category, section.Key, got, want[i].AllNames)
			}
		}
	}
	if len(reference.Sections) != len(MemoryCategories) {
		t.Errorf("sections for %d categories, want %d", len(reference.Sections), len(MemoryCategories))
	}
	for category, perLanguage := range reference.Names {
		for _, language := range Languages {
			if got := SectionNames(category, language); !reflect.DeepEqual(got, perLanguage[string(language)]) {
				t.Errorf("SectionNames(%q, %s) = %v, want %v", category, language, got, perLanguage[string(language)])
			}
		}
	}
}
