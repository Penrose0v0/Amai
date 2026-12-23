//go:build amai_testcontrol

package testcontrol

import (
	"context"
	"errors"
	"slices"
	"sync"
	"time"

	"connectrpc.com/connect"

	amaiv1 "github.com/Penrose0v0/Amai/src/hub/gen/amai/v1"
	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/privacy"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
	tcv1 "github.com/Penrose0v0/Amai/src/hub/internal/testcontrol/gen/amai/v1"
)

// 隐私分类的测试入口：E11 的批处理驱动与分类器的解析。与进程内驱动（InProcessSUT.classification / drainClassificationQueue）对应：
//
//	进程内驱动                                                   这里
//	MemoryEngineClassifierFactory.make(claudeCode, <模型>)        privacy.MakeClassifier(EngineClaudeCode, <模型>)：同一个记忆模型的分类器，按顺序输出，经外发闸门
//	PrivacyClassificationWorker.runOnce（E11 的评测设置）          drainOnce：同样的取数、复用、组批、写回与退避（internal/privacy 的 Pack / Apply）
//	反复 runOnce 到没有可做的为止                                 DrainClassificationQueue
//
// Swift 的后台批处理（PrivacyClassificationWorker）从 2026-11-27 起不在 App 里运行，Hub 也没有移植它的循环（privacy/apply.go 的说明）；
// 这里是它在测试构建里的对应物，只有评测用。分类器本身与 App 的按需分类是同一个。

// EnvClassifier 选择测试构建里分类用的分类器。取值 "scripted" 时用 ScriptedClassifier（不调用模型）；不设置时按请求的模型。
const EnvClassifier = "AMAI_HUB_TEST_CLASSIFIER"

// ScriptedClassifier 是确定的假分类器：内容块 L1、应用 L0、窗口标题 L1。Swift 一侧的测试用同样的规则。
type ScriptedClassifier struct{}

// ScriptedClassifierIdentifier 是它的标识（写进分类依据）。
const ScriptedClassifierIdentifier = "test:scripted-classifier"

func (ScriptedClassifier) Identifier() string { return ScriptedClassifierIdentifier }

func (ScriptedClassifier) Classify(ctx context.Context, batch privacy.Batch) (privacy.Result, error) {
	if err := ctx.Err(); err != nil {
		return privacy.Result{}, err
	}
	result := privacy.Result{Levels: map[privacy.Target]domain.PrivacyLevel{}, Reasons: map[privacy.Target]privacy.Reason{}}
	for target := range batch.Targets() {
		level := domain.PrivacyLevel(1)
		if target.Kind == privacy.TargetApp {
			level = 0
		}
		result.Levels[target] = level
	}
	return result, nil
}

// ScriptedTopics 是与 ScriptedClassifier 配套的类别分类器：全部是 work（在助手的默认授权之内）。
type ScriptedTopics struct{}

func (ScriptedTopics) Identifier() string { return ScriptedClassifierIdentifier }

func (ScriptedTopics) Classify(ctx context.Context, batch privacy.Batch) (privacy.Result, error) {
	if err := ctx.Err(); err != nil {
		return privacy.Result{}, err
	}
	result := privacy.Result{Topics: map[privacy.Target]domain.Topics{}}
	for target := range batch.Targets() {
		result.Topics[target] = domain.TopicsOf("work")
	}
	return result, nil
}

// classifierAvailability 是这个模型的分类器（测试构建选了假分类器时是它）。
func (s *service) classifierAvailability(model string) privacy.Availability {
	if s.fakes.classifier {
		return privacy.Available(ScriptedClassifier{}, "").WithTopics(ScriptedTopics{})
	}
	return privacy.MakeClassifier(
		privacy.EngineConfiguration{Mode: privacy.EngineClaudeCode, ClaudeCodeModel: model},
		// 子进程的工作目录在系统临时目录里（不在 Hub 的数据目录里：不计入数据目录的字节与泄漏扫描）。
		privacy.FactoryContext{},
	)
}

func (s *service) DescribeClassifier(
	ctx context.Context, req *connect.Request[tcv1.DescribeClassifierRequest],
) (*connect.Response[tcv1.DescribeClassifierResponse], error) {
	if err := requireOwner(ctx); err != nil {
		return nil, err
	}
	availability := s.classifierAvailability(req.Msg.GetClassifierModel())
	out := &tcv1.DescribeClassifierResponse{Available: availability.Classifier != nil, PrincipalName: availability.PrincipalName, Reason: availability.Reason}
	if availability.Classifier != nil {
		out.Classifier = availability.Classifier.Identifier()
	}
	return connect.NewResponse(out), nil
}

// drainOptions 是评测用的批处理设置：PrivacyClassifierEvaluation.Configuration().worker（立即重试、失败 3 次后停在长间隔、
// 单批 300 秒），其余是 PrivacyClassificationWorker.Options 的缺省值（一批一个窗口、40 个待分类块、8 个上下文块、一轮 5 批）。
// 占空比为 1：不节流。
type drainOptions struct {
	windowsPerBatch, blocksPerBatch, contextBlocksPerWindow, maxBatchesPerRun int
	batchTimeout                                                              time.Duration
	retry                                                                     privacy.RetryPolicy
}

func benchDrainOptions() drainOptions {
	return drainOptions{
		windowsPerBatch: 1, blocksPerBatch: 40, contextBlocksPerWindow: 8, maxBatchesPerRun: 5,
		batchTimeout: 300 * time.Second,
		retry:        privacy.RetryPolicy{MaxAttempts: 3, RetryDelay: 0, MaxRetryDelay: 0, ParkedRetryDelay: 365 * 24 * time.Hour},
	}
}

// drainReport 是一轮的结果（PrivacyClassificationWorker.RunReport 里评测用到的几项）。
type drainReport struct {
	batches, reused int
}

// countingClassifier 记下分类器被调用了几批、失败几批（InProcessSUT.CountingClassifier）。
type countingClassifier struct {
	privacy.Classifier
	mu            sync.Mutex
	calls, failed int
}

func (c *countingClassifier) Classify(ctx context.Context, batch privacy.Batch) (privacy.Result, error) {
	result, err := c.Classifier.Classify(ctx, batch)
	c.mu.Lock()
	c.calls++
	if err != nil {
		c.failed++
	}
	c.mu.Unlock()
	return result, err
}

func (c *countingClassifier) counts() (calls, failed int) {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.calls, c.failed
}

// classifyBounded 在时限内调用分类器；到时取消并按超时失败。对应 PrivacyClassificationWorker.withTimeout。
func classifyBounded(ctx context.Context, timeout time.Duration, classifier privacy.Classifier, batch privacy.Batch) (privacy.Result, error) {
	bounded, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	type outcome struct {
		result privacy.Result
		err    error
	}
	done := make(chan outcome, 1)
	go func() {
		result, err := classifier.Classify(bounded, batch)
		done <- outcome{result, err}
	}()
	select {
	case finished := <-done:
		if finished.err != nil && ctx.Err() == nil && bounded.Err() != nil {
			return privacy.Result{}, privacy.ErrTimedOut
		}
		return finished.result, finished.err
	case <-bounded.Done():
		if ctx.Err() != nil {
			return privacy.Result{}, ctx.Err()
		}
		return privacy.Result{}, privacy.ErrTimedOut
	}
}

// failureKind 是写进重试表的失败种类：分类错误的种类，其余按模型错误（与 Swift 的 `?? "model_error"` 相同）。
func failureKind(err error) string {
	var classification *privacy.Error
	if errors.As(err, &classification) {
		return string(classification.Kind)
	}
	return string(privacy.KindModel)
}

// drainOnce 做一轮。对应 PrivacyClassificationWorker.runOnce（不含节流与"是否允许做重活"的判断：评测里总是允许，占空比为 1）。
func (s *service) drainOnce(ctx context.Context, classifier privacy.Classifier, options drainOptions) (drainReport, error) {
	var report drainReport
	database := s.hub.Store
	wanted := max(1, options.windowsPerBatch) * max(1, options.maxBatchesPerRun)
	pending, err := database.PendingPrivacyContexts(ctx, time.Now(), wanted)
	if err != nil || len(pending) == 0 {
		return report, err
	}
	ids := make([]int64, len(pending))
	for i, p := range pending {
		ids[i] = p.ContextID
	}
	// 先复用：同一上下文里相同的文字、同一个应用。不调用模型。
	if report.reused, err = database.ReusePrivacyClassifications(ctx, ids); err != nil {
		return report, err
	}
	var windows []privacy.Window
	for _, id := range ids {
		window, err := database.PrivacyClassificationWindow(
			ctx, domain.Owner(), id, max(1, options.blocksPerBatch), max(0, options.contextBlocksPerWindow), store.PrivacyBlockRestriction{},
		)
		if err != nil {
			return report, err
		}
		if window != nil {
			windows = append(windows, *window)
		}
	}
	basis := domain.BasisModel(classifier.Identifier())
	recordFailure := func(contextIDs []int64, kind string) error {
		now := time.Now()
		return database.RecordPrivacyClassificationFailure(ctx, contextIDs, kind, classifier.Identifier(),
			func(attempts int) time.Time { return now.Add(options.retry.Backoff(attempts)) }, now)
	}
	for _, batch := range privacy.Pack(windows, max(1, options.windowsPerBatch), max(1, options.blocksPerBatch)) {
		if err := ctx.Err(); err != nil {
			return report, err
		}
		contextIDs := make([]int64, len(batch.Windows))
		for i, window := range batch.Windows {
			contextIDs[i] = window.ContextID
		}
		report.batches++
		result, err := classifyBounded(ctx, options.batchTimeout, classifier, batch)
		if err != nil {
			if ctx.Err() != nil {
				return report, ctx.Err()
			}
			if err := recordFailure(contextIDs, failureKind(err)); err != nil {
				return report, err
			}
			continue
		}
		applied, err := privacy.Apply(ctx, database, result, batch, basis)
		if err != nil {
			return report, err
		}
		if err := database.ClearPrivacyClassificationFailures(ctx, applied.Complete); err != nil {
			return report, err
		}
		// 漏给的条目：按失败退避，避免每一轮都拿同一批去问、又被同样漏掉。
		if len(applied.Incomplete) > 0 {
			if err := recordFailure(applied.Incomplete, "incomplete"); err != nil {
				return report, err
			}
		}
	}
	return report, nil
}

func (s *service) DrainClassificationQueue(
	ctx context.Context, req *connect.Request[tcv1.DrainClassificationQueueRequest],
) (*connect.Response[tcv1.DrainClassificationQueueResponse], error) {
	if err := requireOwner(ctx); err != nil {
		return nil, err
	}
	availability := s.classifierAvailability(req.Msg.GetClassifierModel())
	if availability.Classifier == nil {
		return nil, connect.NewError(connect.CodeFailedPrecondition, errors.New("the classifier is not available: "+availability.Reason))
	}
	counting := &countingClassifier{Classifier: availability.Classifier}
	options := benchDrainOptions()
	// 反复做到没有可做的为止（与进程内驱动相同的上限）。
	for range 10_000 {
		report, err := s.drainOnce(ctx, counting, options)
		if err != nil {
			return nil, fail(err)
		}
		if report.batches == 0 && report.reused == 0 {
			break
		}
	}
	calls, failed := counting.counts()
	return connect.NewResponse(&tcv1.DrainClassificationQueueResponse{
		Classifier: availability.Classifier.Identifier(), ClassifierCalls: int32(calls), FailedClassifierCalls: int32(failed),
	}), nil
}

func topicsFromProto(m *amaiv1.ContentTopics) (*domain.Topics, error) {
	if m == nil {
		return nil, nil
	}
	var out domain.Topics
	for _, name := range m.GetCategories() {
		topic, ok := domain.TopicOf(name)
		if !ok {
			return nil, invalid("unknown category")
		}
		out |= topic
	}
	return &out, nil
}

func (s *service) PlaceObservationTopics(
	ctx context.Context, req *connect.Request[tcv1.PlaceObservationTopicsRequest],
) (*connect.Response[tcv1.PlaceObservationTopicsResponse], error) {
	if err := requireOwner(ctx); err != nil {
		return nil, err
	}
	var err error
	found := store.ScreenTopics{ObservationID: req.Msg.GetObservationId(), Blocks: map[int64]domain.Topics{}}
	if found.App, err = topicsFromProto(req.Msg.GetApp()); err != nil {
		return nil, err
	}
	if found.Title, err = topicsFromProto(req.Msg.GetTitle()); err != nil {
		return nil, err
	}
	for _, block := range req.Msg.GetBlocks() {
		topics, err := topicsFromProto(block.GetTopics())
		if err != nil {
			return nil, err
		}
		if topics == nil {
			return nil, invalid("topics is required")
		}
		found.Blocks[block.GetBlockId()] = *topics
	}
	written, err := s.hub.Store.ApplyScreenTopics(ctx, found)
	if err != nil {
		return nil, fail(err)
	}
	return connect.NewResponse(&tcv1.PlaceObservationTopicsResponse{Written: int32(written)}), nil
}

// classifyForReaderBatch 是一次交给分类服务的条数：服务对一次请求的上下文数与等待时间都有上限。
const classifyForReaderBatch = 20

func (s *service) ClassifyForReader(
	ctx context.Context, req *connect.Request[tcv1.ClassifyForReaderRequest],
) (*connect.Response[tcv1.ClassifyForReaderResponse], error) {
	if err := requireOwner(ctx); err != nil {
		return nil, err
	}
	principal, ok := ParsePrincipal(req.Msg.GetPrincipal())
	if !ok || !principal.IsDownstream() {
		return nil, invalid("principal is not a downstream reader")
	}
	reader, err := s.readClassifier(ctx, req.Msg.GetClassifierModel())
	if err != nil {
		return nil, fail(err)
	}
	if reader == nil {
		return nil, connect.NewError(connect.CodeFailedPrecondition, errors.New("the classifier is not available"))
	}
	out := &tcv1.ClassifyForReaderResponse{}
	add := func(o privacy.Outcome) {
		out.Classified += int32(o.Classified)
		out.Remaining += int32(o.Remaining)
	}
	const trigger = "bench:reader"
	for ids := range slices.Chunk(req.Msg.GetObservationIds(), classifyForReaderBatch) {
		add(reader.service.ClassifyObservations(ctx, ids, trigger, principal, 0))
	}
	var targets []privacy.DerivedTarget
	query := store.NewActivityQuery()
	query.Limit = 5000
	activities, err := s.hub.Store.SearchActivities(ctx, domain.Owner(), query)
	if err != nil {
		return nil, fail(err)
	}
	for _, a := range activities {
		targets = append(targets, privacy.DerivedTarget{Kind: privacy.DerivedActivity, ID: a.ID})
	}
	for chunk := range slices.Chunk(targets, classifyForReaderBatch) {
		add(reader.service.ClassifyDerived(ctx, chunk, trigger, principal))
	}
	return connect.NewResponse(out), nil
}
