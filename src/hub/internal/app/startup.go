package app

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/files"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// StartupFileName：Hub 在升级数据库期间在数据目录里写下的进度（权限 0600，没有内容）。升级耗时随数据增长，期间还没有
// socket 可以握手：监管它的 App 与按需启动它的转发进程据此知道它在工作、不是卡住了。启动完成或失败时删掉；
// 进程被杀时会留下，所以读的一方要核对 pid，并且只在进度还在更新时才继续等。
const StartupFileName = "host-startup.json"

// StartupStatus 是升级数据库的进度。
type StartupStatus struct {
	PID       int       `json:"pid"`
	State     string    `json:"state"`
	Percent   int       `json:"percent"`
	StartedAt time.Time `json:"started_at"`
	UpdatedAt time.Time `json:"updated_at"`
}

// StateUpgradingDatabase 是 StartupStatus.State 目前唯一的取值。
const StateUpgradingDatabase = "upgrading_database"

// startupReporter 写进度文件。写不成不影响升级本身。
type startupReporter struct {
	path   string
	status StartupStatus
}

func newStartupReporter(dataDir string) *startupReporter {
	return &startupReporter{path: filepath.Join(dataDir, StartupFileName)}
}

// progress 是 store.Options.MigrationProgress：百分比变了，或距上次写已满一秒时更新文件。
func (r *startupReporter) progress(p store.MigrationProgress) {
	now := time.Now().UTC()
	if r.status.PID == 0 {
		r.status = StartupStatus{PID: os.Getpid(), State: StateUpgradingDatabase, StartedAt: now}
	} else if p.Percent == r.status.Percent && now.Sub(r.status.UpdatedAt) < time.Second {
		return
	}
	r.status.Percent, r.status.UpdatedAt = p.Percent, now
	data, err := json.Marshal(r.status)
	if err != nil {
		return
	}
	if err := os.WriteFile(r.path+".tmp", append(data, '\n'), 0o600); err != nil {
		return
	}
	_ = files.Replace(r.path+".tmp", r.path)
}

func (r *startupReporter) finish() {
	_ = files.Remove(r.path + ".tmp")
	_ = files.Remove(r.path)
}

// ReadStartupStatus 读出进度。没有正在升级的 Hub 时返回 os.ErrNotExist。
func ReadStartupStatus(dataDir string) (StartupStatus, error) {
	var status StartupStatus
	data, err := os.ReadFile(filepath.Join(dataDir, StartupFileName))
	if err != nil {
		return status, err
	}
	if err := json.Unmarshal(data, &status); err != nil {
		return status, fmt.Errorf("app: the startup file is unreadable: %w", err)
	}
	return status, nil
}

var (
	// ErrDatabaseUpgrade：升级数据库失败。整个升级在一个事务里，数据库与升级之前相同。
	ErrDatabaseUpgrade = errors.New("app: the database upgrade failed; the database is unchanged")
	// ErrDiskSpace：磁盘空间不够升级数据库。什么都没有改动。
	ErrDiskSpace = errors.New("app: not enough disk space to upgrade the database; nothing was changed")
)

// openError 给打开主数据库的错误归类。
func openError(dataDir string, err error) error {
	var de *domain.Error
	if errors.As(err, &de) && de.Kind == domain.KindUnusable {
		switch {
		case store.IsDiskSpaceError(de):
			return fmt.Errorf("%w (%w)", ErrDiskSpace, err)
		case store.IsMigrationError(de):
			return fmt.Errorf("%w (%w)", ErrDatabaseUpgrade, err)
		}
		return fmt.Errorf("app: the database in %s cannot be used (%w); the file was left as it is", dataDir, err)
	}
	return fmt.Errorf("app: open the store: %w", err)
}
