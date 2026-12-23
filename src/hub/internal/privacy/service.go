package privacy

import (
	"context"
	"errors"
	"log/slog"
	"math"
	"slices"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// ObservationStore 是按需分类在感知数据一侧用到的存储接口。*store.Store 满足它。
type ObservationStore interface {
	ClassificationWriter
	UnclassifiedContextIDsForObservations(ctx context.Context, observationIDs []string) ([]int64, error)
	UnclassifiedContextIDsForBlocks(ctx context.Context, blockIDs []int64) ([]int64, error)
	// TopicNeed：这个主体读屏幕内容之前，哪些等级的内容要先判定类别。
	TopicNeed(ctx context.Context, principal domain.Principal, scope domain.AccessScope) (store.TopicNeed, error)
	ContextIDsMissingTopics(ctx context.Context, restriction store.PrivacyBlockRestriction) ([]int64, error)
	ApplyScreenTopics(ctx context.Context, found store.ScreenTopics) (int, error)
	PrivacyClassificationWindow(
		ctx context.Context, principal domain.Principal, contextID int64, maxPendingBlocks, maxContextBlocks int, restrict store.PrivacyBlockRestriction,
	) (*store.PrivacyClassificationWindow, error)
	IsCloudEngineAuthorized(ctx context.Context, name string) (bool, error)
	RecordPrivacyClassificationEvent(ctx context.Context, event store.PrivacyClassificationEvent) error
}

var _ ObservationStore = (*store.Store)(nil)

// Availability 是"现在用哪个分类器"的答案：一个分类器，或者没有可用的分类器及其原因。
// 对应 PrivacyClassificationService.Availability。
type Availability struct {
	// 为 nil 表示没有可用的分类器。
	Classifier Classifier
	// 类别分类器；与 Classifier 用同一个模型。为 nil 时不判定类别，没有判定的内容按涉及全部类别处理。
	Topics Classifier
	// 云端模型的引擎主体名（须与记忆生成引擎相同，授权按它核对）；本机分类器为空。
	PrincipalName string
	// 没有可用的分类器时的原因（固定的短语，写进事件记录）。
	Reason string
}

// Available：有分类器。principalName 为空表示它在本机运行，不需要授权。
func Available(classifier Classifier, principalName string) Availability {
	return Availability{Classifier: classifier, PrincipalName: principalName}
}

// WithTopics 加上类别分类器。
func (a Availability) WithTopics(classifier Classifier) Availability {
	a.Topics = classifier
	return a
}

// Unavailable：没有可用的分类器。
func Unavailable(reason string) Availability { return Availability{Reason: reason} }

// Resolver 在每次请求前给出当前的分类器（用户可能换了记忆模型）。
type Resolver func(ctx context.Context) Availability

// ServiceOptions 是按需分类的参数。用 DefaultServiceOptions 取得默认值，再按需改字段。
type ServiceOptions struct {
	// 一次请求最多处理多少个上下文（检索的结果条数有限）。
	MaxContexts     int
	WindowsPerBatch int
	BlocksPerBatch  int
	// 判定类别时一批最多多少个块：每个条目的输出更长，评测的批次也小（docs/permission-categories-design.md §8）。
	TopicBlocksPerBatch int
	// 每个窗口附带几个已分类的块作为上下文。
	ContextBlocksPerWindow int
	// 每个上下文最多取多少个待分类的块（只取请求范围之内的）。
	MaxPendingBlocksPerContext int
	// 同时进行的批次。
	Concurrency int
	// 有多个批次时先单独做第一批，再并发做其余的：第一批写下系统提示（分类标准）的缓存，其余批次才能命中。
	// 同时开始时它们都在第一批写完缓存之前发出，全部错过（2026-11-28 实测）。代价是多等一批的时间，
	// 所以只用于后台（记忆生成读到的数据）；下游 Agent 在等的请求不用。trigger 以 `memory-agent` 开头时总是打开。
	WarmCacheFirst bool
	// 单批的时限。
	BatchTimeout time.Duration
	// 整个请求的等待上限：下游 Agent 在等，超时的部分不交付（进行中的分类继续，结果之后照常写回）。
	RequestTimeout time.Duration

	// 事件记录里的时间；nil 时用 time.Now。
	Now func() time.Time
	// 日志；nil 时用 slog.Default()。只有数量与结果。
	Logger *slog.Logger
}

// DefaultServiceOptions 是 Swift 的 PrivacyClassificationService.Options 的默认值。
func DefaultServiceOptions() ServiceOptions {
	return ServiceOptions{
		MaxContexts: 64, WindowsPerBatch: 1, BlocksPerBatch: 40, TopicBlocksPerBatch: 20, ContextBlocksPerWindow: 8, MaxPendingBlocksPerContext: 120,
		Concurrency: 3, BatchTimeout: 60 * time.Second, RequestTimeout: 90 * time.Second,
	}
}

// 一次请求的结局，取值即 privacy_classification_event.outcome。
const (
	// 请求的条目全部分好了。
	OutcomeOK = "ok"
	// 有一部分没有分好（漏项、部分批次失败）：没分好的保持未分类、不交付。
	OutcomePartial = "partial"
	// 全部失败（超时、格式错误、模型出错）。
	OutcomeFailed = "failed"
	// 用户没有授权这个云端模型处理这些数据：没有调用。
	OutcomeUnauthorized = "unauthorized"
	// 没有可用的分类器：没有调用。
	OutcomeUnavailable = "unavailable"
)

// Outcome 是一次请求的结果。只有数量。
type Outcome struct {
	Contexts   int
	Requested  int
	Classified int
	// 正在被别的请求分类、这次只是等待的上下文（或派生数据）数。
	Joined int
	// 请求结束时仍有未分类内容的上下文（这些内容不交付）。
	Remaining int
	Outcome   string
}

// and 把随后的类别判定并进来：数量相加，结局取第一个不是 ok 的。
func (o Outcome) and(topics Outcome) Outcome {
	o.Contexts += topics.Contexts
	o.Requested += topics.Requested
	o.Classified += topics.Classified
	o.Joined += topics.Joined
	o.Remaining += topics.Remaining
	if o.Outcome == OutcomeOK {
		o.Outcome = topics.Outcome
	}
	return o
}

// Service 是按需的 L0–L3 分类（ADR-0015 第三次调整）。对应 PrivacyClassificationService。
//
// 入库时不做模型分类；分类只发生在数据被读到的时候：
//
//  1. 记忆生成 Agent 实际读到的未分类感知数据：检索命中、读取的感知数据（ClassifyObservations），
//     概览里给出的摘录（ClassifyBlocks）。从未被读到的数据可以一直保持未分类。
//  2. 下游 Agent 检索命中未分类数据时：先分类、写回，再按正常的权限检查交付（ClassifyObservations、ClassifyDerived）。
//
// 规则：
//   - 用记忆模型；云端模型只在用户已授权它作为 Amai 的引擎处理数据时调用（存储层的引擎授权），否则不调用、记为 unauthorized。
//   - 并发请求命中同一个上下文（或同一条派生数据）时，后来的等待正在进行的那次，不重复调用模型。
//   - 失败、超时、漏项：对应的条目保持未分类。未分类的内容对下游不可见，"禁止交付"由存储层的权限检查保证，这里不做任何放行。
//   - 定级之后，请求的主体只开放了一部分类别时，再判定内容涉及哪些类别（topics.go）；六个类别全部开放的主体不需要，不多调用。
//     没有判定出来的按涉及全部类别处理，同样由存储层保证。
//   - 每次请求记一条 privacy_classification_event（触发来源、数量、耗时、token、结果；不含内容）。
//
// **Hub 里只创建一个 Service**：去重只在一个实例之内有效。Swift 的应用里有三个进程内实例（应用、对外 MCP、助手），
// 它们之间会对同一批内容重复调用模型（写回只升不降，结果一致，但多花了调用）；Hub 是唯一打开主数据库的进程，
// 所有入口共用这一个实例。分类结果与写回的语义不变。
//
// 全部方法可以并发调用。
type Service struct {
	observations ObservationStore
	derived      DerivedStore
	resolve      Resolver
	options      ServiceOptions
	logger       *slog.Logger

	mu              sync.Mutex
	inFlight        map[screenKey]*classificationTask
	derivedInFlight map[string]*classificationTask
	tasks           sync.WaitGroup
}

// screenKey 是一个上下文正在进行的一种分类：定级与判定类别互不等待。
type screenKey struct {
	context int64
	topics  bool
}

// classificationTask 是一次正在进行的分类（一组上下文或一组派生数据）。
type classificationTask struct {
	done   chan struct{}
	cancel context.CancelFunc
}

// NewService 创建服务。derived 可以为 nil（存储层的派生数据接口尚未就绪时）：此时 ClassifyDerived 以 failed 结束。
func NewService(observations ObservationStore, derived DerivedStore, resolve Resolver, options ServiceOptions) *Service {
	logger := options.Logger
	if logger == nil {
		logger = slog.Default()
	}
	if options.Now == nil {
		options.Now = time.Now
	}
	return &Service{
		observations: observations, derived: derived, resolve: resolve, options: options, logger: logger,
		inFlight: map[screenKey]*classificationTask{}, derivedInFlight: map[string]*classificationTask{},
	}
}

// ClassifyBlocks 分类指定的内容块（记忆生成 Agent 在概览里看到的摘录），连同它们所在上下文的应用与窗口标题。
// principal 是请求的主体：写进记录，并决定要不要判定类别；零值表示 Amai 自己（不需要类别）。
func (s *Service) ClassifyBlocks(ctx context.Context, ids []int64, trigger string, principal domain.Principal) Outcome {
	return s.classifyScreen(ctx, trigger, principal, store.RestrictToBlocks(ids), 0, func(ctx context.Context) ([]int64, error) {
		return s.observations.UnclassifiedContextIDsForBlocks(ctx, ids)
	})
}

// ClassifyObservations 分类检索命中、被读取的感知数据：下游即将交付的，或记忆生成 Agent 读到的。
// pendingBlocksPerContext 是每个上下文这次最多分多少块（不大于零时用 ServiceOptions 的上限）。检索只返回摘录，
// 给一个较小的值可以缩短下游等待；没分到的块不交付，读全文时再分。
func (s *Service) ClassifyObservations(ctx context.Context, ids []string, trigger string, principal domain.Principal, pendingBlocksPerContext int) Outcome {
	return s.classifyScreen(ctx, trigger, principal, store.RestrictToObservations(ids), pendingBlocksPerContext, func(ctx context.Context) ([]int64, error) {
		return s.observations.UnclassifiedContextIDsForObservations(ctx, ids)
	})
}

// JudgesTopics 报告现在能不能判定类别：配置了可用的模型，云端模型另外要有授权。只说明配置，与内容无关。
func (s *Service) JudgesTopics(ctx context.Context) bool {
	available := s.resolve(ctx)
	if available.Classifier == nil || available.Topics == nil {
		return false
	}
	if available.PrincipalName == "" {
		return true
	}
	authorized, err := s.observations.IsCloudEngineAuthorized(ctx, available.PrincipalName)
	return err == nil && authorized
}

// CancelAll 停止全部进行中的分类（删除数据之前）。被取消的批次不写入。
func (s *Service) CancelAll() {
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, task := range s.inFlight {
		task.cancel()
	}
	for _, task := range s.derivedInFlight {
		task.cancel()
	}
	s.inFlight = map[screenKey]*classificationTask{}
	s.derivedInFlight = map[string]*classificationTask{}
}

// Close 停止全部进行中的分类，并等它们结束。之后不应再提交请求。
func (s *Service) Close() {
	s.CancelAll()
	s.tasks.Wait()
}

// MARK: 感知数据

// screenPass 是对一个范围的一种分类：定级，或判定类别。
type screenPass struct {
	topics      bool
	restriction store.PrivacyBlockRestriction
	// pending 返回这个范围里还有内容等待这种分类的上下文。
	pending func(context.Context) ([]int64, error)
}

// classifyScreen 先定级，再判定这个主体需要的类别；两步共用一个等待上限。
func (s *Service) classifyScreen(
	ctx context.Context, trigger string, principal domain.Principal, restriction store.PrivacyBlockRestriction, pendingBlocksPerContext int,
	unrated func(context.Context) ([]int64, error),
) Outcome {
	deadline := time.Now().Add(s.options.RequestTimeout)
	outcome := s.run(ctx, trigger, principal, screenPass{restriction: restriction, pending: unrated}, pendingBlocksPerContext, deadline)
	if !principal.IsDownstream() {
		return outcome
	}
	need, err := s.observations.TopicNeed(ctx, principal, domain.ScopeObservation)
	if err != nil || !need.Any() {
		return outcome
	}
	restriction = restriction.MissingTopics(need)
	return outcome.and(s.run(ctx, trigger, principal, screenPass{topics: true, restriction: restriction, pending: func(ctx context.Context) ([]int64, error) {
		return s.observations.ContextIDsMissingTopics(ctx, restriction)
	}}, pendingBlocksPerContext, deadline))
}

// eventPrincipal 是写进事件记录的主体。
func eventPrincipal(principal domain.Principal) string {
	if !principal.IsValid() {
		return ""
	}
	return principal.Identifier()
}

// classifierFor 取这一种分类用的分类器；没有时给出原因。
func (a Availability) classifierFor(topics bool) (Classifier, string) {
	if !topics || a.Classifier == nil {
		return a.Classifier, a.Reason
	}
	return a.Topics, "no topics classifier"
}

func (s *Service) run(
	ctx context.Context, trigger string, principal domain.Principal, pass screenPass, pendingBlocksPerContext int, deadline time.Time,
) Outcome {
	pending := pass.pending
	started := time.Now()
	outcome := Outcome{Outcome: OutcomeOK}
	event := store.PrivacyClassificationEvent{At: s.options.Now(), Trigger: trigger, Principal: eventPrincipal(principal), Outcome: OutcomeOK}
	defer func() {
		if event.Contexts > 0 || event.Outcome != OutcomeOK {
			s.record(event, started)
		}
	}()
	finish := func(kind string) Outcome {
		outcome.Outcome, event.Outcome = kind, kind
		return outcome
	}

	contexts, err := pending(ctx)
	if err != nil {
		event.Error = "store"
		return finish(OutcomeFailed)
	}
	if len(contexts) > s.options.MaxContexts {
		contexts = contexts[:s.options.MaxContexts]
	}
	if len(contexts) == 0 {
		return outcome
	}
	outcome.Contexts, event.Contexts = len(contexts), len(contexts)

	available := s.resolve(ctx)
	classifier, reason := available.classifierFor(pass.topics)
	if classifier == nil {
		event.Error = reason
		outcome.Remaining = len(contexts)
		return finish(OutcomeUnavailable)
	}
	event.Classifier = classifier.Identifier()
	reader := domain.OnDevice(localPrincipalName)
	if available.PrincipalName != "" {
		// 云端模型：用户必须已授权它处理数据。授权查不到按未授权处理。
		if authorized, err := s.observations.IsCloudEngineAuthorized(ctx, available.PrincipalName); err != nil || !authorized {
			outcome.Remaining = len(contexts)
			return finish(OutcomeUnauthorized)
		}
		reader = domain.CloudEngine(available.PrincipalName)
	}

	// 去重：正在被别的请求分类的上下文，等它；其余的由这次请求做。
	counter := &counter{}
	var waits []*classificationTask
	var mine []int64
	var task *classificationTask
	s.mu.Lock()
	for _, id := range contexts {
		if existing := s.inFlight[screenKey{id, pass.topics}]; existing != nil {
			waits = append(waits, existing)
		} else {
			mine = append(mine, id)
		}
	}
	outcome.Joined, event.Joined = len(waits), len(waits)
	if len(mine) > 0 {
		options := s.options
		if pendingBlocksPerContext > 0 {
			options.MaxPendingBlocksPerContext = max(1, min(pendingBlocksPerContext, options.MaxPendingBlocksPerContext))
		}
		if pass.topics {
			options.BlocksPerBatch = options.TopicBlocksPerBatch
		}
		if strings.HasPrefix(trigger, "memory-agent") {
			options.WarmCacheFirst = true
		}
		taskCtx, cancel := context.WithCancel(context.Background())
		task = &classificationTask{done: make(chan struct{}), cancel: cancel}
		for _, id := range mine {
			s.inFlight[screenKey{id, pass.topics}] = task
		}
		s.tasks.Add(1)
		go func(task *classificationTask) {
			defer s.tasks.Done()
			defer cancel()
			s.work(taskCtx, mine, pass, reader, classifier, options, counter)
			s.mu.Lock()
			for _, id := range mine {
				if key := (screenKey{id, pass.topics}); s.inFlight[key] == task {
					delete(s.inFlight, key)
				}
			}
			s.mu.Unlock()
			close(task.done)
		}(task)
	}
	s.mu.Unlock()

	if task != nil {
		s.await(ctx, task, deadline)
	}
	for _, wait := range waits {
		s.await(ctx, wait, deadline)
	}

	totals := counter.totals()
	outcome.Requested, outcome.Classified = totals.requested, totals.classified
	event.Requested, event.Classified = totals.requested, totals.classified
	event.InputTokens, event.OutputTokens, event.CachedInputTokens = totals.inputTokens, totals.outputTokens, totals.cachedInputTokens
	event.Error = totals.firstError
	// 以数据库为准：结束时仍未分类的上下文不交付。
	remaining, err := pending(ctx)
	if err != nil {
		remaining = contexts
	}
	requested := map[int64]bool{}
	for _, id := range contexts {
		requested[id] = true
	}
	left := map[int64]bool{}
	for _, id := range remaining {
		if requested[id] {
			left[id] = true
		}
	}
	outcome.Remaining = len(left)
	// 分好了一部分（例如一个上下文的待分类块超过单次上限）记为 partial，而不是 failed。
	result := OutcomeFailed
	switch {
	case outcome.Remaining == 0:
		result = OutcomeOK
	case outcome.Remaining < len(contexts) || totals.classified > 0:
		result = OutcomePartial
	}
	if result != OutcomeOK {
		s.logger.Info("privacy classification left contexts unclassified",
			"outcome", result, "remaining", outcome.Remaining, "contexts", len(contexts), "trigger", triggerGroup(trigger))
	}
	return finish(result)
}

// localPrincipalName 是本机分类器读取未分类内容时的主体名（本机主体不需要授权，名称只用于区分）。
const localPrincipalName = "privacy-classifier"

// triggerGroup 是日志里的触发来源：`downstream:<工具名>` 只留前缀。
func triggerGroup(trigger string) string {
	if before, _, found := strings.Cut(trigger, ":"); found {
		return before
	}
	return trigger
}

// await 最多等到 deadline；到时或 ctx 取消时不再等（被等的分类继续，结果之后照常写回，但这次请求不交付它们）。
func (s *Service) await(ctx context.Context, task *classificationTask, deadline time.Time) {
	timer := time.NewTimer(time.Until(deadline))
	defer timer.Stop()
	select {
	case <-task.done:
	case <-timer.C:
	case <-ctx.Done():
	}
}

func (s *Service) record(event store.PrivacyClassificationEvent, started time.Time) {
	event.LatencyMilliseconds = int(time.Since(started).Milliseconds())
	// 不用请求的上下文：请求被取消也要留下记录。
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if err := s.observations.RecordPrivacyClassificationEvent(ctx, event); err != nil {
		s.logger.Warn("privacy classification event not recorded", "outcome", event.Outcome)
	}
}

// work 读出窗口、组批、并发分类、写回。超时或失败的批次不写入（条目保持未分类）。
// 对应 PrivacyClassificationService.work。
func (s *Service) work(
	ctx context.Context, contexts []int64, pass screenPass, reader domain.Principal,
	classifier Classifier, options ServiceOptions, counter *counter,
) {
	segments := newSegmenter()
	var windows []Window
	for _, id := range contexts {
		if ctx.Err() != nil {
			return
		}
		window, err := s.observations.PrivacyClassificationWindow(
			ctx, reader, id, options.MaxPendingBlocksPerContext, options.ContextBlocksPerWindow, pass.restriction)
		if err != nil || window == nil {
			continue
		}
		expanded := segments.expand(*window, segmentBudgetFactor*options.MaxPendingBlocksPerContext)
		windows = append(windows, expanded)
		counter.request(window.PendingCount())
	}
	batches := Pack(windows, options.WindowsPerBatch, options.BlocksPerBatch)
	basis := domain.BasisModel(classifier.Identifier())
	classifyBatches(ctx, batches, classifier, options, counter, func(batch Batch, result Result) (int, error) {
		answered, merged := segments.collect(batch, result)
		if pass.topics {
			return applyTopics(ctx, s.observations, merged, answered)
		}
		applied, err := Apply(ctx, s.observations, merged, answered, basis)
		return applied.Blocks + applied.Fields, err
	})
}

// classifyBatches 并发分类各批，成功的交给 write 写回（返回写入的条目数）。超时或失败的批次不写入。
func classifyBatches(
	ctx context.Context, batches []Batch, classifier Classifier, options ServiceOptions, counter *counter,
	write func(Batch, Result) (int, error),
) {
	// 输出格式不对（个数不符、解析不了）时，把这一批对半拆开各重试一次：真实数据上 Sonnet 偶尔数错，
	// 批次越小越不容易错。只重试一层，不无限拆分；仍然失败的保持未分类。
	var classifyBatch func(batch Batch, retrySplit bool)
	classifyBatch = func(batch Batch, retrySplit bool) {
		result, err := classifyWithTimeout(ctx, options.BatchTimeout, classifier, batch)
		if err == nil {
			// 取消之后不写：那些内容仍未分类，之后再做。
			err = ctx.Err()
		}
		if err == nil {
			var written int
			if written, err = write(batch, result); err == nil {
				counter.add(written, result.Usage)
				return
			}
			counter.fail(failureName(err))
			return
		}
		var classification *Error
		if errors.As(err, &classification) && retrySplit && len(batch.Windows) == 1 &&
			(classification.Kind == KindLengthMismatch || classification.Kind == KindUnparseable) {
			window := batch.Windows[0]
			half := (len(window.PendingBlockIDs()) + 1) / 2
			var parts []Window
			if half >= 4 {
				parts = Split(window, half)
			}
			if len(parts) <= 1 {
				counter.fail(string(classification.Kind))
				return
			}
			counter.retried()
			for _, part := range parts {
				classifyBatch(Batch{Windows: []Window{part}}, false)
			}
			return
		}
		counter.fail(failureName(err))
	}

	first := 0
	if options.WarmCacheFirst && len(batches) > 1 {
		classifyBatch(batches[0], true)
		first = 1
	}
	queue := make(chan Batch)
	var workers sync.WaitGroup
	for range max(1, options.Concurrency) {
		workers.Add(1)
		go func() {
			defer workers.Done()
			for batch := range queue {
				classifyBatch(batch, true)
			}
		}()
	}
	for _, batch := range batches[first:] {
		queue <- batch
	}
	close(queue)
	workers.Wait()
}

// failureName 是记进事件的失败种类：分类错误的种类；取消；其余只有错误的类型名。
func failureName(err error) string {
	if errors.Is(err, context.Canceled) || errors.Is(err, context.DeadlineExceeded) {
		return "cancelled"
	}
	return errorKindName(err)
}

// MARK: 派生数据

// ClassifyDerived 分类下游即将交付的派生数据（记忆、活动、笔记），包括从 Markdown 导入、还没有分类的旧记忆。
// 与感知数据同一套规则：授权、去重、失败不交付、记录。
func (s *Service) ClassifyDerived(ctx context.Context, targets []DerivedTarget, trigger string, principal domain.Principal) Outcome {
	deadline := time.Now().Add(s.options.RequestTimeout)
	outcome := s.runDerived(ctx, targets, trigger, principal, false, deadline)
	if s.derived == nil || !principal.IsDownstream() {
		return outcome
	}
	return outcome.and(s.runDerived(ctx, targets, trigger, principal, true, deadline))
}

// runDerived 是对这些派生数据的一种分类：定级，或判定类别（活动与每天的笔记）。
func (s *Service) runDerived(ctx context.Context, targets []DerivedTarget, trigger string, principal domain.Principal, topics bool, deadline time.Time) Outcome {
	pending, work, suffix := func(targets []DerivedTarget) ([]DerivedItem, error) {
		return s.derived.UnclassifiedDerived(ctx, targets)
	}, s.workDerived, ""
	if topics {
		pending, work, suffix = func(targets []DerivedTarget) ([]DerivedItem, error) {
			return s.derived.DerivedMissingTopics(ctx, principal, targets)
		}, s.workDerivedTopics, "#topics"
	}
	started := time.Now()
	outcome := Outcome{Outcome: OutcomeOK}
	event := store.PrivacyClassificationEvent{At: s.options.Now(), Trigger: trigger, Principal: eventPrincipal(principal), Outcome: OutcomeOK}
	defer func() {
		if event.Requested > 0 || event.Outcome != OutcomeOK {
			s.record(event, started)
		}
	}()
	finish := func(kind string) Outcome {
		outcome.Outcome, event.Outcome = kind, kind
		return outcome
	}
	if s.derived == nil {
		if len(targets) == 0 {
			return outcome
		}
		event.Error = "store"
		return finish(OutcomeFailed)
	}
	items, err := pending(targets)
	if err != nil || len(items) == 0 {
		return outcome
	}
	groups := map[string]bool{}
	for _, item := range items {
		groups[item.Context] = true
	}
	outcome.Requested, event.Requested = len(items), len(items)
	outcome.Contexts, event.Contexts = len(groups), len(groups)

	available := s.resolve(ctx)
	classifier, reason := available.classifierFor(topics)
	if classifier == nil {
		event.Error = reason
		outcome.Remaining = len(items)
		return finish(OutcomeUnavailable)
	}
	event.Classifier = classifier.Identifier()
	if available.PrincipalName != "" {
		if authorized, err := s.observations.IsCloudEngineAuthorized(ctx, available.PrincipalName); err != nil || !authorized {
			outcome.Remaining = len(items)
			return finish(OutcomeUnauthorized)
		}
	}

	counter := &counter{}
	var waits []*classificationTask
	var mine []DerivedItem
	var task *classificationTask
	s.mu.Lock()
	for _, item := range items {
		if existing := s.derivedInFlight[item.Target.Key()+suffix]; existing != nil {
			waits = append(waits, existing)
		} else {
			mine = append(mine, item)
		}
	}
	outcome.Joined, event.Joined = len(items)-len(mine), len(items)-len(mine)
	if len(mine) > 0 {
		taskCtx, cancel := context.WithCancel(context.Background())
		task = &classificationTask{done: make(chan struct{}), cancel: cancel}
		for _, item := range mine {
			s.derivedInFlight[item.Target.Key()+suffix] = task
		}
		options := s.options
		if topics {
			options.BlocksPerBatch = options.TopicBlocksPerBatch
		}
		s.tasks.Add(1)
		go func(task *classificationTask) {
			defer s.tasks.Done()
			defer cancel()
			work(taskCtx, mine, classifier, options, counter)
			s.mu.Lock()
			for _, item := range mine {
				if s.derivedInFlight[item.Target.Key()+suffix] == task {
					delete(s.derivedInFlight, item.Target.Key()+suffix)
				}
			}
			s.mu.Unlock()
			close(task.done)
		}(task)
	}
	s.mu.Unlock()

	if task != nil {
		s.await(ctx, task, deadline)
	}
	for _, wait := range waits {
		s.await(ctx, wait, deadline)
	}

	totals := counter.totals()
	outcome.Classified, event.Classified = totals.classified, totals.classified
	event.InputTokens, event.OutputTokens, event.CachedInputTokens = totals.inputTokens, totals.outputTokens, totals.cachedInputTokens
	event.Error = totals.firstError
	remaining := len(items)
	itemTargets := make([]DerivedTarget, len(items))
	for i, item := range items {
		itemTargets[i] = item.Target
	}
	if left, err := pending(itemTargets); err == nil {
		remaining = len(left)
	}
	outcome.Remaining = remaining
	switch {
	case remaining == 0:
		return finish(OutcomeOK)
	case remaining < len(items):
		return finish(OutcomePartial)
	default:
		return finish(OutcomeFailed)
	}
}

// workDerived：派生数据按所在位置分组，每组当成一个"窗口"交给同一个分类器（按顺序输出，同一份标准）。
// 编号是这一批里的局部编号，不是数据库里的标识。对应 PrivacyClassificationService.workDerived。
func (s *Service) workDerived(ctx context.Context, items []DerivedItem, classifier Classifier, options ServiceOptions, counter *counter) {
	targets := map[int64]DerivedTarget{}
	next := int64(1)
	windows := derivedWindows(items, func(item DerivedItem) []Block {
		targets[next] = item.Target
		next++
		return []Block{{ID: next - 1, Kind: "derived", Text: item.Text, Pending: true}}
	})
	basis := domain.BasisModel(classifier.Identifier())
	segments := newSegmenter()
	for index := range windows {
		windows[index] = segments.expand(windows[index], math.MaxInt)
	}
	for _, batch := range Pack(windows, options.WindowsPerBatch, options.BlocksPerBatch) {
		if ctx.Err() != nil {
			return
		}
		result, err := classifyWithTimeout(ctx, options.BatchTimeout, classifier, batch)
		if err == nil {
			err = ctx.Err()
		}
		if err != nil {
			counter.fail(failureName(err))
			continue
		}
		levels := map[DerivedTarget]domain.PrivacyLevel{}
		_, complete := segments.collect(batch, result)
		for target, level := range complete.Levels {
			if derived, ok := targets[target.ID]; ok && target.Kind == TargetBlock {
				levels[derived] = level
			}
		}
		written, err := s.derived.ApplyDerivedClassification(ctx, levels, basis)
		if err != nil {
			counter.fail(failureName(err))
			continue
		}
		counter.add(written, result.Usage)
	}
}

// derivedWindows 把派生数据按所在的位置分组，每组一个窗口；blocks 给出一条数据的各个待评条目。
func derivedWindows(items []DerivedItem, blocks func(DerivedItem) []Block) []Window {
	grouped := map[string][]DerivedItem{}
	var contexts []string
	for _, item := range items {
		if _, seen := grouped[item.Context]; !seen {
			contexts = append(contexts, item.Context)
		}
		grouped[item.Context] = append(grouped[item.Context], item)
	}
	sort.Strings(contexts)
	var windows []Window
	for offset, context := range contexts {
		var all []Block
		for _, item := range grouped[context] {
			all = append(all, blocks(item)...)
		}
		title := context
		windows = append(windows, Window{
			ContextID: -int64(offset + 1), ObservationID: "", AppName: store.Str(derivedWindowAppName), WindowTitle: &title,
			NeedsApp: false, NeedsTitle: false, ContentBelongsToApp: true, Blocks: all,
		})
	}
	return windows
}

// workDerivedTopics 判定活动与每天的笔记涉及的类别：标题与每一句各是一个待评条目，同一天的放进同一个窗口。
// 一条数据的全部条目都有结果之后才写回；缺任何一个都保持未判定。
func (s *Service) workDerivedTopics(ctx context.Context, items []DerivedItem, classifier Classifier, options ServiceOptions, counter *counter) {
	type progress struct {
		item      DerivedItem
		topics    []domain.Topics
		remaining int
	}
	type place struct {
		of    *progress
		index int
	}
	places := map[int64]place{}
	next := int64(1)
	var blank []*progress
	windows := derivedWindows(items, func(item DerivedItem) []Block {
		texts := append([]string{item.Title}, item.Sentences...)
		state := &progress{item: item, topics: make([]domain.Topics, len(texts))}
		var blocks []Block
		for index, text := range texts {
			// 没有文字的（笔记没有标题、只有空白的一段）不涉及任何类别。
			if strings.TrimSpace(text) == "" {
				continue
			}
			places[next] = place{state, index}
			blocks = append(blocks, Block{ID: next, Kind: "derived", Text: text, Pending: true})
			state.remaining++
			next++
		}
		if state.remaining == 0 {
			blank = append(blank, state)
		}
		return blocks
	})
	write := func(state *progress) (int, error) {
		written, err := s.derived.ApplyDerivedTopics(ctx, state.item, state.topics)
		if written {
			return 1, err
		}
		return 0, err
	}
	for _, state := range blank {
		if _, err := write(state); err != nil {
			counter.fail(failureName(err))
		}
	}
	segments := newSegmenter()
	for index := range windows {
		windows[index] = segments.expand(windows[index], math.MaxInt)
	}
	windows = slices.DeleteFunc(windows, func(w Window) bool { return w.PendingCount() == 0 })
	var mu sync.Mutex
	classifyBatches(ctx, Pack(windows, options.WindowsPerBatch, options.BlocksPerBatch), classifier, options, counter, func(batch Batch, result Result) (int, error) {
		_, merged := segments.collect(batch, result)
		var complete []*progress
		mu.Lock()
		for target, topics := range merged.Topics {
			at, ok := places[target.ID]
			if !ok || target.Kind != TargetBlock {
				continue
			}
			delete(places, target.ID)
			at.of.topics[at.index] = topics
			if at.of.remaining--; at.of.remaining == 0 {
				complete = append(complete, at.of)
			}
		}
		mu.Unlock()
		total := 0
		for _, state := range complete {
			written, err := write(state)
			if err != nil {
				return total, err
			}
			total += written
		}
		return total, nil
	})
}

// counter 汇总一次请求里各批次的数量。并发安全。
type counter struct {
	mu                                                                  sync.Mutex
	requested, classified, inputTokens, outputTokens, cachedInputTokens int
	firstError                                                          string
	// 因格式错误拆开重试的批次数（只用于统计）。
	retries int
}

type counterTotals struct {
	requested, classified, inputTokens, outputTokens, cachedInputTokens int
	firstError                                                          string
}

func (c *counter) request(n int) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.requested += n
}

func (c *counter) add(classified int, usage *llm.Usage) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.classified += classified
	if usage != nil {
		c.inputTokens += usage.InputTokens
		c.outputTokens += usage.OutputTokens
		c.cachedInputTokens += usage.CachedInputTokens
	}
}

func (c *counter) fail(kind string) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.firstError == "" {
		c.firstError = kind
	}
}

func (c *counter) retried() {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.retries++
}

func (c *counter) totals() counterTotals {
	c.mu.Lock()
	defer c.mu.Unlock()
	return counterTotals{c.requested, c.classified, c.inputTokens, c.outputTokens, c.cachedInputTokens, c.firstError}
}
