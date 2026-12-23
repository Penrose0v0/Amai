package privacy

import (
	"context"
	"math"
	"sort"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// 组批与写回。对应 PrivacyClassificationWorker.swift 里被按需分类复用的静态函数（pack、split、apply、withTimeout）
// 与退避的算法（Options.backoff）。Worker 的后台循环（扫描全部未分类内容、按占空比节流）没有移植：
// 它从 2026-11-27 起不在应用里运行，只有评测在用。

// ClassificationWriter 是写回分类结果用到的存储接口。*store.Store 满足它。
type ClassificationWriter interface {
	SetBlockPrivacy(ctx context.Context, ids []int64, level *domain.PrivacyLevel, basis domain.PrivacyBasis, opts store.PrivacyWriteOptions) (int, error)
	SetContextPrivacy(ctx context.Context, observationID string, field store.ContextField, level *domain.PrivacyLevel, basis domain.PrivacyBasis, opts store.PrivacyWriteOptions) (bool, error)
}

// Applied 是一批结果写回之后的情况。
type Applied struct {
	// 等级发生了变化的内容块与字段数。
	Blocks int
	Fields int
	// 全部条目都答到的窗口（上下文标识），与有条目没答到的窗口（那些条目保持未分类）。
	Complete   []int64
	Incomplete []int64
}

// Apply 把一批的结果写回：只接受批次之内的目标；经 SetBlockPrivacy / SetContextPrivacy，存储层保证只升不降、用户优先、L4 不动。
// 对应 PrivacyClassificationWorker.apply。
func Apply(ctx context.Context, writer ClassificationWriter, result Result, batch Batch, basis domain.PrivacyBasis) (Applied, error) {
	targets := batch.Targets()
	level := func(target Target) (domain.PrivacyLevel, bool) {
		if !targets[target] {
			return 0, false
		}
		value, ok := result.Levels[target]
		return value, ok
	}
	var applied Applied
	for _, window := range batch.Windows {
		byLevel := map[domain.PrivacyLevel][]int64{}
		answered := true
		for _, block := range window.Blocks {
			if !block.Pending {
				continue
			}
			if value, ok := level(BlockTarget(block.ID)); ok {
				byLevel[value] = append(append(byLevel[value], block.ID), block.Covers...)
			} else {
				answered = false
			}
		}
		levels := make([]domain.PrivacyLevel, 0, len(byLevel))
		for value := range byLevel {
			levels = append(levels, value)
		}
		sort.Slice(levels, func(i, j int) bool { return levels[i] < levels[j] })
		for _, value := range levels {
			changed, err := writer.SetBlockPrivacy(ctx, byLevel[value], domain.Level(value), basis, store.PrivacyWriteOptions{})
			if err != nil {
				return applied, err
			}
			applied.Blocks += changed
		}
		fields := []struct {
			field  store.ContextField
			target Target
			needed bool
		}{
			{store.ContextApp, AppTarget(window.ContextID), window.NeedsApp},
			{store.ContextTitle, TitleTarget(window.ContextID), window.NeedsTitle},
		}
		for _, item := range fields {
			if !item.needed {
				continue
			}
			value, ok := level(item.target)
			if !ok {
				answered = false
				continue
			}
			changed, err := writer.SetContextPrivacy(ctx, window.ObservationID, item.field, domain.Level(value), basis, store.PrivacyWriteOptions{})
			if err != nil {
				return applied, err
			}
			if changed {
				applied.Fields++
			}
		}
		if answered {
			applied.Complete = append(applied.Complete, window.ContextID)
		} else {
			applied.Incomplete = append(applied.Incomplete, window.ContextID)
		}
	}
	return applied, nil
}

// applyTopics 把一批的类别判定写回：与 Apply 一样只接受批次之内的目标，同一信息的其他表示（Covers）一起写。
func applyTopics(ctx context.Context, writer interface {
	ApplyScreenTopics(ctx context.Context, found store.ScreenTopics) (int, error)
}, result Result, batch Batch) (int, error) {
	total := 0
	for _, window := range batch.Windows {
		found := store.ScreenTopics{ContextID: window.ContextID, Blocks: map[int64]domain.Topics{}}
		for _, block := range window.Blocks {
			topics, ok := result.Topics[BlockTarget(block.ID)]
			if !block.Pending || !ok {
				continue
			}
			for _, id := range append([]int64{block.ID}, block.Covers...) {
				found.Blocks[id] = topics
			}
		}
		if topics, ok := result.Topics[AppTarget(window.ContextID)]; ok && window.NeedsApp {
			found.App = &topics
		}
		if topics, ok := result.Topics[TitleTarget(window.ContextID)]; ok && window.NeedsTitle {
			found.Title = &topics
		}
		if found.App == nil && found.Title == nil && len(found.Blocks) == 0 {
			continue
		}
		written, err := writer.ApplyScreenTopics(ctx, found)
		if err != nil {
			return total, err
		}
		total += written
	}
	return total, nil
}

// Pack 按窗口组批：窗口按取出的顺序放进去，直到窗口数或待分类块数达到上限。
// 待分类的块超过单批上限的窗口先拆开：按顺序输出时，一次要给出的值越多越容易数错（实测：一个窗口 100 块时
// Sonnet 给出的个数不对，整批被拒）。对应 PrivacyClassificationWorker.pack。
func Pack(windows []Window, windowsPerBatch, blocksPerBatch int) []Batch {
	var batches []Batch
	var current []Window
	blocks := 0
	for _, whole := range windows {
		for _, window := range Split(whole, max(1, blocksPerBatch)) {
			count := len(window.PendingBlockIDs())
			if len(current) > 0 && (len(current) >= windowsPerBatch || blocks+count > blocksPerBatch) {
				batches = append(batches, Batch{Windows: current})
				current, blocks = nil, 0
			}
			current = append(current, window)
			blocks += count
		}
	}
	if len(current) > 0 {
		batches = append(batches, Batch{Windows: current})
	}
	return batches
}

// Split 把待分类块多于 maxPending 的窗口拆成几段，每段至多 maxPending 个待分类块。
// 应用与标题只在第一段里分类；上下文块（已有等级的）每段都带上；段内保持原来的顺序。
// 对应 PrivacyClassificationWorker.split。
func Split(window Window, maxPending int) []Window {
	// 段内保持窗口里原来的顺序（存储层按块的标识排序给出；被切开的长文本用临时标识，不能按标识排）。
	var pending, context []int
	for index, block := range window.Blocks {
		if block.Pending {
			pending = append(pending, index)
		} else {
			context = append(context, index)
		}
	}
	if len(pending) <= maxPending {
		return []Window{window}
	}
	var parts []Window
	for start := 0; start < len(pending); start += maxPending {
		chunk := pending[start:min(start+maxPending, len(pending))]
		indexes := append(append([]int{}, chunk...), context...)
		sort.Ints(indexes)
		blocks := make([]Block, len(indexes))
		for i, index := range indexes {
			blocks[i] = window.Blocks[index]
		}
		part := window
		part.NeedsApp = start == 0 && window.NeedsApp
		part.NeedsTitle = start == 0 && window.NeedsTitle
		part.Blocks = blocks
		parts = append(parts, part)
	}
	return parts
}

// RetryPolicy 是失败之后的退避：第 n 次失败后等待 RetryDelay * 2^(n-1)，最多 MaxRetryDelay；失败满 MaxAttempts 次之后
// 改为按 ParkedRetryDelay 的长间隔重试（不永久放弃：之后新到的内容块仍需要分类）。
//
// 对应 PrivacyClassificationWorker.Options 里的退避参数。按需分类（Service）不使用它——它没有持久化的失败状态，
// 下次有人再读到同一数据时自然重来；这里保留算法，供将来的后台分类与 store.RecordPrivacyClassificationFailure 配合。
type RetryPolicy struct {
	MaxAttempts      int
	RetryDelay       time.Duration
	MaxRetryDelay    time.Duration
	ParkedRetryDelay time.Duration
}

// DefaultRetryPolicy：4 次，60 秒起，最多 1 小时，之后每 6 小时。
func DefaultRetryPolicy() RetryPolicy {
	return RetryPolicy{MaxAttempts: 4, RetryDelay: 60 * time.Second, MaxRetryDelay: time.Hour, ParkedRetryDelay: 6 * time.Hour}
}

// Backoff 是第 attempts 次失败之后的等待时间。
func (p RetryPolicy) Backoff(attempts int) time.Duration {
	if attempts >= p.MaxAttempts {
		return p.ParkedRetryDelay
	}
	delay := p.RetryDelay.Seconds() * math.Pow(2, float64(max(0, attempts-1)))
	return time.Duration(min(p.MaxRetryDelay.Seconds(), delay) * float64(time.Second))
}

// classifyWithTimeout 在时限内调用分类器；到时取消调用并返回 ErrTimedOut。ctx 被取消时返回 ctx.Err()。
// 不等不理会取消的分类器返回：它之后给出的结果被丢弃。对应 PrivacyClassificationWorker.withTimeout。
func classifyWithTimeout(ctx context.Context, timeout time.Duration, classifier Classifier, batch Batch) (Result, error) {
	bounded, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	type outcome struct {
		result Result
		err    error
	}
	done := make(chan outcome, 1)
	go func() {
		result, err := classifier.Classify(bounded, batch)
		done <- outcome{result, err}
	}()
	select {
	case finished := <-done:
		if finished.err == nil {
			return finished.result, nil
		}
		if ctx.Err() != nil {
			return Result{}, ctx.Err()
		}
		if bounded.Err() != nil {
			return Result{}, ErrTimedOut
		}
		return Result{}, finished.err
	case <-bounded.Done():
		if ctx.Err() != nil {
			return Result{}, ctx.Err()
		}
		return Result{}, ErrTimedOut
	}
}
