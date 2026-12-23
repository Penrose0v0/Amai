package memorygen

import (
	"context"
	"fmt"
	"sync"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/privacy"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// 一次运行内的共享状态：RunEvidenceIndex（RunEvidence.swift:81-105）、RunReadLedger（RunReadLedger.swift:9-20）、
// RunReadClassifier（RunReadClassifier.swift:27-78）与分类服务的接线（AppModel.swift:434-440）。Go 侧新增的测试。

func rsDetail(id string, blocks ...int64) *store.ObservationDetail {
	detail := &store.ObservationDetail{ID: id}
	for _, block := range blocks {
		detail.Blocks = append(detail.Blocks, store.ObservationBlock{ID: block})
	}
	return detail
}

// 容量 50,000：再记一条会超出时整体清空，之后只剩新记下的。
func TestRunEvidenceIndex_clearsWhenItWouldExceedTheCapacity(t *testing.T) {
	index := NewRunEvidenceIndex()
	for block := int64(1); block <= runEvidenceCapacity; block++ {
		index.NoteBlock(block, "o-old")
	}
	if observation, ok := index.ObservationContaining(1); !ok || observation != "o-old" {
		t.Fatalf("block 1 = %q, %v", observation, ok)
	}
	// 正好到容量：note(detail) 的条件是 count + blocks > capacity。
	index.Note(rsDetail("o-new", runEvidenceCapacity+1))
	if _, ok := index.ObservationContaining(1); ok {
		t.Error("the index was not cleared")
	}
	if observation, ok := index.ObservationContaining(runEvidenceCapacity + 1); !ok || observation != "o-new" {
		t.Errorf("new block = %q, %v", observation, ok)
	}

	// note(block:in:) 的条件是 count >= capacity。
	other := NewRunEvidenceIndex()
	for block := int64(1); block < runEvidenceCapacity; block++ {
		other.NoteBlock(block, "o-old")
	}
	other.NoteBlock(runEvidenceCapacity, "o-last") // 49,999 条时再记一条：不清空。
	if _, ok := other.ObservationContaining(1); !ok {
		t.Error("cleared below the capacity")
	}
	other.NoteBlock(runEvidenceCapacity+1, "o-next") // 已满：清空后再记。
	if _, ok := other.ObservationContaining(1); ok {
		t.Error("not cleared at the capacity")
	}
}

// 文字识别与辅助功能的内容块都记下；同一块后读到的覆盖先前的。
func TestRunEvidenceIndex_notesTextAndAccessibilityBlocks(t *testing.T) {
	index := NewRunEvidenceIndex()
	detail := rsDetail("o-1", 1, 2)
	detail.AXBlocks = []store.ObservationBlock{{ID: 3}}
	index.Note(detail)
	index.Note(rsDetail("o-2", 2))
	for block, want := range map[int64]string{1: "o-1", 2: "o-2", 3: "o-1"} {
		if observation, ok := index.ObservationContaining(block); !ok || observation != want {
			t.Errorf("block %d = %q, %v; want %s", block, observation, ok, want)
		}
	}
}

// 账本累计最高等级与是否读到未分类内容，并计数。
func TestRunReadLedger_mergesDisclosures(t *testing.T) {
	ledger := NewRunReadLedger()
	low, high := domain.PrivacyLevel(1), domain.PrivacyLevel(3)
	ledger.Record(store.Disclosure{MaxLevel: &low})
	ledger.Record(store.Disclosure{IncludesUnclassified: true})
	ledger.Record(store.Disclosure{MaxLevel: &high})
	ledger.Record(store.Disclosure{MaxLevel: &low})
	disclosure := ledger.Disclosure()
	if disclosure.MaxLevel == nil || *disclosure.MaxLevel != 3 || !disclosure.IncludesUnclassified || ledger.Reads() != 4 {
		t.Errorf("disclosure = %+v, reads = %d", disclosure, ledger.Reads())
	}
}

// 读后分类：去重；同一时间只发一个请求，排队期间读到的并进下一批；Drain 等队列清空。
func TestRunReadClassifier_deduplicatesCoalescesAndDrains(t *testing.T) {
	var mu sync.Mutex
	var batches []string
	inFlight, maxInFlight := 0, 0
	release := make(chan struct{})
	first := true
	enter := func(kind string, ids any) {
		mu.Lock()
		inFlight++
		if inFlight > maxInFlight {
			maxInFlight = inFlight
		}
		batches = append(batches, fmt.Sprint(kind, ids))
		wait := first
		first = false
		mu.Unlock()
		if wait {
			<-release
		}
		mu.Lock()
		inFlight--
		mu.Unlock()
	}
	classifier := NewRunReadClassifier(context.Background(), ReadClassification{
		Observations: func(_ context.Context, ids []string) { enter("o", ids) },
		Blocks:       func(_ context.Context, ids []int64) { enter("b", ids) },
	})
	classifier.NoteRead([]string{"o-1", "o-1"}, nil)
	// 第一批正在进行：之后读到的排队，并进下一批；已经排过的不重复。
	time.Sleep(20 * time.Millisecond)
	classifier.NoteRead([]string{"o-1", "o-2"}, []int64{7})
	classifier.NoteRead([]string{"o-3"}, []int64{7, 8})
	close(release)
	classifier.Drain(5 * time.Second)

	mu.Lock()
	defer mu.Unlock()
	want := []string{"o[o-1]", "o[o-2 o-3]", "b[7 8]"}
	if fmt.Sprint(batches) != fmt.Sprint(want) {
		t.Errorf("batches = %v, want %v", batches, want)
	}
	if maxInFlight != 1 {
		t.Errorf("max in flight = %d", maxInFlight)
	}
	if classifier.Requests() != 2 {
		t.Errorf("requests = %d", classifier.Requests())
	}
}

// Drain 有上限：到时不再等，进行中的请求继续。
func TestRunReadClassifier_drainGivesUpAfterTheTimeout(t *testing.T) {
	release := make(chan struct{})
	defer close(release)
	classifier := NewRunReadClassifier(context.Background(), ReadClassification{
		Observations: func(context.Context, []string) { <-release },
	})
	classifier.NoteRead([]string{"o-1"}, nil)
	started := time.Now()
	classifier.Drain(30 * time.Millisecond)
	if elapsed := time.Since(started); elapsed > 2*time.Second {
		t.Errorf("drain waited %v", elapsed)
	}
	// 没有排队时立即返回。
	NewRunReadClassifier(context.Background(), ReadClassification{}).Drain(time.Hour)
}

type rsFakeService struct {
	mu    sync.Mutex
	calls []string
}

func (s *rsFakeService) ClassifyObservations(_ context.Context, ids []string, trigger string, principal domain.Principal, pending int) privacy.Outcome {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.calls = append(s.calls, fmt.Sprintf("observations %v %s %q %d", ids, trigger, principal.Identifier(), pending))
	return privacy.Outcome{}
}

func (s *rsFakeService) ClassifyBlocks(_ context.Context, ids []int64, trigger string, principal domain.Principal) privacy.Outcome {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.calls = append(s.calls, fmt.Sprintf("blocks %v %s %q", ids, trigger, principal.Identifier()))
	return privacy.Outcome{}
}

// 接线与 App 相同：触发来源 memory-agent:read / memory-agent:overview，主体为空，块数上限用服务的默认值。
func TestReadClassificationFromService_usesTheAppTriggers(t *testing.T) {
	service := &rsFakeService{}
	classification := ReadClassificationFromService(service)
	classification.Observations(context.Background(), []string{"o-1"})
	classification.Blocks(context.Background(), []int64{5})
	want := []string{`observations [o-1] memory-agent:read "none" 0`, `blocks [5] memory-agent:overview "none"`}
	if fmt.Sprint(service.calls) != fmt.Sprint(want) {
		t.Errorf("calls = %v", service.calls)
	}
}
