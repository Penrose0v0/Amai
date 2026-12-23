// Package adopt 是 Go Hub 接管 Swift 应用主数据库的流程（docs/host-client-architecture.md §8.4）与回滚（§8.5）。
//
// 形状沿用 AmaiUpgrade 已经验证过的做法（Sources/AmaiUpgrade/UpgradeMigration.swift）：日志先行、演练、单一提交点、
// 提交前可完整恢复。
//
//	预检 → 备份（数据库快照、图像、墓碑日志、Markdown 记忆、配置、对话记录，带清单）→ 演练（在快照的副本上接管并核对）
//	→ 接管正式库（追加的迁移、全文索引重建、导入配置里属于 Hub 的项、并入对话记录）→ 核对 → 提交点
//
// 提交点之前任何一步失败、或进程在任何一点被杀：正式库恢复成接管前的快照，接管过程中新建的文件删掉，图像与记忆目录不动；
// 备份留在原处（不自动删除任何数据）。被杀的情况由下一次 Run、Recover 或 serve 的拒绝启动发现（日志停在 in_progress）。
//
// 数据目录就是 Swift 应用的 store/ 目录（主数据库与图像都在原处，§8.4"不变的东西"），Hub 原地接管，不复制。
package adopt

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/blob"
	"github.com/Penrose0v0/Amai/src/hub/internal/dirlock"
	"github.com/Penrose0v0/Amai/src/hub/internal/diskspace"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// Options 配置一次接管。
type Options struct {
	// DataDir：Swift 应用的 store/ 目录，接管后就是 Hub 的数据目录。必需。
	DataDir string
	// SwiftRoot：Swift 应用的数据根目录（~/Library/Application Support/Amai：config.json、index/assistant.sqlite）。
	// 为空时取 DataDir 的上一级。
	SwiftRoot string
	// MemoryDir：Markdown 记忆目录（要备份，接管后 Hub 往这里导出）。为空时取 config.json 的 memory.root，没有时是 ~/.amai/memory。
	MemoryDir string
	// BackupRoot：备份放在哪个目录下（每次接管一个子目录 adoption-<时刻>）。为空时是 SwiftRoot。不能在 DataDir 里面。
	BackupRoot string
	// HostVersion 写进日志。
	HostVersion string
	Logger      *slog.Logger
	Now         func() time.Time
	// Hook 只供测试与故障注入：在每个检查点调用（见 Checkpoints）。返回 ErrSimulatedCrash 时 Run 立即返回、不做任何收尾，
	// 模拟进程在这一点被杀；返回其他错误时按普通的失败处理（恢复到接管前）。
	Hook func(checkpoint string) error
	// Home 只供测试：展开 config.json 里的 ~。为空时取当前用户的主目录。
	Home string
}

// Checkpoints 是 Run 依次经过的检查点（Hook 的参数）。故障注入在每一点各做一次。
var Checkpoints = []string{
	"preflight", "journal.started", "backup.database", "backup.blobs", "backup.memory", "backup.done",
	"rehearsal.done", "journal.adopting", "adopt.migrated", "adopt.settings", "adopt.chat", "verify.done", "commit.done",
}

// ErrSimulatedCrash：Hook 返回它时 Run 当作进程在这一点被杀（只供测试）。
var ErrSimulatedCrash = errors.New("adopt: simulated crash")

// ErrInUse：另一个进程打开着数据库（Swift 应用、进程内模式的 amai-mcp），或者 Hub 正在运行。
var ErrInUse = errors.New("adopt: the database is in use by another process; quit Amai and any amai-mcp client first")

// ErrNotEnoughSpace：磁盘空间不够做快照与演练。
var ErrNotEnoughSpace = errors.New("adopt: not enough free disk space for the backup and the rehearsal")

// ErrLegacyData：有 v0.2.x 的旧数据（Markdown 记忆或旧的抽取结果）还没迁移——没有主数据库，或者 Swift 的数据库
// 还没有"数据库是记忆的真相"的标记（v0.3.x 的应用内迁移没做或没做完）。Hub 不迁移它们：
// 必须先安装 v0.3.x，由它在应用内完成迁移，再升级。没有做任何改动。
var ErrLegacyData = errors.New("adopt: data from Amai v0.2.x has not been migrated; install Amai v0.3.x first to migrate it")

// Outcome 是一次 Run 的结局。
type Outcome string

const (
	// OutcomeAdopted：这一次完成了接管。
	OutcomeAdopted Outcome = "adopted"
	// OutcomeFresh：没有 Swift 的数据库（全新安装）：没有东西要接管，Hub 启动时新建。
	OutcomeFresh Outcome = "fresh"
	// OutcomeAlreadyHub：数据库已经由 Hub 持有（之前接管过，或由 Hub 新建）。
	OutcomeAlreadyHub Outcome = "already_host"
)

// Report 是一次 Run 的结果。只有数量、路径与哈希，没有内容。
type Report struct {
	Outcome   Outcome `json:"outcome"`
	BackupDir string  `json:"backup_dir,omitempty"`
	// Recovered：开始之前先恢复了一次没有完成的接管。
	Recovered    bool          `json:"recovered,omitempty"`
	Rehearsal    *Verification `json:"rehearsal,omitempty"`
	Verification *Verification `json:"verification,omitempty"`
	// SettingsImported：从 config.json 导入了 Hub 的设置；ChatImported：并入了助手的对话记录。
	SettingsImported bool    `json:"settings_imported,omitempty"`
	ChatImported     bool    `json:"chat_imported,omitempty"`
	BlobFiles        int     `json:"blob_files,omitempty"`
	MemoryFiles      int     `json:"memory_files,omitempty"`
	Seconds          float64 `json:"seconds"`
}

// Manifest 是接管备份的清单（备份目录里的 adoption-manifest.json）。
type Manifest struct {
	Version   int       `json:"version"`
	CreatedAt time.Time `json:"created_at"`
	DataDir   string    `json:"data_dir"`
	SwiftRoot string    `json:"swift_root"`
	MemoryDir string    `json:"memory_dir"`
	// Database 是数据库快照（amai.sqlite）。Fingerprints 是它的基线表指纹。
	Database     FileEntry                         `json:"database"`
	Fingerprints map[string]store.TableFingerprint `json:"fingerprints"`
	// Blobs：图像目录（blobs/…）。Memory：Markdown 记忆目录（memory/…）。
	Blobs  []FileEntry `json:"blobs"`
	Memory []FileEntry `json:"memory"`
	// Config、Chat、TombstoneJournal：config.json、对话记录快照、墓碑日志（有才有）。
	Config           *FileEntry `json:"config,omitempty"`
	Chat             *FileEntry `json:"chat,omitempty"`
	TombstoneJournal *FileEntry `json:"tombstone_journal,omitempty"`
	// LatestTombstoneSeq：快照里最大的墓碑编号。
	LatestTombstoneSeq int64 `json:"latest_tombstone_seq"`
}

const (
	manifestFileName = "adoption-manifest.json"
	snapshotFileName = "amai.sqlite"
	chatSnapshotName = "assistant.sqlite"
	tombstoneJournal = "tombstones.journal"
	indexDirectory   = "index"
	chatFileName     = "assistant.sqlite"
	// recallFileName：Hub 的助手检索索引（internal/app 的 recallFileName）。
	recallFileName      = "assistant-recall.sqlite"
	swiftConfigFileName = "config.json"
	manifestVersion     = 1
)

type run struct {
	opts    Options
	log     *slog.Logger
	now     func() time.Time
	journal Journal
	dbFile  string
}

func (o *Options) normalize() error {
	if o.DataDir == "" {
		return errors.New("adopt: the data directory is not configured")
	}
	abs, err := filepath.Abs(o.DataDir)
	if err != nil {
		return err
	}
	o.DataDir = abs
	// 标准布局（<Swift 根目录>/store）里 Swift 根目录就是上一级；其他位置（测试、手工复制的副本）不猜，
	// 不去读上一级目录里不相干的 config.json 或对话记录。
	if o.SwiftRoot == "" && filepath.Base(o.DataDir) == "store" {
		o.SwiftRoot = filepath.Dir(o.DataDir)
	}
	if o.SwiftRoot != "" {
		if o.SwiftRoot, err = filepath.Abs(o.SwiftRoot); err != nil {
			return err
		}
	}
	if o.BackupRoot == "" {
		o.BackupRoot = o.DataDir + "-adoption-backups"
	}
	if o.BackupRoot, err = filepath.Abs(o.BackupRoot); err != nil {
		return err
	}
	if rel, err := filepath.Rel(o.DataDir, o.BackupRoot); err == nil && (rel == "." || !startsWithParent(rel)) {
		return errors.New("adopt: the backup directory must not be inside the data directory")
	}
	if o.Home == "" {
		if o.Home, err = os.UserHomeDir(); err != nil {
			return err
		}
	}
	return nil
}

func startsWithParent(rel string) bool {
	return rel == ".." || len(rel) > 3 && rel[:3] == ".."+string(filepath.Separator)
}

func (r *run) hook(checkpoint string) error {
	if r.opts.Hook == nil {
		return nil
	}
	return r.opts.Hook(checkpoint)
}

func (r *run) setPhase(phase Phase) error {
	r.journal.Phase = phase
	r.journal.UpdatedAt = r.now().UTC()
	return writeJournal(r.opts.DataDir, r.journal)
}

// Run 接管 DataDir 里 Swift 应用的主数据库。见包注释。要求没有 Hub 在运行、没有其他进程打开着数据库。
// 一次没有完成的接管先恢复，再从头开始。已经接管过或没有 Swift 数据库时什么都不改，报告相应的结局。
func Run(ctx context.Context, opts Options) (Report, error) {
	start := time.Now()
	if err := opts.normalize(); err != nil {
		return Report{}, err
	}
	r := &run{opts: opts, log: opts.Logger, now: opts.Now, dbFile: filepath.Join(opts.DataDir, store.DatabaseFileName)}
	if r.log == nil {
		r.log = slog.Default()
	}
	if r.now == nil {
		r.now = time.Now
	}
	if err := os.MkdirAll(opts.DataDir, 0o700); err != nil {
		return Report{}, err
	}
	unlock, err := dirlock.Acquire(filepath.Join(opts.DataDir, dirlock.FileName))
	if errors.Is(err, dirlock.ErrHeld) {
		return Report{}, ErrInUse
	}
	if err != nil {
		return Report{}, err
	}
	defer unlock()

	report := Report{}
	finish := func() (Report, error) {
		report.Seconds = time.Since(start).Seconds()
		return report, nil
	}

	journal, ok, err := ReadJournal(opts.DataDir)
	if err != nil {
		return report, err
	}
	if ok && journal.State == StateInProgress {
		r.log.Warn("an adoption did not finish; restoring the state before it", "phase", string(journal.Phase))
		if err := recoverLocked(ctx, opts, r.log, r.now, journal); err != nil {
			return report, fmt.Errorf("adopt: recover the interrupted adoption: %w", err)
		}
		report.Recovered = true
	} else if ok && journal.State == StateRecovered {
		// 上一次恢复之后没能删掉的备份（新的接管会覆盖日志，之后就找不到它了）。
		removeFailedBackup(opts, r.log, journal)
	}

	lineage, err := store.InspectLineage(ctx, opts.DataDir)
	if err != nil {
		return report, err
	}
	switch lineage {
	case store.LineageAbsent:
		// 全新安装：没有东西要接管。日志记成已提交（没有备份），之后的回滚只能撤回 schema。
		if !ok || journal.State != StateCommitted {
			// 没有数据库、却有 v0.2.x 的旧数据：Hub 不实现 v0.2 的迁移（§8.4 的升级路径约束），必须先装 v0.3.x 完成迁移。
			// 在这里建库会让旧记忆与 Hub 的导出混在同一个目录里，所以什么都不建、不动，交给调用方说明。
			if legacy := r.legacyData(); legacy.present() {
				r.log.Warn("legacy (v0.2.x) data found and no database; refusing", "memory_files", legacy.MemoryFiles, "extracted_days", legacy.ExtractedDays)
				return report, fmt.Errorf("%w (%d memory files, %d extracted days)", ErrLegacyData, legacy.MemoryFiles, legacy.ExtractedDays)
			}
			// 新建数据库并写入设置：与接管时同一套导入（config.json 有就读它，没有就是缺省值——
			// 记忆目录作为导出目录等）。否则全新安装的 Hub 设置表是空的，不往记忆目录导出。
			if err := os.MkdirAll(opts.DataDir, 0o700); err != nil {
				return report, err
			}
			st, err := store.Open(ctx, opts.DataDir, store.Options{Logger: r.log, Now: opts.Now})
			if err != nil {
				return report, fmt.Errorf("adopt: create the database: %w", err)
			}
			imported, err := r.importSettings(ctx, st)
			if closeErr := st.Close(); err == nil {
				err = closeErr
			}
			if err != nil {
				return report, fmt.Errorf("adopt: import settings: %w", err)
			}
			report.SettingsImported = imported
			now := r.now().UTC()
			j := Journal{State: StateCommitted, Phase: PhaseCommit, Fresh: true, HostVersion: opts.HostVersion,
				StartedAt: now, UpdatedAt: now, CommittedAt: &now}
			if err := writeJournal(opts.DataDir, j); err != nil {
				return report, err
			}
		}
		report.Outcome = OutcomeFresh
		return finish()
	case store.LineageHub:
		report.Outcome = OutcomeAlreadyHub
		return finish()
	case store.LineageUnknown:
		return report, fmt.Errorf("adopt: %s is not a database this Hub can adopt; it was left as it is", r.dbFile)
	}

	// 预检。
	if err := r.preflight(ctx); err != nil {
		return report, err
	}
	if err := r.hook("preflight"); err != nil {
		return report, err
	}

	preexisting, err := topLevelEntries(opts.DataDir)
	if err != nil {
		return report, err
	}
	preexisting = slices.DeleteFunc(preexisting, func(name string) bool { return name == JournalFileName || name == JournalFileName+".tmp" })
	now := r.now().UTC()
	r.journal = Journal{
		State: StateInProgress, Phase: PhaseStarted, HostVersion: opts.HostVersion, StartedAt: now, UpdatedAt: now,
		Preexisting: preexisting,
	}
	if err := os.MkdirAll(opts.BackupRoot, 0o700); err != nil {
		return report, err
	}
	if r.journal.BackupDir, err = os.MkdirTemp(opts.BackupRoot, "adoption-"+now.Format("20060102-150405")+"-"); err != nil {
		return report, err
	}
	if err := writeJournal(opts.DataDir, r.journal); err != nil {
		return report, err
	}
	report.BackupDir = r.journal.BackupDir

	if err := r.adopt(ctx, &report); err != nil {
		if errors.Is(err, ErrSimulatedCrash) {
			return report, err
		}
		r.log.Error("adoption failed; restoring the state before it", "phase", string(r.journal.Phase), "error", err.Error())
		r.journal.LastError = errorCategory(err)
		if recoverErr := recoverLocked(ctx, opts, r.log, r.now, r.journal); recoverErr != nil {
			return report, errors.Join(err, fmt.Errorf("adopt: restoring the state before the adoption also failed (run `amai-hub adoption recover`): %w", recoverErr))
		}
		if _, statErr := os.Stat(report.BackupDir); errors.Is(statErr, os.ErrNotExist) {
			report.BackupDir = ""
		}
		return report, err
	}
	report.Outcome = OutcomeAdopted
	return finish()
}

func errorCategory(err error) string {
	switch {
	case errors.Is(err, ErrInUse):
		return "in_use"
	case errors.Is(err, ErrNotEnoughSpace):
		return "disk_space"
	case errors.Is(err, context.Canceled), errors.Is(err, context.DeadlineExceeded):
		return "cancelled"
	}
	return "failed"
}

func (r *run) preflight(ctx context.Context) error {
	if err := probeExclusive(r.dbFile); err != nil {
		if errors.Is(err, errInUse) {
			return ErrInUse
		}
		return err
	}
	if err := store.CheckSwiftMigrations(ctx, r.dbFile); err != nil {
		return err
	}
	// v0.3.x 在应用内迁移 v0.2.x 的记忆，迁移完成时写下"数据库是记忆的真相"；全新安装一开始就写。没有标记而有旧数据：
	// 迁移没做或在途中被打断（v0.3.x 会恢复现场再迁移）。接管它会让 Hub 的导出与没迁移的旧记忆混在同一个目录里。
	switched, err := store.SwiftMemoryTruthSwitched(ctx, r.dbFile)
	if err != nil {
		return err
	}
	if legacy := r.legacyData(); !switched && legacy.present() {
		r.log.Warn("legacy (v0.2.x) data has not been migrated into the Swift database; refusing", "memory_files", legacy.MemoryFiles, "extracted_days", legacy.ExtractedDays)
		return fmt.Errorf("%w (%d memory files, %d extracted days)", ErrLegacyData, legacy.MemoryFiles, legacy.ExtractedDays)
	}
	problems, err := store.CheckFile(ctx, r.dbFile, false)
	if err != nil {
		return err
	}
	if len(problems) > 0 {
		return fmt.Errorf("adopt: the Swift database fails its integrity check (%d problems); it was left as it is", len(problems))
	}
	// 空间：快照 + 演练的副本（各约一个数据库的大小）+ 余量；图像与记忆目录在 APFS 上是写时复制，不占空间，
	// 其他文件系统上要整份复制。
	if err := os.MkdirAll(r.opts.BackupRoot, 0o700); err != nil {
		return err
	}
	dbSize := fileSize(r.dbFile) + fileSize(r.dbFile+"-wal")
	need := 2*dbSize + 64<<20
	if !cloneSupported(r.opts.BackupRoot) {
		blobs, _ := treeSize(filepath.Join(r.opts.DataDir, blob.DirectoryName))
		memory, _ := treeSize(r.memoryDir())
		need += blobs + memory
	}
	free, err := diskspace.Free(r.opts.BackupRoot)
	if err != nil {
		return err
	}
	if free < need {
		return fmt.Errorf("%w (need %d MB, have %d MB)", ErrNotEnoughSpace, need>>20, free>>20)
	}
	return nil
}

func fileSize(path string) int64 {
	info, err := os.Stat(path)
	if err != nil {
		return 0
	}
	return info.Size()
}

// memoryDir 是要备份的 Markdown 记忆目录：显式给出的，或 Swift 根目录里 config.json 的 memory.root（没有写时是 ~/.amai/memory）。
// 没有给出、也没有 config.json 时为空：不知道记忆目录在哪里，就不去碰任何记忆目录。
func (r *run) memoryDir() string {
	if r.opts.MemoryDir != "" {
		return r.opts.MemoryDir
	}
	if r.opts.SwiftRoot == "" {
		return ""
	}
	cfg, ok, err := readSwiftConfig(filepath.Join(r.opts.SwiftRoot, swiftConfigFileName))
	if err != nil || !ok {
		return ""
	}
	return cfg.memoryRoot(r.opts.Home)
}

// swiftFile 是 Swift 根目录里的一个文件；没有 Swift 根目录时为空。
func (r *run) swiftFile(parts ...string) string {
	if r.opts.SwiftRoot == "" {
		return ""
	}
	return filepath.Join(append([]string{r.opts.SwiftRoot}, parts...)...)
}

func (r *run) adopt(ctx context.Context, report *Report) error {
	if err := r.hook("journal.started"); err != nil {
		return err
	}
	backupDir := r.journal.BackupDir
	manifest, err := r.backup(ctx, backupDir)
	if err != nil {
		return fmt.Errorf("adopt: backup: %w", err)
	}
	report.BlobFiles, report.MemoryFiles = len(manifest.Blobs), len(manifest.Memory)
	if err := r.setPhase(PhaseBackup); err != nil {
		return err
	}
	if err := r.hook("backup.done"); err != nil {
		return err
	}

	// 演练：在快照的副本上走一遍接管并核对。发现差异到此为止，正式库不动。
	rehearsal, err := r.rehearse(ctx, backupDir, manifest)
	report.Rehearsal = &rehearsal
	if err != nil {
		return fmt.Errorf("adopt: rehearsal: %w", err)
	}
	if err := rehearsal.err("rehearsal"); err != nil {
		return err
	}
	if err := r.setPhase(PhaseRehearsal); err != nil {
		return err
	}
	if err := r.hook("rehearsal.done"); err != nil {
		return err
	}

	// 接管正式库。先写日志：从这里开始，恢复要用快照替换数据库。
	if err := r.setPhase(PhaseAdopting); err != nil {
		return err
	}
	if err := r.hook("journal.adopting"); err != nil {
		return err
	}
	st, err := store.Open(ctx, r.opts.DataDir, store.Options{Logger: r.log, Now: r.opts.Now})
	if err != nil {
		return fmt.Errorf("adopt: open the database: %w", err)
	}
	if err := r.hook("adopt.migrated"); err != nil {
		_ = st.Close()
		return err
	}
	imported, err := r.importSettings(ctx, st)
	if closeErr := st.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		return fmt.Errorf("adopt: import settings: %w", err)
	}
	report.SettingsImported = imported
	if err := r.hook("adopt.settings"); err != nil {
		return err
	}
	chat, err := r.importChat(ctx)
	if err != nil {
		return fmt.Errorf("adopt: import the assistant history: %w", err)
	}
	report.ChatImported = chat
	if err := r.setPhase(PhaseAdopted); err != nil {
		return err
	}
	if err := r.hook("adopt.chat"); err != nil {
		return err
	}

	verification, err := Compare(ctx, filepath.Join(backupDir, snapshotFileName), manifest.Fingerprints, r.dbFile)
	report.Verification = &verification
	if err != nil {
		return fmt.Errorf("adopt: verify: %w", err)
	}
	if err := verification.err("post-adoption"); err != nil {
		return err
	}
	if err := r.setPhase(PhaseVerified); err != nil {
		return err
	}
	if err := r.hook("verify.done"); err != nil {
		return err
	}

	// 提交点。
	committed := r.now().UTC()
	r.journal.State, r.journal.Phase, r.journal.CommittedAt, r.journal.LastError = StateCommitted, PhaseCommit, &committed, ""
	r.journal.UpdatedAt = committed
	if err := writeJournal(r.opts.DataDir, r.journal); err != nil {
		return err
	}
	r.log.Info("adoption committed", "backup", backupDir, "tables", verification.Tables, "rows", verification.Rows, "probes", verification.Probes)
	return r.hook("commit.done")
}

// backup 生成接管前的备份。快照之后才复制图像：图像文件落盘后从不原地修改，没有 Hub 在运行，快照引用的文件不会被删。
func (r *run) backup(ctx context.Context, dir string) (Manifest, error) {
	m := Manifest{Version: manifestVersion, CreatedAt: r.now().UTC(), DataDir: r.opts.DataDir, SwiftRoot: r.opts.SwiftRoot}
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return m, err
	}
	snapshot := filepath.Join(dir, snapshotFileName)
	if err := store.SnapshotFile(ctx, r.dbFile, snapshot); err != nil {
		return m, err
	}
	sum, size, err := hashFile(snapshot)
	if err != nil {
		return m, err
	}
	m.Database = FileEntry{Path: snapshotFileName, SHA256: sum, Size: size}
	if m.Fingerprints, err = store.BaselineFingerprints(ctx, snapshot, true); err != nil {
		return m, err
	}
	summary, err := store.InspectDatabase(ctx, snapshot, true)
	if err == nil {
		m.LatestTombstoneSeq = summary.LatestTombstoneSeq
	}
	if err := r.hook("backup.database"); err != nil {
		return m, err
	}

	if m.Blobs, err = copyTree(filepath.Join(r.opts.DataDir, blob.DirectoryName), filepath.Join(dir, blob.DirectoryName), blob.DirectoryName); err != nil {
		return m, fmt.Errorf("images: %w", err)
	}
	// 墓碑日志（ADR-0021）：Swift 时代没有；有的话（之前接管、回滚过）原样带上。恢复时用的是数据目录里**当前的**日志。
	if _, err := os.Stat(filepath.Join(r.opts.DataDir, tombstoneJournal)); err == nil {
		if err := copyFile(filepath.Join(r.opts.DataDir, tombstoneJournal), filepath.Join(dir, tombstoneJournal), 0o600); err != nil {
			return m, err
		}
		sum, size, err := hashFile(filepath.Join(dir, tombstoneJournal))
		if err != nil {
			return m, err
		}
		m.TombstoneJournal = &FileEntry{Path: tombstoneJournal, SHA256: sum, Size: size}
	}
	if err := r.hook("backup.blobs"); err != nil {
		return m, err
	}

	if m.MemoryDir = r.memoryDir(); m.MemoryDir != "" {
		if m.Memory, err = copyTree(m.MemoryDir, filepath.Join(dir, "memory"), "memory"); err != nil {
			return m, fmt.Errorf("memory directory: %w", err)
		}
	}
	if config := r.swiftFile(swiftConfigFileName); config != "" && fileExists(config) {
		if err := copyFile(config, filepath.Join(dir, swiftConfigFileName), 0o600); err != nil {
			return m, err
		}
		sum, size, err := hashFile(filepath.Join(dir, swiftConfigFileName))
		if err != nil {
			return m, err
		}
		m.Config = &FileEntry{Path: swiftConfigFileName, SHA256: sum, Size: size}
	}
	if chat := r.swiftFile(indexDirectory, chatFileName); chat != "" && fileExists(chat) {
		if err := store.SnapshotFile(ctx, chat, filepath.Join(dir, chatSnapshotName)); err != nil {
			return m, fmt.Errorf("assistant history: %w", err)
		}
		sum, size, err := hashFile(filepath.Join(dir, chatSnapshotName))
		if err != nil {
			return m, err
		}
		m.Chat = &FileEntry{Path: chatSnapshotName, SHA256: sum, Size: size}
	}
	if err := r.hook("backup.memory"); err != nil {
		return m, err
	}
	data, err := json.MarshalIndent(m, "", "  ")
	if err != nil {
		return m, err
	}
	if err := writeFileDurably(filepath.Join(dir, manifestFileName), append(data, '\n'), 0o600); err != nil {
		return m, err
	}
	return m, nil
}

// rehearse 在快照的副本上执行接管（迁移、全文索引重建）并与快照比较。副本用完即删。
func (r *run) rehearse(ctx context.Context, backupDir string, m Manifest) (Verification, error) {
	dir := filepath.Join(backupDir, "rehearsal")
	_ = os.RemoveAll(dir)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return Verification{}, err
	}
	defer os.RemoveAll(dir)
	if err := copyFile(filepath.Join(backupDir, snapshotFileName), filepath.Join(dir, store.DatabaseFileName), 0o600); err != nil {
		return Verification{}, err
	}
	st, err := store.Open(ctx, dir, store.Options{Logger: r.log, Now: r.opts.Now})
	if err != nil {
		return Verification{}, err
	}
	if _, err := r.importSettings(ctx, st); err != nil {
		_ = st.Close()
		return Verification{}, err
	}
	if err := st.Close(); err != nil {
		return Verification{}, err
	}
	if m.Chat != nil {
		// 在副本上试开（打开会写 WAL 设置）：备份里的文件保持与清单相符。
		trial := filepath.Join(dir, chatSnapshotName)
		if err := copyFile(filepath.Join(backupDir, chatSnapshotName), trial, 0o600); err != nil {
			return Verification{}, err
		}
		chat, err := store.OpenChatSessions(ctx, trial)
		if err != nil {
			return Verification{}, fmt.Errorf("the assistant history cannot be opened by the Hub: %w", err)
		}
		_ = chat.Close()
	}
	return Compare(ctx, filepath.Join(backupDir, snapshotFileName), m.Fingerprints, filepath.Join(dir, store.DatabaseFileName))
}

// importSettings 把 config.json 里属于 Hub 的项写进设置表（只在设置表还是初始状态时；重复接管不覆盖）。
func (r *run) importSettings(ctx context.Context, st *store.Store) (bool, error) {
	var cfg swiftConfig
	ok := false
	if config := r.swiftFile(swiftConfigFileName); config != "" {
		var err error
		if cfg, ok, err = readSwiftConfig(config); err != nil {
			// 与 Swift 的 ConfigStore 相同：读不出来的配置按缺省值处理（App 自己也是这样运行的）。
			r.log.Warn("config.json is unreadable; importing the default settings", "error_type", fmt.Sprintf("%T", err))
			cfg, ok = swiftConfig{}, false
		}
	}
	snap, err := st.Settings(ctx)
	if err != nil {
		return false, err
	}
	// 只在第一次接管时导入一次（设置表还没被写过）；之后以 Hub 为准。接管在提交点之前失败时快照恢复，设置表随之消失，
	// 再次接管会重新导入：可以重入。config.json 本身不改动，回滚之后 App 读到的仍是它。
	if snap.Version != 0 {
		return false, nil
	}
	exportDir := r.memoryDir()
	_, err = st.UpdateSettings(ctx, 0, func(s *store.HubSettings) error {
		return cfg.apply(s, exportDir)
	}, r.now())
	return ok, err
}

// importChat 把 Swift 的对话记录（<SwiftRoot>/index/assistant.sqlite）复制成 Hub 的（<DataDir>/index/assistant.sqlite）。
// Hub 已经有自己的对话记录时不动。Swift 的原文件不改。
func (r *run) importChat(ctx context.Context) (bool, error) {
	src := r.swiftFile(indexDirectory, chatFileName)
	dst := filepath.Join(r.opts.DataDir, indexDirectory, chatFileName)
	if src == "" || !fileExists(src) || fileExists(dst) || filepath.Clean(src) == filepath.Clean(dst) {
		return false, nil
	}
	if err := os.MkdirAll(filepath.Dir(dst), 0o700); err != nil {
		return false, err
	}
	if err := store.SnapshotFile(ctx, src, dst); err != nil {
		return false, err
	}
	chat, err := store.OpenChatSessions(ctx, dst)
	if err != nil {
		return false, err
	}
	return true, chat.Close()
}

func fileExists(path string) bool {
	info, err := os.Stat(path)
	return err == nil && !info.IsDir()
}

// cloneSupported 报告 dir 所在的文件系统能不能写时复制（试一次）。
func cloneSupported(dir string) bool {
	probe := filepath.Join(dir, ".adopt-clone-probe")
	target := probe + "-clone"
	_ = os.Remove(probe)
	_ = os.Remove(target)
	if err := os.WriteFile(probe, []byte("probe"), 0o600); err != nil {
		return false
	}
	defer os.Remove(probe)
	defer os.Remove(target)
	return cloneFile(probe, target) == nil
}

// MARK: 恢复

// Recover 把一次没有完成的接管恢复到接管前的状态（要求没有 Hub 在运行）。没有待恢复的接管时什么都不做。
func Recover(ctx context.Context, opts Options) (bool, error) {
	if err := opts.normalize(); err != nil {
		return false, err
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
		return false, ErrInUse
	}
	if err != nil {
		return false, err
	}
	defer unlock()
	journal, ok, err := ReadJournal(opts.DataDir)
	if err != nil || !ok || journal.State != StateInProgress {
		return false, err
	}
	return true, recoverLocked(ctx, opts, log, now, journal)
}

// recoverLocked：调用方已持有数据目录的锁。
//
//  1. 正式库可能被改动过（日志到了 adopting 及之后）：校验快照，用它替换数据库（连同 -wal / -shm），核对指纹；
//  2. 删掉接管过程中在数据目录顶层新建的条目（墓碑日志、index/ 等；图像目录不在其列——接管不往里写）；
//  3. 图像目录逐个核对清单：缺失的从备份补回（接管不删图像，这是兜底）；
//  4. 日志记为 recovered，然后删除这次接管的备份目录（removeFailedBackup）。
func recoverLocked(ctx context.Context, opts Options, log *slog.Logger, now func() time.Time, journal Journal) error {
	dbFile := filepath.Join(opts.DataDir, store.DatabaseFileName)
	var manifest *Manifest
	if journal.BackupDir != "" {
		if m, err := readManifest(journal.BackupDir); err == nil {
			manifest = &m
		}
	}
	if journal.Phase.touchesDatabase() {
		if manifest == nil {
			return fmt.Errorf("adopt: the backup %s is missing or unreadable; the database was left as it is", journal.BackupDir)
		}
		snapshot := filepath.Join(journal.BackupDir, snapshotFileName)
		if err := verifyEntry(journal.BackupDir, manifest.Database); err != nil {
			return err
		}
		staged := dbFile + ".restore"
		_ = os.Remove(staged)
		if err := copyFile(snapshot, staged, 0o600); err != nil {
			return err
		}
		for _, suffix := range []string{"-wal", "-shm"} {
			if err := os.Remove(dbFile + suffix); err != nil && !errors.Is(err, os.ErrNotExist) {
				return err
			}
		}
		if err := os.Rename(staged, dbFile); err != nil {
			return err
		}
		if err := syncDir(opts.DataDir); err != nil {
			return err
		}
		fingerprints, err := store.BaselineFingerprints(ctx, dbFile, false)
		if err != nil {
			return err
		}
		for table, want := range manifest.Fingerprints {
			if fingerprints[table] != want {
				return fmt.Errorf("adopt: the restored database does not match the backup (%s)", table)
			}
		}
		lineage, err := store.InspectLineage(ctx, opts.DataDir)
		if err != nil {
			return err
		}
		if lineage != store.LineageSwift {
			return errors.New("adopt: the restored database is not the Swift database")
		}
	}
	// 接管过程中新建的顶层条目。
	keep := map[string]bool{JournalFileName: true, dirlock.FileName: true, store.DatabaseFileName: true}
	for _, name := range journal.Preexisting {
		keep[name] = true
	}
	entries, err := topLevelEntries(opts.DataDir)
	if err != nil {
		return err
	}
	for _, name := range entries {
		if keep[name] || name == JournalFileName+".tmp" {
			continue
		}
		if journal.Preexisting == nil {
			// 日志里没有清单（不应发生）：不删任何东西。
			break
		}
		if err := os.RemoveAll(filepath.Join(opts.DataDir, name)); err != nil {
			return err
		}
	}
	_ = os.Remove(filepath.Join(opts.DataDir, JournalFileName+".tmp"))
	// 图像：接管不往图像目录写，也不删；这里只核对存在与大小，缺失的从备份补回。
	if manifest != nil {
		for _, entry := range manifest.Blobs {
			target := filepath.Join(opts.DataDir, filepath.FromSlash(entry.Path))
			if info, err := os.Stat(target); err == nil && info.Size() == entry.Size {
				continue
			}
			if !validEntryPath(entry.Path) {
				continue
			}
			if err := os.MkdirAll(filepath.Dir(target), 0o700); err != nil {
				return err
			}
			_ = os.Remove(target)
			if err := copyFile(filepath.Join(journal.BackupDir, filepath.FromSlash(entry.Path)), target, 0o600); err != nil {
				return err
			}
			log.Warn("restored an image file from the adoption backup")
		}
	}
	at := now().UTC()
	journal.State, journal.RecoveredAt, journal.UpdatedAt = StateRecovered, &at, at
	if err := writeJournal(opts.DataDir, journal); err != nil {
		return err
	}
	// 恢复已经完成并记下：这次失败的接管的备份（约一个数据库大小的快照加图像的 clone 与清单）不再有用——数据库已从它恢复并
	// 核对过，图像已按清单补齐，记忆目录、config.json 与 Swift 的对话记录接管从不改动。删掉；删不掉时留给下一次 Run 再删。
	removeFailedBackup(opts, log, journal)
	return nil
}

// removeFailedBackup 删除一次已恢复的接管留下的备份目录。只删日志里记下的、在备份根目录里、名字是 adoption-* 的目录
// （日志被改过也不会删到别处）。已提交的接管的备份不经这里（见 DiscardBackup）。
func removeFailedBackup(opts Options, log *slog.Logger, journal Journal) {
	if journal.State != StateRecovered || journal.BackupDir == "" {
		return
	}
	dir := filepath.Clean(journal.BackupDir)
	if filepath.Dir(dir) != filepath.Clean(opts.BackupRoot) || !strings.HasPrefix(filepath.Base(dir), "adoption-") {
		log.Warn("the backup of the recovered adoption is not in the backup directory; it was left as it is")
		return
	}
	if err := os.RemoveAll(dir); err != nil {
		log.Warn("could not remove the backup of the recovered adoption", "error_type", fmt.Sprintf("%T", err))
		return
	}
	log.Info("removed the backup of the recovered adoption")
}

func readManifest(dir string) (Manifest, error) {
	var m Manifest
	data, err := os.ReadFile(filepath.Join(dir, manifestFileName))
	if err != nil {
		return m, err
	}
	if err := json.Unmarshal(data, &m); err != nil {
		return m, err
	}
	if m.Version != manifestVersion {
		return m, fmt.Errorf("adopt: backup manifest version %d is not supported", m.Version)
	}
	return m, nil
}
