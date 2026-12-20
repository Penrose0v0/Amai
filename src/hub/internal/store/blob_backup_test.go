package store

import (
	"bytes"
	"errors"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/blob"
	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 备份对图像文件的支持（docs/host-client-architecture.md §11.4）：快照引用的文件在备份完成之前不会被删。

func snapshotFiles(t *testing.T, s *Store, snapshot string) []SnapshotImageFile {
	t.Helper()
	files, err := s.SnapshotImageFiles(ctxBg, snapshot)
	noError(t, err)
	return files
}

// 备份进行中发生图像删除（用户删除、图像到期、清扫）：快照引用的文件在备份完成之前仍然存在，内容不变；
// 备份结束之后积下的删除才执行。把快照与复制出来的文件放在一起，就是一个自洽的数据库。
func TestBackup_ImagesReferencedByTheSnapshotSurviveDeletionsUntilTheBackupCompletes(t *testing.T) {
	s := openStore(t)
	add(t, s, 0, "erased", screen(0))
	add(t, s, 100, "expired", heicScreen(t, 1))
	add(t, s, 200, "kept", screen(2))
	blobs := storedBlobs(t, s)
	contents := map[string][]byte{}
	for _, b := range blobs {
		data, err := os.ReadFile(blobFile(s, b.path))
		noError(t, err)
		contents[b.path] = data
	}

	// 1. 暂停处理待删清单；2. 生成快照；3. 列出快照引用的文件。
	pause := s.PauseImageFileRemoval()
	backupDir := t.TempDir()
	snapshot := filepath.Join(backupDir, DatabaseFileName)
	noError(t, s.Backup(ctxBg, snapshot))
	files := snapshotFiles(t, s, snapshot)
	equal(t, "snapshot files", len(files), 3)
	for i, f := range files {
		equal(t, "path", f.Path, blobs[i].path)
		equal(t, "bytes", f.Bytes, int64(blobs[i].bytes))
		equal(t, "format", f.Format, blobs[i].format)
	}
	equal(t, "image directory", s.ImageDirectory(), filepath.Join(s.Directory(), blob.DirectoryName))

	// 备份进行中：用户删除一段时间、图像保留期到期、清扫（不管文件多新）、一张新图入库。
	_, err := s.Erase(ctxBg, at(-10), at(10), at(1000))
	// 文件确实还在磁盘上：删除如实报告"还有残留"，要到备份结束才算完成。
	expectError(t, err, domain.ErrResidueNotCleared)
	purged, err := s.PurgeImages(ctxBg, at(150))
	noError(t, err)
	equal(t, "purge", purged, ImagePurgeOutcome{Observations: 1, Images: 1, Bytes: int64(blobs[1].bytes), FilesNotRemoved: 2})
	report := sweepRegardlessOfAge(t, s)
	equal(t, "sweep during backup", report, BlobSweepReport{FailedRemovals: 2, RemovalPaused: true})
	add(t, s, 300, "new", screen(3))

	// 数据库里那两张图已经没有了……
	equal(t, "live blobs", len(storedBlobs(t, s)), 2)
	equal(t, "trash", trashCount(t, s), 2)
	expectNoImage(t, readImage(t, s, owner, "erased"))
	expectImageUnavailable(t, readImage(t, s, owner, "expired"), ImageUnavailableExpired)
	// ……快照引用的每个文件都还在，内容没变。4. 复制。
	for _, f := range files {
		data, err := os.ReadFile(filepath.Join(s.ImageDirectory(), filepath.FromSlash(f.Path)))
		if err != nil {
			t.Fatalf("a file referenced by the snapshot is gone during the backup: %v", err)
		}
		if !bytes.Equal(data, contents[f.Path]) {
			t.Fatal("a file referenced by the snapshot changed during the backup")
		}
		target := filepath.Join(backupDir, blob.DirectoryName, filepath.FromSlash(f.Path))
		noError(t, os.MkdirAll(filepath.Dir(target), 0o700))
		noError(t, os.WriteFile(target, data, 0o600))
	}

	// 5. 备份结束：积下的删除立刻执行。
	notRemoved, err := pause.Resume(ctxBg)
	noError(t, err)
	equal(t, "not removed", notRemoved, 0)
	equal(t, "trash", trashCount(t, s), 0)
	equalSlices(t, "files after the backup", blobFiles(t, s), blobPaths(storedBlobs(t, s)))
	for _, gone := range blobs[:2] {
		if fileExists(blobFile(s, gone.path)) {
			t.Fatalf("%s was not removed after the backup", gone.path)
		}
	}
	// 多调一次 Resume 不会把别人的暂停解开，也不会重复计数。
	notRemoved, err = pause.Resume(ctxBg)
	noError(t, err)
	equal(t, "second resume", notRemoved, 0)
	equal(t, "sweep after the backup", sweepLater(t, s), BlobSweepReport{})

	// 快照加复制出来的文件是一个自洽的数据库：三张图都读得出来，没有缺文件的记录，也没有多余的文件。
	restored := openStoreAt(t, backupDir)
	for _, id := range []string{"erased", "expired", "kept"} {
		expectUnmasked(t, readImage(t, restored, owner, id))
	}
	expectNoImage(t, readImage(t, restored, owner, "new"))
	equal(t, "restored sweep", sweepLater(t, restored), BlobSweepReport{})
	equalSlices(t, "restored files", blobFiles(t, restored), blobPaths(blobs))
}

// 多个备份同时进行：全部结束才恢复删除。
func TestBackup_NestedPausesResumeOnlyWhenAllAreDone(t *testing.T) {
	s := openStore(t)
	add(t, s, 0, "o-1", screen(0))
	stored := firstBlob(t, s)
	first, second := s.PauseImageFileRemoval(), s.PauseImageFileRemoval()
	purged, err := s.PurgeImages(ctxBg, at(50))
	noError(t, err)
	equal(t, "files not removed", purged.FilesNotRemoved, 1)
	notRemoved, err := first.Resume(ctxBg)
	noError(t, err)
	equal(t, "after the first resume", notRemoved, 0)
	if !fileExists(blobFile(s, stored.path)) {
		t.Fatal("the file was removed while a backup was still running")
	}
	// 暂停期间到期清理（PurgeObservations）同样不删文件。
	_, err = s.PurgeObservations(ctxBg, at(50))
	noError(t, err)
	if !fileExists(blobFile(s, stored.path)) {
		t.Fatal("the file was removed while a backup was still running")
	}
	_, err = second.Resume(ctxBg)
	noError(t, err)
	equal(t, "files", len(blobFiles(t, s)), 0)
	equal(t, "trash", trashCount(t, s), 0)
}

// 暂停与正在进行的清单处理互斥：PauseImageFileRemoval 返回之后，没有任何删除还在进行。
func TestBackup_PauseWaitsForARemovalInProgress(t *testing.T) {
	s := openStore(t)
	add(t, s, 0, "o-1", screen(0))
	stored := firstBlob(t, s)
	inRemoval, release := make(chan struct{}), make(chan struct{})
	s.failpoint = func(point string) error {
		if point == "image.trash.after-unlink" {
			close(inRemoval)
			<-release
		}
		return nil
	}
	purgeDone := make(chan error, 1)
	go func() {
		_, err := s.PurgeImages(ctxBg, at(50))
		purgeDone <- err
	}()
	<-inRemoval
	paused := make(chan *ImageRemovalPause, 1)
	go func() { paused <- s.PauseImageFileRemoval() }()
	select {
	case <-paused:
		t.Fatal("the pause returned while a removal was still in progress")
	case <-time.After(50 * time.Millisecond):
	}
	close(release)
	noError(t, <-purgeDone)
	pause := <-paused
	s.failpoint = nil
	// 那次删除在暂停之前已经做完：它删掉的文件不在此后的任何快照里。
	if fileExists(blobFile(s, stored.path)) {
		t.Fatal("the removal that was in progress did not finish")
	}
	snapshot := filepath.Join(t.TempDir(), "snapshot.sqlite")
	noError(t, s.Backup(ctxBg, snapshot))
	equal(t, "snapshot files", len(snapshotFiles(t, s, snapshot)), 0)
	_, err := pause.Resume(ctxBg)
	noError(t, err)
}

// 列快照的文件不改动快照，也不拿不合格式的路径当文件；读不了的快照报错。
func TestBackup_SnapshotListingIsReadOnlyAndRefusesForeignPaths(t *testing.T) {
	s := openStore(t)
	add(t, s, 0, "o-1", screen(0))
	stored := firstBlob(t, s)
	dir := t.TempDir()
	snapshot := filepath.Join(dir, "snapshot.sqlite")
	noError(t, s.Backup(ctxBg, snapshot))
	before, err := os.ReadFile(snapshot)
	noError(t, err)
	equal(t, "files", len(snapshotFiles(t, s, snapshot)), 1)
	after, err := os.ReadFile(snapshot)
	noError(t, err)
	if !bytes.Equal(before, after) {
		t.Fatal("listing modified the snapshot")
	}
	entries, err := os.ReadDir(dir)
	noError(t, err)
	equal(t, "files next to the snapshot", len(entries), 1)

	// 快照里有一行写坏了的路径：不列出它，并且让调用方知道。
	exec(t, s, "INSERT INTO blob (hash, path, bytes, width, height, format, redaction_state, redaction_version, first_seen) "+
		"VALUES (x'', '../amai.sqlite', 1, 1, 1, 'heic', 'none_needed', 1, 0)")
	damaged := filepath.Join(dir, "damaged.sqlite")
	noError(t, s.Backup(ctxBg, damaged))
	files, err := s.SnapshotImageFiles(ctxBg, damaged)
	if !errors.Is(err, ErrMalformedImagePaths) {
		t.Fatalf("malformed path: %v", err)
	}
	equal(t, "files", len(files), 1)
	equal(t, "path", files[0].Path, stored.path)

	noError(t, os.WriteFile(filepath.Join(dir, "garbage.sqlite"), bytes.Repeat([]byte{0x5A}, 8192), 0o600))
	for _, name := range []string{"garbage.sqlite", "missing.sqlite"} {
		if _, err := s.SnapshotImageFiles(ctxBg, filepath.Join(dir, name)); !errors.Is(err, domain.ErrUnusable) {
			t.Errorf("%s: %v", name, err)
		}
	}
	if fileExists(filepath.Join(dir, "missing.sqlite")) {
		t.Fatal("listing created the snapshot it could not find")
	}
}
