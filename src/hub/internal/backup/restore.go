package backup

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"os"
	"path/filepath"
	"slices"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/files"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// 恢复的流程（docs/host-client-architecture.md §11.4"恢复流程"）。调用方保证 Hub 已停止并持有数据目录的锁。
//
//  1. 校验备份：清单、每个文件的哈希。损坏的备份在动任何东西之前被拒绝。
//  2. 读出**当前**数据库里各发件流的确认水位（设备据此删除过本机的记录），记进进度文件。
//  3. 把快照与图像复制到数据目录里的暂存区，再校验一遍。
//  4. 换入：当前的数据库（连同 -wal / -shm）、图像目录、对话记录挪到 .restore/previous，暂存的换进来；
//     检索索引（可重建）挪走即丢弃。
//  5. 打开存储：Open 用**当前的**墓碑日志重放备份之后的墓碑——删除命中的感知数据、失去全部关键证据的派生数据与图像文件，
//     并清掉文件里的残留（压实全文索引、截断 WAL）。墓碑日志不随备份回退，备份之后被用户删除的数据不会重新出现。
//  6. 重建全文索引；清扫图像目录（记录还在、文件丢了的置为已过期）；完整性检查。
//  7. 发件流：恢复后的水位低于设备已经删除的序号（步骤 2 记下的当前水位）时，这段数据不可恢复，记为缺口（Hub 声明）。
//  8. 备份时刻到现在的时间范围记入待补做（备份之后生成的记忆不在快照里）。
//  9. 删除 .restore 与进度文件，完成。
//
// 每一步之前把阶段写进进度文件（restore.json）。中途失败（包括进程被杀）之后再次执行同一条命令会从记下的阶段继续；
// 进度文件存在时 Hub 拒绝启动。

const (
	// ProgressFileName 是数据目录里恢复的进度文件。存在表示有一次恢复没有完成，Hub 拒绝启动。
	ProgressFileName = "restore.json"
	workDirName      = ".restore"
	// GapReason 是恢复时 Hub 声明的缺口的原因。
	GapReason = "restored-from-backup"
	// RegenerationReason 是恢复时记下的待补做范围的原因。
	RegenerationReason = "restored-from-backup"
)

// 恢复的阶段。
const (
	phaseStaging = "staging"
	phaseSwap    = "swap"
	phaseReplay  = "replay"
)

// ErrRestorePending：数据目录里有一次没有完成的恢复。再次执行恢复命令（同一份备份）以完成它。
var ErrRestorePending = errors.New("backup: a restore into this data directory has not finished; run the restore command again")

// progress 是进度文件的内容。只有路径、阶段、序号与时间。
type progress struct {
	From      string    `json:"from"`
	Phase     string    `json:"phase"`
	StartedAt time.Time `json:"started_at"`
	// Current：恢复之前数据库里的确认水位；CurrentUnreadable：当前的数据库读不出来（缺口无法判断）。
	Current           []store.StreamWatermark `json:"current"`
	CurrentUnreadable bool                    `json:"current_unreadable"`
	// Revoked：恢复之前已经吊销的设备。备份里它们可能还有效，恢复不能让它们重新可用。
	Revoked []string `json:"revoked,omitempty"`
}

// RestoreOptions 配置一次恢复。
type RestoreOptions struct {
	// Now 为 nil 时用 time.Now。
	Now    func() time.Time
	Logger *slog.Logger
	// StoreOptions 是打开存储时的选项（日志、时钟、用户追加的本地 L4 应用）。
	StoreOptions store.Options
	// FailPoint 只供测试：在命名的位置返回错误，模拟恢复中途失败。
	FailPoint func(step string) error
}

// RestoreReport 是一次恢复的结果。只有数量、序号与时间。
type RestoreReport struct {
	Manifest Manifest `json:"manifest"`
	// ReplayedTombstones：恢复后数据库里的最新墓碑编号减去快照里的（备份之后的删除，已经重放）。
	ReplayedTombstones int64 `json:"replayed_tombstones"`
	// Gaps：声明的缺口；UnknownDevices：备份之后才配对的设备（恢复后要重新配对，它们的缺口无法记在恢复的数据库里）。
	Gaps           int  `json:"gaps"`
	UnknownDevices int  `json:"unknown_devices"`
	GapsUnknown    bool `json:"gaps_unknown"`
	// RevokedAgain：备份里还有效、恢复之前已经吊销的设备，恢复后仍然是吊销的。GapsUnknown 时无从得知，要由用户核对。
	RevokedAgain int `json:"revoked_again"`
	// PendingRegeneration：记下的待补做范围。
	PendingFrom *time.Time `json:"pending_from,omitempty"`
	PendingTo   *time.Time `json:"pending_to,omitempty"`
	// ExpiredImages：恢复后清扫发现文件缺失、置为已过期的图像记录数。
	ExpiredImages int           `json:"expired_images"`
	Resumed       bool          `json:"resumed"`
	Duration      time.Duration `json:"duration_ns"`
}

// RestorePending 报告数据目录里是否有一次没有完成的恢复。
func RestorePending(dataDir string) bool {
	_, err := os.Stat(filepath.Join(dataDir, ProgressFileName))
	return err == nil
}

// Restore 把 from 处的备份恢复到 dataDir。见本文件开头的流程。
func Restore(ctx context.Context, from, dataDir string, opts RestoreOptions) (RestoreReport, error) {
	var report RestoreReport
	started := time.Now()
	now := time.Now
	if opts.Now != nil {
		now = opts.Now
	}
	log := opts.Logger
	if log == nil {
		log = slog.Default()
	}
	fail := func(step string) error {
		if opts.FailPoint == nil {
			return nil
		}
		return opts.FailPoint(step)
	}
	from, err := filepath.Abs(from)
	if err != nil {
		return report, err
	}
	dataDir, err = filepath.Abs(dataDir)
	if err != nil {
		return report, err
	}
	if rel, err := filepath.Rel(dataDir, from); err == nil && rel != ".." && !filepath.IsAbs(rel) && !startsWithParent(rel) {
		return report, errors.New("backup: the backup must not be inside the data directory")
	}

	// 1. 校验。每次（包括继续一次中断的恢复）都完整校验：之后的步骤只信任校验过的文件。
	manifest, err := Verify(from)
	if err != nil {
		return report, err
	}
	report.Manifest = manifest

	work := filepath.Join(dataDir, workDirName)
	staging := filepath.Join(work, "staging")
	previous := filepath.Join(work, "previous")
	state, resumed, err := loadProgress(dataDir)
	if err != nil {
		return report, err
	}
	if resumed && state.From != from && state.Phase != phaseStaging {
		return report, fmt.Errorf("%w (it was restoring %s)", ErrRestorePending, state.From)
	}
	report.Resumed = resumed
	if !resumed || state.Phase == phaseStaging {
		// 2. 当前的水位：只在第一次（还没有换入）时读。换入之后的数据库已经是备份的，不能再读。
		if !resumed {
			state = progress{From: from, StartedAt: now().UTC()}
			summary, err := store.InspectDatabase(ctx, filepath.Join(dataDir, store.DatabaseFileName), false)
			switch {
			case err == nil:
				state.Current, state.Revoked = summary.Streams, summary.RevokedDevices
			case errors.Is(err, domain.ErrUnusable):
				// 当前的数据库不存在或读不出来（恢复往往正是因为它坏了）：无法判断缺口，恢复照常进行。
				state.CurrentUnreadable = true
			default:
				return report, err
			}
		}
		state.From, state.Phase = from, phaseStaging
		if err := files.EnsurePrivateDirectory(dataDir); err != nil {
			return report, err
		}
		if err := saveProgress(dataDir, state); err != nil {
			return report, err
		}
		// 3. 暂存。
		if err := os.RemoveAll(staging); err != nil {
			return report, err
		}
		if err := stage(from, staging, manifest); err != nil {
			return report, err
		}
		if err := fail("after-staging"); err != nil {
			return report, err
		}
		state.Phase = phaseSwap
		if err := saveProgress(dataDir, state); err != nil {
			return report, err
		}
	}
	if state.Phase == phaseSwap {
		// 4. 换入。每一项都可以重复执行：暂存里还有的才换。
		if err := swapIn(dataDir, staging, previous, manifest, fail); err != nil {
			return report, err
		}
		state.Phase = phaseReplay
		if err := saveProgress(dataDir, state); err != nil {
			return report, err
		}
	}

	// 5–8. 打开存储（重放当前的墓碑日志）并收尾。可以重复执行：缺口与待补做的写入都是幂等的。
	if err := fail("before-replay"); err != nil {
		return report, err
	}
	if err := finish(ctx, dataDir, manifest, state, now(), opts, &report); err != nil {
		return report, err
	}
	if err := fail("after-replay"); err != nil {
		return report, err
	}

	// 9. 完成。
	if err := os.RemoveAll(work); err != nil {
		return report, err
	}
	if err := files.Remove(filepath.Join(dataDir, ProgressFileName)); err != nil && !errors.Is(err, os.ErrNotExist) {
		return report, err
	}
	_ = files.SyncDirectory(dataDir)
	report.Duration = time.Since(started)
	log.Info("restore finished", "replayed_tombstones", report.ReplayedTombstones, "gaps", report.Gaps,
		"unknown_devices", report.UnknownDevices, "images", len(manifest.Images), "resumed", report.Resumed,
		"duration_ms", report.Duration.Milliseconds())
	return report, nil
}

func startsWithParent(rel string) bool {
	return len(rel) >= 3 && rel[:3] == ".."+string(filepath.Separator)
}

// stage 把备份复制到暂存区并逐一核对哈希。
func stage(from, staging string, manifest Manifest) error {
	entries := append([]FileEntry{manifest.Database}, manifest.Images...)
	if manifest.Chat != nil {
		entries = append(entries, *manifest.Chat)
	}
	for _, entry := range entries {
		sum, n, err := copyFile(filepath.Join(from, filepath.FromSlash(entry.Path)), filepath.Join(staging, filepath.FromSlash(entry.Path)))
		if err != nil {
			return fmt.Errorf("backup: stage: %w", err)
		}
		if sum != entry.SHA256 || n != entry.Bytes {
			return fmt.Errorf("%w: a file changed while it was being restored", ErrCorrupt)
		}
	}
	// 没有图像的备份也要有一个图像目录：换入时用它替换当前的图像目录。
	if err := os.MkdirAll(filepath.Join(staging, ImagesDirectory), 0o700); err != nil {
		return err
	}
	return syncTree(staging)
}

// swapIn 把暂存区换进数据目录，当前的挪到 previous。顺序保证任何时候中断再执行都是对的：
// 一项的暂存还在，说明它还没有换入；先把当前的（连同 -wal / -shm）挪走，再把暂存的改名进来。
func swapIn(dataDir, staging, previous string, manifest Manifest, fail func(string) error) error {
	if err := os.MkdirAll(filepath.Join(previous, "index"), 0o700); err != nil {
		return err
	}
	move := func(name string) error {
		src := filepath.Join(dataDir, name)
		if _, err := os.Lstat(src); errors.Is(err, os.ErrNotExist) {
			return nil
		}
		dst := filepath.Join(previous, name)
		if err := os.RemoveAll(dst); err != nil {
			return err
		}
		return files.Replace(src, dst)
	}
	swap := func(name string, companions ...string) error {
		staged := filepath.Join(staging, name)
		if _, err := os.Lstat(staged); errors.Is(err, os.ErrNotExist) {
			return nil
		}
		// 旧的 -wal 不能留下：SQLite 会把它当成这个数据库的日志应用到恢复的快照上。
		for _, companion := range companions {
			if err := move(name + companion); err != nil {
				return err
			}
		}
		if err := move(name); err != nil {
			return err
		}
		if err := os.MkdirAll(filepath.Dir(filepath.Join(dataDir, name)), 0o700); err != nil {
			return err
		}
		return files.Replace(staged, filepath.Join(dataDir, name))
	}
	if err := swap(store.DatabaseFileName, "-wal", "-shm", "-journal"); err != nil {
		return err
	}
	if err := fail("mid-swap"); err != nil {
		return err
	}
	if err := swap(ImagesDirectory); err != nil {
		return err
	}
	chat := filepath.Join("index", ChatFileName)
	if manifest.Chat != nil {
		if err := os.MkdirAll(filepath.Join(staging, "index"), 0o700); err != nil {
			return err
		}
		if _, err := os.Lstat(filepath.Join(staging, ChatFileName)); err == nil {
			if err := files.Replace(filepath.Join(staging, ChatFileName), filepath.Join(staging, chat)); err != nil {
				return err
			}
		}
		if err := swap(chat, "-wal", "-shm", "-journal"); err != nil {
			return err
		}
	}
	// 检索索引是可重建的缓存，内容来自恢复之前的数据库：丢弃（助手的与各个对外 MCP 客户端的），之后按恢复的数据重建。
	for _, suffix := range []string{"", "-wal", "-shm", "-journal"} {
		if err := move(filepath.Join("index", store.RecallIndexFileName+suffix)); err != nil {
			return err
		}
	}
	if err := move(filepath.Join("index", store.PrincipalRecallDirectory)); err != nil {
		return err
	}
	return files.SyncDirectory(dataDir)
}

// finish 打开恢复后的存储：重放墓碑日志、重建全文索引、清扫图像、声明缺口、记下待补做范围、完整性检查。
func finish(ctx context.Context, dataDir string, manifest Manifest, state progress, now time.Time, opts RestoreOptions, report *RestoreReport) error {
	st, err := store.Open(ctx, dataDir, opts.StoreOptions)
	if err != nil {
		return fmt.Errorf("backup: open the restored store: %w", err)
	}
	defer st.Close()
	latest, err := st.LatestTombstoneSeq(ctx)
	if err != nil {
		return err
	}
	report.ReplayedTombstones = max(latest-manifest.TombstoneSeq, 0)
	if err := st.RebuildFullTextIndexes(ctx); err != nil {
		return err
	}
	sweep, err := st.SweepBlobs(ctx, now, store.BlobSweepOptions{})
	if err != nil {
		return err
	}
	report.ExpiredImages = sweep.MissingFiles

	if state.CurrentUnreadable {
		report.GapsUnknown = true
	} else {
		devices, err := st.Devices(ctx)
		if err != nil {
			return err
		}
		known := map[string]bool{}
		for _, d := range devices {
			if d.RevokedAt == nil {
				known[d.ID] = true
			}
		}
		restored := map[string]int64{}
		for _, w := range manifest.Streams {
			restored[w.StreamID] = w.AckedSeq
		}
		unknown := map[string]bool{}
		for _, current := range state.Current {
			acked := restored[current.StreamID]
			if current.AckedSeq <= acked {
				continue
			}
			if !known[current.DeviceID] {
				// 已吊销的设备不需要重新配对。
				if !slices.Contains(state.Revoked, current.DeviceID) {
					unknown[current.DeviceID] = true
				}
				continue
			}
			if _, err := st.DeclareGap(ctx, store.GapDeclaration{
				Stream:   store.StreamRef{DeviceID: current.DeviceID, StreamID: current.StreamID},
				FirstSeq: acked + 1, LastSeq: current.AckedSeq, Reason: GapReason, DeclaredByHub: true,
			}, now); err != nil {
				return err
			}
			report.Gaps++
		}
		report.UnknownDevices = len(unknown)
		// 缺口记完之后再吊销：吊销的设备不能再有任何写入。
		for _, id := range state.Revoked {
			if known[id] {
				if err := st.RevokeDevice(ctx, id, now); err != nil {
					return err
				}
				report.RevokedAgain++
			}
		}
	}

	from, to := manifest.CreatedAt, now
	if to.After(from) {
		if _, err := st.AddPendingRegeneration(ctx, store.LocalDeviceID, from, to, RegenerationReason, now); err != nil {
			return err
		}
		report.PendingFrom, report.PendingTo = &from, &to
	}
	problems, err := st.IntegrityProblems(ctx)
	if err != nil {
		return err
	}
	if len(problems) > 0 {
		return fmt.Errorf("backup: the restored database failed the integrity check (%d problems)", len(problems))
	}
	return nil
}

func loadProgress(dataDir string) (progress, bool, error) {
	var state progress
	data, err := os.ReadFile(filepath.Join(dataDir, ProgressFileName))
	if errors.Is(err, os.ErrNotExist) {
		return state, false, nil
	}
	if err != nil {
		return state, false, err
	}
	if err := json.Unmarshal(data, &state); err != nil {
		return state, false, fmt.Errorf("backup: the restore progress file is unreadable: %w", err)
	}
	return state, true, nil
}

func saveProgress(dataDir string, state progress) error {
	data, err := json.MarshalIndent(state, "", "  ")
	if err != nil {
		return err
	}
	path := filepath.Join(dataDir, ProgressFileName)
	tmp := path + ".tmp"
	file, err := os.OpenFile(tmp, os.O_WRONLY|os.O_CREATE|os.O_TRUNC, 0o600)
	if err != nil {
		return err
	}
	if _, err := file.Write(append(data, '\n')); err != nil {
		_ = file.Close()
		return err
	}
	if err := file.Sync(); err != nil {
		_ = file.Close()
		return err
	}
	if err := file.Close(); err != nil {
		return err
	}
	if err := files.Replace(tmp, path); err != nil {
		return err
	}
	return files.SyncDirectory(dataDir)
}
