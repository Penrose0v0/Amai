package jobs

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"log/slog"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

type syncBuffer struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (b *syncBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.Write(p)
}

func (b *syncBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.String()
}

func newScheduler(t *testing.T, finished chan<- Status) (*Scheduler, *syncBuffer) {
	t.Helper()
	logs := &syncBuffer{}
	s := New(Options{
		Logger: slog.New(slog.NewJSONHandler(logs, &slog.HandlerOptions{Level: slog.LevelDebug})),
		OnFinish: func(_ string, st Status) {
			if finished != nil {
				finished <- st
			}
		},
	})
	t.Cleanup(func() {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = s.Stop(ctx)
	})
	return s, logs
}

func wait(t *testing.T, ch <-chan Status) Status {
	t.Helper()
	select {
	case st := <-ch:
		return st
	case <-time.After(5 * time.Second):
		t.Fatal("a job did not finish in time")
		return Status{}
	}
}

func TestRunAtStartThenPeriodically(t *testing.T) {
	finished := make(chan Status, 16)
	s, _ := newScheduler(t, finished)
	var runs atomic.Int32
	if err := s.Add(Job{Name: "tick", Interval: 20 * time.Millisecond, RunAtStart: true, Run: func(context.Context) error {
		runs.Add(1)
		return nil
	}}); err != nil {
		t.Fatal(err)
	}
	s.Start()
	for i := 0; i < 3; i++ {
		if st := wait(t, finished); st.LastResult != "ok" || st.Runs != i+1 {
			t.Fatalf("run %d: %+v", i, st)
		}
	}
}

func TestInitialDelayAndTrigger(t *testing.T) {
	finished := make(chan Status, 16)
	s, _ := newScheduler(t, finished)
	if err := s.Add(Job{Name: "later", Interval: time.Hour, InitialDelay: time.Hour, Run: func(context.Context) error { return nil }}); err != nil {
		t.Fatal(err)
	}
	if err := s.Add(Job{Name: "manual", Run: func(context.Context) error { return nil }}); err != nil {
		t.Fatal(err)
	}
	s.Start()
	select {
	case st := <-finished:
		t.Fatalf("a delayed job ran early: %+v", st)
	case <-time.After(50 * time.Millisecond):
	}
	if !s.Trigger("later") || s.Trigger("missing") {
		t.Fatal("trigger")
	}
	if st := wait(t, finished); st.Name != "later" || st.Runs != 1 {
		t.Fatalf("%+v", st)
	}
	s.Trigger("manual")
	if st := wait(t, finished); st.Name != "manual" || st.NextRun != nil {
		t.Fatalf("%+v", st)
	}
	for _, st := range s.Status() {
		if st.Name == "later" && (st.NextRun == nil || time.Until(*st.NextRun) < 30*time.Minute) {
			t.Fatalf("next run of the periodic job: %+v", st)
		}
	}
}

func TestNoConcurrentRunsOfTheSameJob(t *testing.T) {
	s, _ := newScheduler(t, nil)
	var active, maxActive atomic.Int32
	release := make(chan struct{})
	if err := s.Add(Job{Name: "slow", Interval: time.Millisecond, RunAtStart: true, Run: func(ctx context.Context) error {
		n := active.Add(1)
		defer active.Add(-1)
		for {
			m := maxActive.Load()
			if n <= m || maxActive.CompareAndSwap(m, n) {
				break
			}
		}
		select {
		case <-release:
		case <-ctx.Done():
		}
		return nil
	}}); err != nil {
		t.Fatal(err)
	}
	s.Start()
	time.Sleep(20 * time.Millisecond)
	// 周期那一轮正在进行：RunNow 等它结束，不会并发。
	done := make(chan error, 1)
	go func() { done <- s.RunNow(context.Background(), "slow") }()
	time.Sleep(20 * time.Millisecond)
	close(release)
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	if maxActive.Load() != 1 {
		t.Fatalf("ran concurrently: %d", maxActive.Load())
	}
}

func TestTimeoutFailuresSkipsAndCategories(t *testing.T) {
	finished := make(chan Status, 16)
	s, logs := newScheduler(t, finished)
	secret := "CANARY-JOB-ERROR-5512"
	jobs := []Job{
		{Name: "timeout", Timeout: 10 * time.Millisecond, Run: func(ctx context.Context) error {
			<-ctx.Done()
			return ctx.Err()
		}},
		{Name: "skip", Run: func(context.Context) error { return Skip("export_directory_unavailable") }},
		{Name: "store", Run: func(context.Context) error { return fmt.Errorf("wrapped %s: %w", secret, domain.ErrUnusable) }},
		{Name: "unknown", Run: func(context.Context) error { return errors.New(secret) }},
		{Name: "explicit", Run: func(context.Context) error { return Categorize("integrity_problems", errors.New(secret)) }},
		{Name: "panic", Run: func(context.Context) error { panic(secret) }},
	}
	for _, job := range jobs {
		if err := s.Add(job); err != nil {
			t.Fatal(err)
		}
	}
	s.Start()
	want := map[string][2]string{
		"timeout": {"failed", "timeout"}, "skip": {"skipped", ""}, "store": {"failed", "store_unusable"},
		"unknown": {"failed", "error:*errors.errorString"}, "explicit": {"failed", "integrity_problems"},
		"panic": {"failed", "panic"},
	}
	for name := range want {
		s.Trigger(name)
	}
	for range want {
		st := wait(t, finished)
		if st.LastResult != want[st.Name][0] || st.LastErrorCategory != want[st.Name][1] {
			t.Fatalf("%s: %+v", st.Name, st)
		}
		if st.Name == "skip" && st.LastSkipReason != "export_directory_unavailable" {
			t.Fatalf("skip reason %+v", st)
		}
	}
	if strings.Contains(logs.String(), secret) {
		t.Fatal("the error text leaked into the log")
	}
	for _, st := range s.Status() {
		if strings.Contains(fmt.Sprintf("%+v", st), secret) {
			t.Fatal("the error text leaked into the status")
		}
	}
}

func TestStopCancelsRunningJobsAndWaits(t *testing.T) {
	s := New(Options{Logger: slog.New(slog.DiscardHandler)})
	started := make(chan struct{})
	var returned atomic.Bool
	if err := s.Add(Job{Name: "long", RunAtStart: true, Run: func(ctx context.Context) error {
		close(started)
		<-ctx.Done()
		time.Sleep(10 * time.Millisecond)
		returned.Store(true)
		return ctx.Err()
	}}); err != nil {
		t.Fatal(err)
	}
	s.Start()
	<-started
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if err := s.Stop(ctx); err != nil {
		t.Fatal(err)
	}
	if !returned.Load() {
		t.Fatal("stop returned before the job did")
	}
	if st := s.Status()[0]; st.LastResult != "canceled" || st.Failures != 0 {
		t.Fatalf("a canceled run counted as a failure: %+v", st)
	}
	if err := s.RunNow(context.Background(), "long"); !errors.Is(err, ErrStopped) {
		t.Fatalf("run after stop: %v", err)
	}
}

func TestStopGivesUpAtTheDeadline(t *testing.T) {
	s := New(Options{Logger: slog.New(slog.DiscardHandler)})
	block := make(chan struct{})
	defer close(block)
	started := make(chan struct{})
	_ = s.Add(Job{Name: "stuck", RunAtStart: true, Run: func(context.Context) error {
		close(started)
		<-block
		return nil
	}})
	s.Start()
	<-started
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Millisecond)
	defer cancel()
	if err := s.Stop(ctx); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("stop: %v", err)
	}
}

func TestAddValidation(t *testing.T) {
	s := New(Options{Logger: slog.New(slog.DiscardHandler)})
	if s.Add(Job{Name: "x"}) == nil || s.Add(Job{Run: func(context.Context) error { return nil }}) == nil ||
		s.Add(Job{Name: "n", Interval: -1, Run: func(context.Context) error { return nil }}) == nil {
		t.Fatal("invalid jobs accepted")
	}
	ok := Job{Name: "a", Run: func(context.Context) error { return nil }}
	if s.Add(ok) != nil || s.Add(ok) == nil {
		t.Fatal("duplicate")
	}
	s.Start()
	if s.Add(Job{Name: "b", Run: ok.Run}) == nil {
		t.Fatal("add after start")
	}
	_ = s.Stop(context.Background())
}
