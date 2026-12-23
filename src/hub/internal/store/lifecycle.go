package store

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"math"
	"strconv"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 生命周期里属于感知数据的部分（对应 AmaiDatabase+Lifecycle.swift 的"删除与保留期限"一节）。
// 派生数据的连带删除与来源失效经 derived 钩子接入；图像文件的清理经 blobs 钩子接入（见 hooks.go）。

// Erase 是用户主动删除：删掉时间段内的全部感知数据，并留下墓碑——进行中的写入在提交时比对，
// 之后的补传与回填也不会把这段时间写回来（不变式 45）。
//
// 顺序（ADR-0021 第 6 条）：
//  1. 分配单调递增的墓碑编号，把墓碑追加进独立于数据库的日志并落盘；
//  2. 一个事务：写墓碑表、删感知数据、清无引用的内容 / 内容块 / 全文索引 / 上下文，连同派生数据的连带清理；
//  3. 删图像文件、压实全文索引、截断 WAL，让被删内容不再留在文件里。做不到时返回 domain.ErrResidueNotCleared：
//     数据行已经删除，但删除不算完成（不变式 47）。
//
// 第 2 步失败时墓碑已经在日志里：这次调用返回错误，墓碑在下一次 Erase 或下一次打开时重放。
func (s *Store) Erase(ctx context.Context, from, to, now time.Time) (EraseOutcome, error) {
	// 墓碑只覆盖过去：结束时间在未来的话，之后正常采集到的数据会被它一直丢掉，而且没有任何提示。
	if to.After(now) {
		to = now
	}
	if to.Before(from) {
		return EraseOutcome{}, nil
	}
	start, end := toUnix(from), toUnix(to)

	s.eraseMu.Lock()
	defer s.eraseMu.Unlock()
	// 先补上之前没有完成的删除（日志里有、数据库里没有的墓碑）。
	if err := s.reconcileTombstonesLocked(ctx); err != nil {
		return EraseOutcome{}, err
	}
	var latest sql.NullInt64
	if err := s.writeDB.QueryRowContext(ctx, "SELECT MAX(id) FROM tombstone").Scan(&latest); err != nil {
		return EraseOutcome{}, err
	}
	entry := journalEntry{Seq: max(latest.Int64, s.journal.lastSeq()) + 1, Start: start, End: end, CreatedAt: toUnix(now)}
	if err := s.journal.append(entry); err != nil {
		return EraseOutcome{}, fmt.Errorf("store: tombstone journal: %w", err)
	}
	if err := s.fail("erase.after-journal"); err != nil {
		return EraseOutcome{}, err
	}

	outcome := EraseOutcome{TombstoneSeq: entry.Seq}
	err := s.write(ctx, func(tx *sql.Tx) error {
		if _, err := tx.Exec(
			"INSERT INTO tombstone (id, start_time, end_time, created_at) VALUES (?, ?, ?, ?)", entry.Seq, start, end, entry.CreatedAt,
		); err != nil {
			return err
		}
		preview, derived, err := s.eraseCaptures(tx, start, end, false)
		if err != nil {
			return err
		}
		outcome.Report, outcome.Derived = preview.Report, derived
		return s.fail("erase.before-commit")
	})
	if err != nil {
		return EraseOutcome{}, err
	}
	// 即使这段时间的行早已被到期清理删掉，索引的旧段与 WAL 里仍可能留着它们的内容：用户主动删除时总是清一遍。
	if err := s.scrubAfterErase(ctx); err != nil {
		return outcome, err
	}
	if outcome.Derived.DeletedActivities+outcome.Derived.DeletedMemories > 0 {
		s.log.Info("erase removed derived data left without key evidence",
			"activities", outcome.Derived.DeletedActivities, "memories", outcome.Derived.DeletedMemories)
	}
	return outcome, nil
}

// scrubAfterErase 清掉被删内容在文件里的残留：图像文件、全文索引的旧段、WAL。
func (s *Store) scrubAfterErase(ctx context.Context) error {
	// 图像：行在事务里随感知数据删除（触发器），文件在提交之后删。
	imageResidue, err := s.blobs.removeTrashedFiles(ctx)
	if err != nil {
		return err
	}
	// 已上传、还没有被引用的图像不带时间，可能属于被删除的时间段：一并清掉。
	uploadResidue, err := s.blobs.removeUnreferencedUploads(ctx)
	if err != nil {
		return err
	}
	imageResidue += uploadResidue
	if err := s.scrubDeletedContent(ctx); err != nil {
		return err
	}
	// 有图像文件没能删掉：与日志里的残留一样，删除不算完成。
	if imageResidue > 0 {
		return domain.ResidueNotCleared()
	}
	return nil
}

// errRollbackPreview 让预览的事务回滚。
var errRollbackPreview = errors.New("preview")

// PreviewErase 是删除一个时间段之前的预览：哪些活动与记忆将被一并删除，哪些将失去部分证据但保留。
//
// 与 Erase 执行的是同一段代码，在事务里做完之后整个回滚：结果与实际删除一致，数据库不留任何改动（也不写墓碑）。
// 预览里有活动标题与记忆文字，只有用户本人可读（不变式 26）。执行期间占用写连接。
func (s *Store) PreviewErase(ctx context.Context, principal domain.Principal, from, to time.Time) (ErasePreview, error) {
	if err := requireOwner(principal, "erase_preview"); err != nil {
		return ErasePreview{}, err
	}
	var preview ErasePreview
	err := s.write(ctx, func(tx *sql.Tx) error {
		var err error
		preview, _, err = s.eraseCaptures(tx, toUnix(from), toUnix(to), true)
		if err != nil {
			return err
		}
		return errRollbackPreview
	})
	if err != nil && !errors.Is(err, errRollbackPreview) {
		return ErasePreview{}, err
	}
	return preview, nil
}

// eraseCaptures 是用户主动删除对数据库的全部改动（墓碑除外）：删除感知数据，再清理依赖它们的派生内容。
func (s *Store) eraseCaptures(tx *sql.Tx, start, end float64, wantPreview bool) (ErasePreview, DerivedErasure, error) {
	var preview ErasePreview
	loss := s.derived.beginSourceLoss(tx, sourceDeleted)
	report, err := s.deleteCaptures(tx, start, end, true, loss)
	if err != nil {
		return preview, DerivedErasure{}, err
	}
	preview.Report = report
	var into *ErasePreview
	if wantPreview {
		into = &preview
	}
	derived, err := loss.finishUserErase(start, end, into)
	return preview, derived, err
}

// PurgeObservations 是自动过期：删除早于 cutoff 的感知数据。不留墓碑（过期的时间段不会再有写入）。
// 派生数据全部保留：指向过期感知数据的来源关联由派生数据的钩子置为 source_expired。
func (s *Store) PurgeObservations(ctx context.Context, before time.Time) (EraseOutcome, error) {
	var outcome EraseOutcome
	err := s.write(ctx, func(tx *sql.Tx) error {
		loss := s.derived.beginSourceLoss(tx, sourceExpired)
		report, err := s.deleteCaptures(tx, -math.MaxFloat64, toUnix(before), false, loss)
		if err != nil {
			return err
		}
		derived, err := loss.finishExpiry()
		outcome = EraseOutcome{Report: report, Derived: derived}
		return err
	})
	if err != nil {
		return EraseOutcome{}, err
	}
	// 随感知数据到期的图像：行已在事务里删除，文件在这里删；没删掉的留在待删清单里，由下一次清扫处理。
	if _, err := s.blobs.removeTrashedFiles(ctx); err != nil {
		return outcome, err
	}
	return outcome, nil
}

// deleteCaptures 删除 [start, end]（endInclusive 为 false 时是 [start, end)）里的感知数据，并清掉因此失去引用的
// 内容、内容块、全文索引与上下文。loss 记下哪些派生数据因此失去了来源：关联的状态在删除终点之前改。
func (s *Store) deleteCaptures(tx *sql.Tx, start, end float64, endInclusive bool, loss sourceLoss) (EraseReport, error) {
	upper := "<"
	if endInclusive {
		upper = "<="
	}
	timeRange := "wall_time >= ? AND wall_time " + upper + " ?"
	var report EraseReport
	if err := tx.QueryRow("SELECT COUNT(*) FROM observation WHERE "+timeRange, start, end).Scan(&report.Observations); err != nil {
		return report, err
	}
	// 先记下这段时间引用过的内容与上下文，删除后只检查这些是否还有别处引用，不必扫全表。
	// 文字识别与辅助功能两份内容都算。
	contentIDs, err := queryInt64s(tx,
		`SELECT text_content_id FROM observation WHERE text_content_id IS NOT NULL AND `+timeRange+`
		 UNION SELECT ax_content_id FROM observation WHERE ax_content_id IS NOT NULL AND `+timeRange,
		start, end, start, end)
	if err != nil {
		return report, err
	}
	contextIDs, err := queryInt64s(tx, "SELECT DISTINCT context_id FROM observation WHERE "+timeRange, start, end)
	if err != nil {
		return report, err
	}
	// 指向这些感知数据的来源关联先改状态：要在删除之前，失去的证据的等级才算得出来。
	if err := loss.invalidateLinks("observation", "to_id IN (SELECT id FROM observation WHERE "+timeRange+")", start, end); err != nil {
		return report, err
	}
	// observation 随 capture 级联删除（deferred_ocr 随 observation 级联删除）。
	res, err := tx.Exec("DELETE FROM capture WHERE "+timeRange, start, end)
	if err != nil {
		return report, err
	}
	n, _ := res.RowsAffected()
	report.Captures = int(n)
	if err := s.fail("erase.after-captures"); err != nil {
		return report, err
	}
	for _, contentID := range contentIDs {
		var referenced bool
		if err := tx.QueryRow(
			"SELECT EXISTS(SELECT 1 FROM observation WHERE text_content_id = ? OR ax_content_id = ?)", contentID, contentID,
		).Scan(&referenced); err != nil {
			return report, err
		}
		if referenced {
			continue
		}
		blockIDs, err := queryInt64s(tx, "SELECT DISTINCT block_id FROM content_block WHERE content_id = ?", contentID)
		if err != nil {
			return report, err
		}
		// content_block 随 content 级联删除。
		if _, err := tx.Exec("DELETE FROM content WHERE id = ?", contentID); err != nil {
			return report, err
		}
		for _, blockID := range blockIDs {
			if err := tx.QueryRow("SELECT EXISTS(SELECT 1 FROM content_block WHERE block_id = ?)", blockID).Scan(&referenced); err != nil {
				return report, err
			}
			if referenced {
				continue
			}
			if err := loss.invalidateLinks("block", "to_id = ?", strconv.FormatInt(blockID, 10)); err != nil {
				return report, err
			}
			if err := keepLevelsBeforeDelete(tx, blockID); err != nil {
				return report, err
			}
			if _, err := tx.Exec("DELETE FROM block_fts WHERE rowid = ?", blockID); err != nil {
				return report, err
			}
			if _, err := tx.Exec("DELETE FROM block WHERE id = ?", blockID); err != nil {
				return report, err
			}
			report.Blocks++
		}
	}
	// 窗口标题也是内容：没有任何引用的上下文一并删除。
	for _, contextID := range contextIDs {
		if _, err := tx.Exec(
			`DELETE FROM context WHERE id = ?
			   AND NOT EXISTS (SELECT 1 FROM observation WHERE context_id = context.id)
			   AND NOT EXISTS (SELECT 1 FROM content WHERE context_id = context.id)
			   AND NOT EXISTS (SELECT 1 FROM block WHERE context_id = context.id)`, contextID,
		); err != nil {
			return report, err
		}
	}
	return report, nil
}

// fullTextTables 是四张全文索引表。压实时四张都做：派生数据的连带删除也发生在同一次用户删除里。
var fullTextTables = []string{"block_fts", "activity_fts", "memory_fts", "person_fts"}

// scrubDeletedContent：被删除的内容在三处还可能留有痕迹——全文索引的旧段（删除只打了标记）、页面的未分配区和 WAL 文件。
// 用户主动删除（与重放墓碑）之后把它们清掉；压实与重写的耗时随数据库大小增长，所以只在这时做，到期清理不做。
//
// 页面的未分配区：secure_delete 只清零被删除的单元与释放的页。SQLite 平衡 B 树时重建页面（btree.c 的 rebuildPage）
// 从页尾重新排放单元，不清零新的内容区之前的旧字节——移到别的页面的单元在原页面单元指针数组与内容区之间留下一份旧副本，
// 之后这一行被删除时只有它当时所在的位置被清零（docs/audits/2026-12-16-host-adoption-rehearsal.md 第 5 节第 2 条，
// erase_residue_test.go 复现；同一个 B 树实现，Swift 用的系统 SQLite 也一样）。SQL 里没有只整理某些页面的办法，
// 所以用 VACUUM 重写整个文件：新文件里只有留存的行。代价与数据库大小成正比（见 vacuumAfterErase）。
func (s *Store) scrubDeletedContent(ctx context.Context) error {
	err := s.write(ctx, func(tx *sql.Tx) error {
		for _, table := range fullTextTables {
			if _, err := tx.Exec("INSERT INTO " + table + " (" + table + ") VALUES ('optimize')"); err != nil {
				return err
			}
		}
		return nil
	})
	if err != nil {
		return err
	}
	if err := s.vacuumAfterErase(ctx); err != nil {
		return err
	}
	return s.truncateWAL(ctx)
}

// vacuumAfterErase 用 VACUUM 重写主数据库，清掉页面未分配区里的旧副本（见 scrubDeletedContent）。
//
// 安全性：VACUUM 会改写没有 INTEGER PRIMARY KEY 的表的隐式 rowid；这里没有任何东西依赖它（四张全文索引的 rowid
// 都是 INTEGER PRIMARY KEY 的 id / seq，observation 的短编号也不用 rowid——Swift 同样按这个前提设计）。
// 代价：读一遍并写一遍整个数据库（写进 WAL，之后的截断检查点再写回主文件），需要约一个数据库大小的临时空间；
// 期间写连接被占用，摄入等写入排队，读取不受影响。失败（多半是磁盘空间不够）时删除不算完成：返回 ErrResidueNotCleared，
// 数据行已经删除，残留留到下一次成功的删除。
func (s *Store) vacuumAfterErase(ctx context.Context) error {
	started := time.Now()
	if _, err := s.writeDB.ExecContext(ctx, "VACUUM"); err != nil {
		s.log.Error("vacuum after erase failed; erased content may remain in unallocated page space", "error_type", fmt.Sprintf("%T", err))
		return errors.Join(domain.ResidueNotCleared(), err)
	}
	s.log.Info("vacuumed the database after an erase", "duration_ms", time.Since(started).Milliseconds())
	return nil
}

// truncateWAL 截断 WAL。不能在事务里做。有别的连接正在读（界面的统计、一次检索）时它不报错，
// 而是返回 busy = 1、什么都不截断：必须看返回值，并在读事务结束后重试。
func (s *Store) truncateWAL(ctx context.Context) error {
	conn, err := s.writeDB.Conn(ctx)
	if err != nil {
		return err
	}
	defer conn.Close()
	// 重试的节奏由下面的循环掌握：检查点期间关掉连接自己的忙等，否则每次尝试都会先等满一个超时。
	if _, err := conn.ExecContext(ctx, "PRAGMA busy_timeout = 0"); err != nil {
		return err
	}
	defer func() {
		_, _ = conn.ExecContext(context.WithoutCancel(ctx), "PRAGMA busy_timeout = "+strconv.FormatInt(s.busyTimeout.Milliseconds(), 10))
	}()
	for attempt := 0; attempt < 10; attempt++ {
		var busy, logFrames, checkpointed int
		err := conn.QueryRowContext(ctx, "PRAGMA wal_checkpoint(TRUNCATE)").Scan(&busy, &logFrames, &checkpointed)
		if err == nil && busy == 0 {
			return nil
		}
		if err != nil && !isBusy(err) {
			return err
		}
		if err := s.sleep(ctx, time.Duration(100*(attempt+1))*time.Millisecond); err != nil {
			return err
		}
	}
	// 没能截断：被删内容的旧页还在 -wal 文件里，直到下一次成功的检查点。不能把这当成删除完成。
	s.log.Error("wal truncate after erase did not complete: readers kept the log busy")
	return domain.ResidueNotCleared()
}

// reconcileTombstones 让墓碑日志与数据库里的墓碑表一致，以并集为准（ADR-0021"取舍与风险"）：
//   - 日志里有、数据库里没有的（数据库是从旧快照恢复来的，或上一次删除在写数据库之前中断）：
//     写进墓碑表，并删除命中的数据；
//   - 数据库里有、日志里没有的（Swift 时代的墓碑，或日志文件丢失）：补进日志。
func (s *Store) reconcileTombstones(ctx context.Context) error {
	s.eraseMu.Lock()
	defer s.eraseMu.Unlock()
	return s.reconcileTombstonesLocked(ctx)
}

func (s *Store) reconcileTombstonesLocked(ctx context.Context) error {
	type key struct {
		seq        int64
		start, end float64
	}
	inJournal := map[key]bool{}
	entries := s.journal.all()
	for _, e := range entries {
		inJournal[key{e.Seq, e.Start, e.End}] = true
	}
	var missingInJournal []journalEntry
	var renumbered []journalEntry
	replayed := 0
	err := s.write(ctx, func(tx *sql.Tx) error {
		missingInJournal, renumbered, replayed = nil, nil, 0
		rows, err := tx.Query("SELECT id, start_time, end_time, created_at FROM tombstone ORDER BY id")
		if err != nil {
			return err
		}
		inDB := map[key]bool{}
		usedSeq := map[int64]bool{}
		var maxSeq int64
		for rows.Next() {
			// 时间按存储的浮点数原样比较：经 time.Time 往返会丢掉最低位。
			var e journalEntry
			if err := rows.Scan(&e.Seq, &e.Start, &e.End, &e.CreatedAt); err != nil {
				rows.Close()
				return err
			}
			k := key{e.Seq, e.Start, e.End}
			inDB[k] = true
			usedSeq[e.Seq] = true
			maxSeq = max(maxSeq, e.Seq)
			if !inJournal[k] {
				missingInJournal = append(missingInJournal, e)
			}
		}
		if err := errors.Join(rows.Err(), rows.Close()); err != nil {
			return err
		}
		for _, e := range entries {
			maxSeq = max(maxSeq, e.Seq)
		}
		for _, e := range entries {
			if inDB[key{e.Seq, e.Start, e.End}] {
				continue
			}
			seq := e.Seq
			if usedSeq[seq] {
				// 同一个编号在两边是不同的时间段（日志曾经丢失过）：两个都保留，日志里的这个换一个新编号。
				maxSeq++
				seq = maxSeq
				renumbered = append(renumbered, journalEntry{Seq: seq, Start: e.Start, End: e.End, CreatedAt: e.CreatedAt})
			}
			usedSeq[seq] = true
			if _, err := tx.Exec(
				"INSERT INTO tombstone (id, start_time, end_time, created_at) VALUES (?, ?, ?, ?)", seq, e.Start, e.End, e.CreatedAt,
			); err != nil {
				return err
			}
			if _, _, err := s.eraseCaptures(tx, e.Start, e.End, false); err != nil {
				return err
			}
			replayed++
		}
		return nil
	})
	if err != nil {
		return err
	}
	for _, e := range append(missingInJournal, renumbered...) {
		if err := s.journal.append(e); err != nil {
			return err
		}
	}
	if replayed > 0 {
		s.log.Warn("replayed tombstones that were missing from the database", "count", replayed)
		// 重放删除了数据：与用户删除一样，清掉文件里的残留。
		return s.scrubAfterErase(ctx)
	}
	return nil
}
