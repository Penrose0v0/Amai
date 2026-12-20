package memorygen

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"log/slog"
	"math"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
	"github.com/Penrose0v0/Amai/src/hub/internal/toolloop"
)

// TaskConfig 对应 MemoryGenerationTask.Configuration（MemoryGenerationTask.swift:114-140）。
type TaskConfig struct {
	// 各模式的预算。**初值，待评测**（与 Swift 相同的值）。
	IncrementalBudgets toolloop.Budgets
	DayCloseBudgets    toolloop.Budgets
	PeopleBudgets      toolloop.Budgets
	// "识别人物"运行一次最多新建多少个人物（平常的运行见 Policy.MaxNewPeoplePerRun）。
	MaxNewPeoplePerIdentification int
	Policy                        Policy
	// 读到的未分类感知数据怎样分类（ADR-0015）。nil：不自动分类，由模型用 classify_content 定级。
	ReadClassification *ReadClassification
	// 运行结束时最多等多久，让这次运行读到的数据分类完。超时的部分之后照常写回。
	ReadClassificationDrain time.Duration
}

// DefaultTaskConfig 给出 Swift 的默认值：增量 40 步 / 60 万 token / 10 分钟，日终 80 步 / 150 万 / 30 分钟，
// 识别人物 120 步 / 150 万 / 30 分钟；识别人物最多新建 60 人；读后分类最多等 120 秒。
func DefaultTaskConfig() TaskConfig {
	return TaskConfig{
		IncrementalBudgets:            toolloop.NewBudgets(40, 600_000, 10*time.Minute),
		DayCloseBudgets:               toolloop.NewBudgets(80, 1_500_000, 30*time.Minute),
		PeopleBudgets:                 toolloop.NewBudgets(120, 1_500_000, 30*time.Minute),
		MaxNewPeoplePerIdentification: 60,
		Policy:                        DefaultPolicy(),
		ReadClassificationDrain:       120 * time.Second,
	}
}

// Budgets 是某种模式的预算。
func (c TaskConfig) Budgets(mode Mode) toolloop.Budgets {
	switch mode {
	case ModeDayClose:
		return c.DayCloseBudgets
	case ModePeople:
		return c.PeopleBudgets
	default:
		return c.IncrementalBudgets
	}
}

// Task 把一次记忆生成运行串起来（ADR-0013）：运行记录 → 工具目录 → 提示词 → 执行器 → 收尾。
// 对应 MemoryGenerationTask（MemoryGenerationTask.swift:113-346）。
//
// 这里只管"跑一次"。什么时候跑、跑哪一段由 Planner 的调用方决定，游标的读写也在调用方：
// 按 Outcome.AdvancesCursor 决定是否推进。
type Task struct {
	Store    *store.Store
	Executor toolloop.Executor
	// ModelFailures：原生循环的模型调用失败的记录（Engine.ModelFailures）；nil 表示没有（脚本、Claude Code）。
	// 只用于运行记录与调度器区分"重试用尽"与"不可重试"，见 ModelFailureRecorder。
	ModelFailures *ModelFailureRecorder
	Language      Language
	// "本地时间"与"一天"的时区；nil 按 time.Local。
	Location *time.Location
	Config   TaskConfig
	// 读后分类请求的生命周期（通常是 Hub 的生命周期）；nil 按 context.Background()。
	Background context.Context
	// 时钟；nil 按 time.Now。
	Now func() time.Time
	// 日志；nil 按 slog.Default()。只记结构信息。
	Logger *slog.Logger

	// 测试用：Writer 建好之后调用（例如设置提交点的钩子）。
	onWriter func(*Writer)
}

func (t Task) now() time.Time {
	if t.Now != nil {
		return t.Now()
	}
	return time.Now()
}

func (t Task) logger() *slog.Logger {
	if t.Logger != nil {
		return t.Logger
	}
	return slog.Default()
}

func (t Task) location() *time.Location {
	if t.Location != nil {
		return t.Location
	}
	return time.Local
}

// Run 跑一次。结束状态都在返回值里；只有存储层出错（运行记录写不进去）或工具定义不合格时才返回错误。
//
// 取消 = 取消 ctx：执行器以 cancelled 结束，这里照常等最后一次写入收尾、写完运行记录再返回。
// 对应 MemoryGenerationTask.run（MemoryGenerationTask.swift:163-259）。
func (t Task) Run(ctx context.Context, run Run, onEvent toolloop.EventHandler) (Outcome, error) {
	// 收尾与运行记录不受取消影响：这次调用可能正是因为被取消才走到收尾。
	durable := context.WithoutCancel(ctx)
	log := t.logger()
	location := t.location()

	// 运行记录要在执行器开始之前登记，所以标识由这里生成，再交给宿主：两边的标识一致。
	runID, err := newRunID()
	if err != nil {
		return Outcome{}, err
	}
	if t.ModelFailures != nil {
		t.ModelFailures.reset()
	}
	ledger := NewRunReadLedger()
	evidence := NewRunEvidenceIndex()
	scope := RunScope{ID: runID, Mode: run.Mode, Start: run.Start, End: run.End, Model: t.Executor.ModelIdentifier()}
	var readClassifier *RunReadClassifier
	if t.Config.ReadClassification != nil {
		background := t.Background
		if background == nil {
			background = context.Background()
		}
		readClassifier = NewRunReadClassifier(background, *t.Config.ReadClassification)
	}
	policy := t.Config.Policy
	if run.Mode == ModePeople {
		policy.MaxNewPeoplePerRun = t.Config.MaxNewPeoplePerIdentification
	}
	writer := NewWriter(WriterOptions{
		Store: t.Store, Run: scope, Evidence: evidence, Language: t.Language, Location: location, Policy: policy,
		SuggestsClassification: readClassifier == nil, Now: t.Now, Logger: t.Logger,
	})
	if t.onWriter != nil {
		t.onWriter(writer)
	}
	var only map[string]bool
	if run.Mode == ModePeople {
		only = IdentificationToolNames
	}
	catalog, err := NewCatalog(ToolEnvironment{
		Store: t.Store, Ledger: ledger, Evidence: evidence, Writer: writer,
		Location: location, Language: t.Language, Policy: policy, ReadClassifier: readClassifier,
	}, only)
	if err != nil {
		return Outcome{}, err
	}
	request := toolloop.RunRequest{
		SystemPrompt: SystemPrompt(t.Language, readClassifier != nil),
		Task:         TaskPrompt(run, location),
		Tools:        catalog,
		Budgets:      t.Config.Budgets(run.Mode),
		RunID:        runID,
		Hooks:        toolloop.RunHooks{Logger: t.Logger},
	}
	model := t.Executor.ModelIdentifier()
	promptDigest := sha256Hex(request.EffectiveSystemPrompt())
	toolsDigest := catalog.Digest()
	rangeStart, rangeEnd := run.Start, run.End
	if err := t.Store.BeginRun(durable, store.AgentRunStart{
		ID: runID, Mode: string(run.Mode), RangeStart: &rangeStart, RangeEnd: &rangeEnd,
		Executor: t.Executor.Identifier(), Model: &model,
		PromptDigest: &promptDigest, ToolsDigest: &toolsDigest,
	}, t.now()); err != nil {
		return Outcome{}, err
	}
	log.Info("generation run started", "mode", string(run.Mode), "tools", len(catalog.Tools()))

	result := t.Executor.Run(ctx, request, onEvent)

	if readClassifier != nil {
		readClassifier.Drain(t.Config.ReadClassificationDrain)
	}
	// 宿主在超时或取消时不等工具返回；最后一次写入可能还在提交。等它结束，运行记录才与数据一致。
	writer.Quiesce()
	// 没有进入 Writer 的写入调用（参数不合格、运行停止之后才提交）也记入审计。
	// 它们排在这次运行其余记录的后面，不是发生的先后：审计表没有序号列。
	readTools := make(map[string]bool)
	writeTools := make(map[string]bool)
	for _, tool := range catalog.Tools() {
		if tool.Access() == toolloop.AccessWrite {
			writeTools[tool.Name()] = true
		} else {
			readTools[tool.Name()] = true
		}
	}
	for _, write := range result.Record.Writes {
		if write.Accepted || !writeTools[write.Tool] || !hostOnlyReasons[write.RejectReason] {
			continue
		}
		kind, operation := auditTarget(write.Tool)
		reason := write.RejectReason
		if err := t.Store.RecordRunWrite(durable, runID, store.AgentRunWrite{
			TargetKind: kind, Operation: operation, Accepted: false, RejectReason: &reason,
		}, t.now()); err != nil {
			return Outcome{}, err
		}
	}
	read := ledger.Disclosure()
	// 模型自己结束了，不等于任务做完了：没读输入、或者想写没写成就停下的，记为失败，游标不动。
	var completion Completion
	if result.Status() == toolloop.StatusCompleted {
		completion = assessCompletion(result.Record.StepTrace, run.Mode, readTools)
	}
	status := storeStatus(result.Status())
	var runError *string
	switch {
	case !completion.IsComplete():
		status = store.RunFailed
		runError = store.Str("task_incomplete:" + string(completion.Reason))
	case result.Record.Failure != "":
		// 只有类别与类型名，不含内容。
		runError = store.Str(string(result.Record.Failure))
	case result.Record.ErrorType != "":
		runError = store.Str(result.Record.ErrorType)
	}
	var classificationRequests *int
	if readClassifier != nil {
		requests := readClassifier.Requests()
		classificationRequests = &requests
	}
	failureCategory, failureTransient := modelFailureOf(result.Record, t.ModelFailures)
	if err := t.Store.FinishRun(durable, runID, store.AgentRunFinish{
		Status: status, Steps: result.Steps(),
		InputTokens: result.Usage().InputTokens, OutputTokens: result.Usage().OutputTokens,
		Read:        store.PrivacyFloor{Level: read.MaxLevel, Unclassified: read.IncludesUnclassified},
		Error:       runError,
		Diagnostics: runDiagnostics(result.Record, classificationRequests, failureCategory, failureTransient),
	}, t.now()); err != nil {
		return Outcome{}, err
	}
	// "识别人物"不写活动，也不对应一段时间：不碰时间线上的占位。没做完的运行也不碰：那段时间还要重跑。
	if result.Status() == toolloop.StatusCompleted && completion.IsComplete() && run.Mode != ModePeople {
		// 兜底时间线的占位：被这次运行写下的正式活动大段覆盖的，清掉；Agent 没有描述的时段保留占位。
		// 空闲与隐私暂停的时段由规则写下（Agent 只描述在做的事）；被正式活动大段覆盖的不写。
		// 清理失败不影响这次运行的结果。
		err := clearCoveredPlaceholders(durable, t.Store, run)
		if err == nil {
			timeline := FallbackTimeline{Store: t.Store, Language: t.Language, Location: location, Now: t.Now}
			_, err = timeline.Fill(durable, run.Start, run.End, RuleOrigins)
		}
		if err != nil {
			log.Error("could not update rule placeholders", "error", fmt.Sprintf("%T", err))
		}
	}
	outcome := Outcome{
		RunID: runID, Run: run, Result: result,
		WritesAccepted: writer.AcceptedCount(), WritesRejected: writer.RejectedCount(),
		Completion:            completion,
		ModelFailureCategory:  failureCategory,
		ModelFailureTransient: failureTransient,
	}
	log.Info("generation run finished",
		"mode", string(run.Mode), "status", outcome.StatusLabel(), "steps", result.Steps(),
		"accepted", outcome.WritesAccepted, "rejected", outcome.WritesRejected)
	return outcome, nil
}

// taskDiagnostics 是写进 agent_run.diagnostics 的 JSON：逐步用量与工具调用、执行器事件时间线、工具统计。
// 只有结构信息。对应 MemoryGenerationTask.Diagnostics（MemoryGenerationTask.swift:262-279）。
//
// modelFailureCategory / modelFailureTransient 来自 ModelFailureRecorder（agent.Record 还没有这两项）；
// Swift 的 modelRetryCategories（重试按类别的计数）没有移植。
type taskDiagnostics struct {
	DurationSeconds float64                           `json:"durationSeconds"`
	ToolCalls       int                               `json:"toolCalls"`
	ToolStats       map[string]toolloop.ToolCallStats `json:"toolStats"`
	ModelRetries    int                               `json:"modelRetries"`
	// 运行因模型调用失败而结束时：失败的类别，以及它是瞬时失败（重试用尽）还是不可重试的失败。
	ModelFailureCategory  string `json:"modelFailureCategory,omitempty"`
	ModelFailureTransient *bool  `json:"modelFailureTransient,omitempty"`
	StalledRounds         int    `json:"stalledRounds"`
	// 命中缓存的输入 token（累计）。
	CachedInputTokens int `json:"cachedInputTokens"`
	// 这次运行发出的读后分类请求次数（合并后的批次）。
	ClassificationRequests *int                  `json:"classificationRequests,omitempty"`
	Steps                  []toolloop.StepTrace  `json:"steps"`
	Events                 []toolloop.TraceEvent `json:"events"`
}

// runDiagnostics 编码诊断记录；键按字典序（与 Swift 的 JSONEncoder.sortedKeys 相同的排列）。编码失败时返回 nil。
func runDiagnostics(record toolloop.Record, classificationRequests *int, failureCategory string, failureTransient *bool) *string {
	stats := make(map[string]toolloop.ToolCallStats)
	for name, stat := range record.ToolStats {
		if stat.Calls > 0 {
			stats[name] = stat
		}
	}
	steps, events := record.StepTrace, record.ExecutorTrace
	if steps == nil {
		steps = []toolloop.StepTrace{}
	}
	if events == nil {
		events = []toolloop.TraceEvent{}
	}
	value := taskDiagnostics{
		DurationSeconds: math.Round(record.DurationSeconds*10) / 10, ToolCalls: record.ToolCalls,
		ToolStats: stats, ModelRetries: record.ModelRetries, StalledRounds: record.StalledRounds,
		ModelFailureCategory: failureCategory, ModelFailureTransient: failureTransient,
		CachedInputTokens: record.Usage.CachedInputTokens, ClassificationRequests: classificationRequests,
		Steps: steps, Events: events,
	}
	raw, err := json.Marshal(value)
	if err != nil {
		return nil
	}
	// 经过一次通用结构，让各层的键都按字典序输出。
	var generic any
	decoder := json.NewDecoder(bytes.NewReader(raw))
	decoder.UseNumber()
	if err := decoder.Decode(&generic); err != nil {
		return nil
	}
	var out bytes.Buffer
	encoder := json.NewEncoder(&out)
	encoder.SetEscapeHTML(false)
	if err := encoder.Encode(generic); err != nil {
		return nil
	}
	text := string(bytes.TrimRight(out.Bytes(), "\n"))
	return &text
}

// clearCoveredPlaceholders 删掉运行范围内被正式活动覆盖一半以上的占位活动。
// 对应 MemoryGenerationTask.clearCoveredPlaceholders（MemoryGenerationTask.swift:281-294）。
func clearCoveredPlaceholders(ctx context.Context, database *store.Store, run Run) error {
	query := store.NewActivityQuery()
	from, to := run.Start, run.End
	query.From, query.To = &from, &to
	query.Limit = 2000
	activities, err := database.SearchActivities(ctx, domain.Owner(), query)
	if err != nil {
		return err
	}
	for i := range activities {
		placeholder := &activities[i]
		if !IsPlaceholderActivity(placeholder) {
			continue
		}
		covered := false
		for j := range activities {
			formal := &activities[j]
			if !IsPlaceholderActivity(formal) &&
				overlapFraction(placeholder.Start, placeholder.End, formal.Start, formal.End) >= 0.5 {
				covered = true
				break
			}
		}
		if covered {
			if _, err := database.DeleteActivity(ctx, placeholder.ID, domain.AuthorSystem(placeholder.Origin)); err != nil {
				return err
			}
		}
	}
	return nil
}

// hostOnlyReasons 是宿主拒绝、工具的处理函数没有运行的情况。超时、取消、工具抛错时处理函数运行过，
// Writer 已经自己记了审计（MemoryGenerationTask.swift:304）。
var hostOnlyReasons = map[string]bool{"invalid_arguments": true, "refused": true}

// auditTarget 对应 MemoryGenerationTask.auditTarget（MemoryGenerationTask.swift:306-321）。
func auditTarget(tool string) (kind, operation string) {
	switch tool {
	case "upsert_activity":
		return "activity", "upsert"
	case "create_memory":
		return "memory", "create"
	case "update_memory":
		return "memory", "update"
	case "merge_memories":
		return "memory", "merge"
	case "retire_memory":
		return "memory", "retire"
	case "classify_content":
		return "classification", "classify"
	case "create_person":
		return "person", "create"
	case "update_person":
		return "person", "update"
	case "link_person_memory":
		return "person", "link"
	case "unlink_person_memory":
		return "person", "unlink"
	case "merge_person":
		return "person", "propose_merge"
	default:
		return "tool", tool
	}
}

// storeStatus 对应 MemoryGenerationTask.storeStatus（MemoryGenerationTask.swift:323-332）。
func storeStatus(status toolloop.RunStatus) store.AgentRunStatus {
	switch status {
	case toolloop.StatusCompleted:
		return store.RunCompleted
	case toolloop.StatusMaxSteps:
		return store.RunMaxSteps
	case toolloop.StatusBudget:
		return store.RunBudget
	case toolloop.StatusTimeout:
		return store.RunTimeout
	case toolloop.StatusCancelled:
		return store.RunCancelled
	default:
		return store.RunFailed
	}
}

// sha256Hex 与宿主运行记录里的 promptDigest 是同一种算法（实际系统提示的 SHA-256）。
func sha256Hex(text string) string {
	sum := sha256.Sum256([]byte(text))
	return hex.EncodeToString(sum[:])
}

// newRunID 生成一个随机的 UUID（第 4 版），写法与 Swift 的 UUID().uuidString 相同（大写）。
func newRunID() (string, error) {
	var b [16]byte
	if _, err := rand.Read(b[:]); err != nil {
		return "", err
	}
	b[6] = (b[6] & 0x0F) | 0x40
	b[8] = (b[8] & 0x3F) | 0x80
	return fmt.Sprintf("%08X-%04X-%04X-%04X-%012X", b[0:4], b[4:6], b[6:8], b[8:10], b[10:16]), nil
}
