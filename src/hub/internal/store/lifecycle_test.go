package store

import (
	"context"
	"database/sql"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

func erase(t *testing.T, s *Store, from, to, now float64) EraseOutcome {
	t.Helper()
	outcome, err := s.Erase(ctxBg, at(from), at(to), at(now))
	noError(t, err)
	return outcome
}

func isErased(t *testing.T, s *Store, when float64) bool {
	t.Helper()
	hit, err := s.IsErased(ctxBg, LocalDeviceID, at(when))
	noError(t, err)
	return hit
}

// MARK: LifecycleTests（StoreTests.swift）

func TestLifecycle_EraseRemovesRowsContentAndIndex(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, capture(0, withText("保留的内容 keepme")))
	mustWrite(t, s, capture(100, withText("保留的内容 keepme\n要删除的内容 eraseme"), withTitle("私密标题")))
	mustWrite(t, s, capture(300, withText("之后的内容 later")))
	report := erase(t, s, 90, 200, 100_000).Report
	equal(t, "captures", report.Captures, 1)
	equal(t, "observations", report.Observations, 1)
	// 时间段内的两行都只属于被删的上下文（标题不同），一并删除；时间段外的同文块不受影响。
	equal(t, "blocks", report.Blocks, 2)
	equal(t, "eraseme", len(search(t, s, owner, keywords("eraseme"))), 0)
	kept := search(t, s, owner, keywords("keepme"))
	equal(t, "keepme hits", len(kept), 1)
	equal(t, "keepme count", kept[0].Count, 1)
	st := stats(t, s)
	equal(t, "captures left", st.Captures, 2)
	equal(t, "blocks left", st.Blocks, 2)
	// 只被删除的数据用过的上下文（含它的标题）也删掉了。
	equal(t, "contexts left", st.Contexts, 1)
	// 全文索引里也没有被删的块了。
	equal(t, "index rows", count(t, s, "SELECT COUNT(*) FROM block_fts"), 2)
}

// 被删的内容里与时间段外共用的块保留，其余的块删除。
func TestLifecycle_SharedBlocksSurviveWhenStillReferenced(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, capture(0, withText("共用的一行\n只在这里的一行")))
	mustWrite(t, s, capture(100, withText("共用的一行\n另一行")))
	equal(t, "blocks", erase(t, s, -1, 50, 100_000).Report.Blocks, 1)
	text, _ := requireObservation(t, s, owner, "o-c-100.0").Text()
	equal(t, "text", text, "共用的一行\n另一行")
}

// 删除时正在处理中的批次：提交时落在墓碑里，不会把数据写回来（不变式 2）。
func TestLifecycle_WritesIntoAnErasedRangeAreDropped(t *testing.T) {
	s := openStore(t)
	erase(t, s, 0, 100, 100_000)
	equal(t, "inside", mustWrite(t, s, capture(50)).Result, Tombstoned)
	expectWritten(t, mustWrite(t, s, capture(101)), 1, 1)
	equal(t, "erased at 50", isErased(t, s, 50), true)
	equal(t, "erased at 101", isErased(t, s, 101), false)
	equal(t, "observations", stats(t, s).Observations, 1)
}

// 结束时间在未来的删除：墓碑只覆盖到现在，之后正常采集到的数据不会被它丢掉。
func TestLifecycle_EraseNeverCoversTheFuture(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, capture(0))
	equal(t, "captures", erase(t, s, -10, 86_400, 100).Report.Captures, 1)
	equal(t, "erased at 50", isErased(t, s, 50), true)
	equal(t, "erased at 200", isErased(t, s, 200), false)
	expectWritten(t, mustWrite(t, s, capture(200)), 1, 1)
	// 整个范围都在未来：什么都不做，也不写墓碑。
	outcome := erase(t, s, 500, 600, 300)
	equal(t, "tombstone seq", outcome.TombstoneSeq, int64(0))
	equal(t, "erased at 550", isErased(t, s, 550), false)
	equal(t, "tombstones", count(t, s, "SELECT COUNT(*) FROM tombstone"), 1)
}

// 删除时另一个连接正握着读事务（一次检索、界面的统计）：WAL 的截断会被挡住。
// 这时不能当作删除完成——等读事务结束后重试，被删内容最终不在任何文件里（不变式 47）。
func TestLifecycle_EraseWaitsForReadersBeforeDeclaringTheFilesClean(t *testing.T) {
	dir := t.TempDir()
	s := openStoreAt(t, dir)
	canary := "CANARY-41d0c7e9-READER-RACE"
	mustWrite(t, s, capture(0, withText("含有 "+canary+" 的一行")))

	// 另一个连接握着读事务。它在截断第一次被挡住之后才结束：不靠真实时间赛跑，而是由等待的回调放行。
	reader, err := s.readDB.BeginTx(ctxBg, &sql.TxOptions{ReadOnly: true})
	noError(t, err)
	var n int
	noError(t, reader.QueryRow("SELECT COUNT(*) FROM capture").Scan(&n))
	var once sync.Once
	blocked := 0
	s.sleep = func(context.Context, time.Duration) error {
		blocked++
		once.Do(func() { _ = reader.Rollback() })
		return nil
	}
	erase(t, s, -1, 10, 100)
	if blocked == 0 {
		t.Fatal("the truncate was never blocked: the test did not exercise the retry")
	}
	if filesContain(t, dir, canary) {
		t.Fatal("erased content is still in the files")
	}
}

// 读者一直不走：截断做不成，删除必须报告残留而不是当作完成。数据行已经删除。
func TestLifecycle_EraseReportsResidueWhenTheLogCannotBeTruncated(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, capture(0, withText("会被删除的一行")))
	reader, err := s.readDB.BeginTx(ctxBg, &sql.TxOptions{ReadOnly: true})
	noError(t, err)
	defer reader.Rollback()
	var n int
	noError(t, reader.QueryRow("SELECT COUNT(*) FROM capture").Scan(&n))
	attempts := 0
	s.sleep = func(context.Context, time.Duration) error { attempts++; return nil }
	_, err = s.Erase(ctxBg, at(-1), at(10), at(100))
	expectError(t, err, domain.ErrResidueNotCleared)
	equal(t, "attempts", attempts, 10)
	noError(t, reader.Rollback())
	equal(t, "captures", stats(t, s).Captures, 0)
	equal(t, "erased", isErased(t, s, 5), true)
	// 忙等超时在检查点之后恢复。
	var busy int
	noError(t, s.writeDB.QueryRow("PRAGMA busy_timeout").Scan(&busy))
	equal(t, "busy timeout restored", busy, 5000)
}

// 用户删除之后，被删的文字与标题不应还能从数据库文件（含 WAL）里读出来。
func TestLifecycle_ErasedTextIsGoneFromTheFiles(t *testing.T) {
	dir := t.TempDir()
	s := openStoreAt(t, dir)
	canary := "CANARY-7f3a91c2-PRIVATE-NOTE"
	titleCanary := "TITLE-55e1b0aa-SECRET"
	mustWrite(t, s, capture(0, withText("普通内容")))
	mustWrite(t, s, capture(10, withText("这一段含有 "+canary+" 以及相邻文字"), withTitle(titleCanary)))
	equal(t, "canary before", filesContain(t, dir, canary), true)
	equal(t, "title canary before", filesContain(t, dir, titleCanary), true)
	erase(t, s, 5, 20, 100_000)
	equal(t, "canary after", filesContain(t, dir, canary), false)
	equal(t, "title canary after", filesContain(t, dir, titleCanary), false)
	// 索引里的词也清掉了（小写后的检索词）。
	equal(t, "index term after", filesContain(t, dir, "7f3a91c2"), false)
}

func TestLifecycle_RetentionPurgesOnlyOlderData(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, capture(0, withText("旧内容 old")))
	mustWrite(t, s, capture(100, withText("新内容 new")))
	outcome, err := s.PurgeObservations(ctxBg, at(100))
	noError(t, err)
	equal(t, "captures", outcome.Report.Captures, 1)
	equal(t, "blocks", outcome.Report.Blocks, 1)
	equal(t, "captures left", stats(t, s).Captures, 1)
	// 到期清理不留墓碑（不变式 45）。
	equal(t, "erased", isErased(t, s, 0), false)
	equal(t, "tombstone seq", outcome.TombstoneSeq, int64(0))
	equal(t, "journal entries", len(s.journal.all()), 0)
}

func TestLifecycle_CursorsPersist(t *testing.T) {
	s := openStore(t)
	position, err := s.Cursor(ctxBg, "feeder")
	noError(t, err)
	if position != nil {
		t.Fatalf("cursor = %v before it was set", position)
	}
	noError(t, s.SetCursor(ctxBg, "feeder", at(10), at(11)))
	noError(t, s.SetCursor(ctxBg, "feeder", at(20), at(21)))
	position, err = s.Cursor(ctxBg, "feeder")
	noError(t, err)
	equal(t, "cursor", *position, at(20))
}

// MARK: 删除预览、墓碑编号与墓碑日志（Go 新增，ADR-0021 第 6 条）

// 预览与实际删除走同一段代码，在事务里做完之后回滚：数量一致，数据库不留任何改动，也不写墓碑。只有用户本人可读。
func TestLifecycle_PreviewEraseReportsWithoutChangingAnything(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, capture(0, withText("第一行\n第二行")))
	mustWrite(t, s, capture(100, withText("之后的内容")))
	_, err := s.PreviewErase(ctxBg, local, at(-1), at(50))
	expectDenied(t, err, "device:gemma", "erase_preview")
	preview, err := s.PreviewErase(ctxBg, owner, at(-1), at(50))
	noError(t, err)
	equal(t, "preview", preview.Report, EraseReport{Captures: 1, Observations: 1, Blocks: 2})
	st := stats(t, s)
	equal(t, "captures", st.Captures, 2)
	equal(t, "blocks", st.Blocks, 3)
	equal(t, "index rows", count(t, s, "SELECT COUNT(*) FROM block_fts"), 3)
	equal(t, "tombstones", count(t, s, "SELECT COUNT(*) FROM tombstone"), 0)
	equal(t, "journal entries", len(s.journal.all()), 0)
	// 实际删除的数量与预览相同。
	equal(t, "erase", erase(t, s, -1, 50, 100_000).Report, preview.Report)
}

// 墓碑带单调递增的编号；设备确认自己处理到哪个编号，界面看得到哪些设备尚未确认。
func TestTombstones_AreNumberedAndAcknowledgedPerDevice(t *testing.T) {
	s := openStore(t)
	noError(t, s.RegisterDevice(ctxBg, Device{ID: "phone", Name: "Phone", Platform: "ios", Roles: []string{"sensor"}}, at(0)))
	first := erase(t, s, 0, 10, 100)
	second := erase(t, s, 20, 30, 100)
	equal(t, "first seq", first.TombstoneSeq, int64(1))
	equal(t, "second seq", second.TombstoneSeq, int64(2))
	all, err := s.Tombstones(ctxBg, 0)
	noError(t, err)
	equal(t, "tombstones", len(all), 2)
	equal(t, "start", all[1].Start, at(20))
	equal(t, "end", all[1].End, at(30))
	after, err := s.Tombstones(ctxBg, 1)
	noError(t, err)
	equal(t, "after 1", len(after), 1)

	behind, err := s.UnconfirmedTombstones(ctxBg)
	noError(t, err)
	equal(t, "behind", fmt.Sprint(behind), "map[local:2 phone:2]")
	noError(t, s.AcknowledgeTombstones(ctxBg, "phone", 2, at(200)))
	// 编号只前进，不后退；不能确认还不存在的编号；不存在的设备报错。
	noError(t, s.AcknowledgeTombstones(ctxBg, "phone", 1, at(201)))
	expectError(t, s.AcknowledgeTombstones(ctxBg, "phone", 3, at(202)), domain.ErrInvalidWrite)
	expectError(t, s.AcknowledgeTombstones(ctxBg, "nobody", 1, at(203)), domain.ErrNotFound)
	behind, err = s.UnconfirmedTombstones(ctxBg)
	noError(t, err)
	equal(t, "behind after ack", fmt.Sprint(behind), "map[local:2]")
	devices, err := s.Devices(ctxBg)
	noError(t, err)
	for _, d := range devices {
		if d.ID == "phone" {
			equal(t, "acked", d.TombstoneAcked, int64(2))
		}
	}
}

// 墓碑先于数据的删除持久化：日志落盘之后、数据库动之前中断，这次调用失败、数据还在；
// 重新打开时日志被重放，命中的数据在开始服务之前删除，之后的写入被挡住。
func TestTombstoneJournal_IsWrittenBeforeTheDataIsDeletedAndReplayedOnOpen(t *testing.T) {
	dir := t.TempDir()
	s := openStoreAt(t, dir)
	mustWrite(t, s, capture(0, withText("要删除的内容 doomedword")))
	mustWrite(t, s, capture(100, withText("保留的内容")))

	s.failpoint = failAt("erase.after-journal")
	_, err := s.Erase(ctxBg, at(-1), at(50), at(1000))
	expectError(t, err, errInjected)
	// 日志里已经有这个墓碑；数据库还没有动。
	journal, err := os.ReadFile(filepath.Join(dir, tombstoneJournalFileName))
	noError(t, err)
	equal(t, "journal lines", strings.Count(string(journal), "\n"), 1)
	equal(t, "captures", stats(t, s).Captures, 2)
	equal(t, "tombstones", count(t, s, "SELECT COUNT(*) FROM tombstone"), 0)
	noError(t, s.Close())

	reopened := openStoreAt(t, dir)
	equal(t, "captures after replay", stats(t, reopened).Captures, 1)
	equal(t, "erased", isErased(t, reopened, 10), true)
	equal(t, "search", len(search(t, reopened, owner, keywords("doomedword"))), 0)
	equal(t, "resend", mustWrite(t, reopened, capture(0, withText("要删除的内容 doomedword"))).Result, Tombstoned)
	if filesContain(t, dir, "doomedword") {
		t.Fatal("replayed erase left the content in the files")
	}
}

// 事务在删到一半时失败：数据库回滚到删除之前；墓碑已在日志里，下一次删除（或下一次打开）先把它补做完。
func TestTombstoneJournal_AnInterruptedEraseIsCompletedBeforeTheNextOne(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, capture(0, withText("第一段")))
	mustWrite(t, s, capture(100, withText("第二段")))
	s.failpoint = failAt("erase.after-captures")
	_, err := s.Erase(ctxBg, at(-1), at(50), at(1000))
	expectError(t, err, errInjected)
	equal(t, "captures after the failed erase", stats(t, s).Captures, 2)
	equal(t, "tombstones after the failed erase", count(t, s, "SELECT COUNT(*) FROM tombstone"), 0)

	s.failpoint = nil
	second := erase(t, s, 90, 150, 1000)
	equal(t, "second seq", second.TombstoneSeq, int64(2))
	equal(t, "captures", stats(t, s).Captures, 0)
	equal(t, "first range erased", isErased(t, s, 10), true)
	equal(t, "second range erased", isErased(t, s, 120), true)
}

// 恢复旧快照之后重放墓碑日志：快照里还在的、用户后来删掉的数据不会复活（ADR-0021 第 6 条）。
func TestTombstoneJournal_RestoringAnOlderSnapshotDoesNotResurrectErasedData(t *testing.T) {
	dir := t.TempDir()
	s := openStoreAt(t, dir)
	mustWrite(t, s, capture(0, withText("后来被删除的内容 ghostword"), withTitle("后来被删除的标题")))
	mustWrite(t, s, capture(100, withText("一直保留的内容 keeperword")))
	snapshot := filepath.Join(t.TempDir(), "snapshot.sqlite")
	noError(t, s.Backup(ctxBg, snapshot))

	// 快照之后用户删除了第一段时间；之后又写入了新的数据。
	equal(t, "erased captures", erase(t, s, -1, 50, 1000).Report.Captures, 1)
	mustWrite(t, s, capture(200, withText("快照之后的内容")))
	noError(t, s.Close())

	// 恢复：数据库文件换回旧快照（WAL 与共享内存文件一并去掉），墓碑日志留在原处。
	for _, suffix := range []string{"", "-wal", "-shm"} {
		_ = os.Remove(filepath.Join(dir, DatabaseFileName+suffix))
	}
	data, err := os.ReadFile(snapshot)
	noError(t, err)
	noError(t, os.WriteFile(filepath.Join(dir, DatabaseFileName), data, 0o600))
	if !filesContain(t, dir, "ghostword") {
		t.Fatal("the snapshot should still contain the erased content before the replay")
	}

	restored := openStoreAt(t, dir)
	equal(t, "ghost search", len(search(t, restored, owner, keywords("ghostword"))), 0)
	equal(t, "keeper search", len(search(t, restored, owner, keywords("keeperword"))), 1)
	if observation(t, restored, owner, "o-c-0.0") != nil {
		t.Fatal("an erased observation came back from the snapshot")
	}
	st := stats(t, restored)
	equal(t, "captures", st.Captures, 1)
	equal(t, "contexts", st.Contexts, 1)
	equal(t, "erased", isErased(t, restored, 10), true)
	// 墓碑带着原来的编号回到数据库里；重传被挡住；被删的内容不在任何文件里。
	tombstones, err := restored.Tombstones(ctxBg, 0)
	noError(t, err)
	equal(t, "tombstones", len(tombstones), 1)
	equal(t, "seq", tombstones[0].Seq, int64(1))
	equal(t, "resend", mustWrite(t, restored, capture(0, withText("后来被删除的内容 ghostword"))).Result, Tombstoned)
	if filesContain(t, dir, "ghostword") || filesContain(t, dir, "后来被删除的标题") {
		t.Fatal("erased content is still in the files after the replay")
	}
	// 下一个墓碑的编号接着日志往后排，不与已有的相撞。
	equal(t, "next seq", erase(t, restored, 500, 600, 1000).TombstoneSeq, int64(2))
}

// 数据库里有、日志里没有的墓碑（Swift 时代的墓碑，或日志文件丢失）：打开时补进日志。
func TestTombstoneJournal_TombstonesOnlyInTheDatabaseAreCopiedIntoTheJournal(t *testing.T) {
	dir := t.TempDir()
	s := openStoreAt(t, dir)
	erase(t, s, 0, 10, 100)
	erase(t, s, 20, 30, 100)
	noError(t, s.Close())
	noError(t, os.Remove(filepath.Join(dir, tombstoneJournalFileName)))

	reopened := openStoreAt(t, dir)
	entries := reopened.journal.all()
	equal(t, "journal entries", len(entries), 2)
	equal(t, "seq", entries[1].Seq, int64(2))
	equal(t, "tombstones", count(t, reopened, "SELECT COUNT(*) FROM tombstone"), 2)
	equal(t, "next seq", erase(t, reopened, 40, 50, 100).TombstoneSeq, int64(3))
}

// 追加到一半的最后一行被截掉（那次删除还没有开始动数据库）；中间的坏行说明日志损坏，拒绝打开而不是跳过。
func TestTombstoneJournal_TornTailIsDroppedButCorruptionIsRefused(t *testing.T) {
	dir := t.TempDir()
	s := openStoreAt(t, dir)
	erase(t, s, 0, 10, 100)
	noError(t, s.Close())
	path := filepath.Join(dir, tombstoneJournalFileName)
	intact, err := os.ReadFile(path)
	noError(t, err)

	noError(t, os.WriteFile(path, append(append([]byte{}, intact...), []byte(`{"seq":2,"start":17923`)...), 0o600))
	reopened := openStoreAt(t, dir)
	equal(t, "entries", len(reopened.journal.all()), 1)
	after, err := os.ReadFile(path)
	noError(t, err)
	equal(t, "journal", string(after), string(intact))
	noError(t, reopened.Close())

	noError(t, os.WriteFile(path, append([]byte("not json\n"), intact...), 0o600))
	_, err = Open(ctxBg, dir, testOptions())
	expectError(t, err, domain.ErrUnusable)
}

// 日志里只有编号与时间，没有任何内容。
func TestTombstoneJournal_ContainsNoContent(t *testing.T) {
	dir := t.TempDir()
	s := openStoreAt(t, dir)
	mustWrite(t, s, capture(0, withText("含有 journalcanary 的一行"), withTitle("journaltitle")))
	erase(t, s, -1, 10, 100)
	journal, err := os.ReadFile(filepath.Join(dir, tombstoneJournalFileName))
	noError(t, err)
	if strings.Contains(string(journal), "journalcanary") || strings.Contains(string(journal), "journaltitle") {
		t.Fatal("the tombstone journal contains content")
	}
	if !strings.HasPrefix(string(journal), `{"seq":1,"start":`) {
		t.Fatalf("journal = %q", journal)
	}
}
