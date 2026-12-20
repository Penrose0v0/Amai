package privacy

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"reflect"
	"sort"
	"strconv"
	"strings"
	"testing"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm/llmtest"
)

// 与 Swift 实现的一致性：testdata/spec/privacy 下的向量是 Swift（AmaiCore + AmaiPrivacy 的提示词与解析部分）对一批固定输入的输出，
// 原由 testdata/spec/privacy/gen 生成；生成器已随 Swift 后端移除（最后能重新生成的提交是 171ff95），向量现在是冻结的参照。这里逐字节 / 逐值比较；唯一被接受的差异在 TestParsingMatchesReference 里单独计数。

const specDirectory = "../../testdata/spec/privacy"

type referenceStrings struct {
	Version               string                         `json:"version"`
	Definitions           []string                       `json:"definitions"`
	Topics                []string                       `json:"topics"`
	Examples              map[string][]map[string]string `json:"examples"`
	ExampleOutOfRange     bool                           `json:"exampleOutOfRange"`
	Systems               map[string]string              `json:"systems"`
	OutputSchemaReasons   string                         `json:"outputSchemaReasons"`
	OutputSchemaNoReasons string                         `json:"outputSchemaNoReasons"`
	Reasons               []string                       `json:"reasons"`
	ErrorKinds            map[string]string              `json:"errorKinds"`
	DerivedWindowAppName  string                         `json:"derivedWindowAppName"`
	Identifiers           map[string]string              `json:"identifiers"`
}

func loadStrings(t testing.TB) referenceStrings {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join(specDirectory, "strings.json"))
	if err != nil {
		t.Fatal(err)
	}
	var reference referenceStrings
	if err := json.Unmarshal(raw, &reference); err != nil {
		t.Fatal(err)
	}
	return reference
}

func readLines(t testing.TB, name string) [][]byte {
	t.Helper()
	file, err := os.Open(filepath.Join(specDirectory, name))
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	scanner := bufio.NewScanner(file)
	scanner.Buffer(make([]byte, 1<<20), 1<<26)
	var lines [][]byte
	for scanner.Scan() {
		lines = append(lines, append([]byte(nil), scanner.Bytes()...))
	}
	if err := scanner.Err(); err != nil {
		t.Fatal(err)
	}
	return lines
}

func expectSame(t *testing.T, what, got, want string) {
	t.Helper()
	if got == want {
		return
	}
	at := 0
	for at < len(got) && at < len(want) && got[at] == want[at] {
		at++
	}
	from := max(0, at-60)
	t.Errorf("%s differs at byte %d (got %d bytes, want %d):\n got …%q\nwant …%q", what, at, len(got), len(want),
		got[from:min(len(got), at+60)], want[from:min(len(want), at+60)])
}

func systemPrompts() map[string]string {
	return map[string]string{
		"direct":          DirectSystemPrompt(),
		"sensitive":       sensitiveSystemPrompt(),
		"low":             lowSystemPrompt(),
		"high":            highSystemPrompt(),
		"refsP6Reasons":   RefSystemPrompt(true, StandardVersion),
		"refsP6NoReasons": RefSystemPrompt(false, StandardVersion),
		"refsP3Reasons":   RefSystemPrompt(true, "p3"),
		"refsP3NoReasons": RefSystemPrompt(false, "p3"),
	}
}

// 标准文本、各主题各语言的例子、全部系统提示、输出 schema、理由代码、错误种类与分类器标识：逐字节。
func TestStandardMatchesReference(t *testing.T) {
	reference := loadStrings(t)
	if StandardVersion != reference.Version {
		t.Fatalf("version = %q, want %q", StandardVersion, reference.Version)
	}
	definitions := StandardDefinitions()
	if len(definitions) != len(reference.Definitions) {
		t.Fatalf("definitions: %d lines, want %d", len(definitions), len(reference.Definitions))
	}
	for i := range definitions {
		expectSame(t, "definitions line "+strconv.Itoa(i+1), definitions[i], reference.Definitions[i])
	}
	if !reflect.DeepEqual(Topics, reference.Topics) {
		t.Fatalf("topics = %v", Topics)
	}
	if len(reference.Examples) != len(Topics) || len(topicExamples) != len(Topics) {
		t.Fatalf("example topics: %d in the reference, %d here", len(reference.Examples), len(topicExamples))
	}
	compared := 0
	for _, topic := range Topics {
		for level, want := range reference.Examples[topic] {
			got, ok := TopicExample(topic, domain.PrivacyLevel(level))
			if !ok {
				t.Fatalf("no example for %s L%d", topic, level)
			}
			expectSame(t, topic+" zh", got.ZH, want["zh"])
			expectSame(t, topic+" en", got.EN, want["en"])
			expectSame(t, topic+" ja", got.JA, want["ja"])
			compared += 3
		}
	}
	if compared != 72 {
		t.Fatalf("compared %d example strings, want 72", compared)
	}
	_, l4 := TopicExample("health", domain.CloudProhibited)
	_, unknown := TopicExample("nothing", domain.Personal)
	if !reference.ExampleOutOfRange || l4 || unknown {
		t.Fatal("an example outside L0–L3 or for an unknown topic")
	}
	prompts := systemPrompts()
	if len(prompts) != len(reference.Systems) {
		t.Fatalf("%d system prompts, want %d", len(prompts), len(reference.Systems))
	}
	for name, want := range reference.Systems {
		expectSame(t, "system prompt "+name, prompts[name], want)
	}
	expectSame(t, "output schema with reasons", RefOutputSchemaJSON(true), reference.OutputSchemaReasons)
	expectSame(t, "output schema without reasons", RefOutputSchemaJSON(false), reference.OutputSchemaNoReasons)
	if !reflect.DeepEqual(reasonNames(), reference.Reasons) {
		t.Fatalf("reasons = %v", reasonNames())
	}
	kinds := map[string]string{
		"unparseable": string(KindUnparseable), "lengthMismatch": string(KindLengthMismatch), "invalidValue": string(KindInvalidValue),
		"timedOut": string(KindTimedOut), "model": string(KindModel),
	}
	if !reflect.DeepEqual(kinds, reference.ErrorKinds) {
		t.Fatalf("error kinds = %v, want %v", kinds, reference.ErrorKinds)
	}
	expectSame(t, "derived window app name", derivedWindowAppName, reference.DerivedWindowAppName)
	model := llmtest.New(llmtest.Turns(), llmtest.WithIdentifier("vendor:model-1"))
	identifiers := map[string]string{
		"direct":       NewOrderedClassifier(model, ModeDirect).Identifier(),
		"hierarchical": NewOrderedClassifier(model, ModeHierarchical).Identifier(),
		"refs":         NewRefClassifier(model).Identifier(),
	}
	if !reflect.DeepEqual(identifiers, reference.Identifiers) {
		t.Fatalf("identifiers = %v, want %v", identifiers, reference.Identifiers)
	}
}

type referenceWindow struct {
	ContextID           int64   `json:"contextId"`
	ObservationID       string  `json:"observationId"`
	AppName             *string `json:"appName"`
	BundleID            *string `json:"bundleId"`
	WindowTitle         *string `json:"windowTitle"`
	NeedsApp            bool    `json:"needsApp"`
	NeedsTitle          bool    `json:"needsTitle"`
	ContentBelongsToApp bool    `json:"contentBelongsToApp"`
	Blocks              []struct {
		ID      int64  `json:"id"`
		Kind    string `json:"kind"`
		Text    string `json:"text"`
		Pending bool   `json:"pending"`
	} `json:"blocks"`
}

func (w referenceWindow) window() Window {
	window := Window{
		ContextID: w.ContextID, ObservationID: w.ObservationID, AppName: w.AppName, BundleID: w.BundleID, WindowTitle: w.WindowTitle,
		NeedsApp: w.NeedsApp, NeedsTitle: w.NeedsTitle, ContentBelongsToApp: w.ContentBelongsToApp,
	}
	for _, block := range w.Blocks {
		window.Blocks = append(window.Blocks, Block{ID: block.ID, Kind: block.Kind, Text: block.Text, Pending: block.Pending})
	}
	return window
}

type referenceRequest struct {
	System   string `json:"system"`
	Messages []struct {
		Role string `json:"role"`
		Text string `json:"text"`
	} `json:"messages"`
	Tools       int     `json:"tools"`
	MaxTokens   int     `json:"maxTokens"`
	Temperature float64 `json:"temperature"`
	Ephemeral   bool    `json:"ephemeral"`
}

type referenceResult struct {
	Levels    map[string]int    `json:"levels"`
	Reasons   map[string]string `json:"reasons"`
	Discarded int               `json:"discarded"`
	Usage     *struct {
		Input  int `json:"input"`
		Output int `json:"output"`
		Cached int `json:"cached"`
	} `json:"usage"`
	Error string `json:"error"`
}

type referenceRun struct {
	Result   *referenceResult   `json:"result"`
	Error    string             `json:"error"`
	Requests []referenceRequest `json:"requests"`
}

func targetName(target Target) string {
	switch target.Kind {
	case TargetBlock:
		return "block:" + strconv.FormatInt(target.ID, 10)
	case TargetApp:
		return "app:" + strconv.FormatInt(target.ID, 10)
	default:
		return "title:" + strconv.FormatInt(target.ID, 10)
	}
}

func targetNames(targets []Target) []string {
	names := make([]string, len(targets))
	for i, target := range targets {
		names[i] = targetName(target)
	}
	return names
}

func sameStrings(a, b []string) bool {
	if len(a) == 0 && len(b) == 0 {
		return true
	}
	return reflect.DeepEqual(a, b)
}

func encodeResult(result Result) referenceResult {
	encoded := referenceResult{Levels: map[string]int{}, Reasons: map[string]string{}, Discarded: result.Discarded}
	for target, level := range result.Levels {
		encoded.Levels[targetName(target)] = int(level)
	}
	for target, reason := range result.Reasons {
		encoded.Reasons[targetName(target)] = string(reason)
	}
	return encoded
}

func compareResult(t *testing.T, what string, got Result, want referenceResult) {
	t.Helper()
	encoded := encodeResult(got)
	if !reflect.DeepEqual(encoded.Levels, want.Levels) || !reflect.DeepEqual(encoded.Reasons, want.Reasons) || encoded.Discarded != want.Discarded {
		t.Errorf("%s: result = %+v, want %+v", what, encoded, want)
	}
	switch {
	case want.Usage == nil && got.Usage != nil, want.Usage != nil && got.Usage == nil:
		t.Errorf("%s: usage presence differs (got %v)", what, got.Usage)
	case want.Usage != nil:
		if got.Usage.InputTokens != want.Usage.Input || got.Usage.OutputTokens != want.Usage.Output || got.Usage.CachedInputTokens != want.Usage.Cached {
			t.Errorf("%s: usage = %+v, want %+v", what, *got.Usage, *want.Usage)
		}
	}
}

// scriptedReply 与生成器里 RecordingModel 的规则相同：
// 直接四分类：第 i 项的等级是 (i * 7 + N) % 4；"是否敏感"：i % 3 == 1；"是否 L1"：i % 2 == 0；"是否 L3"：i % 2 == 1。
func scriptedReply(request llm.Request) string {
	user := ""
	if len(request.Messages) > 0 {
		user = request.Messages[len(request.Messages)-1].Text
	}
	count := 0
	const marker = "Numbered items to rate: "
	if at := strings.LastIndex(user, marker); at >= 0 {
		digits := user[at+len(marker):]
		end := 0
		for end < len(digits) && digits[end] >= '0' && digits[end] <= '9' {
			end++
		}
		count, _ = strconv.Atoi(digits[:end])
	}
	values := make([]string, count)
	key := "answers"
	for i := range values {
		switch {
		case strings.Contains(request.System, "would it be level 2 or 3"):
			values[i] = strconv.FormatBool(i%3 == 1)
		case strings.Contains(request.System, "is it level 1 rather than 0"):
			values[i] = strconv.FormatBool(i%2 == 0)
		case strings.Contains(request.System, "is it very highly sensitive"):
			values[i] = strconv.FormatBool(i%2 == 1)
		default:
			values[i] = strconv.Itoa((i*7 + count) % 4)
		}
	}
	if !strings.Contains(request.System, "{\"answers\":[...]}") {
		key = "levels"
	}
	return "{\"" + key + "\":[" + strings.Join(values, ",") + "]}"
}

func recordingModel(refs bool) *llmtest.Model {
	usage := llm.Usage{InputTokens: 100, OutputTokens: 10, CachedInputTokens: 30}
	return llmtest.New(func(_ context.Context, _ int, request llm.Request) llmtest.Turn {
		if refs {
			return llmtest.Turn{Events: llmtest.Say(`{"levels":[]}`, usage)}
		}
		return llmtest.Turn{Events: llmtest.Say(scriptedReply(request), usage)}
	}, llmtest.WithIdentifier("recording"))
}

func compareRun(t *testing.T, what string, classifier Classifier, model *llmtest.Model, batch Batch, want referenceRun, systems map[string]string) {
	t.Helper()
	result, err := classifier.Classify(context.Background(), batch)
	switch {
	case want.Error != "":
		if err == nil || errorKindName(err) != want.Error {
			t.Errorf("%s: error = %v, want %s", what, err, want.Error)
		}
	case err != nil:
		t.Errorf("%s: unexpected error %v", what, err)
	default:
		compareResult(t, what, result, *want.Result)
	}
	requests := model.Requests()
	if len(requests) != len(want.Requests) {
		t.Errorf("%s: %d requests, want %d", what, len(requests), len(want.Requests))
		return
	}
	for i, got := range requests {
		expected := want.Requests[i]
		label := what + " request " + strconv.Itoa(i+1)
		system := expected.System
		if strings.HasPrefix(system, "@") {
			system = systems[system[1:]]
		}
		expectSame(t, label+" system", got.System, system)
		if len(got.Messages) != len(expected.Messages) {
			t.Errorf("%s: %d messages, want %d", label, len(got.Messages), len(expected.Messages))
			continue
		}
		for j, message := range got.Messages {
			if string(message.Role) != expected.Messages[j].Role {
				t.Errorf("%s: role %q, want %q", label, message.Role, expected.Messages[j].Role)
			}
			expectSame(t, label+" message", message.Text, expected.Messages[j].Text)
		}
		if len(got.Tools) != expected.Tools || got.MaxTokens != expected.MaxTokens || float64(got.Temperature) != expected.Temperature || got.Ephemeral != expected.Ephemeral {
			t.Errorf("%s: tools=%d maxTokens=%d temperature=%v ephemeral=%v, want %+v", label, len(got.Tools), got.MaxTokens, got.Temperature, got.Ephemeral, expected)
		}
	}
}

// 对一批输入构造出的完整分类请求（system 与 user 消息、输出预算、温度）与分类结果：逐字节 / 逐值。
func TestRequestsMatchReference(t *testing.T) {
	reference := loadStrings(t)
	lines := readLines(t, "requests.jsonl")
	if len(lines) < 70 {
		t.Fatalf("only %d request vectors", len(lines))
	}
	requests := 0
	for number, line := range lines {
		var vector struct {
			In struct {
				Windows       []referenceWindow `json:"windows"`
				MaxCharacters int               `json:"maxCharacters"`
			} `json:"in"`
			Out struct {
				PendingCount int      `json:"pendingCount"`
				Targets      []string `json:"targets"`
				Ordered      struct {
					Text    string   `json:"text"`
					Targets []string `json:"targets"`
				} `json:"ordered"`
				OrderedBinary struct {
					Text    string   `json:"text"`
					Targets []string `json:"targets"`
				} `json:"orderedBinary"`
				OrderedSubset struct {
					Text    string   `json:"text"`
					Targets []string `json:"targets"`
					Include []string `json:"include"`
				} `json:"orderedSubset"`
				Refs struct {
					Text string            `json:"text"`
					Refs map[string]string `json:"refs"`
				} `json:"refs"`
				Direct          referenceRun `json:"direct"`
				Hierarchical    referenceRun `json:"hierarchical"`
				RefsP3          referenceRun `json:"refsP3"`
				RefsP6NoReasons referenceRun `json:"refsP6NoReasons"`
			} `json:"out"`
		}
		if err := json.Unmarshal(line, &vector); err != nil {
			t.Fatalf("line %d: %v", number+1, err)
		}
		label := "vector " + strconv.Itoa(number+1)
		var batch Batch
		for _, window := range vector.In.Windows {
			batch.Windows = append(batch.Windows, window.window())
		}
		maxCharacters := vector.In.MaxCharacters
		if batch.PendingCount() != vector.Out.PendingCount {
			t.Errorf("%s: pending count = %d, want %d", label, batch.PendingCount(), vector.Out.PendingCount)
		}
		var all []string
		for target := range batch.Targets() {
			all = append(all, targetName(target))
		}
		sort.Strings(all)
		if !sameStrings(all, vector.Out.Targets) {
			t.Errorf("%s: targets = %v, want %v", label, all, vector.Out.Targets)
		}

		ordered := RenderOrdered(batch, nil, maxCharacters, false)
		expectSame(t, label+" ordered", ordered.Text, vector.Out.Ordered.Text)
		if !sameStrings(targetNames(ordered.Targets), vector.Out.Ordered.Targets) {
			t.Errorf("%s: ordered targets = %v", label, targetNames(ordered.Targets))
		}
		binary := RenderOrdered(batch, nil, maxCharacters, true)
		expectSame(t, label+" ordered binary", binary.Text, vector.Out.OrderedBinary.Text)
		include := map[Target]bool{}
		for i, target := range ordered.Targets {
			if i%2 == 0 {
				include[target] = true
			}
		}
		subset := RenderOrdered(batch, include, maxCharacters, true)
		expectSame(t, label+" ordered subset", subset.Text, vector.Out.OrderedSubset.Text)
		if !sameStrings(targetNames(subset.Targets), vector.Out.OrderedSubset.Targets) {
			t.Errorf("%s: subset targets = %v, want %v", label, targetNames(subset.Targets), vector.Out.OrderedSubset.Targets)
		}
		refs := RenderRefs(batch, maxCharacters)
		expectSame(t, label+" refs", refs.Text, vector.Out.Refs.Text)
		refNames := map[string]string{}
		for ref, target := range refs.Refs {
			refNames[ref] = targetName(target)
		}
		if !reflect.DeepEqual(refNames, vector.Out.Refs.Refs) {
			t.Errorf("%s: refs = %v, want %v", label, refNames, vector.Out.Refs.Refs)
		}

		orderedOptions := DefaultOrderedOptions()
		orderedOptions.MaxCharactersPerBlock = maxCharacters
		direct := recordingModel(false)
		compareRun(t, label+" direct", &OrderedClassifier{Model: direct, Mode: ModeDirect, Options: orderedOptions}, direct, batch, vector.Out.Direct, reference.Systems)
		hierarchical := recordingModel(false)
		compareRun(t, label+" hierarchical", &OrderedClassifier{Model: hierarchical, Mode: ModeHierarchical, Options: orderedOptions}, hierarchical, batch, vector.Out.Hierarchical, reference.Systems)

		refOptions := DefaultRefOptions()
		refOptions.MaxCharactersPerBlock = maxCharacters
		p3 := recordingModel(true)
		compareRun(t, label+" refs p3", &RefClassifier{Model: p3, Options: refOptions}, p3, batch, vector.Out.RefsP3, reference.Systems)
		refOptions.PromptVersion, refOptions.IncludeReasons = StandardVersion, false
		p6 := recordingModel(true)
		compareRun(t, label+" refs p6", &RefClassifier{Model: p6, Options: refOptions}, p6, batch, vector.Out.RefsP6NoReasons, reference.Systems)
		requests += len(vector.Out.Direct.Requests) + len(vector.Out.Hierarchical.Requests) + len(vector.Out.RefsP3.Requests) + len(vector.Out.RefsP6NoReasons.Requests)
	}
	if requests < 300 {
		t.Fatalf("only %d captured requests were compared", requests)
	}
}

// 对一批模型回复的解析结果（前后有解释文字、代码块包裹、思考段、缺字段、等级越界、类型不对）：逐值。
func TestParsingMatchesReference(t *testing.T) {
	lines := readLines(t, "parse.jsonl")
	var header struct {
		Refs map[string]string `json:"refs"`
	}
	if err := json.Unmarshal(lines[0], &header); err != nil {
		t.Fatal(err)
	}
	refs := map[string]Target{}
	for ref, name := range header.Refs {
		kind, id, _ := strings.Cut(name, ":")
		number, _ := strconv.ParseInt(id, 10, 64)
		switch kind {
		case "block":
			refs[ref] = BlockTarget(number)
		case "app":
			refs[ref] = AppTarget(number)
		default:
			refs[ref] = TitleTarget(number)
		}
	}
	type outcome struct {
		Error string `json:"error"`
	}
	compared, accepted := 0, 0
	const longNumberLiteral = "0.9999999999999999999"
	for number, line := range lines[1:] {
		var vector struct {
			In struct {
				Output string `json:"output"`
				Count  int    `json:"count"`
			} `json:"in"`
			Out struct {
				Leading struct {
					outcome
					Trailing bool     `json:"trailing"`
					Keys     []string `json:"keys"`
				} `json:"leading"`
				Ordered struct {
					outcome
					Levels []int `json:"levels"`
				} `json:"ordered"`
				Binary struct {
					outcome
					Answers []bool `json:"answers"`
				} `json:"binary"`
				Refs referenceResult `json:"refs"`
			} `json:"out"`
		}
		if err := json.Unmarshal(line, &vector); err != nil {
			t.Fatalf("line %d: %v", number+2, err)
		}
		label := "reply " + strconv.Quote(vector.In.Output)
		kindOf := func(err error) string {
			if err == nil {
				return ""
			}
			return errorKindName(err)
		}

		members, trailing, err := leadingObject(vector.In.Output)
		if kindOf(err) != vector.Out.Leading.Error {
			t.Errorf("%s: leading error = %q, want %q", label, kindOf(err), vector.Out.Leading.Error)
		} else if err == nil {
			var keys []string
			for key := range members {
				keys = append(keys, key)
			}
			sort.Strings(keys)
			if trailing != vector.Out.Leading.Trailing || !sameStrings(keys, vector.Out.Leading.Keys) {
				t.Errorf("%s: leading = %v trailing=%v, want %v trailing=%v", label, keys, trailing, vector.Out.Leading.Keys, vector.Out.Leading.Trailing)
			}
		}

		levels, err := ParseOrdered(vector.In.Output, vector.In.Count, 0, 3)
		if strings.Contains(vector.In.Output, longNumberLiteral) {
			// 已知的、被接受的差异（见 testdata/spec/privacy/README.md）：很长的数字字面量在 Foundation 里走 NSDecimalNumber，
			// `0.9999999999999999999` 的 doubleValue 是 1、intValue 却是 0，Swift 因此把它当成等级 0；这里按最接近的浮点数当成 1。
			if err != nil || !reflect.DeepEqual(levels, []int{1, 2, 1, 1}) || !reflect.DeepEqual(vector.Out.Ordered.Levels, []int{1, 2, 1, 0}) {
				t.Errorf("%s: the known difference changed: got %v (%v), reference %v", label, levels, err, vector.Out.Ordered.Levels)
			}
			accepted++
		} else if kindOf(err) != vector.Out.Ordered.Error {
			t.Errorf("%s (count %d): ordered error = %q, want %q", label, vector.In.Count, kindOf(err), vector.Out.Ordered.Error)
		} else if err == nil && !(len(levels) == 0 && len(vector.Out.Ordered.Levels) == 0) && !reflect.DeepEqual(levels, vector.Out.Ordered.Levels) {
			t.Errorf("%s: ordered = %v, want %v", label, levels, vector.Out.Ordered.Levels)
		}

		answers, err := ParseOrderedBinary(vector.In.Output, vector.In.Count)
		if kindOf(err) != vector.Out.Binary.Error {
			t.Errorf("%s (count %d): binary error = %q, want %q", label, vector.In.Count, kindOf(err), vector.Out.Binary.Error)
		} else if err == nil && !(len(answers) == 0 && len(vector.Out.Binary.Answers) == 0) && !reflect.DeepEqual(answers, vector.Out.Binary.Answers) {
			t.Errorf("%s: binary = %v, want %v", label, answers, vector.Out.Binary.Answers)
		}

		result, err := ParseRefs(vector.In.Output, refs)
		if kindOf(err) != vector.Out.Refs.Error {
			t.Errorf("%s: refs error = %q, want %q", label, kindOf(err), vector.Out.Refs.Error)
		} else if err == nil {
			compareResult(t, label+" refs", result, vector.Out.Refs)
		}
		compared++
	}
	if compared < 400 {
		t.Fatalf("only %d replies were compared", compared)
	}
	// 被接受的差异只许减少。
	if accepted != 1 {
		t.Fatalf("%d accepted differences, want exactly 1", accepted)
	}
	if !errors.Is(&Error{Kind: KindModel, ModelErrorType: "X"}, ErrModel) || errors.Is(ErrUnparseable, ErrLengthMismatch) {
		t.Fatal("error comparison is by kind")
	}
}

// 文字的清理：换行换成空格，按字符数（字形簇，含印度系文字的合字、emoji 序列、组合符号）截断。
func TestCleanMatchesReference(t *testing.T) {
	lines := readLines(t, "clean.jsonl")
	for number, line := range lines {
		var vector struct {
			In struct {
				Text string `json:"text"`
				Max  int    `json:"max"`
			} `json:"in"`
			Out string `json:"out"`
		}
		if err := json.Unmarshal(line, &vector); err != nil {
			t.Fatalf("line %d: %v", number+1, err)
		}
		expectSame(t, "clean("+strconv.Quote(vector.In.Text)+", "+strconv.Itoa(vector.In.Max)+")", cleanText(vector.In.Text, vector.In.Max), vector.Out)
	}
	if len(lines) < 250 {
		t.Fatalf("only %d clean vectors", len(lines))
	}
}

// chartables.go 是 internal/toolloop 里同名表的副本：对照 testdata/spec/agent/charclasses.json，确认没有走样。
func TestCharacterTablesMatchReference(t *testing.T) {
	raw, err := os.ReadFile("../../testdata/spec/agent/charclasses.json")
	if err != nil {
		t.Fatal(err)
	}
	var reference map[string][][2]rune
	if err := json.Unmarshal(raw, &reference); err != nil {
		t.Fatal(err)
	}
	for name, table := range map[string][]runeRange{
		"whitespacesAndNewlines": trimRanges, "conjunctLinker": conjunctLinkerRanges,
		"conjunctConsonant": conjunctConsonantRanges, "conjunctExtend": conjunctExtendRanges,
	} {
		want := reference[name]
		if len(want) == 0 || len(want) != len(table) {
			t.Fatalf("%s: %d ranges, want %d", name, len(table), len(want))
		}
		for i, r := range table {
			if r.lo != want[i][0] || r.hi != want[i][1] {
				t.Fatalf("%s range %d = %x–%x, want %x–%x", name, i, r.lo, r.hi, want[i][0], want[i][1])
			}
		}
	}
}
