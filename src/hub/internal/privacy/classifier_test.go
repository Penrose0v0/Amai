package privacy

import (
	"context"
	"errors"
	"reflect"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm/llmtest"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// 对应 Tests/AmaiPrivacyTests/OrderedPrivacyClassifierTests.swift，以及 PrivacyClassificationTests.swift 里
// 不依赖后台执行者（Worker 的循环）的部分。数据全部是合成的。

func wechatWindow(needsTitle bool, blocks ...Block) Window {
	return Window{
		ContextID: 7, ObservationID: "o", AppName: store.Str("WeChat"), BundleID: store.Str("com.tencent.xinWeChat"),
		WindowTitle: store.Str("妈妈"), NeedsApp: true, NeedsTitle: needsTitle, ContentBelongsToApp: true, Blocks: blocks,
	}
}

var orderedBatch = Batch{Windows: []Window{wechatWindow(false,
	Block{ID: 100, Kind: "ocr_line", Text: "已分类的上下文", Pending: false},
	Block{ID: 101, Kind: "ocr_line", Text: "妈妈：你爸这周复查，血糖有点高", Pending: true},
	Block{ID: 102, Kind: "ocr_line", Text: "我：好的", Pending: true},
	Block{ID: 103, Kind: "ocr_line", Text: "发送", Pending: true},
)}}

func expectLevels(t *testing.T, got map[Target]domain.PrivacyLevel, want map[Target]domain.PrivacyLevel) {
	t.Helper()
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("levels = %v, want %v", got, want)
	}
}

func TestOrdered_ItemsAreNumberedInOrderAndContextIsNot(t *testing.T) {
	rendered := RenderOrdered(orderedBatch, nil, 300, false)
	want := []Target{AppTarget(7), BlockTarget(101), BlockTarget(102), BlockTarget(103)}
	if !reflect.DeepEqual(rendered.Targets, want) {
		t.Fatalf("targets = %v", rendered.Targets)
	}
	for _, fragment := range []string{
		"1. [app] WeChat (com.tencent.xinWeChat)", "- title: 妈妈", "- 已分类的上下文", "2. 妈妈：你爸这周复查", "4. 发送", "Numbered items to rate: 4.",
	} {
		if !strings.Contains(rendered.Text, fragment) {
			t.Errorf("the prompt is missing %q", fragment)
		}
	}
	// 数据库标识不出现在提示里。
	if strings.Contains(rendered.Text, "101") {
		t.Fatal("a database id appears in the prompt")
	}
}

func TestOrdered_ParsingRejectsAnyLengthMismatchOrBadValueInsteadOfGuessing(t *testing.T) {
	parse := func(output string) ([]int, error) { return ParseOrdered(output, 4, 0, 3) }
	for _, output := range []string{
		`{"levels":[1,2,1,0]}`, "```json\n{\"levels\":[1,2,1,0]}\n```",
		// 开头是完整的 JSON 对象时，其后多出的文字忽略（重复一遍、多余的 ```）。
		"{\"levels\":[1,2,1,0]}```", "{\"levels\":[1,2,1,0]}\n```json\n{\"levels\":[0,0,0,0]}\n```",
	} {
		if levels, err := parse(output); err != nil || !reflect.DeepEqual(levels, []int{1, 2, 1, 0}) {
			t.Errorf("%q: %v, %v", output, levels, err)
		}
	}
	for output, want := range map[string]error{
		`{"levels":[1,2,1]}`:         ErrLengthMismatch,
		`{"levels":[1,2,1,0,0]}`:     ErrLengthMismatch,
		`{"levels":[1,2,1,4]}`:       ErrInvalidValue,
		`{"levels":[1,2,1,"0"]}`:     ErrInvalidValue,
		"levels: 1, 2, 1, 0":         ErrUnparseable,
		`Sure: {"levels":[1,2,1,0]}`: ErrUnparseable,
	} {
		if _, err := parse(output); !errors.Is(err, want) {
			t.Errorf("%q: error = %v, want %v", output, err, want)
		}
	}
	// 二元问题只认 true / false。
	if answers, err := ParseOrderedBinary(`{"answers":[true,false]}`, 2); err != nil || !reflect.DeepEqual(answers, []bool{true, false}) {
		t.Fatalf("answers = %v, %v", answers, err)
	}
	if _, err := ParseOrderedBinary(`{"answers":[1,0]}`, 2); !errors.Is(err, ErrInvalidValue) {
		t.Fatalf("err = %v", err)
	}
	if _, err := ParseOrderedBinary(`{"answers":[true]}`, 2); !errors.Is(err, ErrLengthMismatch) {
		t.Fatalf("err = %v", err)
	}
}

// p6：按合理可预见的伤害定级，公开与否不改变等级；身份默认 1；普通身体状态与医疗信息分开；标题等没有"最高 1"的限制；
// 六个主题的例子进入提示词。
func TestStandardP6RatesByHarmAndCarriesTopicExamples(t *testing.T) {
	text := strings.Join(StandardDefinitions(), "\n")
	if StandardVersion != "p6" {
		t.Fatalf("version = %q", StandardVersion)
	}
	if !strings.HasPrefix(standardLevel0, "0 Low: disclosing it could not reasonably harm anyone.") ||
		!strings.HasPrefix(standardLevel1, "1 Moderate:") || !strings.HasPrefix(standardLevel2, "2 High:") || !strings.HasPrefix(standardLevel3, "3 Very high:") {
		t.Fatal("level definitions")
	}
	for _, present := range []string{
		"Whether information is public or published does not change its level", "specific organization, lab or team", "with no cap",
		"a search for a depression self-test is 2", "a dating app is 1", "a specific body state without a medical context",
		"Amai itself can read every level",
	} {
		if !strings.Contains(text, present) {
			t.Errorf("the standard is missing %q", present)
		}
	}
	// 没有类别级的规则，没有按来源定级，L3 不是"只有用户可见"。
	for _, absent := range []string{
		"clear public basis", "may be public", "it is at most 1", "at least 2", "only the user may see", "confided", "shares privately",
	} {
		if strings.Contains(text, absent) {
			t.Errorf("the standard contains %q", absent)
		}
	}
	for _, topic := range []string{"General", "Work", "Goals", "Social", "Health", "Finance"} {
		if !strings.Contains(text, "- "+topic+": 0 ") {
			t.Errorf("no examples for %s", topic)
		}
	}
	example, _ := TopicExample("health", domain.Sensitive)
	if !strings.Contains(text, example.EN) {
		t.Fatal("the health example is not in the standard")
	}
	// 四种提示词都用同一份定义。
	if !strings.Contains(DirectSystemPrompt(), "Examples by memory topic") || !strings.Contains(sensitiveSystemPrompt(), "Examples by memory topic") {
		t.Fatal("a system prompt does not carry the examples")
	}
	if !strings.Contains(RefSystemPrompt(false, StandardVersion), "Copy each ref") {
		t.Fatal("the ref prompt lost its output rules")
	}
}

func TestOrdered_DirectClassificationMapsValuesToTargets(t *testing.T) {
	model := scriptedModel(func(llm.Request) string { return `{"levels":[1,2,1,0]}` })
	classifier := NewOrderedClassifier(model, ModeDirect)
	result, err := classifier.Classify(background, orderedBatch)
	if err != nil {
		t.Fatal(err)
	}
	expectLevels(t, result.Levels, map[Target]domain.PrivacyLevel{
		AppTarget(7): domain.Personal, BlockTarget(101): domain.Sensitive, BlockTarget(102): domain.Personal, BlockTarget(103): domain.Shareable,
	})
	if classifier.Identifier() != "scripted#p6-ordered" {
		t.Fatalf("identifier = %q", classifier.Identifier())
	}
	// 用量里的缓存命中也带出来。
	if result.Usage == nil || *result.Usage != (llm.Usage{InputTokens: 10, OutputTokens: 5, CachedInputTokens: 4}) {
		t.Fatalf("usage = %+v", result.Usage)
	}
	// 请求：一次性的（不读写会话缓存）、温度 0、输出预算随条目数、没有工具。
	request := model.Requests()[0]
	if !request.Ephemeral || request.Temperature != 0 || request.MaxTokens != 64 || len(request.Tools) != 0 || len(request.Messages) != 1 {
		t.Fatalf("request = ephemeral %v, temperature %v, maxTokens %d", request.Ephemeral, request.Temperature, request.MaxTokens)
	}
	if request.System != DirectSystemPrompt() {
		t.Fatal("the system prompt is not the direct one")
	}
}

func TestOrdered_HierarchicalAsksSensitivityFirstThenSplitsEachGroup(t *testing.T) {
	var mu sync.Mutex
	var users, systems []string
	model := scriptedModel(func(request llm.Request) string {
		mu.Lock()
		users = append(users, request.Messages[len(request.Messages)-1].Text)
		systems = append(systems, request.System)
		mu.Unlock()
		switch {
		case strings.Contains(request.System, "would it be level 2 or 3"):
			return `{"answers":[false,true,false,false]}` // 只有第 2 项敏感
		case strings.Contains(request.System, "is it level 1 rather than 0"):
			return `{"answers":[true,true,false]}` // app、"好的"、"发送"
		default:
			return `{"answers":[false]}` // 血糖：L2 而不是 L3
		}
	})
	classifier := NewOrderedClassifier(model, ModeHierarchical)
	result, err := classifier.Classify(background, orderedBatch)
	if err != nil {
		t.Fatal(err)
	}
	expectLevels(t, result.Levels, map[Target]domain.PrivacyLevel{
		AppTarget(7): domain.Personal, BlockTarget(101): domain.Sensitive, BlockTarget(102): domain.Personal, BlockTarget(103): domain.Shareable,
	})
	if len(users) != 3 {
		t.Fatalf("%d calls", len(users))
	}
	// 第二步只给那一组编号，其余作为上下文。
	high := users[2]
	if !strings.Contains(high, "1. 妈妈：你爸这周复查") || !strings.Contains(high, "- 我：好的") || !strings.Contains(high, "Numbered items to rate: 1.") {
		t.Fatalf("the last prompt = %q", high)
	}
	for _, system := range systems {
		if strings.Contains(system, "at least 2") {
			t.Fatal("a category rule in a system prompt")
		}
	}
	if classifier.Identifier() != "scripted#p6-hier" {
		t.Fatalf("identifier = %q", classifier.Identifier())
	}
	// 三次调用的用量累加。
	if *result.Usage != (llm.Usage{InputTokens: 30, OutputTokens: 15, CachedInputTokens: 12}) {
		t.Fatalf("usage = %+v", *result.Usage)
	}
}

func TestOrdered_AFormatErrorInAnyStepFailsTheWholeBatch(t *testing.T) {
	model := scriptedModel(func(request llm.Request) string {
		if strings.Contains(request.System, "would it be level 2 or 3") {
			return `{"answers":[false,true,false,false]}`
		}
		return `{"answers":[true]}`
	})
	if _, err := NewOrderedClassifier(model, ModeHierarchical).Classify(background, orderedBatch); !errors.Is(err, ErrLengthMismatch) {
		t.Fatalf("err = %v", err)
	}
}

// 模型调用本身的失败只留下错误的类型名；取消原样返回。
func TestOrdered_ModelFailuresKeepOnlyTheTypeName(t *testing.T) {
	secret := errors.New("屏幕上的内容 leaked into an error")
	model := llmtest.New(func(context.Context, int, llm.Request) llmtest.Turn { return llmtest.Turn{Err: secret} })
	_, err := NewOrderedClassifier(model, ModeDirect).Classify(background, orderedBatch)
	var classification *Error
	if !errors.As(err, &classification) || classification.Kind != KindModel || classification.ModelErrorType != "*errors.errorString" {
		t.Fatalf("err = %v", err)
	}
	if strings.Contains(err.Error(), "屏幕") || errors.Is(err, secret) {
		t.Fatalf("the cause leaked: %v", err)
	}
	cancelled, cancel := context.WithCancel(background)
	cancel()
	slow := llmtest.New(func(context.Context, int, llm.Request) llmtest.Turn { return llmtest.Turn{Delay: time.Minute} })
	if _, err := NewOrderedClassifier(slow, ModeDirect).Classify(cancelled, orderedBatch); !errors.Is(err, context.Canceled) {
		t.Fatalf("err = %v", err)
	}
	// 没有待评条目：不调用模型。
	empty := llmtest.New(llmtest.Turns())
	result, err := NewOrderedClassifier(empty, ModeDirect).Classify(background, Batch{})
	if err != nil || len(result.Levels) != 0 || len(empty.Requests()) != 0 {
		t.Fatalf("result = %+v, err = %v, calls = %d", result, err, len(empty.Requests()))
	}
}

func TestRefs_TheClassifierMapsLocalRefsAndDropsEverythingElse(t *testing.T) {
	batch := Batch{Windows: []Window{wechatWindow(true,
		Block{ID: 100, Kind: "ocr_line", Text: "已分类的上下文", Pending: false},
		Block{ID: 101, Kind: "ocr_line", Text: "妈妈：你爸这周复查", Pending: true},
		Block{ID: 102, Kind: "ocr_line", Text: "我：好的", Pending: true},
	)}}
	rendered := RenderRefs(batch, 300)
	if !strings.Contains(rendered.Text, "[-] 已分类的上下文") || strings.Contains(rendered.Text, "100") || strings.Contains(rendered.Text, "101") {
		t.Fatalf("prompt = %q", rendered.Text)
	}
	if !strings.Contains(rendered.Text, "[w1.1] 妈妈：你爸这周复查") || rendered.Refs["w1.2"] != BlockTarget(102) {
		t.Fatalf("refs = %v", rendered.Refs)
	}
	model := scriptedModel(func(llm.Request) string {
		return "```json\n" +
			`{"levels":[{"ref":"w1.1","level":2,"reason":"private_message"},{"ref":"w1.2","level":1},{"ref":"w1.1","level":1},` + "\n" +
			` {"ref":"w1.app","level":1},{"ref":"w1.title","level":"L2"},{"ref":"w1.99","level":0},{"ref":"w2.app","level":0},` + "\n" +
			` {"ref":"w1.2","level":4},{"ref":1,"level":0}]}` + "\n```"
	})
	classifier := NewRefClassifier(model)
	result, err := classifier.Classify(background, batch)
	if err != nil {
		t.Fatal(err)
	}
	expectLevels(t, result.Levels, map[Target]domain.PrivacyLevel{
		BlockTarget(101): domain.Sensitive, // 重复给出时取高
		BlockTarget(102): domain.Personal,
		AppTarget(7):     domain.Personal,
	})
	if result.Discarded != 5 { // "L2"、w1.99、w2.app、level 4、数字编号
		t.Fatalf("discarded = %d", result.Discarded)
	}
	if result.Reasons[BlockTarget(101)] != ReasonPrivateMessage || result.Usage.InputTokens != 10 {
		t.Fatalf("reasons = %v, usage = %+v", result.Reasons, result.Usage)
	}
	if classifier.Identifier() != "scripted#p3" {
		t.Fatalf("identifier = %q", classifier.Identifier())
	}
}

func TestRefs_StrictParsingRejectsProse(t *testing.T) {
	refs := map[string]Target{"w1.1": BlockTarget(1)}
	for _, output := range []string{"Sure! Here: {\"levels\":[]}", "{\"items\":[]}", "{\"levels\":["} {
		if _, err := ParseRefs(output, refs); !errors.Is(err, ErrUnparseable) {
			t.Errorf("%q: err = %v", output, err)
		}
	}
	thought, err := ParseRefs("<think>hmm</think>\n{\"levels\":[{\"ref\":\"w1.1\",\"level\":3}]}", refs)
	if err != nil || thought.Levels[BlockTarget(1)] != domain.Restricted {
		t.Fatalf("result = %+v, err = %v", thought, err)
	}
	// 布尔值不是等级。
	boolean, err := ParseRefs("{\"levels\":[{\"ref\":\"w1.1\",\"level\":true}]}", refs)
	if err != nil || len(boolean.Levels) != 0 {
		t.Fatalf("result = %+v, err = %v", boolean, err)
	}
}

func TestRetryPolicy_RetriesAreBoundedAndThenParkedNotDropped(t *testing.T) {
	policy := RetryPolicy{RetryDelay: 10 * time.Second, MaxRetryDelay: 30 * time.Second, MaxAttempts: 4, ParkedRetryDelay: 1000 * time.Second}
	for attempts, want := range map[int]time.Duration{1: 10 * time.Second, 2: 20 * time.Second, 3: 30 * time.Second, 4: 1000 * time.Second, 9: 1000 * time.Second, 0: 10 * time.Second} {
		if got := policy.Backoff(attempts); got != want {
			t.Errorf("backoff(%d) = %s, want %s", attempts, got, want)
		}
	}
	defaults := DefaultRetryPolicy()
	if defaults.Backoff(1) != time.Minute || defaults.Backoff(3) != 4*time.Minute || defaults.Backoff(4) != 6*time.Hour {
		t.Fatalf("defaults = %+v", defaults)
	}
}

func plainWindow(id int64, blocks int) Window {
	window := Window{ContextID: id, ObservationID: "o", ContentBelongsToApp: true}
	for index := range blocks {
		window.Blocks = append(window.Blocks, Block{ID: id*100 + int64(index), Kind: "ocr_line", Text: "x", Pending: true})
	}
	return window
}

func TestPack_BatchesRespectWindowAndBlockLimits(t *testing.T) {
	batches := Pack([]Window{plainWindow(1, 10), plainWindow(2, 10), plainWindow(3, 25), plainWindow(4, 1)}, 3, 30)
	var got [][]int64
	for _, batch := range batches {
		var ids []int64
		for _, window := range batch.Windows {
			ids = append(ids, window.ContextID)
		}
		got = append(got, ids)
	}
	if !reflect.DeepEqual(got, [][]int64{{1, 2}, {3, 4}}) {
		t.Fatalf("batches = %v", got)
	}
	if len(Pack(nil, 1, 40)) != 0 {
		t.Fatal("an empty input produced a batch")
	}
}

// 待分类块超过单批上限的窗口被拆成几段：每段不超过上限，应用与标题只在第一段，上下文块每段都有。
func TestPack_OversizedWindowsAreSplitAcrossBatches(t *testing.T) {
	window := Window{
		ContextID: 7, ObservationID: "o7", AppName: store.Str("App"), WindowTitle: store.Str("T"), NeedsApp: true, NeedsTitle: true,
		ContentBelongsToApp: true, RemainingPending: 3,
	}
	for index := range 100 {
		window.Blocks = append(window.Blocks, Block{ID: int64(index), Kind: "ocr_line", Text: "x", Pending: true})
	}
	window.Blocks = append(window.Blocks, Block{ID: 1000, Kind: "ocr_line", Text: "context", Pending: false})
	batches := Pack([]Window{window}, 1, 40)
	var sizes []int
	var needsApp, needsTitle []bool
	all := map[int64]bool{}
	for _, batch := range batches {
		part := batch.Windows[0]
		sizes = append(sizes, len(part.PendingBlockIDs()))
		needsApp, needsTitle = append(needsApp, part.NeedsApp), append(needsTitle, part.NeedsTitle)
		hasContext := false
		for i, block := range part.Blocks {
			if block.ID == 1000 && !block.Pending {
				hasContext = true
			}
			if i > 0 && part.Blocks[i-1].ID >= block.ID {
				t.Fatal("blocks are not sorted by id inside a part")
			}
		}
		if !hasContext || part.RemainingPending != 3 || part.ObservationID != "o7" {
			t.Fatalf("part = %+v", part)
		}
		for _, id := range part.PendingBlockIDs() {
			all[id] = true
		}
	}
	if !reflect.DeepEqual(sizes, []int{40, 40, 20}) || !reflect.DeepEqual(needsApp, []bool{true, false, false}) ||
		!reflect.DeepEqual(needsTitle, []bool{true, false, false}) || len(all) != 100 {
		t.Fatalf("sizes = %v, needsApp = %v, pending = %d", sizes, needsApp, len(all))
	}
}

// 写回只接受批次之内的目标：夹带的别的窗口的内容块与不存在的字段被丢弃。对应 idsOutsideTheBatchAreDiscarded。
func TestApply_IDsOutsideTheBatchAreDiscarded(t *testing.T) {
	database := openStore(t)
	a := ingest(t, database, ingestSpec{title: title("A"), lines: []string{"甲"}})
	b := ingest(t, database, ingestSpec{title: title("B"), lines: []string{"乙"}, at: 5})
	blockB := observation(t, database, domain.Owner(), b).Blocks[0].ID
	contexts, err := database.UnclassifiedContextIDsForObservations(background, []string{a})
	if err != nil || len(contexts) != 1 {
		t.Fatalf("contexts = %v, %v", contexts, err)
	}
	window, err := database.PrivacyClassificationWindow(background, domain.OnDevice("test"), contexts[0], 40, 8, store.RestrictToObservations([]string{a}))
	if err != nil || window == nil {
		t.Fatalf("window = %v, %v", window, err)
	}
	batch := Batch{Windows: []Window{*window}}
	result := constantResult(batch, domain.Personal)
	result.Levels[BlockTarget(blockB)] = domain.Shareable
	result.Levels[TitleTarget(999_999)] = domain.Shareable
	applied, err := Apply(background, database, result, batch, domain.BasisModel("fake"))
	if err != nil {
		t.Fatal(err)
	}
	if applied.Blocks != 1 || applied.Fields != 2 || !reflect.DeepEqual(applied.Complete, []int64{contexts[0]}) || len(applied.Incomplete) != 0 {
		t.Fatalf("applied = %+v", applied)
	}
	if !allLevels(t, database, a, 1) || !allLevels(t, database, b, -1) {
		t.Fatalf("levels: a = %v, b = %v", levelsOf(t, database, a), levelsOf(t, database, b))
	}
	if other := observation(t, database, domain.Owner(), b); other.TitlePrivacyLevel != nil {
		t.Fatal("the other window's title was classified")
	}
	if basis := observation(t, database, domain.Owner(), a).Blocks[0].PrivacyBasis; basis == nil || *basis != domain.BasisModel("fake") {
		t.Fatalf("basis = %v", basis)
	}
}

// 漏给的条目让窗口记为不完整；给了的照常写回。对应 missingItemsCountAsAnIncompleteWindow 里与写回有关的部分。
func TestApply_MissingItemsMakeTheWindowIncomplete(t *testing.T) {
	database := openStore(t)
	id := ingest(t, database, ingestSpec{title: title("plan"), lines: []string{"一", "二"}})
	first := observation(t, database, domain.Owner(), id).Blocks[0].ID
	contexts, _ := database.UnclassifiedContextIDsForObservations(background, []string{id})
	window, err := database.PrivacyClassificationWindow(background, domain.OnDevice("test"), contexts[0], 40, 8, store.PrivacyBlockRestriction{})
	if err != nil || window == nil {
		t.Fatal(err)
	}
	result := newResult()
	result.Levels[BlockTarget(first)] = domain.Personal
	applied, err := Apply(background, database, result, Batch{Windows: []Window{*window}}, domain.BasisModel("fake"))
	if err != nil {
		t.Fatal(err)
	}
	if applied.Blocks != 1 || applied.Fields != 0 || len(applied.Complete) != 0 || !reflect.DeepEqual(applied.Incomplete, contexts) {
		t.Fatalf("applied = %+v", applied)
	}
	if levels := levelsOf(t, database, id); levels["一"] != 1 || levels["二"] != -1 {
		t.Fatalf("levels = %v", levels)
	}
}

// 模型给的等级只能首次分类或升级；记忆生成 Agent 之后仍能调高，分类器不能调回去。
// 对应 modelLevelsOnlyFillOrRaiseAndTheMemoryAgentCanStillRaise（规则在存储层，这里经 Apply 走一遍）。
func TestApply_ModelLevelsOnlyFillOrRaise(t *testing.T) {
	database := openStore(t)
	id := ingest(t, database, ingestSpec{title: title("plan"), lines: []string{"一", "二"}})
	blocks := observation(t, database, domain.Owner(), id).Blocks
	// 记忆生成 Agent 先给了"二"一个更高的等级。
	if _, err := database.SetBlockPrivacy(background, []int64{blocks[1].ID}, domain.Level(domain.Sensitive), domain.BasisModel("memory-agent"), store.PrivacyWriteOptions{}); err != nil {
		t.Fatal(err)
	}
	contexts, _ := database.UnclassifiedContextIDsForObservations(background, []string{id})
	window, err := database.PrivacyClassificationWindow(background, domain.OnDevice("test"), contexts[0], 40, 8, store.PrivacyBlockRestriction{})
	if err != nil || window == nil {
		t.Fatal(err)
	}
	batch := Batch{Windows: []Window{*window}}
	if _, err := Apply(background, database, constantResult(batch, domain.Shareable), batch, domain.BasisModel("fake")); err != nil {
		t.Fatal(err)
	}
	if levels := levelsOf(t, database, id); levels["一"] != 0 || levels["二"] != 2 {
		t.Fatalf("levels = %v", levels)
	}
	// 之后 Agent 仍能调高分类器给的等级；分类器（或另一个模型）不能把它调回去。
	raised, _ := database.SetBlockPrivacy(background, []int64{blocks[0].ID}, domain.Level(domain.Restricted), domain.BasisModel("memory-agent"), store.PrivacyWriteOptions{})
	lowered, _ := database.SetBlockPrivacy(background, []int64{blocks[0].ID}, domain.Level(domain.Shareable), domain.BasisModel("fake"), store.PrivacyWriteOptions{})
	if raised != 1 || lowered != 0 || levelsOf(t, database, id)["一"] != 3 {
		t.Fatalf("raised = %d, lowered = %d, levels = %v", raised, lowered, levelsOf(t, database, id))
	}
}

func TestClassifyWithTimeout(t *testing.T) {
	slow := newFake(domain.Personal)
	slow.delay = 30 * time.Second
	started := time.Now()
	if _, err := classifyWithTimeout(background, 100*time.Millisecond, slow, orderedBatch); !errors.Is(err, ErrTimedOut) {
		t.Fatalf("err = %v", err)
	}
	if time.Since(started) > 5*time.Second {
		t.Fatal("the timeout did not bound the call")
	}
	// 调用方取消：不是超时。
	ctx, cancel := context.WithCancel(background)
	go func() {
		time.Sleep(50 * time.Millisecond)
		cancel()
	}()
	if _, err := classifyWithTimeout(ctx, time.Minute, slow, orderedBatch); !errors.Is(err, context.Canceled) {
		t.Fatalf("err = %v", err)
	}
	result, err := classifyWithTimeout(background, time.Minute, newFake(domain.Sensitive), orderedBatch)
	if err != nil || len(result.Levels) != 4 {
		t.Fatalf("result = %+v, err = %v", result, err)
	}
}
