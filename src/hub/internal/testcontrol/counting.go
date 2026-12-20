//go:build amai_testcontrol

package testcontrol

import (
	"context"
	"sync"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/ingest"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// countingStore 在摄入服务与存储之间记下每次写入的结论（只有数量），并跟踪在途的写入（WaitIngestIdle）。
// 计数的口径与 Swift 的 ObservationBridge.Statistics 中由存储得出的那几项相同：首次写入的批次、它的感知数据条数与新增的内容块数，
// 重复的批次，落在墓碑里的批次，事后识别补写的条数。脱敏次数等封装一侧的计数在 Client（评测进程）里，不在这里。
type countingStore struct {
	ingest.Store

	mu       sync.Mutex
	idle     *sync.Cond
	inFlight int
	counts   ingestCounts
}

type ingestCounts struct {
	batches, observations, newBlocks, duplicates, tombstoned, deferredCompleted, deferredGone int
}

func (c *countingStore) begin() {
	c.mu.Lock()
	c.inFlight++
	c.mu.Unlock()
}

func (c *countingStore) end(record func(*ingestCounts)) {
	c.mu.Lock()
	if record != nil {
		record(&c.counts)
	}
	c.inFlight--
	if c.inFlight == 0 && c.idle != nil {
		c.idle.Broadcast()
	}
	c.mu.Unlock()
}

func (c *countingStore) Write(ctx context.Context, batch store.SealedBatch) (store.WriteOutcome, error) {
	c.begin()
	outcome, err := c.Store.Write(ctx, batch)
	c.end(func(n *ingestCounts) {
		if err != nil {
			return
		}
		switch outcome.Result {
		case store.Written:
			n.batches++
			n.observations += outcome.Observations
			n.newBlocks += outcome.NewBlocks
		case store.Duplicate:
			n.duplicates++
		case store.Tombstoned:
			n.tombstoned++
		}
	})
	return outcome, err
}

func (c *countingStore) CompleteDeferredRecognition(
	ctx context.Context, results []store.DeferredTextWrite, ref store.StreamRef, now time.Time,
) (store.DeferredCompletionOutcome, error) {
	c.begin()
	outcome, err := c.Store.CompleteDeferredRecognition(ctx, results, ref, now)
	c.end(func(n *ingestCounts) {
		if err != nil {
			return
		}
		n.deferredCompleted += outcome.Completed
		n.deferredGone += outcome.Gone
		n.newBlocks += outcome.NewBlocks
	})
	return outcome, err
}

// snapshot 返回目前的计数。
func (c *countingStore) snapshot() ingestCounts {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.counts
}

// waitIdle 等到在途的写入全部结束，或 ctx 结束。
func (c *countingStore) waitIdle(ctx context.Context) error {
	done := make(chan struct{})
	go func() {
		c.mu.Lock()
		if c.idle == nil {
			c.idle = sync.NewCond(&c.mu)
		}
		for c.inFlight > 0 && ctx.Err() == nil {
			c.idle.Wait()
		}
		c.mu.Unlock()
		close(done)
	}()
	select {
	case <-done:
		return nil
	case <-ctx.Done():
		// 唤醒等待的 goroutine，让它看到 ctx 已经结束后退出。
		c.mu.Lock()
		if c.idle != nil {
			c.idle.Broadcast()
		}
		c.mu.Unlock()
		<-done
		return ctx.Err()
	}
}
