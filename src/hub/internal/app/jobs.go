package app

import (
	"context"
	"errors"
	"os"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/assistant"
	"github.com/Penrose0v0/Amai/src/hub/internal/backup"
	"github.com/Penrose0v0/Amai/src/hub/internal/export"
	"github.com/Penrose0v0/Amai/src/hub/internal/jobs"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// 后台任务的清单（docs/host-client-architecture.md §7.5、§11.2–§11.4）。进度都在数据库里（导出台账、游标、墓碑编号），
// 调度器本身不持久化任何东西。失败只记错误类别。
const (
	jobTextRetention        = "retention.text"
	jobImageRetention       = "retention.images"
	jobBlobSweep            = "blobs.sweep"
	jobMarkdownExport       = "export.markdown"
	jobIntegrity            = "integrity.check"
	jobL4Recheck            = "privacy.l4-recheck"
	jobCloseInterruptedRuns = "runs.close-interrupted"
	jobRecallCleanup        = "recall.cleanup"
	jobRecallEmbed          = "recall.embed"
	jobDeletionWatch        = "deletions.watch"
	jobBackup               = "backup"
)

// 间隔。与 Swift 的循环相同的：保留期限每 3600 秒、导出每 600 秒。
const (
	retentionInterval   = time.Hour
	blobSweepInterval   = time.Hour
	integrityInterval   = 24 * time.Hour
	recallEmbedInterval = 10 * time.Minute
	backupCheckInterval = time.Hour
	defaultInitialDelay = time.Minute
	defaultBackupDelay  = 15 * time.Minute
	defaultWatchEvery   = 30 * time.Second
)

func (h *Hub) registerJobs() error {
	initial := h.cfg.Jobs.InitialDelay
	if initial <= 0 {
		initial = defaultInitialDelay
	}
	watch := h.cfg.Jobs.WatchInterval
	if watch <= 0 {
		watch = defaultWatchEvery
	}
	list := []jobs.Job{
		// 启动时必须先完成（在记忆生成启动之前，由 Start 同步运行）。之后不周期运行。
		{Name: jobCloseInterruptedRuns, Run: h.closeInterruptedRuns, Timeout: time.Minute},
		// 启动时的检查。
		{Name: jobIntegrity, RunAtStart: true, Interval: integrityInterval, Jitter: time.Minute, Run: h.checkIntegrity},
		{Name: jobL4Recheck, RunAtStart: true, Run: h.recheckCloudProhibition},
		{Name: jobRecallCleanup, RunAtStart: true, Run: h.cleanRecallIndex},
		// 与 Swift 相同：启动后立即一轮导出（目录没有设置时跳过），之后每 600 秒。
		{Name: jobMarkdownExport, RunAtStart: true, Interval: export.ScheduledInterval, Jitter: 10 * time.Second, Run: h.exportMarkdown},
		// 周期任务：启动后等一段时间再开始，不与启动时的重放、迁移和设备的补传争用写连接。
		{Name: jobTextRetention, InitialDelay: initial, Interval: retentionInterval, Jitter: time.Minute, Run: h.purgeText},
		{Name: jobImageRetention, InitialDelay: initial, Interval: retentionInterval, Jitter: time.Minute, Run: h.purgeImages},
		{Name: jobBlobSweep, InitialDelay: initial, Interval: blobSweepInterval, Jitter: time.Minute, Run: h.sweepBlobs},
		{Name: jobRecallEmbed, InitialDelay: initial, Interval: recallEmbedInterval, Jitter: time.Minute, Run: h.embedRecall},
		{Name: jobDeletionWatch, InitialDelay: watch, Interval: watch, Run: h.watchDeletions},
	}
	// 有备份目录就登记定时备份；开关在设置表里，每次检查时读（关闭时跳过），改设置后立即触发一次检查。
	if h.cfg.Backup.Dir != "" {
		list = append(list, h.backupJob())
	}
	for _, job := range list {
		if err := h.Jobs.Add(job); err != nil {
			return err
		}
	}
	return nil
}

// backupJob 是定时备份：启动后等 BackupDelay（缺省 15 分钟）才第一次检查，之后每小时检查一次。
func (h *Hub) backupJob() jobs.Job {
	delay := h.cfg.Jobs.BackupDelay
	if delay <= 0 {
		delay = defaultBackupDelay
	}
	return jobs.Job{Name: jobBackup, InitialDelay: delay, Interval: backupCheckInterval, Jitter: time.Minute, Run: h.scheduledBackup}
}

func (h *Hub) closeInterruptedRuns(ctx context.Context) error {
	closed, err := h.Store.CloseInterruptedRuns(ctx, h.startedAt, h.now())
	if err != nil {
		return err
	}
	if closed > 0 {
		h.log.Info("closed interrupted memory generation runs", "count", closed)
	}
	return nil
}

func (h *Hub) checkIntegrity(ctx context.Context) error {
	problems, err := h.Store.IntegrityProblems(ctx)
	if err != nil {
		return err
	}
	if len(problems) > 0 {
		h.integrityFailed.Store(true)
		h.log.Error("the integrity check found problems; scheduled backups are paused", "problems", len(problems))
		return jobs.Categorize("integrity_problems", errors.New("integrity problems"))
	}
	h.integrityFailed.Store(false)
	return nil
}

func (h *Hub) recheckCloudProhibition(ctx context.Context) error {
	n, err := h.Store.RecheckCloudProhibition(ctx, 500)
	if n > 0 {
		h.log.Info("rechecked content with the current L4 rules", "contexts", n)
	}
	return err
}

func (h *Hub) cleanRecallIndex(ctx context.Context) error {
	if len(h.recalls.all()) == 0 {
		return jobs.Skip("no_recall_index")
	}
	removed, err := h.scrubDeleted(ctx, true)
	if removed > 0 {
		h.log.Info("recall index cleaned", "removed", removed)
	}
	return err
}

// embedRecall 给助手与用过检索的对外 MCP 客户端的索引补算向量（每个主体的索引各算各的）。
func (h *Hub) embedRecall(ctx context.Context) error {
	var sources []*assistant.DatabaseSource
	if source := h.assistant.currentSource(ctx); source != nil && source.HasEmbedder() {
		sources = append(sources, source)
	}
	for _, source := range h.mcpRecall.all() {
		if source.HasEmbedder() {
			sources = append(sources, source)
		}
	}
	if len(sources) == 0 {
		return jobs.Skip("no_embedder")
	}
	var errs []error
	for _, source := range sources {
		n, err := source.EmbedPending(ctx, 0, h.now())
		if n > 0 {
			h.log.Info("embedded recall chunks", "count", n)
		}
		if err != nil {
			errs = append(errs, err)
		}
	}
	return errors.Join(errs...)
}

// maxRetentionDays：没有比这更早的感知数据。天数换算成纳秒从 106752 天起会溢出，截止时间落到将来，清理就会删掉全部——
// 用户把天数填得很大，想要的恰恰是一直保留。
const maxRetentionDays = 100 * 365

// retentionCutoff 是保留 days 天时的截止时间：早于它的到期。
func retentionCutoff(now time.Time, days int) time.Time {
	return now.Add(-time.Duration(min(days, maxRetentionDays)) * 24 * time.Hour)
}

func (h *Hub) purgeText(ctx context.Context) error {
	snap, err := h.Store.Settings(ctx)
	if err != nil {
		return err
	}
	days := snap.Settings.TextRetentionDays
	if days == nil {
		return nil
	}
	outcome, err := h.Store.PurgeObservations(ctx, retentionCutoff(h.now(), *days))
	if outcome.Report.Captures > 0 {
		h.log.Info("observation retention removed captures", "captures", outcome.Report.Captures)
	}
	return err
}

func (h *Hub) purgeImages(ctx context.Context) error {
	snap, err := h.Store.Settings(ctx)
	if err != nil {
		return err
	}
	days := snap.Settings.ImageRetentionDays
	if days == nil {
		return nil
	}
	outcome, err := h.Store.PurgeImages(ctx, retentionCutoff(h.now(), *days))
	if outcome.Images > 0 {
		h.log.Info("image retention removed images", "images", outcome.Images)
	}
	if outcome.FilesNotRemoved > 0 {
		h.log.Error("image retention could not remove files", "files", outcome.FilesNotRemoved)
	}
	return err
}

func (h *Hub) sweepBlobs(ctx context.Context) error {
	report, err := h.Store.SweepBlobs(ctx, time.Now(), store.BlobSweepOptions{})
	if err != nil {
		return err
	}
	if report.OrphanFiles+report.MissingFiles+report.ExpiredUploads+report.TrashedFiles > 0 {
		h.log.Info("blob sweep", "orphans", report.OrphanFiles, "missing", report.MissingFiles, "expired_uploads", report.ExpiredUploads,
			"trashed", report.TrashedFiles)
	}
	if report.FailedRemovals > 0 && !report.RemovalPaused {
		return jobs.Categorize("files_not_removed", errors.New("files not removed"))
	}
	return nil
}

// exportMarkdown 是定时导出的一轮：目标目录来自设置；没有设置时跳过；目录不可用（不存在、不是目录）时跳过并记下状态——
// 不替用户建目录（卷没有挂上时会在别的盘上建出一个）。
func (h *Hub) exportMarkdown(ctx context.Context) error {
	snap, err := h.Store.Settings(ctx)
	if err != nil {
		return err
	}
	root := snap.Settings.MemoryExportDirectory
	if root == "" {
		return jobs.Skip("not_configured")
	}
	if info, err := os.Stat(root); err != nil || !info.IsDir() {
		return jobs.Skip("directory_unavailable")
	}
	exporter := export.New(h.Store, export.Options{
		Language: export.ParseLanguage(snap.Settings.MemoryLanguage), Location: location(snap.Settings.PrimaryTimeZone), Logger: h.log,
	})
	_, err = exporter.RunScheduled(ctx, root)
	return err
}

// watchDeletions 看有没有新的删除（用户删除时间段、删除记忆或活动）：有时清理检索索引（删掉的内容不留在索引文件里），
// 并在打开了"删除后立即备份"时生成新的备份、删除更早的全部备份。
func (h *Hub) watchDeletions(ctx context.Context) error {
	cursor, err := h.deletionCursor(ctx)
	if err != nil {
		return err
	}
	deleted, tombstone := false, false
	for {
		page, err := h.Store.ChangesSince(ctx, cursor, 1000)
		if err != nil {
			return err
		}
		if page.ResetRequired {
			deleted = true
			tombstone = true
		}
		for _, c := range page.Changes {
			switch {
			case c.Kind == store.ChangeTombstone:
				deleted, tombstone = true, true
			case c.Deleted && (c.Kind == store.ChangeMemory || c.Kind == store.ChangeActivity):
				deleted = true
			}
		}
		cursor = page.Next
		if !page.HasMore {
			break
		}
	}
	h.watchCursor.Store(cursor)
	var errs []error
	if deleted {
		if _, err := h.scrubDeleted(ctx, false); err != nil {
			errs = append(errs, jobs.Categorize("recall_scrub_failed", err))
		}
	}
	if tombstone && h.cfg.Backup.AfterErase && h.cfg.Backup.Dir != "" {
		if err := h.backupAfterErase(ctx); err != nil {
			errs = append(errs, err)
		}
	}
	return errors.Join(errs...)
}

// deletionCursor 是删除观察的游标：第一次从启动时的位置开始。
func (h *Hub) deletionCursor(ctx context.Context) (int64, error) {
	if seq := h.watchCursor.Load(); seq >= 0 {
		return seq, nil
	}
	seq, err := h.Store.ChangeSeq(ctx)
	if err != nil {
		return 0, err
	}
	h.watchCursor.Store(seq)
	return seq, nil
}

// MARK: 备份

// backupFallback 是设置表里没有设置过的项取的值（启动配置）。
func (h *Hub) backupFallback() store.BackupPolicy {
	return store.BackupPolicy{Enabled: h.cfg.Backup.DefaultEnabled, Keep: h.cfg.Backup.Keep, Interval: h.cfg.Backup.Interval}
}

// backupPolicyState 是生效的定时备份策略与它来自的设置版本。
type backupPolicyState struct {
	policy  store.BackupPolicy
	version int64
}

// refreshBackupPolicy 按设置更新生效的定时备份策略，报告它是否变了。两次保存的通知顺序颠倒时不让旧版本覆盖新版本。
func (h *Hub) refreshBackupPolicy(snapshot store.SettingsSnapshot) bool {
	next := &backupPolicyState{policy: snapshot.Settings.Backup.Resolve(h.backupFallback()), version: snapshot.Version}
	for {
		previous := h.backupPolicy.Load()
		if previous != nil && previous.version > next.version {
			return false
		}
		if h.backupPolicy.CompareAndSwap(previous, next) {
			return previous == nil || previous.policy != next.policy
		}
	}
}

// currentBackupPolicy 是生效的定时备份策略；还没有读过设置时是启动配置的缺省。
func (h *Hub) currentBackupPolicy() store.BackupPolicy {
	if p := h.backupPolicy.Load(); p != nil {
		return p.policy
	}
	return store.BackupSettings{}.Resolve(h.backupFallback())
}

func (h *Hub) backupKeep() int { return h.currentBackupPolicy().Keep }

func (h *Hub) backupEvery() time.Duration { return h.currentBackupPolicy().Interval }

// scheduledBackup 每小时检查一次：定时备份开启、并且最近一份备份比间隔更旧（或没有备份）时生成一份。按备份目录里的清单判断，
// 所以 Hub 重启不会推迟或重复备份。关闭时跳过（手动备份不经过这里）。完整性检查发现问题时跳过：不让一份坏的快照把好的备份轮换掉。
func (h *Hub) scheduledBackup(ctx context.Context) error {
	if !h.currentBackupPolicy().Enabled {
		return jobs.Skip("disabled")
	}
	if h.integrityFailed.Load() {
		return jobs.Skip("integrity_problems")
	}
	existing, err := backup.List(h.cfg.Backup.Dir)
	if err != nil {
		return jobs.Categorize("backup_directory_unavailable", err)
	}
	if len(existing) > 0 && h.now().Sub(existing[0].Manifest.CreatedAt) < h.backupEvery() {
		return nil
	}
	_, err = h.CreateBackup(ctx, h.cfg.Backup.Dir, h.backupKeep())
	return err
}

// backupAfterErase：最新的墓碑比最新的备份更新时，生成新的备份并删除更早的全部备份（B7 的第一种做法，可配置，默认关闭）。
func (h *Hub) backupAfterErase(ctx context.Context) error {
	latest, err := h.Store.LatestTombstoneSeq(ctx)
	if err != nil {
		return err
	}
	existing, err := backup.List(h.cfg.Backup.Dir)
	if err != nil {
		return jobs.Categorize("backup_directory_unavailable", err)
	}
	if len(existing) == 0 {
		// 还没有任何备份：删除不会留在备份里。
		return nil
	}
	keep := existing[0].Path
	if existing[0].Manifest.TombstoneSeq < latest {
		result, err := h.CreateBackup(ctx, h.cfg.Backup.Dir, 0)
		if err != nil {
			return err
		}
		keep = result.Path
	} else if len(existing) == 1 {
		return nil
	}
	// 更早的备份里还有已删除的内容：全部删除，只留下删除之后的那一份。
	pruned, err := backup.Prune(h.cfg.Backup.Dir, 0, keep)
	if err != nil {
		return jobs.Categorize("backup_prune_failed", err)
	}
	h.log.Info("backed up after an erase and removed earlier backups", "removed", len(pruned))
	return nil
}

// CreateBackup 生成一份备份（定时、手动与删除后的备份共用，串行进行）。keep 为 0 时不清理旧备份。
func (h *Hub) CreateBackup(ctx context.Context, dir string, keep int) (backup.Result, error) {
	if dir == "" {
		return backup.Result{}, errors.New("app: no backup directory is configured")
	}
	if err := h.backupMu.lock(ctx); err != nil {
		return backup.Result{}, err
	}
	defer h.backupMu.unlock()
	result, err := backup.Create(ctx, h.Store, h.chat, backup.Options{
		Dir: dir, Keep: keep, HostVersion: Version, Now: h.now, Logger: h.log, AfterSnapshot: h.cfg.backupAfterSnapshot,
	})
	if err != nil {
		return result, jobs.Categorize("backup_failed", err)
	}
	return result, nil
}
