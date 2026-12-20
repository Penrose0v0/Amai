package store

import (
	"context"
	"fmt"
	"os"
	"sync"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/blob"
)

// 图像一侧的崩溃安全与并发（写法照 crash_test.go）：在写事务的中途、以及"文件已动、数据库未动"的各个缝隙里注入故障，
// 之后数据库的全部内容与之前逐行相同，图像目录里不留没有记录的文件，同一个操作在故障排除之后照常成功。

// imageCrashStore：两条有图的感知数据（共用一张图）、一条还没有图的、一张等在暂存里的上传。
func imageCrashStore(t *testing.T) (*Store, testImage) {
	t.Helper()
	s := openStore(t)
	add(t, s, 0, "o-1", screen(0))
	add(t, s, 10, "o-2", screen(0))
	add(t, s, 20, "o-3", screen(1))
	mustWrite(t, s, surface(30, "o-4"))
	mustWrite(t, s, surface(40, "o-5"))
	pending := screen(2)
	stage(t, s, pending)
	return s, pending
}

func TestImageCrashSafety_AFailureAtAnyPointLeavesTheDatabaseAndTheFilesConsistent(t *testing.T) {
	cases := []struct {
		name      string
		failpoint string
		operation func(s *Store, pending testImage) error
	}{
		{"attach: file promoted but the second transaction not started", "image.attach.after-promote", func(s *Store, pending testImage) error {
			_, err := s.AttachImage(ctxBg, "o-4", pending.ref)
			return err
		}},
		{"attach: image row inserted but the observation not yet pointed at it", "image.attach.after-blob", func(s *Store, pending testImage) error {
			_, err := s.AttachImage(ctxBg, "o-4", pending.ref)
			return err
		}},
		{"attach: everything done but not committed", "image.attach.before-commit", func(s *Store, pending testImage) error {
			_, err := s.AttachImage(ctxBg, "o-4", pending.ref)
			return err
		}},
		{"attach: reuse found, version raised, observation not yet updated", "image.attach.before-reuse", func(s *Store, _ testImage) error {
			reused := screen(1).version(5)
			if _, err := s.StageImage(ctxBg, reused.ref.SHA256, reused.ref.ContentType, reused.data); err != nil {
				return err
			}
			_, err := s.AttachImage(ctxBg, "o-4", reused.ref)
			return err
		}},
		{"image retention: observations expired but not committed", "image.purge.after-expire", func(s *Store, _ testImage) error {
			_, err := s.PurgeImages(ctxBg, at(15))
			return err
		}},
		{"erase: captures deleted (image rows released by triggers) but not committed", "erase.before-commit", func(s *Store, _ testImage) error {
			_, err := s.Erase(ctxBg, at(-1), at(15), at(1000))
			return err
		}},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			s, pending := imageCrashStore(t)
			before := fingerprint(t, s)
			recordedBefore := blobPaths(storedBlobs(t, s))
			reached := false
			s.failpoint = func(point string) error {
				if point == c.failpoint {
					reached = true
					return errInjected
				}
				return nil
			}
			err := c.operation(s, pending)
			expectError(t, err, errInjected)
			if !reached {
				t.Fatalf("failpoint %s was never reached", c.failpoint)
			}
			if fingerprint(t, s) != before {
				t.Fatal("the database changed although the operation failed")
			}
			// 每个有记录的文件都在；记录之外只有暂存里的上传（失败的附图把转正的文件放了回去）。
			var stored []string
			for _, f := range blobFiles(t, s) {
				if blob.IsValidRelativePath(f) {
					stored = append(stored, f)
				}
			}
			equalSlices(t, "stored files", stored, recordedBefore)
			for _, id := range []string{"o-1", "o-2", "o-3"} {
				expectUnmasked(t, readImage(t, s, owner, id))
			}
			// 同一个操作在故障排除之后照常成功：失败没有留下挡路的半成品，也没有浪费掉上传。
			s.failpoint = nil
			noError(t, c.operation(s, pending))
			equalSlices(t, "files match records", storedOnly(blobFiles(t, s)), blobPaths(storedBlobs(t, s)))
			problems, err := s.IntegrityProblems(ctxBg)
			noError(t, err)
			equal(t, "integrity problems", len(problems), 0)
		})
	}
}

func storedOnly(files []string) []string {
	out := []string{}
	for _, f := range files {
		if blob.IsValidRelativePath(f) {
			out = append(out, f)
		}
	}
	return out
}

// 删文件与划掉清单之间崩溃：行已经没了、文件已经没了、清单还在——下一次处理把清单划掉，不报错。
func TestImageCrashSafety_ACrashBetweenUnlinkAndTrashCleanupIsFinishedLater(t *testing.T) {
	s, _ := imageCrashStore(t)
	s.failpoint = failAt("image.trash.after-unlink")
	_, err := s.PurgeImages(ctxBg, at(25))
	expectError(t, err, errInjected)
	s.failpoint = nil
	// 事务已经提交：图像的行没了，文件也删了，只有清单还留着两行。
	equal(t, "blobs", len(storedBlobs(t, s)), 0)
	equal(t, "stored files", len(storedOnly(blobFiles(t, s))), 0)
	equal(t, "trash", trashCount(t, s), 2)
	equal(t, "sweep", sweepNow(t, s), BlobSweepReport{TrashedFiles: 2})
	equal(t, "trash", trashCount(t, s), 0)
}

// 提交了、文件没来得及删就崩溃（进程重启）：重新打开之后清扫按清单删掉文件。
func TestImageCrashSafety_TrashedFilesAreRemovedAfterARestart(t *testing.T) {
	dir := t.TempDir()
	s := openStoreAt(t, dir)
	add(t, s, 0, "o-1", screen(0))
	stored := firstBlob(t, s)
	exec(t, s, "UPDATE observation SET image_state = 'expired', image_blob_id = NULL")
	equal(t, "trash", trashCount(t, s), 1)
	noError(t, s.Close())

	reopened := openStoreAt(t, dir)
	if !fileExists(blobFile(reopened, stored.path)) {
		t.Fatal("the file disappeared without a sweep")
	}
	equal(t, "sweep", sweepNow(t, reopened), BlobSweepReport{TrashedFiles: 1})
	equal(t, "files", len(blobFiles(t, reopened)), 0)
}

// 转正之后、第二个事务之前崩溃（进程重启）：留下一个没有记录的文件，清扫在宽限期之后删掉它；宽限期之内不动。
func TestImageCrashSafety_AFilePromotedBeforeACrashIsSweptAsAnOrphan(t *testing.T) {
	dir := t.TempDir()
	s := openStoreAt(t, dir)
	mustWrite(t, s, surface(0, "o-1"))
	upload := screen(0)
	stage(t, s, upload)
	// 模拟崩溃：转正之后进程没了——既没有提交，也没有把文件放回去。
	orphan := blob.NewRelativePath("2026-10-19", blob.PNG)
	noError(t, s.images().dir.Promote(upload.ref.SHA256, blob.PNG, orphan, time.Now()))
	noError(t, s.Close())

	reopened := openStoreAt(t, dir)
	equal(t, "within the grace period", sweepNow(t, reopened), BlobSweepReport{RecentFilesSkipped: 1})
	equal(t, "after the grace period", sweepLater(t, reopened), BlobSweepReport{OrphanFiles: 1})
	equal(t, "files", len(blobFiles(t, reopened)), 0)
	equal(t, "state", imageState(t, reopened, "o-1").state, "none")
	// 设备重传之后照常入库。
	expectStored(t, attach(t, reopened, "o-1", upload))
}

// 墓碑日志的重放（从旧快照恢复）也删图像文件：被用户删除的画面不因恢复备份而留在磁盘上。
func TestImageCrashSafety_TombstoneReplayOnOpenRemovesImageFiles(t *testing.T) {
	dir := t.TempDir()
	s := openStoreAt(t, dir)
	add(t, s, 0, "gone", screen(0))
	add(t, s, 100, "kept", screen(1))
	blobs := storedBlobs(t, s)
	snapshot := dir + "/snapshot.sqlite"
	noError(t, s.Backup(ctxBg, snapshot))
	goneFile, err := os.ReadFile(blobFile(s, blobs[0].path))
	noError(t, err)
	erase(t, s, -10, 10, 1000)
	noError(t, s.Close())

	// 恢复：数据库与图像文件回到快照时的样子，墓碑日志是当前的。
	for _, suffix := range []string{"", "-wal", "-shm"} {
		_ = os.Remove(dir + "/" + DatabaseFileName + suffix)
	}
	noError(t, os.Rename(snapshot, dir+"/"+DatabaseFileName))
	noError(t, os.WriteFile(blobFile(s, blobs[0].path), goneFile, 0o600))

	restored := openStoreAt(t, dir)
	equalSlices(t, "blobs", storedBlobs(t, restored), blobs[1:])
	equalSlices(t, "files", blobFiles(t, restored), []string{blobs[1].path})
	equal(t, "trash", trashCount(t, restored), 0)
	expectNoImage(t, readImage(t, restored, owner, "gone"))
	expectUnmasked(t, readImage(t, restored, owner, "kept"))
}

// 已经取消的 ctx：附图什么都不做，上传还在。
func TestImageCrashSafety_ACancelledContextAttachesNothing(t *testing.T) {
	s, pending := imageCrashStore(t)
	before := fingerprint(t, s)
	cancelled, cancel := context.WithCancel(ctxBg)
	cancel()
	if _, err := s.AttachImage(cancelled, "o-4", pending.ref); err == nil {
		t.Fatal("an attach with a cancelled context succeeded")
	}
	equal(t, "unchanged", fingerprint(t, s), before)
	equal(t, "upload kept", s.HasStagedImage(pending.ref.SHA256, pending.ref.ContentType), true)
}

// 并发：附图、按主体读取（含遮挡）、到期清理、用户删除、清扫同时进行。开竞态检测运行。
// 结束之后文件与记录一一对应，没有悬空的引用，清扫没有剩下的事。
func TestImageConcurrency_AttachReadPurgeEraseAndSweepShareTheStoreSafely(t *testing.T) {
	s := openStore(t)
	const n = 24
	uploads := make([]testImage, n)
	for i := 0; i < n; i++ {
		id := fmt.Sprintf("o-%d", i)
		// 三个窗口轮流、四种画面：既有去重命中，也有新图。第二行是 L4（引擎读取时要遮）。
		mustWrite(t, s, surface(float64(i*10), id, inWindow(uint32(i%3)), surfaceApp(fmt.Sprintf("App%d", i%3)), blockLevels(nil, l4, nil)))
		uploads[i] = screen(i % 4)
	}
	var wg sync.WaitGroup
	errs := make(chan error, 256)
	run := func(fn func() error) {
		wg.Add(1)
		go func() {
			defer wg.Done()
			if err := fn(); err != nil {
				errs <- err
			}
		}()
	}
	for i := 0; i < n; i++ {
		run(func() error {
			id := fmt.Sprintf("o-%d", i)
			// 同一份文件会被几条感知数据引用：被别的引用用掉时重新上传，至多试几次。
			for attempt := 0; attempt < 20; attempt++ {
				if _, err := s.StageImage(ctxBg, uploads[i].ref.SHA256, uploads[i].ref.ContentType, uploads[i].data); err != nil {
					return err
				}
				outcome, err := s.AttachImage(ctxBg, id, uploads[i].ref)
				if err != nil {
					return err
				}
				if outcome.Result != ImageNotUploaded {
					return nil
				}
			}
			return fmt.Errorf("%s: the upload was never available", id)
		})
	}
	for r := 0; r < 4; r++ {
		run(func() error {
			principal := owner
			if r%2 == 1 {
				principal = imageEngine
			}
			for i := 0; i < 40; i++ {
				result, err := s.ObservationImage(ctxBg, principal, fmt.Sprintf("o-%d", (i*7+r)%n), ImageReadOptions{})
				if err != nil {
					return err
				}
				// 任何时刻读到的要么是完整的图像，要么是一个如实的"没有"——不会是读不出来的半个文件。
				if result != nil && result.Status == ImageUnavailable && result.Unavailable == ImageUnavailableUnreadable {
					return fmt.Errorf("a concurrent read saw an unreadable file")
				}
				if _, err := s.ObservationFrames(ctxBg, principal, at(0), at(1000), 5); err != nil {
					return err
				}
				if _, err := s.ImageStatistics(ctxBg); err != nil {
					return err
				}
			}
			return nil
		})
	}
	run(func() error {
		for i := 0; i < 5; i++ {
			if _, err := s.PurgeImages(ctxBg, at(float64(i*10))); err != nil {
				return err
			}
			if _, err := s.SweepBlobs(ctxBg, time.Now(), BlobSweepOptions{}); err != nil {
				return err
			}
		}
		return nil
	})
	run(func() error {
		_, err := s.Erase(ctxBg, at(195), at(205), at(1000))
		return err
	})
	wg.Wait()
	close(errs)
	for err := range errs {
		t.Fatalf("concurrent operation failed: %v", err)
	}

	blobs := storedBlobs(t, s)
	equalSlices(t, "files match records", storedOnly(blobFiles(t, s)), blobPaths(blobs))
	equal(t, "dangling references", count(t, s,
		"SELECT COUNT(*) FROM observation WHERE image_blob_id IS NOT NULL AND image_blob_id NOT IN (SELECT id FROM blob)"), 0)
	equal(t, "unreferenced images", count(t, s,
		"SELECT COUNT(*) FROM blob WHERE id NOT IN (SELECT image_blob_id FROM observation WHERE image_blob_id IS NOT NULL)"), 0)
	equal(t, "states without a file", count(t, s,
		"SELECT COUNT(*) FROM observation WHERE (image_state = 'stored') != (image_blob_id IS NOT NULL)"), 0)
	equal(t, "trash", trashCount(t, s), 0)
	equal(t, "erased observation", count(t, s, "SELECT COUNT(*) FROM observation WHERE id = 'o-20'"), 0)
	// 用户删除清空了暂存；之后的清扫没有剩下的事。
	report, err := s.SweepBlobs(ctxBg, time.Now().Add(48*time.Hour), BlobSweepOptions{})
	noError(t, err)
	report.ExpiredUploads = 0 // 删除之后才上传、又被去重掉之前的在途文件
	equal(t, "sweep", report, BlobSweepReport{})
	problems, err := s.IntegrityProblems(ctxBg)
	noError(t, err)
	equal(t, "integrity problems", len(problems), 0)
}
