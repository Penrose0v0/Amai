// Package jobs 是 Host 的后台周期任务调度器：保留期限清理、图像清扫、定时导出、完整性检查、定时备份等
// （docs/host-client-architecture.md §7.5、§11.2）。
//
// 刻意做得很小：
//   - 每个任务有名称、间隔、抖动、超时与首次运行的时机；同一个任务不并发（上一轮没结束时，到点的这一轮跳过）。
//   - 不引入持久化的任务队列：任务的进度由它自己在数据库里的游标表达（例如导出台账、记忆生成的游标），
//     进程重启后从数据库的状态继续，调度器本身不需要记住任何东西。
//   - 停止时取消全部进行中的任务，并等它们返回（到调用方给的期限为止）。
//
// 每个任务最近一次的结果（成功、失败的错误类别、跳过的原因）留在内存里，供诊断状态读取。错误只记类别，
// 绝不记错误的文字：底层错误可能带 SQL 片段或路径之外的内容。
package jobs

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"math/rand/v2"
	"slices"
	"sync"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// Job 是一个后台任务。
type Job struct {
	// Name 是任务名（进日志与状态）。在一个调度器里唯一。
	Name string
	// Interval：两轮之间的间隔（从上一轮结束算起）。为 0 表示不周期运行：只在启动时（RunAtStart）或被触发时运行。
	Interval time.Duration
	// Jitter：每次等待额外加上 [0, Jitter) 的随机时长，避免多个任务同时醒来争用写连接。
	Jitter time.Duration
	// RunAtStart：调度器启动时立即运行一轮（而不是等满一个间隔）。
	RunAtStart bool
	// InitialDelay：RunAtStart 为 false 时第一轮之前的等待；为 0 时等一个 Interval。
	InitialDelay time.Duration
	// Timeout：一轮的时限；为 0 表示不限（仍随调度器停止而取消）。
	Timeout time.Duration
	// Run 执行一轮。返回 Skip(...) 表示这一轮跳过（不算失败）。必须响应 ctx 的取消。
	Run func(ctx context.Context) error
}

// Status 是一个任务的状态。只有时间、次数与类别。
type Status struct {
	Name     string        `json:"name"`
	Interval time.Duration `json:"interval_ns"`
	Running  bool          `json:"running"`
	Runs     int           `json:"runs"`
	Failures int           `json:"failures"`
	// LastStart / LastFinish：最近一轮的开始与结束。
	LastStart  *time.Time `json:"last_start,omitempty"`
	LastFinish *time.Time `json:"last_finish,omitempty"`
	// LastResult：ok | skipped | failed | canceled。
	LastResult string `json:"last_result,omitempty"`
	// LastSkipReason：最近一轮跳过的原因（固定的短语）。
	LastSkipReason string `json:"last_skip_reason,omitempty"`
	// LastErrorCategory / LastErrorAt：最近一次失败的错误类别与时间（之后成功了也保留，供诊断）。
	LastErrorCategory string     `json:"last_error_category,omitempty"`
	LastErrorAt       *time.Time `json:"last_error_at,omitempty"`
	// LastDuration：最近一轮的耗时。
	LastDuration time.Duration `json:"last_duration_ns"`
	// NextRun：下一轮预定的时间；不周期运行的任务没有。
	NextRun *time.Time `json:"next_run,omitempty"`
}

// SkipError 表示这一轮没有做（前提不满足，例如导出目录不可用）。不算失败，原因进状态。
type SkipError struct{ Reason string }

func (e *SkipError) Error() string { return "jobs: skipped: " + e.Reason }

// Skip 返回一个表示"跳过"的错误。reason 是固定的短语，不能含内容。
func Skip(reason string) error { return &SkipError{Reason: reason} }

// CategorizedError 给错误一个明确的类别（进状态与日志）。Category 是固定的短语，不能含内容。
type CategorizedError struct {
	Category string
	Err      error
}

func (e *CategorizedError) Error() string { return "jobs: " + e.Category }
func (e *CategorizedError) Unwrap() error { return e.Err }

// Categorize 给错误加上类别。
func Categorize(category string, err error) error {
	if err == nil {
		return nil
	}
	return &CategorizedError{Category: category, Err: err}
}

// Category 是错误的类别：显式给出的类别，或者从已知的错误种类推断；认不出来时是最底层错误的类型名。
func Category(err error) string {
	var categorized *CategorizedError
	switch {
	case err == nil:
		return ""
	case errors.As(err, &categorized):
		return categorized.Category
	case errors.Is(err, context.DeadlineExceeded):
		return "timeout"
	case errors.Is(err, context.Canceled):
		return "canceled"
	case errors.Is(err, domain.ErrUnusable):
		return "store_unusable"
	case errors.Is(err, domain.ErrResidueNotCleared):
		return "residue_not_cleared"
	case errors.Is(err, domain.ErrInvalidWrite):
		return "invalid_write"
	case errors.Is(err, domain.ErrNotFound):
		return "not_found"
	}
	for u := errors.Unwrap(err); u != nil; u = errors.Unwrap(err) {
		err = u
	}
	return fmt.Sprintf("error:%T", err)
}

// Options 配置调度器。
type Options struct {
	// Logger 为 nil 时用 slog.Default()。
	Logger *slog.Logger
	// Now 为 nil 时用 time.Now。只用于状态里的时间；等待用真实的计时器。
	Now func() time.Time
	// OnFinish 在每一轮结束时调用（在任务的 goroutine 里），用于测试与诊断。可以为 nil。
	OnFinish func(name string, status Status)
}

// Scheduler 是调度器。Add 之后 Start；Stop 之后不能再用。
type Scheduler struct {
	log      *slog.Logger
	now      func() time.Time
	onFinish func(string, Status)

	mu      sync.Mutex
	jobs    map[string]*entry
	order   []string
	started bool
	stopped bool
	ctx     context.Context
	cancel  context.CancelFunc
	wg      sync.WaitGroup
}

type entry struct {
	job     Job
	trigger chan struct{}
	// running 防止同一个任务并发（周期一轮、触发一轮、RunNow 之间）。
	running sync.Mutex
	status  Status
}

// ErrUnknownJob：没有这个名字的任务。
var ErrUnknownJob = errors.New("jobs: unknown job")

// ErrStopped：调度器已经停止。
var ErrStopped = errors.New("jobs: the scheduler is stopped")

// ErrBusy：这个任务正在运行。
var ErrBusy = errors.New("jobs: the job is already running")

// New 创建调度器。
func New(opts Options) *Scheduler {
	s := &Scheduler{log: opts.Logger, now: opts.Now, onFinish: opts.OnFinish, jobs: map[string]*entry{}}
	if s.log == nil {
		s.log = slog.Default()
	}
	if s.now == nil {
		s.now = time.Now
	}
	s.ctx, s.cancel = context.WithCancel(context.Background())
	return s
}

// Add 登记一个任务。必须在 Start 之前调用。
func (s *Scheduler) Add(job Job) error {
	if job.Name == "" || job.Run == nil {
		return errors.New("jobs: a job needs a name and a function")
	}
	if job.Interval < 0 || job.Jitter < 0 || job.Timeout < 0 || job.InitialDelay < 0 {
		return errors.New("jobs: durations must not be negative")
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.started {
		return errors.New("jobs: cannot add a job after Start")
	}
	if _, exists := s.jobs[job.Name]; exists {
		return fmt.Errorf("jobs: duplicate job %q", job.Name)
	}
	s.jobs[job.Name] = &entry{job: job, trigger: make(chan struct{}, 1), status: Status{Name: job.Name, Interval: job.Interval}}
	s.order = append(s.order, job.Name)
	return nil
}

// Start 开始调度：每个任务一个 goroutine。
func (s *Scheduler) Start() {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.started || s.stopped {
		return
	}
	s.started = true
	for _, name := range s.order {
		e := s.jobs[name]
		s.wg.Go(func() { s.loop(e) })
	}
}

// Stop 取消全部进行中的任务并等它们返回，到 ctx 的期限为止。之后 Trigger 与 RunNow 都不再运行任何东西。
func (s *Scheduler) Stop(ctx context.Context) error {
	s.mu.Lock()
	s.stopped = true
	s.mu.Unlock()
	s.cancel()
	done := make(chan struct{})
	go func() {
		s.wg.Wait()
		close(done)
	}()
	select {
	case <-done:
		return nil
	case <-ctx.Done():
		return fmt.Errorf("jobs: stop: %w", ctx.Err())
	}
}

// Trigger 让任务尽快运行一轮（与正在等待的那一轮合并）。返回任务是否存在。调度器还没启动时，启动后运行。
func (s *Scheduler) Trigger(name string) bool {
	s.mu.Lock()
	e, ok := s.jobs[name]
	s.mu.Unlock()
	if !ok {
		return false
	}
	select {
	case e.trigger <- struct{}{}:
	default:
	}
	return true
}

// RunNow 在调用方的 goroutine 里运行一轮并返回它的错误（Skip 也原样返回）。任务正在运行时等它结束再运行。
// 用于启动时必须先完成的任务（例如收尾中断的运行）与管理端点的手动触发。
func (s *Scheduler) RunNow(ctx context.Context, name string) error {
	s.mu.Lock()
	e, ok := s.jobs[name]
	stopped := s.stopped
	s.mu.Unlock()
	if !ok {
		return ErrUnknownJob
	}
	if stopped {
		return ErrStopped
	}
	// 调度器停止时也取消这一轮。
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	stop := context.AfterFunc(s.ctx, cancel)
	defer stop()
	return s.runOnce(ctx, e, true)
}

// Status 返回全部任务的状态，按登记的顺序。
func (s *Scheduler) Status() []Status {
	s.mu.Lock()
	defer s.mu.Unlock()
	out := make([]Status, 0, len(s.order))
	for _, name := range s.order {
		out = append(out, s.jobs[name].status)
	}
	return out
}

// Names 返回全部任务名，按登记的顺序。
func (s *Scheduler) Names() []string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return slices.Clone(s.order)
}

func (s *Scheduler) delay(job Job, first bool) time.Duration {
	d := job.Interval
	if first {
		if job.RunAtStart {
			return 0
		}
		if job.InitialDelay > 0 {
			d = job.InitialDelay
		}
	}
	if job.Jitter > 0 {
		d += rand.N(job.Jitter)
	}
	return d
}

func (s *Scheduler) loop(e *entry) {
	first := true
	for {
		periodic := e.job.Interval > 0 || (first && (e.job.RunAtStart || e.job.InitialDelay > 0))
		var timer <-chan time.Time
		var t *time.Timer
		if periodic {
			wait := s.delay(e.job, first)
			t = time.NewTimer(wait)
			timer = t.C
			next := s.now().Add(wait)
			s.mu.Lock()
			e.status.NextRun = &next
			s.mu.Unlock()
		} else {
			s.mu.Lock()
			e.status.NextRun = nil
			s.mu.Unlock()
		}
		first = false
		select {
		case <-s.ctx.Done():
			if t != nil {
				t.Stop()
			}
			return
		case <-timer:
		case <-e.trigger:
			if t != nil {
				t.Stop()
			}
		}
		_ = s.runOnce(s.ctx, e, false)
	}
}

// runOnce 运行一轮并记下结果。wait 为 false 时，任务正在运行就跳过这一轮（不允许并发）。
func (s *Scheduler) runOnce(ctx context.Context, e *entry, wait bool) error {
	if wait {
		e.running.Lock()
	} else if !e.running.TryLock() {
		return ErrBusy
	}
	defer e.running.Unlock()
	if err := ctx.Err(); err != nil {
		return err
	}
	runCtx, cancel := ctx, context.CancelFunc(func() {})
	if e.job.Timeout > 0 {
		runCtx, cancel = context.WithTimeout(ctx, e.job.Timeout)
	}
	defer cancel()

	started := s.now()
	s.mu.Lock()
	e.status.Running = true
	e.status.LastStart = &started
	s.mu.Unlock()

	err := s.call(runCtx, e.job)

	finished := s.now()
	s.mu.Lock()
	st := &e.status
	st.Running = false
	st.Runs++
	st.LastFinish = &finished
	st.LastDuration = finished.Sub(started)
	st.LastSkipReason = ""
	var skip *SkipError
	switch {
	case err == nil:
		st.LastResult = "ok"
	case errors.As(err, &skip):
		st.LastResult = "skipped"
		st.LastSkipReason = skip.Reason
	case errors.Is(err, context.Canceled) && ctx.Err() != nil:
		// 调度器停止（或调用方取消）打断的这一轮：不算任务的失败。
		st.LastResult = "canceled"
	default:
		st.LastResult = "failed"
		st.Failures++
		st.LastErrorCategory = Category(err)
		st.LastErrorAt = &finished
	}
	snapshot := *st
	s.mu.Unlock()

	switch snapshot.LastResult {
	case "failed":
		s.log.Error("job failed", "job", e.job.Name, "error_category", snapshot.LastErrorCategory,
			"duration_ms", snapshot.LastDuration.Milliseconds())
	case "skipped":
		s.log.Info("job skipped", "job", e.job.Name, "reason", snapshot.LastSkipReason)
	default:
		s.log.Debug("job finished", "job", e.job.Name, "result", snapshot.LastResult, "duration_ms", snapshot.LastDuration.Milliseconds())
	}
	if s.onFinish != nil {
		s.onFinish(e.job.Name, snapshot)
	}
	return err
}

// call 运行任务；任务 panic 时转成错误（类别 "panic"），不让进程崩溃。panic 的值可能带内容：不进日志。
func (s *Scheduler) call(ctx context.Context, job Job) (err error) {
	defer func() {
		if recovered := recover(); recovered != nil {
			err = Categorize("panic", errors.New("panic"))
		}
	}()
	return job.Run(ctx)
}
