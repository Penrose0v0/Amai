package adopt

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"time"
)

// JournalFileName 是接管日志在数据目录里的名字。日志先行：每进入一个会改动正式数据的阶段之前先写下它，
// 进程在任何一点被杀，下一次运行（或 serve）都能从日志知道现场停在哪里。
const JournalFileName = "host-adoption.json"

// State 是一次接管的状态。
type State string

const (
	// StateInProgress：接管开始了、还没有到提交点。serve 拒绝启动；下一次 Run 或 Recover 先把现场恢复到接管前。
	StateInProgress State = "in_progress"
	// StateCommitted：到达提交点，数据库由 Host 持有。
	StateCommitted State = "committed"
	// StateRecovered：一次没有完成的接管已经恢复到接管前的状态（数据库仍是 Swift 应用的）。
	StateRecovered State = "recovered"
	// StateRolledBack：接管之后用回滚命令回到了 Swift 的 schema。
	StateRolledBack State = "rolled_back"
)

// Phase 是接管走到的阶段（最后一个完成的）。
type Phase string

const (
	PhaseStarted   Phase = "started"
	PhaseBackup    Phase = "backup"
	PhaseRehearsal Phase = "rehearsal"
	// PhaseAdopting：即将原地改动正式库。从这里开始，恢复要用快照替换数据库。
	PhaseAdopting Phase = "adopting"
	PhaseAdopted  Phase = "adopted"
	PhaseVerified Phase = "verified"
	PhaseCommit   Phase = "commit"
)

// touchesDatabase 报告这个阶段（及之后）是否可能已经改动了正式库。
func (p Phase) touchesDatabase() bool {
	switch p {
	case PhaseAdopting, PhaseAdopted, PhaseVerified, PhaseCommit:
		return true
	}
	return false
}

// Journal 是接管日志的内容。只有状态、时间、路径与名字，没有任何内容。
type Journal struct {
	Version int   `json:"version"`
	State   State `json:"state"`
	Phase   Phase `json:"phase"`
	// Fresh：全新安装，没有可接管的 Swift 数据库（没有备份，回滚只能撤回 schema）。
	Fresh bool `json:"fresh,omitempty"`
	// BackupDir：接管前的备份（数据库快照、图像、墓碑日志、Markdown 记忆、配置、对话记录）。
	BackupDir string `json:"backup_dir,omitempty"`
	// Preexisting：接管开始之前数据目录顶层已有的条目。恢复时删掉其余的（接管过程中新建的）。
	Preexisting []string  `json:"preexisting,omitempty"`
	HostVersion string    `json:"host_version"`
	StartedAt   time.Time `json:"started_at"`
	UpdatedAt   time.Time `json:"updated_at"`
	// CommittedAt：到达提交点的时刻。
	CommittedAt *time.Time `json:"committed_at,omitempty"`
	// RecoveredAt / RolledBackAt：恢复与回滚的时刻。
	RecoveredAt  *time.Time `json:"recovered_at,omitempty"`
	RolledBackAt *time.Time `json:"rolled_back_at,omitempty"`
	// BackupDiscardedAt：用户确认观察期结束、删除了已提交的接管的备份（DiscardBackup）。之后只能按 reverse 回滚。
	BackupDiscardedAt *time.Time `json:"backup_discarded_at,omitempty"`
	// RollbackMode：reverse | snapshot。
	RollbackMode string `json:"rollback_mode,omitempty"`
	// LastError：最近一次失败的类别（不含内容）。
	LastError string `json:"last_error,omitempty"`
}

const journalVersion = 1

// ReadJournal 读出数据目录里的接管日志。没有日志时 ok 为 false。
func ReadJournal(dataDir string) (Journal, bool, error) {
	var j Journal
	data, err := os.ReadFile(filepath.Join(dataDir, JournalFileName))
	if errors.Is(err, os.ErrNotExist) {
		return j, false, nil
	}
	if err != nil {
		return j, false, err
	}
	if err := json.Unmarshal(data, &j); err != nil {
		return j, false, fmt.Errorf("adopt: the adoption journal is unreadable: %w", err)
	}
	if j.Version != journalVersion {
		return j, false, fmt.Errorf("adopt: the adoption journal has version %d; this Host understands %d", j.Version, journalVersion)
	}
	return j, true, nil
}

// Pending 报告数据目录里是否有一次没有完成的接管（serve 据此拒绝启动）。日志读不出来时也按"有"处理：
// 不知道现场停在哪里时不能开始服务。
func Pending(dataDir string) bool {
	j, ok, err := ReadJournal(dataDir)
	if err != nil {
		return true
	}
	return ok && j.State == StateInProgress
}

// writeJournal 原子地写下日志：临时文件、同步、改名、同步目录。返回之后，日志在断电后也在。
func writeJournal(dataDir string, j Journal) error {
	j.Version = journalVersion
	data, err := json.MarshalIndent(j, "", "  ")
	if err != nil {
		return err
	}
	return writeFileDurably(filepath.Join(dataDir, JournalFileName), append(data, '\n'), 0o600)
}

// writeFileDurably 原子地写一个文件并同步它与它所在的目录。
func writeFileDurably(path string, data []byte, mode os.FileMode) error {
	tmp := path + ".tmp"
	file, err := os.OpenFile(tmp, os.O_WRONLY|os.O_CREATE|os.O_TRUNC, mode)
	if err != nil {
		return err
	}
	if _, err := file.Write(data); err != nil {
		_ = file.Close()
		_ = os.Remove(tmp)
		return err
	}
	if err := file.Sync(); err != nil {
		_ = file.Close()
		_ = os.Remove(tmp)
		return err
	}
	if err := file.Close(); err != nil {
		_ = os.Remove(tmp)
		return err
	}
	if err := os.Rename(tmp, path); err != nil {
		_ = os.Remove(tmp)
		return err
	}
	return syncDir(filepath.Dir(path))
}

func syncDir(dir string) error {
	d, err := os.Open(dir)
	if err != nil {
		return err
	}
	defer d.Close()
	// 有的文件系统不支持对目录 fsync：那里改名本身已经是持久的，忽略这种错误。
	_ = d.Sync()
	return nil
}
