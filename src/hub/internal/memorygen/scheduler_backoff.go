package memorygen

import (
	"context"
	"fmt"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// 失败退避。
//
// # Swift 怎样
//
// MemoryGenerationScheduler.swift:345-370：计入失败的运行之后 backoffUntil = now + failureBackoff（30 分钟，固定，
// 不随连续失败次数增长），consecutiveFailures += 1，lastFailureKind 按 modelFailureTransient 分成
// retriesExhausted / notRetryable / incomplete（Q2，只用于日志与诊断：三种的退避完全相同）。都在内存里，进程重启就清零
// （审计 J.3 第 2 条：重启后立即重试同一段）。成功的运行清掉三者。
//
// # Go 怎样
//
// 同样的规则与时长，状态存进数据库（store.RecordGenerationFailure / GenerationBackoff / ClearGenerationBackoff），
// 进程重启后在第一次查看时恢复。种类的取法与 Swift 相同：Outcome.ModelFailureTransient 为真 → retries_exhausted，
// 为假 → not_retryable，未知 → incomplete。
//
// 数据库写不进去时退回内存（volatileBackoffUntil），这一次进程里照样退避，并记一条日志；不因此让调度失败。
//
// # 差别
//
// 持久化；以及超出步数、预算或时间、下一次会缩小范围的运行只等一个查看间隔（scheduler_batch.go），不等满 30 分钟：
// 那是这一批太大，不是引擎出了问题。其余的条件、时长与种类与 Swift 相同。

// FailureKind 是一次计入失败（进入退避）的运行是怎么失败的。只用于日志与诊断：三种情况的退避完全相同。
// 对应 MemoryGenerationScheduler.FailureKind（MemoryGenerationScheduler.swift:98-105）。
type FailureKind string

const (
	// 模型调用的瞬时失败（网络、限流、服务端错误、超时），执行器的重试已经用尽。
	FailureRetriesExhausted FailureKind = "retries_exhausted"
	// 模型调用的不可重试的失败（鉴权、参数、内容被拒等）：不改配置的话重跑也不会成功。
	FailureNotRetryable FailureKind = "not_retryable"
	// 不是模型调用失败：超出步数、预算或时间，或者模型自己结束但任务没有做完。
	FailureIncomplete FailureKind = "incomplete"
)

// failureKindOf 对应 MemoryGenerationScheduler.swift:361-365。
func failureKindOf(outcome Outcome) FailureKind {
	switch {
	case outcome.ModelFailureTransient == nil:
		return FailureIncomplete
	case *outcome.ModelFailureTransient:
		return FailureRetriesExhausted
	default:
		return FailureNotRetryable
	}
}

// loadBackoff 读出数据库里的退避状态，并据此更新状态显示（重启之后第一次查看时恢复连续失败的计数）。
func (s *Scheduler) loadBackoff(ctx context.Context) (*store.GenerationBackoff, error) {
	backoff, err := s.deps.Store.GenerationBackoff(ctx)
	if err != nil {
		return nil, err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if backoff != nil {
		until := backoff.Until
		s.status.ConsecutiveFailures = backoff.ConsecutiveFailures
		s.status.LastFailureKind = FailureKind(backoff.LastFailureKind)
		s.status.BackoffUntil = &until
	} else if s.volatileBackoffUntil == nil {
		s.status.ConsecutiveFailures = 0
		s.status.LastFailureKind = ""
		s.status.BackoffUntil = nil
	}
	return backoff, nil
}

// backingOffUntil 返回退避的结束时刻；不在退避期内时为 nil。对应 `if let until = backoffUntil, now < until`
// （MemoryGenerationScheduler.swift:307）。
func (s *Scheduler) backingOffUntil(backoff *store.GenerationBackoff, now time.Time) *time.Time {
	var until *time.Time
	if backoff != nil {
		value := backoff.Until
		until = &value
	}
	s.mu.Lock()
	if volatile := s.volatileBackoffUntil; volatile != nil && (until == nil || volatile.After(*until)) {
		value := *volatile
		until = &value
	}
	s.mu.Unlock()
	if until == nil || !now.Before(*until) {
		return nil
	}
	return until
}

// recordFailure 记下一次计入失败的运行：退避 FailureBackoff；下一次会缩小范围时只退避一个查看间隔。对应 MemoryGenerationScheduler.swift:357-369。
func (s *Scheduler) recordFailure(ctx context.Context, run Run, outcome Outcome) {
	now := s.now()
	wait := s.options.FailureBackoff
	if s.canRetrySmaller(run, outcome.Result.Status()) {
		wait = min(wait, s.options.Interval)
	}
	until := now.Add(wait)
	kind := failureKindOf(outcome)
	state, err := s.deps.Store.RecordGenerationFailure(ctx, until, string(kind), now)
	s.mu.Lock()
	if err != nil {
		// 写不进数据库：这一次进程里照样退避。
		s.volatileBackoffUntil = &until
		s.status.ConsecutiveFailures++
		s.status.BackoffUntil = &until
	} else {
		s.volatileBackoffUntil = nil
		s.status.ConsecutiveFailures = state.ConsecutiveFailures
		s.status.BackoffUntil = &state.Until
	}
	s.status.LastFailureKind = kind
	failures := s.status.ConsecutiveFailures
	s.mu.Unlock()
	if err != nil {
		s.logger().Error("could not persist the generation back-off", "error", fmt.Sprintf("%T", err))
	}
	// 退避对三种失败一视同仁；日志里分开，排查时能看出是服务不稳（重试用尽）还是配置有问题（不可重试）。
	s.logger().Info("memory generation run failed, backing off",
		"mode", string(run.Mode), "run", outcome.RunID, "kind", string(kind),
		"category", outcome.ModelFailureCategory, "modelRetries", outcome.Result.Record.ModelRetries,
		"backoffSeconds", int(wait.Seconds()), "consecutiveFailures", failures)
}

// clearBackoff 在一次成功的运行之后清掉退避与连续失败的计数（MemoryGenerationScheduler.swift:345-349）。
// 清不掉时记一条日志：下一次查看会因为残留的退避而推迟，直到它过期。
func (s *Scheduler) clearBackoff(ctx context.Context, backoff *store.GenerationBackoff) {
	if backoff != nil {
		if err := s.deps.Store.ClearGenerationBackoff(ctx); err != nil {
			s.logger().Error("could not clear the generation back-off", "error", fmt.Sprintf("%T", err))
		}
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	s.volatileBackoffUntil = nil
	s.status.ConsecutiveFailures = 0
	s.status.LastFailureKind = ""
	s.status.BackoffUntil = nil
}
