package store

import (
	"context"
	"database/sql"
	"errors"
	"strings"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/blob"
)

// 图像的生命周期：到期、随感知数据删除、清扫与自检。对应 AmaiDatabase+ImageLifecycle.swift。
// 规则升级后的回扫（imagesNeedingRedaction / replaceImage / dropImage 等）没有移植：Swift 里没有生产调用方，
// 而且脱敏已经移到设备上，Hub 不做永久脱敏。
//
// 删除的顺序：**事务里**删行（触发器把文件路径记进 blob_trash）→ 事务提交 → 删文件 → 从清单里划掉。
// 任何一步之后崩溃，剩下的要么是清单里的一行（下次清扫接着删），要么是一个没有记录的文件（清扫当作无主文件删）；
// 不会出现"记录没了、文件还在、也没有任何地方记着它"的状态。

// MARK: 待删清单

type trashEntry struct {
	id   int64
	path string
}

// removeTrashedFiles 把待删清单里的文件删掉。在删除了图像行的事务**提交之后**调用；
// Erase / PurgeObservations / PurgeImages / SweepBlobs 都会调。返回没能删掉的文件数（它们留在清单里，下一次再试）。
// 这是 blobs 钩子（hooks.go）；对应 removeTrashedImageFiles。
//
// 备份进行中（见 blob_backup.go）不删任何文件：清单里的全部算作没删掉——对用户删除来说，这就是如实的"还有残留"。
func (i *imageStore) removeTrashedFiles(ctx context.Context) (int, error) {
	i.trashMu.Lock()
	defer i.trashMu.Unlock()
	return i.removeTrashedFilesLocked(ctx)
}

func (i *imageStore) removeTrashedFilesLocked(ctx context.Context) (int, error) {
	s := i.store
	// 走写连接：打开数据库时重放墓碑日志也会走到这里，那时读连接池还没有建。
	var pending []trashEntry
	err := s.write(ctx, func(tx *sql.Tx) error {
		pending = pending[:0]
		rows, err := tx.Query("SELECT id, path FROM blob_trash ORDER BY id")
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var e trashEntry
			if err := rows.Scan(&e.id, &e.path); err != nil {
				return err
			}
			pending = append(pending, e)
		}
		return rows.Err()
	})
	if err != nil || len(pending) == 0 {
		return 0, err
	}
	if i.paused > 0 {
		return len(pending), nil
	}
	var done []int64
	failed := 0
	for _, entry := range pending {
		switch removal := i.dir.Remove(entry.path); removal.Kind {
		case blob.Removed, blob.Absent:
			done = append(done, entry.id)
		case blob.Rejected:
			// 清单里的路径不是这里会写出来的样子：不拿它去删任何东西，把这一行划掉。
			s.log.Error("discarded a malformed entry in the image trash list")
			done = append(done, entry.id)
		default:
			s.log.Error("could not remove a trashed image file", "error", removal.Err)
			failed++
		}
	}
	if err := s.fail("image.trash.after-unlink"); err != nil {
		return failed, err
	}
	err = s.write(ctx, func(tx *sql.Tx) error {
		for _, id := range done {
			if _, err := tx.Exec("DELETE FROM blob_trash WHERE id = ?", id); err != nil {
				return err
			}
		}
		return nil
	})
	return failed, err
}

// removeUnreferencedUploads 删除暂存里的全部上传：用户删除之后调用（blobs 钩子）。
//
// 暂存的图像还没有被任何批次引用，数据库不知道它属于哪个时刻——它可能正是刚被删除的那段时间的画面，
// 而引用它的批次之后会因为墓碑被丢弃（或设备收到墓碑后根本不再发送）。用户删除不应留下这样的残留，
// 所以整个暂存清空；与删除无关的在途上传会在附图时得到 ImageNotUploaded，由设备重新上传。
// 返回没能删掉的文件数。
func (i *imageStore) removeUnreferencedUploads(context.Context) (int, error) {
	i.stagingMu.Lock()
	defer i.stagingMu.Unlock()
	listing := i.dir.Scan()
	failed := 0
	for _, entry := range listing.Staged {
		if removal := i.dir.Remove(entry.Path); removal.Kind == blob.Failed {
			i.store.log.Error("could not remove a staged image upload after an erase", "error", removal.Err)
			failed++
		}
	}
	for _, entry := range listing.Temporaries {
		// 只清暂存目录里的临时文件；日期目录里的属于进行中的写入，归清扫管。
		if !strings.HasPrefix(entry.Path, blob.StagingName+"/") {
			continue
		}
		if removal := i.dir.RemoveTemporary(entry); removal.Kind == blob.Failed {
			failed++
		}
	}
	return failed, nil
}

func blobTotals(q querier) (count int, bytes int64, err error) {
	err = q.QueryRow("SELECT COUNT(*), COALESCE(SUM(bytes), 0) FROM blob").Scan(&count, &bytes)
	return count, bytes, err
}

// MARK: 保留期限

// PurgeImages 是图像的保留期限到期：早于 cutoff 的感知数据的图像置为已过期；不再被任何感知数据引用的图像删除（行与文件）。
// **只动图像**：感知数据的行、文字、内容块、来源关联都不变。不留墓碑。
//
// 去重后多条感知数据共用一张图：只要还有期限内的感知数据引用它，这张图就保留。对应 purgeImages(olderThan:)。
func (s *Store) PurgeImages(ctx context.Context, olderThan time.Time) (ImagePurgeOutcome, error) {
	var outcome ImagePurgeOutcome
	err := s.write(ctx, func(tx *sql.Tx) error {
		outcome = ImagePurgeOutcome{}
		beforeCount, beforeBytes, err := blobTotals(tx)
		if err != nil {
			return err
		}
		// 触发器在最后一个引用消失时删掉图像的行。
		// 指定走"有图像的感知数据"这个部分索引：要看的行数以图像的保留期限为界。
		// 不指定时查询计划按时间索引扫描早于 cutoff 的全部感知数据——文本永久保留，那是整个历史。
		res, err := tx.Exec(
			`UPDATE observation INDEXED BY observation_image SET image_state = 'expired', image_blob_id = NULL
			 WHERE image_blob_id IS NOT NULL AND wall_time < ?`, toUnix(olderThan))
		if err != nil {
			return err
		}
		n, err := res.RowsAffected()
		if err != nil {
			return err
		}
		outcome.Observations = int(n)
		if err := s.fail("image.purge.after-expire"); err != nil {
			return err
		}
		afterCount, afterBytes, err := blobTotals(tx)
		if err != nil {
			return err
		}
		outcome.Images = beforeCount - afterCount
		outcome.Bytes = beforeBytes - afterBytes
		return nil
	})
	if err != nil {
		return ImagePurgeOutcome{}, err
	}
	outcome.FilesNotRemoved, err = s.images().removeTrashedFiles(ctx)
	return outcome, err
}

// MARK: 统计

// ImageStatistics 返回图像的数量与字节数。只有数量。对应 fillImageStatistics。
func (s *Store) ImageStatistics(ctx context.Context) (ImageStatistics, error) {
	var stats ImageStatistics
	err := s.read(ctx, func(tx *sql.Tx) error {
		var err error
		if stats.Images, stats.ImageBytes, err = blobTotals(tx); err != nil {
			return err
		}
		rows, err := tx.Query("SELECT image_state, COUNT(*) FROM observation WHERE image_state != 'none' GROUP BY 1")
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var state string
			var n int
			if err := rows.Scan(&state, &n); err != nil {
				return err
			}
			switch state {
			case "stored":
				stats.ObservationsWithImage = n
			case "withheld":
				stats.WithheldImages = n
			case "expired":
				stats.ExpiredImages = n
			}
		}
		return rows.Err()
	})
	return stats, err
}

// MARK: 清扫与自检

// SweepBlobs 让图像目录与数据库重新一致。Hub 启动时调用一次，之后**周期调用**（docs/host-client-architecture.md §11.2）；
// 耗时随图像数量增长，应在后台执行。与进行中的附图、读取、删除并发是安全的。对应 sweepBlobs(now:minimumAge:)。
//
//   - 待删清单里的文件：删除。
//   - 没有任何记录引用的图像文件（转正之后、提交之前崩溃留下的）与写到一半的临时文件：删除。
//     修改时间距 now 不到 MinimumAge 的不动——它可能正在被写入，记录还没提交。
//   - 已上传、超过 StagedMaxAge 仍没有被任何批次引用的图像：删除。
//   - 记录还在、文件不存在的图像：引用它的感知数据置为已过期，记录删除。
//   - 空的旧日期目录：移除。
//
// **只处理图像目录里符合自己命名格式的文件**；目录里的任何其他东西都不碰，只计入 UnrecognizedEntries。
// 不递归，不跟随符号链接。now 与文件的修改时间比较，正式运行时传当前时间。
func (s *Store) SweepBlobs(ctx context.Context, now time.Time, opts BlobSweepOptions) (BlobSweepReport, error) {
	var report BlobSweepReport
	images := s.images()
	minimumAge, stagedMaxAge := opts.resolved()

	var trashed int
	if err := s.read(ctx, func(tx *sql.Tx) error {
		return tx.QueryRow("SELECT COUNT(*) FROM blob_trash").Scan(&trashed)
	}); err != nil {
		return report, err
	}
	images.trashMu.Lock()
	report.RemovalPaused = images.paused > 0
	failed, err := images.removeTrashedFilesLocked(ctx)
	images.trashMu.Unlock()
	if err != nil {
		return report, err
	}
	report.FailedRemovals = failed
	report.TrashedFiles = max(trashed-failed, 0)

	// 先列文件、后读记录：列目录时已经在的文件，它的记录若已提交就一定读得到。
	listing := images.dir.Scan()
	report.UnrecognizedEntries = listing.Unrecognized
	isRecent := func(entry blob.Entry) bool { return now.Sub(entry.Modified) < minimumAge }
	for _, entry := range listing.Temporaries {
		if isRecent(entry) {
			report.RecentFilesSkipped++
			continue
		}
		switch images.dir.RemoveTemporary(entry).Kind {
		case blob.Removed:
			report.StaleTemporaryFiles++
		case blob.Failed:
			report.FailedRemovals++
		}
	}
	for _, entry := range listing.Staged {
		if now.Sub(entry.Modified) < stagedMaxAge {
			continue
		}
		switch images.dir.Remove(entry.Path).Kind {
		case blob.Removed:
			report.ExpiredUploads++
		case blob.Failed:
			report.FailedRemovals++
		}
	}

	type record struct {
		id   int64
		path string
	}
	var rows []record
	recorded := map[string]bool{}
	// 还在待删清单里的路径（没删掉的，或备份期间暂缓的）：归清单管，这里不当作无主文件再删一遍。
	pendingTrash := map[string]bool{}
	if err := s.read(ctx, func(tx *sql.Tx) error {
		rows, recorded, pendingTrash = rows[:0], map[string]bool{}, map[string]bool{}
		result, err := tx.Query("SELECT id, path FROM blob")
		if err != nil {
			return err
		}
		for result.Next() {
			var r record
			if err := result.Scan(&r.id, &r.path); err != nil {
				result.Close()
				return err
			}
			rows = append(rows, r)
			recorded[r.path] = true
		}
		if err := errors.Join(result.Err(), result.Close()); err != nil {
			return err
		}
		paths, err := queryStringsQ(tx, "SELECT path FROM blob_trash")
		for _, p := range paths {
			pendingTrash[p] = true
		}
		return err
	}); err != nil {
		return report, err
	}
	listed := map[string]bool{}
	for _, entry := range listing.Files {
		listed[entry.Path] = true
		if recorded[entry.Path] || pendingTrash[entry.Path] {
			continue
		}
		if isRecent(entry) {
			report.RecentFilesSkipped++
			continue
		}
		switch images.dir.Remove(entry.Path).Kind {
		case blob.Removed:
			report.OrphanFiles++
		case blob.Failed:
			report.FailedRemovals++
		}
	}

	// 文件不在的记录。列目录之后才写入的图像不在 listed 里，所以逐个再确认一次文件确实不存在。
	var missing []record
	for _, r := range rows {
		if !listed[r.path] && !images.dir.Exists(r.path) {
			missing = append(missing, r)
		}
	}
	if len(missing) > 0 {
		var repairedBlobs, repairedObservations int
		err := s.write(ctx, func(tx *sql.Tx) error {
			repairedBlobs, repairedObservations = 0, 0
			for _, r := range missing {
				// 事务里再核对：这一行还在、路径没换、文件仍然不在。
				var current string
				err := tx.QueryRow("SELECT path FROM blob WHERE id = ?", r.id).Scan(&current)
				if errors.Is(err, sql.ErrNoRows) || (err == nil && current != r.path) || images.dir.Exists(r.path) {
					continue
				}
				if err != nil {
					return err
				}
				res, err := tx.Exec("UPDATE observation SET image_state = 'expired', image_blob_id = NULL WHERE image_blob_id = ?", r.id)
				if err != nil {
					return err
				}
				n, _ := res.RowsAffected()
				repairedObservations += int(n)
				// 引用清空时触发器已经删了这一行；没有任何引用的记录在这里删。
				if _, err := tx.Exec("DELETE FROM blob WHERE id = ?", r.id); err != nil {
					return err
				}
				// 文件本来就不在，不必进待删清单。
				if _, err := tx.Exec("DELETE FROM blob_trash WHERE path = ?", r.path); err != nil {
					return err
				}
				repairedBlobs++
			}
			return s.fail("image.sweep.before-commit")
		})
		if err != nil {
			return report, err
		}
		report.MissingFiles = repairedBlobs
		report.ExpiredObservations = repairedObservations
		if repairedBlobs > 0 {
			s.log.Error("image sweep: stored images had no file and were marked expired", "images", repairedBlobs)
		}
	}

	for _, day := range listing.Days {
		if !isRecent(day) {
			images.dir.RemoveDayIfEmpty(day.Path)
		}
	}
	return report, nil
}
