//go:build amai_testcontrol

package testcontrol

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"strings"
	"testing"
	"time"

	"connectrpc.com/connect"
	"google.golang.org/protobuf/types/known/timestamppb"

	amaiv1 "github.com/Penrose0v0/Amai/src/hub/gen/amai/v1"
	"github.com/Penrose0v0/Amai/src/hub/gen/amai/v1/amaiv1connect"
	"github.com/Penrose0v0/Amai/src/hub/internal/app/apptest"
	"github.com/Penrose0v0/Amai/src/hub/internal/claudecode"
	"github.com/Penrose0v0/Amai/src/hub/internal/ingest/ingesttest"
	"github.com/Penrose0v0/Amai/src/hub/internal/memorygen"
	tcv1 "github.com/Penrose0v0/Amai/src/hub/internal/testcontrol/gen/amai/v1"
	"github.com/Penrose0v0/Amai/src/hub/internal/toolloop"
)

// 记忆生成、分类与助手的测试入口，全部用测试构建的替身（不调用任何模型）。

func scriptedEverything(t *testing.T) {
	t.Setenv(EnvGenerationEngine, "scripted")
	t.Setenv(EnvClassifier, "scripted")
	t.Setenv(EnvAssistantModel, "scripted")
}

func (f *fixture) seed(t *testing.T) {
	t.Helper()
	batch := ingesttest.Batch(1, 10, ingesttest.SurfaceSpec{App: "Notes", Title: "Plan", Lines: []string{"Orion launch moves to December 19", "second line"}})
	f.submit(t, 1, batch)
	if _, err := f.control("").WaitIngestIdle(context.Background(), connect.NewRequest(&tcv1.WaitIngestIdleRequest{})); err != nil {
		t.Fatal(err)
	}
}

func TestGenerationDefaultsAndPlanner(t *testing.T) {
	f := start(t)
	ctx := context.Background()
	defaults, err := f.control("").GetGenerationDefaults(ctx, connect.NewRequest(&tcv1.GetGenerationDefaultsRequest{}))
	if err != nil || defaults.Msg.GetDayCloseGraceSeconds() != memorygen.DefaultPlannerConfig().DayCloseGrace.Seconds() {
		t.Fatalf("defaults: %v %v", defaults, err)
	}
	first := ingesttest.At(0)
	now := first.Add(48 * time.Hour)
	span := 1200.0
	plan, err := f.control("").PlanGeneration(ctx, connect.NewRequest(&tcv1.PlanGenerationRequest{
		Now: timestamppb.New(now), IngestedUntil: timestamppb.New(now), NextAfterIncremental: timestamppb.New(first), NextAfterDayClose: timestamppb.New(first),
		TimeZone: "UTC", MaxIncrementalSpanSeconds: &span,
	}))
	if err != nil {
		t.Fatal(err)
	}
	planner := memorygen.NewPlanner(time.UTC)
	planner.Config.MaxIncrementalSpan = 20 * time.Minute
	want := planner.NextRun(now, nil, nil, now, &first, &first)
	got := plan.Msg.GetWindow()
	if want == nil || got == nil || got.GetMode() != string(want.Mode) || !got.GetStartTime().AsTime().Equal(want.Start) || !got.GetEndTime().AsTime().Equal(want.End) {
		t.Fatalf("plan %v, want %+v", got, want)
	}
	// 没有数据：没有要运行的。
	empty, err := f.control("").PlanGeneration(ctx, connect.NewRequest(&tcv1.PlanGenerationRequest{Now: timestamppb.New(now), IngestedUntil: timestamppb.New(now), TimeZone: "UTC"}))
	if err != nil || empty.Msg.Window != nil {
		t.Fatalf("plan without data: %v %v", empty, err)
	}
}

func TestScriptedGenerationRun(t *testing.T) {
	scriptedEverything(t)
	f := start(t)
	ctx := context.Background()
	f.seed(t)
	if _, err := f.control("").AuthorizeCloudEngine(ctx, connect.NewRequest(&tcv1.AuthorizeCloudEngineRequest{Name: "claude-code"})); err != nil {
		t.Fatal(err)
	}
	window := &tcv1.GenerationWindow{Mode: "incremental", StartTime: timestamppb.New(ingesttest.At(-60)), EndTime: timestamppb.New(ingesttest.At(1200))}
	resp, err := f.control("").RunGeneration(ctx, connect.NewRequest(&tcv1.RunGenerationRequest{
		Window: window, Now: timestamppb.New(ingesttest.At(7200)), Engine: "claude-code:sonnet", Language: "en", TimeZone: "UTC",
	}))
	if err != nil {
		t.Fatal(err)
	}
	record := resp.Msg.GetRecord()
	if record.GetError() != "" || record.GetStatus() != "completed" || record.GetSteps() != 3 || record.GetToolCalls() != 4 {
		t.Fatalf("record: %+v", record)
	}
	if record.GetInputTokens() != 3*int64(BenchScriptUsagePerRound.InputTokens) || record.GetOutputTokens() != 3*int64(BenchScriptUsagePerRound.OutputTokens) {
		t.Fatalf("usage: %+v", record)
	}
	if record.GetWritesAccepted() != 2 || record.GetWritesRejected() != 0 || record.AllAttempts != nil {
		t.Fatalf("writes: %+v", record)
	}
	if record.GetExecutor() != "scripted" || record.GetModel() != "scripted" {
		t.Fatalf("executor %q model %q", record.GetExecutor(), record.GetModel())
	}
	// 提示词摘要：实际系统提示（固定规则 + 任务提示词，没有读后分类）的 SHA-256，与 memorygen 自己算的相同。
	sum := sha256.Sum256([]byte(toolloop.ToolResultRules + "\n\n" + memorygen.SystemPrompt(memorygen.LanguageEn, false)))
	if record.GetPromptDigest() != hex.EncodeToString(sum[:]) || record.GetToolsDigest() == "" {
		t.Fatalf("digests: prompt %q tools %q", record.GetPromptDigest(), record.GetToolsDigest())
	}

	transcript, err := f.control("").GetToolCallTranscript(ctx, connect.NewRequest(&tcv1.GetToolCallTranscriptRequest{}))
	if err != nil {
		t.Fatal(err)
	}
	var tools []string
	for _, call := range transcript.Msg.GetCalls() {
		tools = append(tools, call.GetTool())
		if call.GetRun() != 1 || call.GetIsError() {
			t.Fatalf("call %+v", call)
		}
	}
	if strings.Join(tools, ",") != "get_perception_overview,search_observations,upsert_activity,create_memory" {
		t.Fatalf("transcript tools: %v", tools)
	}
	overview := transcript.Msg.GetCalls()[0]
	if !strings.Contains(overview.GetText(), "Orion launch moves to December 19") || overview.GetArguments()["from"] == "" {
		t.Fatalf("the overview call: %+v", overview)
	}
	if transcript.Msg.GetCalls()[2].GetArguments()["evidence"] == "" {
		t.Fatal("non-string arguments are kept as JSON")
	}

	// 写下的记忆以引擎的主体可见。
	memories, err := f.memories("engine:claude-code").SearchMemories(ctx, connect.NewRequest(&amaiv1.SearchMemoriesRequest{PageSize: 10}))
	if err != nil || len(memories.Msg.GetMemories()) != 1 {
		t.Fatalf("memories: %v %v", memories, err)
	}

	// 第二次运行：序号加一，读后分类（假分类器）记进分类的记账。
	resp, err = f.control("").RunGeneration(ctx, connect.NewRequest(&tcv1.RunGenerationRequest{
		Window: window, Now: timestamppb.New(ingesttest.At(7200)), Engine: "claude-code:sonnet", Language: "en", TimeZone: "UTC", ReadClassification: true,
	}))
	if err != nil || resp.Msg.GetRecord().GetStatus() != "completed" {
		t.Fatalf("second run: %v %v", resp, err)
	}
	sum = sha256.Sum256([]byte(toolloop.ToolResultRules + "\n\n" + memorygen.SystemPrompt(memorygen.LanguageEn, true)))
	if resp.Msg.GetRecord().GetPromptDigest() != hex.EncodeToString(sum[:]) {
		t.Fatal("the prompt digest with read classification")
	}
	transcript, _ = f.control("").GetToolCallTranscript(ctx, connect.NewRequest(&tcv1.GetToolCallTranscriptRequest{}))
	if calls := transcript.Msg.GetCalls(); len(calls) != 8 || calls[7].GetRun() != 2 {
		t.Fatalf("transcript after two runs: %d calls", len(calls))
	}
	stats, err := f.control("").GetClassificationStatistics(ctx, connect.NewRequest(&tcv1.GetClassificationStatisticsRequest{}))
	if err != nil {
		t.Fatal(err)
	}
	triggers := map[string]bool{}
	for _, group := range stats.Msg.GetGroups() {
		triggers[group.GetTrigger()] = group.GetEvents() > 0
	}
	if !triggers["memory-agent:overview"] && !triggers["memory-agent:read"] {
		t.Fatalf("read classification left no record: %+v", stats.Msg.GetGroups())
	}
}

// 只接受 `claude-code:<模型>`：已移除的内置本机模型（`mlx:`）与认不出的引擎都是参数错误，不运行。
// （引擎造不出时记为失败的运行而不是错误：claude 是否装在本机决定不了，由 memorygen 的 FallbackEngine 单元测试覆盖。）
func TestOnlyClaudeCodeEnginesAreAccepted(t *testing.T) {
	f := start(t)
	ctx := context.Background()
	window := &tcv1.GenerationWindow{Mode: "incremental", StartTime: timestamppb.New(ingesttest.At(0)), EndTime: timestamppb.New(ingesttest.At(600))}
	for _, engine := range []string{"mlx:some-model", "gpt"} {
		if _, err := f.control("").RunGeneration(ctx, connect.NewRequest(&tcv1.RunGenerationRequest{
			Window: window, Now: timestamppb.New(ingesttest.At(600)), Engine: engine, Language: "en", TimeZone: "UTC",
		})); connect.CodeOf(err) != connect.CodeInvalidArgument {
			t.Fatalf("%s: %v", engine, err)
		}
	}
}

func TestDrainClassificationQueue(t *testing.T) {
	scriptedEverything(t)
	f := start(t)
	ctx := context.Background()
	f.seed(t)
	described, err := f.control("").DescribeClassifier(ctx, connect.NewRequest(&tcv1.DescribeClassifierRequest{ClassifierModel: "sonnet"}))
	if err != nil || !described.Msg.GetAvailable() || described.Msg.GetClassifier() != ScriptedClassifierIdentifier {
		t.Fatalf("describe: %v %v", described, err)
	}
	drained, err := f.control("").DrainClassificationQueue(ctx, connect.NewRequest(&tcv1.DrainClassificationQueueRequest{ClassifierModel: "sonnet"}))
	if err != nil || drained.Msg.GetClassifierCalls() != 1 || drained.Msg.GetFailedClassifierCalls() != 0 {
		t.Fatalf("drain: %v %v", drained, err)
	}
	stats, err := f.control("").GetStoreStatistics(ctx, connect.NewRequest(&tcv1.GetStoreStatisticsRequest{}))
	if err != nil || stats.Msg.GetUnclassifiedBlocks() != 0 {
		t.Fatalf("after the drain: %v %v", stats, err)
	}
	observation, err := f.observations("").GetObservation(ctx, connect.NewRequest(&amaiv1.GetObservationRequest{Id: ingesttest.SurfaceID(1, 0)}))
	if err != nil {
		t.Fatal(err)
	}
	detail := observation.Msg.GetObservation()
	if detail.GetAppPrivacyLevel() != amaiv1.PrivacyLevel_PRIVACY_LEVEL_L0 || detail.GetBlocks()[0].GetPrivacyLevel() != amaiv1.PrivacyLevel_PRIVACY_LEVEL_L1 {
		t.Fatalf("levels after the drain: app %v block %v", detail.GetAppPrivacyLevel(), detail.GetBlocks()[0].GetPrivacyLevel())
	}
	// 再跑一次：没有可做的，不调用分类器。
	again, err := f.control("").DrainClassificationQueue(ctx, connect.NewRequest(&tcv1.DrainClassificationQueueRequest{ClassifierModel: "sonnet"}))
	if err != nil || again.Msg.GetClassifierCalls() != 0 {
		t.Fatalf("second drain: %v %v", again, err)
	}
}

// 类别按构造摆放，或由按需分类的服务为一个下游主体判完；判完之后只开放了一部分类别的主体读得到。
func TestTopicsForAReader(t *testing.T) {
	scriptedEverything(t)
	f := start(t)
	ctx := context.Background()
	f.seed(t)
	id := ingesttest.SurfaceID(1, 0)
	reader := "external:mcp:reader"
	for _, scope := range []string{"observation", "memory:work"} {
		if _, err := amaiv1connect.NewPrivacyServiceClient(f.http, apptest.LocalBaseURL, headers(f.token, "")).SetGrant(ctx, connect.NewRequest(&amaiv1.SetGrantRequest{
			Principal: reader, Scope: scope, MaxLevel: amaiv1.PrivacyLevel_PRIVACY_LEVEL_L1,
		})); err != nil {
			t.Fatal(err)
		}
	}
	visible := func() int {
		t.Helper()
		got, err := f.observations(reader).GetObservation(ctx, connect.NewRequest(&amaiv1.GetObservationRequest{Id: id}))
		if connect.CodeOf(err) == connect.CodeNotFound {
			return 0
		}
		if err != nil {
			t.Fatal(err)
		}
		return len(got.Msg.GetObservation().GetBlocks())
	}
	if visible() != 0 {
		t.Fatal("readable before anything was judged")
	}
	done, err := f.control("").ClassifyForReader(ctx, connect.NewRequest(&tcv1.ClassifyForReaderRequest{
		Principal: reader, ClassifierModel: "sonnet", ObservationIds: []string{id},
	}))
	if err != nil || done.Msg.GetRemaining() != 0 || done.Msg.GetClassified() == 0 {
		t.Fatalf("classify: %v %v", done, err)
	}
	if visible() == 0 {
		t.Fatal("not readable after the reader's content was judged as work")
	}
	owner, err := f.observations("").GetObservation(ctx, connect.NewRequest(&amaiv1.GetObservationRequest{Id: id}))
	if err != nil {
		t.Fatal(err)
	}
	place := &tcv1.PlaceObservationTopicsRequest{ObservationId: id}
	for _, block := range owner.Msg.GetObservation().GetBlocks() {
		place.Blocks = append(place.Blocks, &tcv1.BlockTopics{BlockId: block.GetId(), Topics: &amaiv1.ContentTopics{Categories: []string{"health"}}})
	}
	if placed, err := f.control("").PlaceObservationTopics(ctx, connect.NewRequest(place)); err != nil || int(placed.Msg.GetWritten()) != len(place.Blocks) {
		t.Fatalf("place: %v %v", placed, err)
	}
	if visible() != 0 {
		t.Fatal("health content is readable with only work open")
	}
}

func TestAskAssistantReturnsThePrompt(t *testing.T) {
	scriptedEverything(t)
	f := start(t)
	ctx := context.Background()
	l1 := amaiv1.PrivacyLevel_PRIVACY_LEVEL_L1
	if _, err := f.control("").PlaceMemory(ctx, connect.NewRequest(&tcv1.PlaceMemoryRequest{
		Category: "work", Section: ptr("Orion"), Text: "The Orion launch moved to December 19", Level: l1, Rule: "bench",
	})); err != nil {
		t.Fatal(err)
	}
	if _, err := f.control("").SyncAssistantDefaultGrants(ctx, connect.NewRequest(&tcv1.SyncAssistantDefaultGrantsRequest{})); err != nil {
		t.Fatal(err)
	}
	work := t.TempDir()
	ask := func(withMemory bool) *tcv1.AskAssistantResponse {
		t.Helper()
		resp, err := f.control("").AskAssistant(ctx, connect.NewRequest(&tcv1.AskAssistantRequest{
			WithMemory: withMemory, StartsConversation: true, Question: "When is the Orion launch?", Now: timestamppb.New(ingesttest.At(7200)),
			Language: "English", TimeZone: "UTC", PromptTimeZone: "Asia/Tokyo", Model: "claude-code:sonnet", WorkDirectory: work,
		}))
		if err != nil {
			t.Fatal(err)
		}
		return resp.Msg
	}
	with := ask(true)
	if with.GetError() != "" || with.GetAnswer() != strings.Join(ScriptedDeltas("When is the Orion launch?"), "") {
		t.Fatalf("answer: %+v", with)
	}
	if !strings.Contains(with.GetPrompt(), "December 19") || !strings.Contains(with.GetPrompt(), "Asia/Tokyo") || len(with.GetSources()) == 0 {
		t.Fatalf("the prompt with memory: %q, sources %v", with.GetPrompt(), with.GetSources())
	}
	bare := ask(false)
	if bare.GetError() != "" || strings.Contains(bare.GetPrompt(), "December 19") || len(bare.GetSources()) != 0 {
		t.Fatalf("the prompt without memory: %q", bare.GetPrompt())
	}
	if _, err := f.control("").AskAssistant(ctx, connect.NewRequest(&tcv1.AskAssistantRequest{Question: "q"})); err != nil {
		// 会话已经建好：后面的请求不再检查建会话用的字段。
		t.Fatalf("a later question: %v", err)
	}
}

func TestAskAssistantNeedsAWorkDirectory(t *testing.T) {
	f := start(t)
	_, err := f.control("").AskAssistant(context.Background(), connect.NewRequest(&tcv1.AskAssistantRequest{
		Question: "q", Now: timestamppb.New(ingesttest.At(0)), TimeZone: "UTC", Model: "claude-code:sonnet",
	}))
	if connect.CodeOf(err) != connect.CodeInvalidArgument {
		t.Fatalf("without a work directory: %v", err)
	}
}

func ptr[T any](v T) *T { return &v }

// `--engine claude` 在 Hub 上走 claudecode 的 Claude Code 执行器（memorygen.EngineFactory 造出），主体是评测授权的 claude-code。
// 只造执行器，不运行它（不调用模型）。
func TestClaudeCodeEngineUsesTheBenchmarkPrincipal(t *testing.T) {
	if _, ok := claudecode.Locate("", ""); !ok {
		t.Skip("claude is not installed on this machine")
	}
	s := &service{}
	engine, err := s.engineExecutor(context.Background(), "claude-code:sonnet")
	if err != nil || engine.IsFallback() {
		t.Fatalf("engine: %+v %v", engine, err)
	}
	claude, ok := engine.Executor.(*claudecode.ClaudeCodeExecutor)
	if !ok {
		t.Fatalf("executor %T, want the Claude Code executor", engine.Executor)
	}
	if claude.Model != "sonnet" || claude.PrincipalName() != "claude-code" || !claude.Capabilities().SendsDataOffDevice ||
		claude.ModelIdentifier() != "claude-code:sonnet" {
		t.Fatalf("executor: model %q principal %q", claude.Model, claude.PrincipalName())
	}
}
