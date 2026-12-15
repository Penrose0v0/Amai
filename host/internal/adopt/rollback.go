package adopt

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"os"
	"path/filepath"
	"time"

	"github.com/Penrose0v0/Amai/host/internal/backup"
	"github.com/Penrose0v0/Amai/host/internal/dirlock"
	"github.com/Penrose0v0/Amai/host/internal/store"
)

// 回滚：从 Host 回到 Swift 单进程（§8.5）。要求 Host 已停止、接管已经提交。两种做法（D15 待定，两种都提供）：
//
//   - reverse（缺省，§8.5 建议的做法）：原地撤回接管追加的迁移（store.ReverseAdoption），提交点之后的感知数据、活动、记忆、
//     人物与删除都保留；Host 独有的状态（设备、发件流水位、对外 MCP 的令牌、Host 的设置表、变更日志）随之删除。
//     Host 的对话记录复制回 Swift 的位置（Swift 原来的文件改名保留）。
//   - snapshot：恢复接管前的快照，提交点之后的数据丢失——但**用户在这之后的删除不会被撤销**：先用 Host 打开快照，
//     它按数据目录里当前的墓碑日志重放删除（ADR-0021；store.Open 的 reconcileTombstones），再撤回迁移。
//     回滚前的数据库移进备份目录保留（不自动删除）。
//
// 两种做法结束时数据库都是 Swift 的 v7 schema（对象与列逐项与基线相同），墓碑日志留在数据目录里：以后再次接管时，
// 回滚期间之前的删除照样重放。之后由用户关掉 hostReadPath、用 Swift 应用打开。

// RollbackMode 是回滚的做法。
type RollbackMode string

const (
	RollbackReverse  RollbackMode = "reverse"
	RollbackSnapshot RollbackMode = "snapshot"
)

// RollbackReport 是一次回滚的结果。只有数量、名字与路径。
type RollbackReport struct {
	Mode    RollbackMode        `json:"mode"`
	Reverse store.ReverseReport `json:"reverse"`
	// TombstonesReplayed：snapshot 做法里，快照之后的墓碑编号区间内重放的个数（墓碑日志里比快照新的）。
	TombstonesReplayed int64 `json:"tombstones_replayed"`
	// SetAside：回滚前的数据库（snapshot 做法）与 Swift 原来的对话记录（reverse 做法）改名保留在哪里。
	SetAside []string `json:"set_aside,omitempty"`
	// ChatReturned：Host 的对话记录复制回了 Swift 的位置。
	ChatReturned bool    `json:"chat_returned,omitempty"`
	Seconds      float64 `json:"seconds"`
}

// ErrNotAdopted：没有已提交的接管可以回滚。
var ErrNotAdopted = errors.New("adopt: there is no committed adoption to roll back")

// Rollback 见本文件开头。
func Rollback(ctx context.Context, opts Options, mode RollbackMode) (RollbackReport, error) {
	start := time.Now()
	report := RollbackReport{Mode: mode}
	if mode != RollbackReverse && mode != RollbackSnapshot {
		return report, fmt.Errorf("adopt: unknown rollback mode %q (reverse | snapshot)", mode)
	}
	if err := opts.normalize(); err != nil {
		return report, err
	}
	log := opts.Logger
	if log == nil {
		log = slog.Default()
	}
	now := opts.Now
	if now == nil {
		now = time.Now
	}
	unlock, err := dirlock.Acquire(filepath.Join(opts.DataDir, dirlock.FileName))
	if errors.Is(err, dirlock.ErrHeld) {
		return report, ErrInUse
	}
	if err != nil {
		return report, err
	}
	defer unlock()
	if backup.RestorePending(opts.DataDir) {
		return report, backup.ErrRestorePending
	}
	journal, ok, err := ReadJournal(opts.DataDir)
	if err != nil {
		return report, err
	}
	if !ok || journal.State != StateCommitted {
		return report, ErrNotAdopted
	}
	dbFile := filepath.Join(opts.DataDir, store.DatabaseFileName)
	if lineage, err := store.InspectLineage(ctx, opts.DataDir); err != nil {
		return report, err
	} else if lineage != store.LineageHost {
		return report, ErrNotAdopted
	}
	if err := probeExclusive(dbFile); err != nil {
		return report, ErrInUse
	}
	stamp := now().UTC().Format("20060102-150405")

	switch mode {
	case RollbackSnapshot:
		if journal.Fresh || journal.BackupDir == "" {
			return report, errors.New("adopt: this installation started fresh; there is no pre-adoption snapshot (use --mode reverse)")
		}
		manifest, err := readManifest(journal.BackupDir)
		if err != nil {
			return report, fmt.Errorf("adopt: the adoption backup is unreadable: %w", err)
		}
		if err := verifyEntry(journal.BackupDir, manifest.Database); err != nil {
			return report, err
		}
		// 回滚前的数据库（含提交点之后的数据）先检查点，再整体移进备份目录。
		if err := checkpoint(ctx, opts.DataDir, log); err != nil {
			return report, err
		}
		aside := filepath.Join(journal.BackupDir, "host-before-rollback-"+stamp+".sqlite")
		if err := os.Rename(dbFile, aside); err != nil {
			return report, err
		}
		for _, suffix := range []string{"-wal", "-shm"} {
			_ = os.Remove(dbFile + suffix)
		}
		report.SetAside = append(report.SetAside, aside)
		if err := copyFile(filepath.Join(journal.BackupDir, snapshotFileName), dbFile, 0o600); err != nil {
			return report, err
		}
		// 用 Host 打开快照：追加的迁移再执行一次，并按**当前的**墓碑日志重放快照之后的删除。
		st, err := store.Open(ctx, opts.DataDir, store.Options{Logger: log, Now: opts.Now})
		if err != nil {
			return report, fmt.Errorf("adopt: open the restored snapshot: %w", err)
		}
		latest, err := st.LatestTombstoneSeq(ctx)
		if closeErr := st.Close(); err == nil {
			err = closeErr
		}
		if err != nil {
			return report, err
		}
		report.TombstonesReplayed = latest - manifest.LatestTombstoneSeq
	case RollbackReverse:
		// 先让 Host 自己打开一次：上一次运行没有补完的删除在撤回之前补完。
		if err := checkpoint(ctx, opts.DataDir, log); err != nil {
			return report, err
		}
	}

	reverse, err := store.ReverseAdoption(ctx, opts.DataDir)
	report.Reverse = reverse
	if err != nil {
		return report, fmt.Errorf("adopt: reverse the Host migrations: %w", err)
	}
	if problems, err := store.CheckFile(ctx, dbFile, false); err != nil {
		return report, err
	} else if len(problems) > 0 {
		return report, fmt.Errorf("adopt: the rolled-back database fails its integrity check (%d problems)", len(problems))
	}

	if mode == RollbackReverse {
		returned, aside, err := returnChat(ctx, opts, stamp)
		if err != nil {
			return report, fmt.Errorf("adopt: return the assistant history: %w", err)
		}
		report.ChatReturned = returned
		if aside != "" {
			report.SetAside = append(report.SetAside, aside)
		}
	}

	at := now().UTC()
	journal.State, journal.RolledBackAt, journal.RollbackMode, journal.UpdatedAt = StateRolledBack, &at, string(mode), at
	if err := writeJournal(opts.DataDir, journal); err != nil {
		return report, err
	}
	report.Seconds = time.Since(start).Seconds()
	log.Info("adoption rolled back", "mode", string(mode), "dropped_objects", len(reverse.DroppedObjects))
	return report, nil
}

// checkpoint 用 Host 打开一次数据库再关上：重放墓碑日志，并把 WAL 并回主文件。
func checkpoint(ctx context.Context, dir string, log *slog.Logger) error {
	st, err := store.Open(ctx, dir, store.Options{Logger: log})
	if err != nil {
		return err
	}
	return st.Close()
}

// returnChat 把 Host 的对话记录复制回 Swift 的位置；Swift 原来的文件改名保留。
func returnChat(ctx context.Context, opts Options, stamp string) (bool, string, error) {
	if opts.SwiftRoot == "" {
		return false, "", nil
	}
	src := filepath.Join(opts.DataDir, indexDirectory, chatFileName)
	dst := filepath.Join(opts.SwiftRoot, indexDirectory, chatFileName)
	if !fileExists(src) || filepath.Clean(src) == filepath.Clean(dst) {
		return false, "", nil
	}
	if err := os.MkdirAll(filepath.Dir(dst), 0o700); err != nil {
		return false, "", err
	}
	staged := dst + ".rollback"
	_ = os.Remove(staged)
	if err := store.SnapshotFile(ctx, src, staged); err != nil {
		return false, "", err
	}
	aside := ""
	if fileExists(dst) {
		aside = dst + ".before-rollback-" + stamp
		if err := os.Rename(dst, aside); err != nil {
			return false, "", err
		}
		for _, suffix := range []string{"-wal", "-shm"} {
			_ = os.Rename(dst+suffix, aside+suffix)
		}
	}
	if err := os.Rename(staged, dst); err != nil {
		return false, aside, err
	}
	return true, aside, nil
}

// Status 是数据目录的接管状态（`amai-host adoption status`）。
type Status struct {
	Lineage string   `json:"lineage"`
	Journal *Journal `json:"journal,omitempty"`
	// Pending：有一次没有完成的接管（serve 拒绝启动，先 recover 或重新 run）。
	Pending bool `json:"pending"`
}

// ReadStatus 只读地报告数据目录的接管状态。
func ReadStatus(ctx context.Context, dataDir string) (Status, error) {
	var s Status
	lineage, err := store.InspectLineage(ctx, dataDir)
	if err != nil {
		return s, err
	}
	s.Lineage = map[store.Lineage]string{
		store.LineageAbsent: "absent", store.LineageHost: "host", store.LineageSwift: "swift", store.LineageUnknown: "unknown",
	}[lineage]
	journal, ok, err := ReadJournal(dataDir)
	if err != nil {
		s.Pending = true
		return s, err
	}
	if ok {
		s.Journal = &journal
		s.Pending = journal.State == StateInProgress
	}
	return s, nil
}
