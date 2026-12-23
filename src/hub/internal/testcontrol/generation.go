//go:build amai_testcontrol

package testcontrol

import (
	"context"
	"errors"
	"fmt"
	"reflect"
	"strings"
	"sync"
	"time"

	"connectrpc.com/connect"
	"google.golang.org/protobuf/types/known/timestamppb"

	"github.com/Penrose0v0/Amai/src/hub/internal/claudecode"
	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm/modelconfig"
	"github.com/Penrose0v0/Amai/src/hub/internal/memorygen"
	"github.com/Penrose0v0/Amai/src/hub/internal/privacy"
	tcv1 "github.com/Penrose0v0/Amai/src/hub/internal/testcontrol/gen/amai/v1"
	"github.com/Penrose0v0/Amai/src/hub/internal/toolloop"
)

// 记忆生成的测试入口：与进程内驱动（Sources/AmaiBenchmark/SUT/InProcessSUT.swift）逐项对应。
//
//	进程内驱动                                          这里
//	GenerationPlanner.Configuration().dayCloseGrace     memorygen.DefaultPlannerConfig().DayCloseGrace
//	GenerationPlanner(...).nextRun                      memorygen.Planner.NextRun（同一套参数）
//	GenerationEngine.makeExecutor（每次运行新建）        engineExecutor：memorygen.EngineFactory 造出的执行器（每次运行新建）
//	TracingExecutor（AgentTool.observed）               tracingExecutor（agent.Tool.Observed）
//	MemoryGenerationTask.run                            memorygen.Task.Run（DefaultTaskConfig）
//	ReadClassificationBench.make                        readClassification：同一个记忆模型的分类器，单独一个分类服务
//
// 引擎的来源必须与进程内驱动相同：`claude-code:<模型>` 两边都是本机的 Claude Code CLI（Hub 上是 claudecode 的执行器，
// 内部 MCP 入口是回环 HTTP；Swift 经 mcp-relay 转接进程），访问主体都是 `claude-code`（评测写下的是这个名字的云端引擎授权，
// 概览与检索也以它读）。Hub 的正式装配给 Claude Code 的主体名是 `claude-code:<模型>`（随设置里的确认），这里按评测改回
// `claude-code`——只在测试构建里，正式构建的记忆生成不经过这里。
//
// 内置的本机模型（`mlx:<标签>`）已移除（docs/project-structure-plan.md §5），只接受 `claude-code:<模型>`。
//
// 运行的"现在"（RunGenerationRequest.now）与进程内驱动一样不用：MemoryGenerationTask 没有这个入参，派生数据的写入时间戳
// 取真实时间。为了两种驱动可比，这里也用真实时间。

// claudeCodePrincipal 是评测里 Claude Code 引擎的访问主体名（Swift 的 ClaudeCodeExecutor 的缺省值，ScenarioRunner 授权的就是它）。
const claudeCodePrincipal = "claude-code"

// generationState 是各次运行共有的东西：运行序号、工具调用的转录、读后分类用的分类服务。
type generationState struct {
	mu         sync.Mutex
	runs       int
	transcript []*tcv1.ToolCall
	// readClassifiers：按记忆模型缓存的读后分类服务（进程内驱动在 enableReadClassification 时建一次）。
	readClassifiers map[string]*readClassifier
	// latest 是最近建好的一个：助手问答用它，相当于 Hub 设置里的记忆模型。没有开启读后分类的运行里为 nil。
	latest *readClassifier
}

func (g *generationState) nextRun() int {
	g.mu.Lock()
	defer g.mu.Unlock()
	g.runs++
	return g.runs
}

func (g *generationState) record(run int) toolloop.Observer {
	return func(_ context.Context, entry toolloop.TranscriptEntry) {
		call := &tcv1.ToolCall{Run: int32(run), Tool: entry.Tool, Arguments: map[string]string{}, IsError: entry.Output.IsError}
		for key, value := range entry.Arguments.Values() {
			if text, ok := value.StringValue(); ok {
				call.Arguments[key] = text
			} else {
				call.Arguments[key] = value.CanonicalJSON()
			}
		}
		var texts []string
		for _, part := range entry.Output.Parts {
			if part.JPEG == nil {
				texts = append(texts, part.Text)
			}
		}
		call.Text = strings.Join(texts, "\n")
		g.mu.Lock()
		g.transcript = append(g.transcript, call)
		g.mu.Unlock()
	}
}

func (g *generationState) calls() []*tcv1.ToolCall {
	g.mu.Lock()
	defer g.mu.Unlock()
	return append([]*tcv1.ToolCall(nil), g.transcript...)
}

// tracingExecutor 包在正式执行器外面：工具目录原样交给它，只是每个工具多一个旁听。模型看到的定义、宿主的校验与预算、
// 工具的处理函数都不变（目录的摘要相同）。对应 Sources/AmaiBenchmark/Common/TracingExecutor.swift。
type tracingExecutor struct {
	toolloop.Executor
	observe toolloop.Observer
}

func (t tracingExecutor) Run(ctx context.Context, request toolloop.RunRequest, onEvent toolloop.EventHandler) toolloop.Result {
	tools := request.Tools.Tools()
	observed := make([]toolloop.Tool, len(tools))
	for i, tool := range tools {
		observed[i] = tool.Observed(t.observe)
	}
	if catalog, err := toolloop.NewCatalog(observed...); err == nil {
		request.Tools = catalog
	}
	return t.Executor.Run(ctx, request, onEvent)
}

// MARK: 引擎

// engineExecutor 按评测的引擎标签（claude-code:<模型>）造一个执行器；造不出时给出原因。
// 测试构建选了脚本化的引擎（EnvGenerationEngine）时一律用它，与进程内驱动的 executorOverride 相同。
func (s *service) engineExecutor(ctx context.Context, label string) (memorygen.Engine, error) {
	if s.fakes.generation {
		return memorygen.AgentEngine(NewBenchScriptExecutor()), nil
	}
	config := modelconfig.Default()
	factory := memorygen.EngineFactory{}
	model, ok := strings.CutPrefix(label, "claude-code:")
	if !ok {
		return memorygen.Engine{}, invalid("engine must be claude-code:<model>")
	}
	config.Mode, config.ClaudeCodeModel = modelconfig.ModeClaudeCode, model
	engine := factory.Make(ctx, config)
	if engine.IsFallback() {
		return engine, nil
	}
	if claude, ok := engine.Executor.(*claudecode.ClaudeCodeExecutor); ok {
		claude.Principal = claudeCodePrincipal
	}
	return engine, nil
}

// readClassification 是读后分类（App 的行为）：只有 Claude Code 引擎有合格的分类器，用同一个记忆模型。
// 对应 ReadClassificationBench.make：分类器的云端主体写下授权，再单独建一个分类服务（不经 Hub 的设置）。
// 分类器不可用时为 nil：模型改用 classify_content 定级（与 App 相同）。
func (s *service) readClassification(ctx context.Context, label string) (*memorygen.ReadClassification, error) {
	model, ok := strings.CutPrefix(label, "claude-code:")
	if !ok {
		return nil, nil
	}
	reader, err := s.readClassifier(ctx, model)
	if err != nil || reader == nil {
		return nil, err
	}
	return &reader.classification, nil
}

// readClassifier 是一个记忆模型的按需分类：记忆生成的读后分类、助手问答读到未分类内容时，用的是同一个服务。
type readClassifier struct {
	service        *privacy.Service
	resolve        privacy.Resolver
	classification memorygen.ReadClassification
}

// readClassifier 第一次用到时建好；分类器不可用时为 nil。
func (s *service) readClassifier(ctx context.Context, model string) (*readClassifier, error) {
	s.generation.mu.Lock()
	cached, found := s.generation.readClassifiers[model]
	s.generation.mu.Unlock()
	if found {
		return cached, nil
	}
	availability := s.classifierAvailability(model)
	var made *readClassifier
	if availability.Classifier != nil {
		if availability.PrincipalName != "" {
			if err := s.hub.Store.AuthorizeCloudEngine(ctx, availability.PrincipalName, false, time.Now()); err != nil {
				return nil, err
			}
		}
		options := privacy.DefaultServiceOptions()
		options.Logger = s.logger
		resolve := func(context.Context) privacy.Availability { return availability }
		service := privacy.NewService(s.hub.Store, privacy.StoreDerived(s.hub.Store), resolve, options)
		made = &readClassifier{service: service, resolve: resolve, classification: memorygen.ReadClassificationFromService(service)}
	}
	s.generation.mu.Lock()
	if s.generation.readClassifiers == nil {
		s.generation.readClassifiers = map[string]*readClassifier{}
	}
	s.generation.readClassifiers[model] = made
	s.generation.latest = made
	s.generation.mu.Unlock()
	return made, nil
}

// MARK: RPC

func (s *service) GetGenerationDefaults(
	ctx context.Context, _ *connect.Request[tcv1.GetGenerationDefaultsRequest],
) (*connect.Response[tcv1.GetGenerationDefaultsResponse], error) {
	if err := requireOwner(ctx); err != nil {
		return nil, err
	}
	return connect.NewResponse(&tcv1.GetGenerationDefaultsResponse{
		DayCloseGraceSeconds: memorygen.DefaultPlannerConfig().DayCloseGrace.Seconds(),
	}), nil
}

func optionalTime(t *timestamppb.Timestamp, field string) (*time.Time, error) {
	if t == nil {
		return nil, nil
	}
	value, err := requireTime(t, field)
	if err != nil {
		return nil, err
	}
	return &value, nil
}

func (s *service) PlanGeneration(ctx context.Context, req *connect.Request[tcv1.PlanGenerationRequest]) (*connect.Response[tcv1.PlanGenerationResponse], error) {
	if err := requireOwner(ctx); err != nil {
		return nil, err
	}
	m := req.Msg
	now, err := requireTime(m.GetNow(), "now")
	if err != nil {
		return nil, err
	}
	ingestedUntil, err := requireTime(m.GetIngestedUntil(), "ingested_until")
	if err != nil {
		return nil, err
	}
	var cursors [4]*time.Time
	for i, field := range []struct {
		t    *timestamppb.Timestamp
		name string
	}{
		{m.GetIncrementalCursor(), "incremental_cursor"}, {m.GetDayCloseCursor(), "day_close_cursor"},
		{m.GetNextAfterIncremental(), "next_after_incremental"}, {m.GetNextAfterDayClose(), "next_after_day_close"},
	} {
		if cursors[i], err = optionalTime(field.t, field.name); err != nil {
			return nil, err
		}
	}
	location, err := time.LoadLocation(m.GetTimeZone())
	if err != nil || m.GetTimeZone() == "" {
		return nil, invalid("time_zone is not a time zone")
	}
	planner := memorygen.NewPlanner(location)
	if m.MaxIncrementalSpanSeconds != nil {
		planner.Config.MaxIncrementalSpan = time.Duration(m.GetMaxIncrementalSpanSeconds() * float64(time.Second))
	}
	run := planner.NextRun(now, cursors[0], cursors[1], ingestedUntil, cursors[2], cursors[3])
	out := &tcv1.PlanGenerationResponse{}
	if run != nil {
		out.Window = &tcv1.GenerationWindow{Mode: string(run.Mode), StartTime: timestamppb.New(run.Start), EndTime: timestamppb.New(run.End)}
	}
	return connect.NewResponse(out), nil
}

func (s *service) RunGeneration(ctx context.Context, req *connect.Request[tcv1.RunGenerationRequest]) (*connect.Response[tcv1.RunGenerationResponse], error) {
	if err := requireOwner(ctx); err != nil {
		return nil, err
	}
	m := req.Msg
	window := m.GetWindow()
	if window == nil {
		return nil, invalid("window is required")
	}
	mode := memorygen.Mode(window.GetMode())
	switch mode {
	case memorygen.ModeIncremental, memorygen.ModeDayClose, memorygen.ModePeople:
	default:
		return nil, invalid("window.mode is not a generation mode")
	}
	start, err := requireTime(window.GetStartTime(), "window.start_time")
	if err != nil {
		return nil, err
	}
	end, err := requireTime(window.GetEndTime(), "window.end_time")
	if err != nil {
		return nil, err
	}
	location, err := time.LoadLocation(m.GetTimeZone())
	if err != nil || m.GetTimeZone() == "" {
		return nil, invalid("time_zone is not a time zone")
	}
	// 与进程内驱动相同：en 之外一律按简体中文。
	language := memorygen.LanguageZhHans
	if m.GetLanguage() == string(memorygen.LanguageEn) {
		language = memorygen.LanguageEn
	}

	record := &tcv1.GenerationRunRecord{Status: string(toolloop.StatusFailed)}
	respond := func() (*connect.Response[tcv1.RunGenerationResponse], error) {
		return connect.NewResponse(&tcv1.RunGenerationResponse{Record: record}), nil
	}
	engine, err := s.engineExecutor(ctx, m.GetEngine())
	if err != nil {
		return nil, err
	}
	if engine.IsFallback() {
		// 运行跑不起来不是 RPC 错误：写在记录里（进程内驱动在 makeExecutor 抛错时同样如此）。
		record.Error = "engine unavailable: " + engine.Reason
		return respond()
	}
	config := memorygen.DefaultTaskConfig()
	if m.GetReadClassification() {
		classification, err := s.readClassification(ctx, m.GetEngine())
		if err != nil {
			record.Error = errorTypeName(err) + ": read classification"
			return respond()
		}
		config.ReadClassification = classification
	}
	run := s.generation.nextRun()
	task := memorygen.Task{
		Store:         s.hub.Store,
		Executor:      tracingExecutor{Executor: engine.Executor, observe: s.generation.record(run)},
		ModelFailures: engine.ModelFailures,
		Language:      language,
		Location:      location,
		Config:        config,
		Background:    context.WithoutCancel(ctx),
		Logger:        s.logger,
	}
	outcome, err := task.Run(ctx, memorygen.Run{Mode: mode, Start: start, End: end}, nil)
	if err != nil {
		record.Error = errorTypeName(err) + ": " + err.Error()
		return respond()
	}
	result := outcome.Result.Record
	record.Status = string(result.Status)
	record.Failure = string(result.Failure)
	if record.Failure == "" {
		record.Failure = result.ErrorType
	}
	record.Steps = int32(result.Steps)
	record.ToolCalls = int32(result.ToolCalls)
	record.InvalidToolCalls = int32(result.InvalidToolCalls())
	record.InputTokens = int64(result.Usage.InputTokens)
	record.CachedInputTokens = int64(result.Usage.CachedInputTokens)
	record.OutputTokens = int64(result.Usage.OutputTokens)
	record.WritesAccepted = int32(outcome.WritesAccepted)
	record.WritesRejected = int32(outcome.WritesRejected)
	record.PromptDigest, record.ToolsDigest = result.PromptDigest, result.ToolsDigest
	record.Executor, record.Model = result.Executor, result.Model
	// 被拒写入的原因：与进程内驱动相同，取这次运行的审计（含宿主拒绝、处理函数没有运行的那几次）。
	record.RejectReasons = map[string]int32{}
	if writes, err := s.hub.Store.RunWrites(context.WithoutCancel(ctx), domain.Owner(), outcome.RunID); err == nil {
		for _, write := range writes {
			if write.Accepted {
				continue
			}
			reason := "rejected"
			if write.RejectReason != nil {
				reason = *write.RejectReason
			}
			record.RejectReasons[reason]++
		}
	}
	// 运行内部重试过模型调用（原生循环）：用量里已经含被丢弃的那几次的消耗（internal/toolloop 的 NativeLoopExecutor 计入），
	// 模型调用次数要加上重试。Claude Code 的重试在 CLI 内部，运行记录里看不到（与 Swift 相同）。
	if result.ModelRetries > 0 {
		record.AllAttempts = &tcv1.TokenUsage{
			InputTokens: record.InputTokens, CachedInputTokens: record.CachedInputTokens, OutputTokens: record.OutputTokens,
			ModelCalls: int32(result.Steps + result.ModelRetries),
		}
	}
	return respond()
}

func (s *service) GetToolCallTranscript(
	ctx context.Context, _ *connect.Request[tcv1.GetToolCallTranscriptRequest],
) (*connect.Response[tcv1.GetToolCallTranscriptResponse], error) {
	if err := requireOwner(ctx); err != nil {
		return nil, err
	}
	return connect.NewResponse(&tcv1.GetToolCallTranscriptResponse{Calls: s.generation.calls()}), nil
}

// errorTypeName 是错误的类型名（不带包名与指针），不含错误的描述。与 Swift 的 String(describing: type(of: error)) 同样的用途。
func errorTypeName(err error) string {
	var ce *connect.Error
	if errors.As(err, &ce) {
		return "connect.Error(" + ce.Code().String() + ")"
	}
	t := reflect.TypeOf(err)
	for t.Kind() == reflect.Pointer {
		t = t.Elem()
	}
	if name := t.Name(); name != "" {
		return name
	}
	return fmt.Sprintf("%T", err)
}
