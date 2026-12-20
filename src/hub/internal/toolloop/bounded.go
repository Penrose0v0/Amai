package toolloop

import (
	"context"
	"sync"
	"time"
)

// 有界调用。对应 Sources/AmaiAgent/BoundedCall.swift。

type boundedKind int

const (
	boundedValue boundedKind = iota
	boundedThrew
	boundedTimedOut
	boundedCancelled
)

type boundedOutcome[V any] struct {
	kind  boundedKind
	value V
	err   error
}

// boundedCall 给一次调用加上时限与取消，并且**不等它配合**。
//
// 超时、调用方的 ctx 被取消或有人调用 cancel() 时，outcome() 立刻返回，同时取消交给被包住的调用的 ctx；
// 如果那个调用不响应取消，它会在后台继续跑到自己结束，结果被丢弃（settled 可以再等它一小会儿）。
// 被包住的调用在自己的 goroutine 里运行：它结束，这个 goroutine 才结束。
type boundedCall[V any] struct {
	timeout   time.Duration
	operation func(context.Context) (V, error)

	mu       sync.Mutex
	resolved bool
	result   boundedOutcome[V]
	// 第一个结局到达时关闭。
	done chan struct{}
	// 被包住的调用自己的结局（返回值或错误），不管它是不是第一个到达的。
	settledOutcome boundedOutcome[V]
	// 被包住的调用返回时关闭。
	settledDone chan struct{}
}

func newBoundedCall[V any](timeout time.Duration, operation func(context.Context) (V, error)) *boundedCall[V] {
	return &boundedCall[V]{timeout: timeout, operation: operation, done: make(chan struct{}), settledDone: make(chan struct{})}
}

// resolve：第一个到达的结局生效，其余的被丢弃。
func (c *boundedCall[V]) resolve(outcome boundedOutcome[V]) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.resolved {
		return
	}
	c.resolved = true
	c.result = outcome
	close(c.done)
}

// OperationPanic 是被包住的调用（工具的处理函数、模型的流）panic 时记下的错误。只有这个类型名进入运行记录，
// panic 的值可能带有内容，不保留。Hub 不因单个调用崩溃。
type OperationPanic struct{}

func (OperationPanic) Error() string { return "agent: operation panicked" }

func (c *boundedCall[V]) run(ctx context.Context) (result boundedOutcome[V]) {
	defer func() {
		if recover() != nil {
			result = boundedOutcome[V]{kind: boundedThrew, err: OperationPanic{}}
		}
	}()
	value, err := c.operation(ctx)
	if err != nil {
		return boundedOutcome[V]{kind: boundedThrew, err: err}
	}
	return boundedOutcome[V]{kind: boundedValue, value: value}
}

// cancel 从外部取消。可以在 outcome() 之前、之中或之后调用。
func (c *boundedCall[V]) cancel() {
	c.resolve(boundedOutcome[V]{kind: boundedCancelled})
}

// outcome 运行并等待结局。只应调用一次。ctx 的取消等同于 cancel()；ctx 里的值传给被包住的调用。
func (c *boundedCall[V]) outcome(ctx context.Context) boundedOutcome[V] {
	// 被包住的调用只在结局定下来之后才被取消（不直接继承 ctx 的取消）：否则 ctx 取消时，"调用自己因取消而返回错误"
	// 与"这里看到 ctx 取消"谁先到是不确定的，结局会在 cancelled 与 threw 之间摇摆。
	workCtx, cancelWork := context.WithCancel(context.WithoutCancel(ctx))
	go func() {
		result := c.run(workCtx)
		c.resolve(result)
		c.mu.Lock()
		c.settledOutcome = result
		c.mu.Unlock()
		close(c.settledDone)
	}()
	timer := time.NewTimer(c.timeout)
	select {
	case <-c.done:
	case <-timer.C:
		c.resolve(boundedOutcome[V]{kind: boundedTimedOut})
	case <-ctx.Done():
		c.resolve(boundedOutcome[V]{kind: boundedCancelled})
	}
	// 无论谁先到，都不再需要另外两方。对已经结束的调用取消是空操作。
	timer.Stop()
	cancelWork()
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.result
}

// settled：超时或取消之后，再等被包住的调用自己结束，最多等 limit。返回它的真实结局；到时仍没结束时返回 false。
//
// 写入类工具用它：超时被报告之后写入可能仍会提交，宿主等它一小会儿，按真实结果记录，而不是记成"超时"。
func (c *boundedCall[V]) settled(limit time.Duration) (boundedOutcome[V], bool) {
	timer := time.NewTimer(limit)
	defer timer.Stop()
	select {
	case <-c.settledDone:
		c.mu.Lock()
		defer c.mu.Unlock()
		return c.settledOutcome, true
	case <-timer.C:
		return boundedOutcome[V]{}, false
	}
}
