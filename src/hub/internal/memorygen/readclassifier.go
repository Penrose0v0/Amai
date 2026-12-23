package memorygen

import (
	"context"
	"sync"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/privacy"
)

// ReadClassification 是记忆生成 Agent 读到的感知数据怎样分类（ADR-0015，2026-11-28 收窄的范围）。
// 由调用方注入（Hub 里是 internal/privacy 的分类服务）；这一层不依赖具体的分类器。
// 对应 ReadClassification（RunReadClassifier.swift:7-17）。
//
// 两个函数都只处理传入的那些数据里**还没有等级**的部分，已分类的不重复分类——这由分类服务按数据库核对，不靠这里记住。
// 函数返回即表示这一批处理完（成功与否由分类服务自己记录）。
type ReadClassification struct {
	// 检索命中、被读取的感知数据（`o:…`）。
	Observations func(ctx context.Context, ids []string)
	// 概览里给出的摘录（`b:…`）。
	Blocks func(ctx context.Context, ids []int64)
}

// ReadClassifyingService 是读后分类用到的那部分分类服务（接口隔离：只要这两个方法）。
// internal/privacy 的 *Service 满足它。
type ReadClassifyingService interface {
	ClassifyObservations(ctx context.Context, ids []string, trigger string, principal domain.Principal, pendingBlocksPerContext int) privacy.Outcome
	ClassifyBlocks(ctx context.Context, ids []int64, trigger string, principal domain.Principal) privacy.Outcome
}

var _ ReadClassifyingService = (*privacy.Service)(nil)

// 分类请求的触发来源，写进分类记录（AppModel.swift:436-439）。
const (
	readClassificationObservationTrigger = "memory-agent:read"
	readClassificationBlockTrigger       = "memory-agent:overview"
)

// ReadClassificationFromService 把分类服务接成 ReadClassification。对应 AppModel.swift:434-440：
// 感知数据按 "memory-agent:read"、摘录按 "memory-agent:overview" 发出；主体为空（Swift 传 nil），
// 每个上下文的块数上限用服务的默认值（Swift 的 pendingBlocksPerContext 为 nil；Go 里不大于零即默认）。
// 分类器是否可用由调用方在每次运行前判断，不可用时不注入（模型改用 classify_content 定级）。
func ReadClassificationFromService(service ReadClassifyingService) ReadClassification {
	return ReadClassification{
		Observations: func(ctx context.Context, ids []string) {
			service.ClassifyObservations(ctx, ids, readClassificationObservationTrigger, domain.Principal{}, 0)
		},
		Blocks: func(ctx context.Context, ids []int64) {
			service.ClassifyBlocks(ctx, ids, readClassificationBlockTrigger, domain.Principal{})
		},
	}
}

// RunReadClassifier 是一次运行里读到的未分类数据的分类队列。对应 RunReadClassifier（RunReadClassifier.swift:27-78）。
//
//   - 只排入工具**实际返回给模型**的数据：检索结果里列出的条目、get_observation 读的那一条、概览里的摘录。
//   - 不阻塞读取：分类只决定下游能不能看到，以及派生数据的等级下限。
//   - 合并后串行发出：同一时间只有一个分类请求，排队期间读到的数据并进下一次。
//   - 运行结束时 Drain 等队列清空（有上限）。
//
// 可以并发使用。
type RunReadClassifier struct {
	classification ReadClassification
	// 分类请求用的 context：不随单次工具调用或运行的取消而取消（Swift 的 worker 是不继承取消的 Task）；
	// 它被取消（Hub 关停）之后，排队的数据不再发出。
	ctx context.Context

	mu                 sync.Mutex
	queuedObservations []string
	queuedBlocks       []int64
	seenObservations   map[string]struct{}
	seenBlocks         map[int64]struct{}
	// 非 nil 表示 worker 在运行；worker 结束时关闭。
	working  chan struct{}
	requests int
}

// NewRunReadClassifier 创建队列。ctx 是分类请求的生命周期（通常是 Hub 的生命周期，不是这次运行的）。
func NewRunReadClassifier(ctx context.Context, classification ReadClassification) *RunReadClassifier {
	return &RunReadClassifier{
		classification:   classification,
		ctx:              ctx,
		seenObservations: make(map[string]struct{}),
		seenBlocks:       make(map[int64]struct{}),
	}
}

// Requests 是这次运行发出的分类请求次数（合并后的批次）。
func (c *RunReadClassifier) Requests() int {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.requests
}

// NoteRead 排入工具刚返回给模型的感知数据与内容块；已经排过的不重复。不等分类完成。
func (c *RunReadClassifier) NoteRead(observations []string, blocks []int64) {
	c.mu.Lock()
	defer c.mu.Unlock()
	for _, id := range observations {
		if _, seen := c.seenObservations[id]; !seen {
			c.seenObservations[id] = struct{}{}
			c.queuedObservations = append(c.queuedObservations, id)
		}
	}
	for _, id := range blocks {
		if _, seen := c.seenBlocks[id]; !seen {
			c.seenBlocks[id] = struct{}{}
			c.queuedBlocks = append(c.queuedBlocks, id)
		}
	}
	if c.working != nil || (len(c.queuedObservations) == 0 && len(c.queuedBlocks) == 0) {
		return
	}
	done := make(chan struct{})
	c.working = done
	go c.work(done)
}

func (c *RunReadClassifier) take() (observations []string, blocks []int64, ok bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if len(c.queuedObservations) == 0 && len(c.queuedBlocks) == 0 {
		c.working = nil
		return nil, nil, false
	}
	observations, blocks = c.queuedObservations, c.queuedBlocks
	c.queuedObservations, c.queuedBlocks = nil, nil
	return observations, blocks, true
}

func (c *RunReadClassifier) work(done chan struct{}) {
	defer close(done)
	for {
		observations, blocks, ok := c.take()
		if !ok {
			return
		}
		if c.ctx.Err() != nil {
			continue
		}
		c.mu.Lock()
		c.requests++
		c.mu.Unlock()
		if len(observations) > 0 && c.classification.Observations != nil {
			c.classification.Observations(c.ctx, observations)
		}
		if len(blocks) > 0 && c.classification.Blocks != nil {
			c.classification.Blocks(c.ctx, blocks)
		}
	}
}

// Drain 等排队的分类做完，最多 timeout；到时不再等（进行中的请求继续，结果之后照常写回）。
func (c *RunReadClassifier) Drain(timeout time.Duration) {
	c.mu.Lock()
	working := c.working
	c.mu.Unlock()
	if working == nil {
		return
	}
	timer := time.NewTimer(timeout)
	defer timer.Stop()
	select {
	case <-working:
	case <-timer.C:
	}
}
