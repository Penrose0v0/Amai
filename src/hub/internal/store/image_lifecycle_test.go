package store

import (
	"errors"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/blob"
	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// MARK: ImageLifecycleTests（ImageStoreTests.swift）

func trashCount(t *testing.T, s *Store) int {
	t.Helper()
	return count(t, s, "SELECT COUNT(*) FROM blob_trash")
}

// 用户删除：范围内的感知数据的图像，行与文件都消失；范围外的不动。
func TestImageLifecycle_EraseRemovesImageRowsAndFiles(t *testing.T) {
	s := openStore(t)
	add(t, s, 0, "keep", screen(0))
	add(t, s, 100, "gone", screen(1))
	blobs := storedBlobs(t, s)
	equal(t, "blobs", len(blobs), 2)

	erase(t, s, 50, 150, 1000)
	equalSlices(t, "blobs", storedBlobs(t, s), blobs[:1])
	equalSlices(t, "files", blobFiles(t, s), []string{blobs[0].path})
	equal(t, "trash", trashCount(t, s), 0)
	expectNoImage(t, readImage(t, s, owner, "gone"))
	expectUnmasked(t, readImage(t, s, owner, "keep"))
	st := imageStats(t, s)
	equal(t, "images", st.Images, 1)
	equal(t, "observations with image", st.ObservationsWithImage, 1)
	// 清扫没有剩下的事可做。
	equal(t, "sweep", sweepLater(t, s), BlobSweepReport{})
}

// 去重后被范围外的感知数据引用的图像保留；最后一个引用被删除时才消失。
func TestImageLifecycle_ImageSharedWithObservationsOutsideTheRangeSurvives(t *testing.T) {
	s := openStore(t)
	blobID := expectStored(t, add(t, s, 0, "first", screen(0)))
	expectReused(t, add(t, s, 100, "second", screen(0)), blobID)
	stored := firstBlob(t, s)

	erase(t, s, 50, 150, 1000)
	equalSlices(t, "blobs", storedBlobs(t, s), []storedBlob{stored})
	equalSlices(t, "files", blobFiles(t, s), []string{stored.path})
	expectGray(t, expectUnmasked(t, readImage(t, s, owner, "first")), 140, 19, 128)

	erase(t, s, -10, 10, 1000)
	equal(t, "blobs", len(storedBlobs(t, s)), 0)
	equal(t, "files", len(blobFiles(t, s)), 0)
	equal(t, "trash", trashCount(t, s), 0)
}

// 删除前的预览在事务里做完再回滚：图像的行与文件都不受影响，待删清单里也不留东西。
func TestImageLifecycle_ErasePreviewLeavesImagesUntouched(t *testing.T) {
	s := openStore(t)
	add(t, s, 0, "o-1", screen(0))
	blobs := storedBlobs(t, s)
	_, err := s.PreviewErase(ctxBg, owner, at(-10), at(10))
	noError(t, err)
	equalSlices(t, "blobs", storedBlobs(t, s), blobs)
	equalSlices(t, "files", blobFiles(t, s), []string{blobs[0].path})
	equal(t, "trash", trashCount(t, s), 0)
	equal(t, "state", imageState(t, s, "o-1").state, "stored")
}

// 图像保留期限：只删图像。感知数据、文字、检索都不变；仍被期限内的数据引用的图像保留。
func TestImageLifecycle_PurgeImagesOnlyTouchesImages(t *testing.T) {
	s := openStore(t)
	add(t, s, 0, "old", screen(0))
	add(t, s, 10, "old-shared", screen(1))
	if outcome := add(t, s, 100, "new-shared", screen(1)); outcome.Result != ImageReused {
		t.Fatalf("new-shared: %+v", outcome)
	}
	add(t, s, 110, "new", screen(2))
	mustWrite(t, s, surface(20, "old-withheld"))
	_, err := s.MarkImageWithheld(ctxBg, "old-withheld", ImageWithheldMaskingFailed)
	noError(t, err)
	before := storedBlobs(t, s)
	equal(t, "blobs", len(before), 3)
	textBefore := stats(t, s)

	outcome, err := s.PurgeImages(ctxBg, at(50))
	noError(t, err)
	equal(t, "outcome", outcome, ImagePurgeOutcome{Observations: 2, Images: 1, Bytes: int64(before[0].bytes)})

	equalSlices(t, "blobs", storedBlobs(t, s), before[1:])
	equalSlices(t, "files", blobFiles(t, s), blobPaths(before[1:]))
	expectImageUnavailable(t, readImage(t, s, owner, "old"), ImageUnavailableExpired)
	expectImageUnavailable(t, readImage(t, s, owner, "old-shared"), ImageUnavailableExpired)
	expectImageUnavailable(t, readImage(t, s, owner, "old-withheld"), ImageUnavailableWithheld)
	expectUnmasked(t, readImage(t, s, owner, "new-shared"))
	expectUnmasked(t, readImage(t, s, owner, "new"))

	// 文字一点没动。
	after := stats(t, s)
	equal(t, "observations", after.Observations, textBefore.Observations)
	equal(t, "blocks", after.Blocks, textBefore.Blocks)
	equal(t, "contents", after.Contents, textBefore.Contents)
	equal(t, "captures", after.Captures, textBefore.Captures)
	images := imageStats(t, s)
	equal(t, "image stats", images, ImageStatistics{
		Images: 2, ImageBytes: int64(before[1].bytes + before[2].bytes), ObservationsWithImage: 2, WithheldImages: 1, ExpiredImages: 2,
	})
	text, _ := requireObservation(t, s, owner, "old").Text()
	equal(t, "text", text, "第一行\n第二行\n第三行")
	if len(search(t, s, owner, keywords("第二行"))) == 0 {
		t.Fatal("search lost the text")
	}
	equal(t, "tombstones", count(t, s, "SELECT COUNT(*) FROM tombstone"), 0)

	// 已过期的不能再附图，再清一次也没有可做的。
	if got := attach(t, s, "old", screen(0)); got != (ImageAttachOutcome{Result: ImageAlreadyResolved, State: "expired"}) {
		t.Fatalf("attach to an expired image: %+v", got)
	}
	again, err := s.PurgeImages(ctxBg, at(50))
	noError(t, err)
	equal(t, "second purge", again, ImagePurgeOutcome{})
}

// 文本到期删除感知数据时，它的图像一并删除。
func TestImageLifecycle_TextExpiryRemovesTheImagesOfExpiredObservations(t *testing.T) {
	s := openStore(t)
	add(t, s, 0, "old", screen(0))
	add(t, s, 100, "new", screen(1))
	blobs := storedBlobs(t, s)
	outcome, err := s.PurgeObservations(ctxBg, at(50))
	noError(t, err)
	equal(t, "observations", outcome.Report.Observations, 1)
	equalSlices(t, "blobs", storedBlobs(t, s), blobs[1:])
	equalSlices(t, "files", blobFiles(t, s), []string{blobs[1].path})
	equal(t, "trash", trashCount(t, s), 0)
}

// MARK: BlobSweepTests（ImageStoreTests.swift）

var hexOf = func(c string) string { return strings.Repeat(c, 32) }

// 无主文件（转正之后、提交之前崩溃留下的）与写到一半的临时文件被删除；记录在的文件不动。
func TestBlobSweep_OrphansAndStaleTemporaryFilesAreRemoved(t *testing.T) {
	s := openStore(t)
	add(t, s, 0, "o-1", screen(0))
	stored := firstBlob(t, s)
	day := filepath.Join(s.Directory(), "blobs", "2026-10-19")
	orphan := filepath.Join(day, "b-"+hexOf("a")+".heic")
	temporary := filepath.Join(day, "b-"+hexOf("b")+".heic.tmp")
	otherDay := filepath.Join(s.Directory(), "blobs", "2026-01-02", "b-"+hexOf("c")+".heic")
	for _, path := range []string{orphan, temporary, otherDay} {
		writeForeign(t, path, "x")
	}

	// 刚写的文件可能正在等事务提交：不动。
	cautious := sweepNow(t, s)
	equal(t, "cautious", cautious, BlobSweepReport{RecentFilesSkipped: 3})
	if !fileExists(orphan) || !fileExists(temporary) || !fileExists(otherDay) {
		t.Fatal("a recent file was removed")
	}

	report := sweepLater(t, s)
	equal(t, "report", report, BlobSweepReport{OrphanFiles: 2, StaleTemporaryFiles: 1})
	equalSlices(t, "files", blobFiles(t, s), []string{stored.path})
	// 清空了的日期目录被移走，有文件的留着。
	if fileExists(filepath.Dir(otherDay)) || !fileExists(day) {
		t.Fatal("day directories were not tidied as expected")
	}
	expectUnmasked(t, readImage(t, s, owner, "o-1"))
}

// 清扫只碰图像目录里自己格式的文件。目录里别的东西、目录之外的文件、符号链接指向的文件，永远不删。
func TestBlobSweep_NothingOutsideItsOwnFilesIsEverRemoved(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("symlinks")
	}
	s := openStore(t)
	add(t, s, 0, "o-1", screen(0))
	dir := s.Directory()
	blobs := filepath.Join(dir, "blobs")
	day := filepath.Join(blobs, "2026-10-19")
	hex := hexOf("d")
	outside := []string{
		// 图像目录之外。
		filepath.Join(dir, "backups", "b-"+hex+".heic"),
		filepath.Join(dir, "b-"+hex+".heic"),
		filepath.Join(dir, "notes.txt"),
	}
	foreign := []string{
		// 图像目录里、但不是这里写的。
		filepath.Join(blobs, "b-"+hex+".heic"),
		filepath.Join(blobs, "README.txt"),
		filepath.Join(blobs, "not-a-day", "b-"+hex+".heic"),
		filepath.Join(blobs, "2026-10-19x", "b-"+hex+".heic"),
		filepath.Join(day, "photo.heic"),
		filepath.Join(day, "b-"+hex+".txt"),
		filepath.Join(day, "b-"+strings.ToUpper(hex)+".heic"),
		filepath.Join(day, "b-"+hex[1:]+".heic"),
		filepath.Join(day, "b-"+hex+".heic.bak"),
		filepath.Join(day, "x.tmp"),
		// 日期目录里的子目录：不递归。
		filepath.Join(day, "nested", "b-"+hex+".heic"),
		filepath.Join(day, "b-"+hexOf("e")+".heic", "inner.txt"),
	}
	for _, path := range append(append([]string{}, outside...), foreign...) {
		writeForeign(t, path, "keep me")
	}
	// 名字合格、其实是指向目录之外的符号链接：不跟过去，也不删。
	target := filepath.Join(dir, "precious.txt")
	writeForeign(t, target, "precious")
	link := filepath.Join(day, "b-"+hexOf("f")+".heic")
	noError(t, os.Symlink(target, link))
	// 名字像日期的符号链接目录。
	linkedDay := filepath.Join(blobs, "2026-02-03")
	noError(t, os.Symlink(filepath.Join(dir, "backups"), linkedDay))
	database := filepath.Join(dir, DatabaseFileName)

	report := sweepRegardlessOfAge(t, s)
	// blobs 下 5 项（两个文件、两个目录、一个符号链接）+ 日期目录下 9 项（六个文件、两个目录、一个符号链接）。
	equal(t, "report", report, BlobSweepReport{UnrecognizedEntries: 14})
	for _, path := range append(append(append([]string{}, outside...), foreign...), target, database) {
		if !fileExists(path) {
			t.Errorf("%s was removed", filepath.Base(path))
		}
	}
	content, err := os.ReadFile(target)
	noError(t, err)
	equal(t, "target", string(content), "precious")
	for _, l := range []string{link, linkedDay} {
		if _, err := os.Readlink(l); err != nil {
			t.Errorf("symlink %s is gone", filepath.Base(l))
		}
	}
	equal(t, "blobs", len(storedBlobs(t, s)), 1)
	expectUnmasked(t, readImage(t, s, owner, "o-1"))
}

// 图像目录被换成了指向别处的符号链接：不往里写，也不清扫那里的任何东西。
func TestBlobSweep_SymlinkedBlobRootIsNeverWrittenOrSwept(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("symlinks")
	}
	s := openStore(t)
	dir := s.Directory()
	elsewhere := filepath.Join(dir, "elsewhere")
	victimPath := "2026-10-19/b-" + hexOf("a") + ".heic"
	victim := filepath.Join(elsewhere, filepath.FromSlash(victimPath))
	writeForeign(t, victim, "not ours")
	noError(t, os.Symlink(elsewhere, filepath.Join(dir, "blobs")))

	mustWrite(t, s, surface(0, "o-1"))
	// 上传这一步就写不进去。
	upload := screen(0)
	_, err := s.StageImage(ctxBg, upload.ref.SHA256, upload.ref.ContentType, upload.data)
	var ioErr *blob.IOError
	if !errors.As(err, &ioErr) {
		t.Fatalf("staging into a symlinked directory: %v", err)
	}
	outcome, err := s.AttachImage(ctxBg, "o-1", upload.ref)
	noError(t, err)
	equal(t, "attach", outcome.Result, ImageNotUploaded)
	equal(t, "state", imageState(t, s, "o-1").state, "none")
	equal(t, "blobs", len(storedBlobs(t, s)), 0)

	exec(t, s, "INSERT INTO blob_trash (path) VALUES (?)", victimPath)
	report := sweepRegardlessOfAge(t, s)
	// 待删清单里的那一项没有被当成"已经删了"：如实报告没删掉，留着下次再试。
	equal(t, "report", report, BlobSweepReport{FailedRemovals: 1})
	equal(t, "trash", trashCount(t, s), 1)
	entries, err := os.ReadDir(filepath.Dir(victim))
	noError(t, err)
	if !fileExists(victim) || len(entries) != 1 {
		t.Fatal("a file behind the symlinked directory was touched")
	}
	// 用户删除同样如实报告有残留。
	_, err = s.Erase(ctxBg, at(-10), at(10), at(1000))
	expectError(t, err, domain.ErrResidueNotCleared)
	if !fileExists(victim) {
		t.Fatal("a file behind the symlinked directory was removed by an erase")
	}
}

// 记录还在、文件没了：读取如实报告；清扫把引用它的感知数据改成已过期并删除记录。
func TestBlobSweep_MissingFilesAreReportedAndRepaired(t *testing.T) {
	s := openStore(t)
	add(t, s, 0, "o-1", screen(0))
	add(t, s, 10, "o-2", screen(0))
	add(t, s, 20, "o-3", screen(1))
	blobs := storedBlobs(t, s)
	equal(t, "blobs", len(blobs), 2)
	noError(t, os.Remove(blobFile(s, blobs[0].path)))

	expectImageUnavailable(t, readImage(t, s, owner, "o-1"), ImageUnavailableFileMissing)
	expectImageUnavailable(t, readImage(t, s, imageEngine, "o-2"), ImageUnavailableFileMissing)

	report := sweepNow(t, s)
	equal(t, "report", report, BlobSweepReport{MissingFiles: 1, ExpiredObservations: 2})
	equalSlices(t, "blobs", storedBlobs(t, s), blobs[1:])
	equal(t, "trash", trashCount(t, s), 0)
	expectImageUnavailable(t, readImage(t, s, owner, "o-1"), ImageUnavailableExpired)
	expectImageUnavailable(t, readImage(t, s, owner, "o-2"), ImageUnavailableExpired)
	expectUnmasked(t, readImage(t, s, owner, "o-3"))
	// 文字不受影响。
	equal(t, "blocks", len(requireObservation(t, s, owner, "o-1").Blocks), 3)
	equal(t, "second sweep", sweepLater(t, s), BlobSweepReport{})
}

// 文件在、内容坏了：读取如实报告，不崩溃。
func TestBlobSweep_CorruptFilesAreReportedAsUnreadable(t *testing.T) {
	s := openStore(t)
	add(t, s, 0, "o-1", heicScreen(t, 0), blockLevels(nil, l4, nil))
	stored := firstBlob(t, s)
	file := blobFile(s, stored.path)
	original, err := os.ReadFile(file)
	noError(t, err)
	// 完全不是图像。
	noError(t, os.WriteFile(file, []byte("garbage"), 0o600))
	expectImageUnavailable(t, readImage(t, s, owner, "o-1"), ImageUnavailableUnreadable)
	expectImageUnavailable(t, readImage(t, s, imageEngine, "o-1"), ImageUnavailableUnreadable)
	// 是图像，但不是记录的格式。
	noError(t, os.WriteFile(file, screen(0).data, 0o600))
	expectImageUnavailable(t, readImage(t, s, owner, "o-1"), ImageUnavailableUnreadable)
	// 文件头完好、内容被截断：需要解码（遮挡）的读取报告读不出来，不交付任何像素。
	noError(t, os.WriteFile(file, original[:len(original)*2/3], 0o600))
	expectImageUnavailable(t, readImage(t, s, imageEngine, "o-1"), ImageUnavailableUnreadable)
	// 名字合格的位置上是一个目录：按文件不在处理。
	noError(t, os.Remove(file))
	noError(t, os.Mkdir(file, 0o700))
	expectImageUnavailable(t, readImage(t, s, owner, "o-1"), ImageUnavailableFileMissing)
}

// 行已删除、文件还没删时崩溃：待删清单还在，清扫接着删（不必等文件"够旧"）。
// 清单里不合格式的路径（路径穿越、绝对路径、数据库文件）不会被拿去删任何东西。
func TestBlobSweep_TrashListSurvivesACrashAndRejectsForeignPaths(t *testing.T) {
	s := openStore(t)
	add(t, s, 0, "o-1", screen(0))
	stored := firstBlob(t, s)
	file := blobFile(s, stored.path)
	precious := filepath.Join(s.Directory(), "precious.txt")
	writeForeign(t, precious, "precious")
	// 模拟"事务提交了、文件没来得及删"：只做事务那一半。
	exec(t, s, "DELETE FROM capture")
	for _, path := range []string{"../precious.txt", precious, "2026-10-19/../../precious.txt", DatabaseFileName} {
		exec(t, s, "INSERT INTO blob_trash (path) VALUES (?)", path)
	}
	equal(t, "blobs", len(storedBlobs(t, s)), 0)
	equal(t, "trash", trashCount(t, s), 5)
	if !fileExists(file) {
		t.Fatal("the file is already gone")
	}

	report := sweepNow(t, s)
	equal(t, "report", report, BlobSweepReport{TrashedFiles: 5})
	if fileExists(file) {
		t.Fatal("the trashed file is still there")
	}
	if !fileExists(precious) || !fileExists(filepath.Join(s.Directory(), DatabaseFileName)) {
		t.Fatal("a file outside the image directory was removed")
	}
	equal(t, "trash", trashCount(t, s), 0)
	problems, err := s.IntegrityProblems(ctxBg)
	noError(t, err)
	equal(t, "integrity problems", len(problems), 0)
}

// MARK: Host 特有

// 清扫可以周期调用：对一个一致的目录反复清扫什么都不做，进行中的上传与刚转正的文件不受影响。
func TestBlobSweep_IsSafeToRunPeriodically(t *testing.T) {
	s := openStore(t)
	add(t, s, 0, "o-1", screen(0))
	waiting := screen(1)
	stage(t, s, waiting)
	files := blobFiles(t, s)
	for i := 0; i < 3; i++ {
		equal(t, "sweep", sweepLater(t, s), BlobSweepReport{})
	}
	equalSlices(t, "files", blobFiles(t, s), files)
	// 暂存的上传之后照常被引用。
	mustWrite(t, s, surface(10, "o-2"))
	outcome, err := s.AttachImage(ctxBg, "o-2", waiting.ref)
	noError(t, err)
	expectStored(t, outcome)
	equal(t, "sweep", sweepLater(t, s), BlobSweepReport{})
	equal(t, "files", len(blobFiles(t, s)), 2)
}

// 暂存了很久才被引用的图：转正之后、提交之前，清扫不会把它当成放了很久的无主文件删掉。
func TestBlobSweep_AFreshlyPromotedUploadIsNotMistakenForAnOrphan(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, surface(0, "o-1"))
	upload := screen(0)
	stage(t, s, upload)
	staged := blobFile(s, blobFiles(t, s)[0])
	old := time.Now().Add(-12 * time.Hour)
	noError(t, os.Chtimes(staged, old, old))

	// 在两个事务之间（文件已经转正、行还没提交）跑一次清扫。
	var report BlobSweepReport
	var sweepErr error
	s.failpoint = func(point string) error {
		if point == "image.attach.after-promote" {
			report, sweepErr = s.SweepBlobs(ctxBg, time.Now(), BlobSweepOptions{})
		}
		return nil
	}
	outcome, err := s.AttachImage(ctxBg, "o-1", upload.ref)
	s.failpoint = nil
	noError(t, err)
	noError(t, sweepErr)
	expectStored(t, outcome)
	equal(t, "sweep during attach", report, BlobSweepReport{RecentFilesSkipped: 1})
	expectUnmasked(t, readImage(t, s, owner, "o-1"))
	equal(t, "sweep afterwards", sweepLater(t, s), BlobSweepReport{})
}
