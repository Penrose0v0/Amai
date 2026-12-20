package app

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"sync"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/backup"
	"github.com/Penrose0v0/Amai/src/hub/internal/jobs"
)

// 手动备份是异步任务（POST /v1/admin/backups 返回任务，GET /v1/admin/backups/tasks/{id} 查询）：一份备份在大的数据目录上
// 要几十秒到几分钟，还要排在正在进行的定时备份之后，同步等待会让客户端超时（演练里 300 秒）。任务只在内存里：
// Host 重启后查不到之前的任务，但生成完的备份在备份目录里（GET /v1/admin/backups）。

// BackupTaskState 是手动备份任务的状态。
type BackupTaskState string

const (
	BackupTaskRunning   BackupTaskState = "running"
	BackupTaskSucceeded BackupTaskState = "succeeded"
	BackupTaskFailed    BackupTaskState = "failed"
)

// BackupTask 是一次手动备份。只有路径、时间、计数与错误类别。
type BackupTask struct {
	ID         string          `json:"id"`
	State      BackupTaskState `json:"state"`
	StartedAt  time.Time       `json:"started_at"`
	FinishedAt *time.Time      `json:"finished_at,omitempty"`
	// Backup：成功时生成的备份。
	Backup *backup.Info `json:"backup,omitempty"`
	// Placement：图像各用哪种方式放进备份。
	Placement *backup.Placement `json:"placement,omitempty"`
	// ErrorCategory：失败时的错误类别。
	ErrorCategory string `json:"error_category,omitempty"`
}

// keptBackupTasks：内存里保留最近几个结束的任务。
const keptBackupTasks = 16

// backupTasks 管理手动备份任务。同一时刻最多一个：已有一个在进行时，新的请求得到那一个（不排起一串整份备份）。
type backupTasks struct {
	mu      sync.Mutex
	tasks   []*BackupTask // 旧的在前
	running *BackupTask
	ctx     context.Context
	cancel  context.CancelFunc
	wg      sync.WaitGroup
}

func newBackupTasks() *backupTasks {
	ctx, cancel := context.WithCancel(context.Background())
	return &backupTasks{ctx: ctx, cancel: cancel}
}

// start 开始一个手动备份任务（或返回正在进行的那一个）。run 在任务自己的 context 里执行：请求结束不影响它，Host 关闭时取消。
func (b *backupTasks) start(now time.Time, run func(ctx context.Context) (backup.Result, error)) BackupTask {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.running != nil {
		return *b.running
	}
	id := make([]byte, 8)
	_, _ = rand.Read(id)
	task := &BackupTask{ID: hex.EncodeToString(id), State: BackupTaskRunning, StartedAt: now.UTC()}
	b.tasks = append(b.tasks, task)
	if len(b.tasks) > keptBackupTasks {
		b.tasks = b.tasks[len(b.tasks)-keptBackupTasks:]
	}
	b.running = task
	b.wg.Add(1)
	go func() {
		defer b.wg.Done()
		result, err := run(b.ctx)
		b.mu.Lock()
		defer b.mu.Unlock()
		finished := time.Now().UTC()
		task.FinishedAt = &finished
		if err != nil {
			task.State, task.ErrorCategory = BackupTaskFailed, jobs.Category(err)
		} else {
			task.State = BackupTaskSucceeded
			task.Backup = &backup.Info{Path: result.Path, Manifest: result.Manifest}
			task.Placement = &result.Placement
		}
		b.running = nil
	}()
	return *task
}

// get 返回一个任务的当前状态。
func (b *backupTasks) get(id string) (BackupTask, bool) {
	b.mu.Lock()
	defer b.mu.Unlock()
	for _, task := range b.tasks {
		if task.ID == id {
			return *task, true
		}
	}
	return BackupTask{}, false
}

// stop 取消正在进行的任务并等它结束（backup.Create 会删掉生成到一半的目录），最多等到 ctx 到期。
func (b *backupTasks) stop(ctx context.Context) {
	b.cancel()
	done := make(chan struct{})
	go func() {
		b.wg.Wait()
		close(done)
	}()
	select {
	case <-done:
	case <-ctx.Done():
	}
}
