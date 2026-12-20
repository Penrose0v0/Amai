package adopt

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/auth"
	"github.com/Penrose0v0/Amai/src/hub/internal/backup"
	"github.com/Penrose0v0/Amai/src/hub/internal/dirlock"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// 回滚：从 Host 回到 Swift 单进程（§8.5）。要求 Host 已停止、接管已经提交。两种做法（D15 待定，两种都提供）：
//
//   - reverse（缺省，§8.5 建议的做法）：原地撤回接管追加的迁移（store.ReverseAdoption），提交点之后的感知数据、活动、记忆、
//     人物与删除都保留；Host 独有的状态（设备、发件流水位、对外 MCP 的令牌、Host 的设置表、变更日志）随之删除。
//   - snapshot：恢复接管前的快照，提交点之后的数据丢失——但**用户在这之后的删除不会被撤销**：先用 Host 打开快照，
//     它按数据目录里当前的墓碑日志重放删除（ADR-0021；store.Open 的 reconcileTombstones），再撤回迁移。
//     回滚前的数据库移进备份目录保留（不自动删除）。
//
// 两种做法结束时数据库都是 Swift 的 v7 schema（对象与列逐项与基线相同），墓碑日志留在数据目录里：以后再次接管时，
// 回滚期间之前的删除照样重放。之后由用户关掉 hostReadPath、用 Swift 应用打开。
//
// 两种做法都把 Host 的对话记录复制回 Swift 的位置（Swift 原来的文件改名保留：接管时它没有被改动，回滚前对话里的删除
// 只在 Host 那份里）。日志记为 rolled_back（回滚的提交点）**之后**，删掉 Host 留在数据目录里的、Swift 不认识的文件
// （removeHostResidue：已复制回去的对话记录的 Host 副本、Host 的 TLS 身份）——提交之前任何一步失败，它们都还在，可以重新回滚。
// 删除中途失败时再次执行 rollback 会补做。host-adoption.json、host.lock、tombstones.journal 按设计保留。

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
	// SetAside：回滚前的数据库（snapshot 做法）与 Swift 原来的对话记录改名保留在哪里。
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
	if ok && journal.State == StateRolledBack {
		// 已经回滚过：只补做提交之后的清理（上一次可能在删除途中失败）。
		if err := removeHostResidue(opts); err != nil {
			return report, err
		}
		return report, ErrNotAdopted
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
		if journal.BackupDiscardedAt != nil {
			return report, errors.New("adopt: the pre-adoption backup was discarded; there is no snapshot to return to (use --mode reverse)")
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

	returned, aside, err := returnChat(ctx, opts, stamp)
	if err != nil {
		return report, fmt.Errorf("adopt: return the assistant history: %w", err)
	}
	report.ChatReturned = returned
	if aside != "" {
		report.SetAside = append(report.SetAside, aside)
	}

	at := now().UTC()
	journal.State, journal.RolledBackAt, journal.RollbackMode, journal.UpdatedAt = StateRolledBack, &at, string(mode), at
	if err := writeJournal(opts.DataDir, journal); err != nil {
		return report, err
	}
	// 回滚已经提交：Host 的文件从这里开始才删。
	if err := removeHostResidue(opts); err != nil {
		return report, fmt.Errorf("adopt: rolled back, but removing the Host's files failed (run the rollback again to finish): %w", err)
	}
	report.Seconds = time.Since(start).Seconds()
	log.Info("adoption rolled back", "mode", string(mode), "dropped_objects", len(reverse.DroppedObjects))
	return report, nil
}

// ErrBackupNeeded：接管还没有提交（或已经回滚），备份仍是恢复所需，不能删除。
var ErrBackupNeeded = errors.New("adopt: the adoption backup is only discarded after a committed adoption")

// DiscardBackup 删除已提交的接管的备份（接管前的数据库快照、图像的 clone、记忆目录与配置的副本、清单）。
//
// 保留规则（§8.8）：失败的接管的备份在恢复成功之后自动删除；已提交的那一份是 snapshot 回滚唯一的依据，自动流程从不删它，
// 直到用户确认观察期结束、执行这一步（`amai-host adoption discard-backup --confirm`）。之后 snapshot 回滚不再可用，
// reverse 回滚不受影响（它不用备份）。备份里含有接管之后被用户删除的内容（B7 同类）：这是删除它的唯一时机。
// snapshot 回滚时移进备份目录的"回滚前的数据库"不在这里：回滚之后日志不再是 committed。
func DiscardBackup(opts Options) (string, error) {
	if err := opts.normalize(); err != nil {
		return "", err
	}
	unlock, err := dirlock.Acquire(filepath.Join(opts.DataDir, dirlock.FileName))
	if errors.Is(err, dirlock.ErrHeld) {
		return "", ErrInUse
	}
	if err != nil {
		return "", err
	}
	defer unlock()
	journal, ok, err := ReadJournal(opts.DataDir)
	if err != nil {
		return "", err
	}
	if !ok || journal.State != StateCommitted {
		return "", ErrBackupNeeded
	}
	if journal.BackupDir == "" {
		return "", nil
	}
	dir := filepath.Clean(journal.BackupDir)
	if !strings.HasPrefix(filepath.Base(dir), "adoption-") {
		return "", fmt.Errorf("adopt: the journal names a backup directory that is not an adoption backup; it was left as it is")
	}
	// 先记下"已删除"：删到一半被打断时，snapshot 回滚不会去用一份残缺的备份；再次执行会把剩下的删掉。
	if journal.BackupDiscardedAt == nil {
		at := time.Now().UTC()
		if opts.Now != nil {
			at = opts.Now().UTC()
		}
		journal.BackupDiscardedAt, journal.UpdatedAt = &at, at
		if err := writeJournal(opts.DataDir, journal); err != nil {
			return "", err
		}
	}
	if err := os.RemoveAll(dir); err != nil {
		return dir, err
	}
	return dir, nil
}

// checkpoint 用 Host 打开一次数据库再关上：重放墓碑日志，并把 WAL 并回主文件。
func checkpoint(ctx context.Context, dir string, log *slog.Logger) error {
	st, err := store.Open(ctx, dir, store.Options{Logger: log})
	if err != nil {
		return err
	}
	return st.Close()
}

// removeHostResidue 删掉回滚之后 Host 留在数据目录里的文件：
//
//   - index/assistant.sqlite（连同 -wal、-shm）：Host 的对话记录副本。只在它已经复制回 Swift 的位置时删（Swift 的根目录不知道、
//     或复制没有发生时留着：那时它是对话记录唯一的一份）。留着已经复制回去的这一份，之后在 Swift 里删除的对话在这里不会随之删除；
//   - index/assistant-recall.sqlite（连同 -wal、-shm）与 index/recall/：Host 的检索索引（助手的、对外 MCP 各个客户端的），
//     可重建的派生数据（Swift 在自己的 index/ 里有一份）；
//   - identity/：Host 的 TLS 私钥与证书。回滚后没有 Host 使用它；再次接管时 Host 生成新的身份（设备需要重新配对）。
//
// index/ 删空之后一并删掉（Swift 的 store/ 里没有这个目录）。
func removeHostResidue(opts Options) error {
	recall := filepath.Join(indexDirectory, recallFileName)
	residue := []string{
		auth.IdentityDirName, recall, recall + "-wal", recall + "-shm", recall + "-journal",
		filepath.Join(indexDirectory, store.PrincipalRecallDirectory),
	}
	hostChat := filepath.Join(opts.DataDir, indexDirectory, chatFileName)
	if opts.SwiftRoot != "" {
		swiftChat := filepath.Join(opts.SwiftRoot, indexDirectory, chatFileName)
		if filepath.Clean(swiftChat) != filepath.Clean(hostChat) && fileExists(swiftChat) {
			residue = append(residue, hostChat, hostChat+"-wal", hostChat+"-shm", hostChat+"-journal")
		}
	}
	var errs []error
	for _, path := range residue {
		if !filepath.IsAbs(path) {
			path = filepath.Join(opts.DataDir, path)
		}
		if err := os.RemoveAll(path); err != nil {
			errs = append(errs, err)
		}
	}
	index := filepath.Join(opts.DataDir, indexDirectory)
	if entries, err := os.ReadDir(index); err == nil && len(entries) == 0 {
		if err := os.Remove(index); err != nil {
			errs = append(errs, err)
		}
	}
	if len(errs) == 0 {
		return syncDir(opts.DataDir)
	}
	return errors.Join(errs...)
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
