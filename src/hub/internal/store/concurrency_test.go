package store

import (
	"fmt"
	"sync"
	"testing"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 并发：多个写入方经唯一的写连接串行，读取方走读连接池；同一个批次并发重发只写入一次。开竞态检测运行。
func TestConcurrency_WritersAndReadersShareTheStoreSafely(t *testing.T) {
	s := openStore(t)
	registerPhone(t, s)
	grantFully(t, s, cloud, domain.ScopeObservation, domain.Personal, GrantOptions{})
	const writers, perWriter = 4, 25
	var wg sync.WaitGroup
	errs := make(chan error, writers*perWriter*2+64)
	written := make(chan WriteResult, writers*perWriter*2)
	for w := 0; w < writers; w++ {
		wg.Add(1)
		go func(w int) {
			defer wg.Done()
			for i := 0; i < perWriter; i++ {
				seq := int64(w*perWriter + i + 1)
				batch := onStream(capture(float64(seq), withText(fmt.Sprintf("并发写入的内容 第 %d 条 concurrentword", seq))), seq)
				// 每个批次发两次：至少一次投递下的重发。
				for attempt := 0; attempt < 2; attempt++ {
					outcome, err := s.Write(ctxBg, batch)
					if err != nil {
						errs <- err
						return
					}
					written <- outcome.Result
				}
			}
		}(w)
	}
	for r := 0; r < 4; r++ {
		wg.Add(1)
		go func(r int) {
			defer wg.Done()
			principal := owner
			if r%2 == 1 {
				principal = cloud
			}
			for i := 0; i < 40; i++ {
				if _, err := trySearch(s, principal, keywords("concurrentword")); err != nil {
					errs <- err
					return
				}
				if _, err := s.Statistics(ctxBg); err != nil {
					errs <- err
					return
				}
			}
		}(r)
	}
	wg.Wait()
	close(errs)
	close(written)
	for err := range errs {
		t.Fatalf("concurrent operation failed: %v", err)
	}
	results := map[WriteResult]int{}
	for r := range written {
		results[r]++
	}
	equal(t, "written", results[Written], writers*perWriter)
	equal(t, "duplicates", results[Duplicate], writers*perWriter)
	st := stats(t, s)
	equal(t, "captures", st.Captures, writers*perWriter)
	equal(t, "observations", st.Observations, writers*perWriter)
	// 全部到达之后水位连续到最后一条，水位之上没有遗留。
	state := streamState(t, s, "s1")
	equal(t, "watermark", state.AckedSeq, int64(writers*perWriter))
	equal(t, "arrived above", len(state.ArrivedAbove), 0)
	problems, err := s.IntegrityProblems(ctxBg)
	noError(t, err)
	equal(t, "integrity problems", len(problems), 0)
}
