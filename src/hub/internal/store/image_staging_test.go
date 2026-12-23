package store

import (
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"hash/crc32"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/blob"
	"github.com/Penrose0v0/Amai/src/hub/internal/blob/blobtest"
	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 已上传、尚未被引用的图像（Hub 特有：图像先于引用它的批次到达）。

func stagedFiles(t *testing.T, s *Store) []string {
	t.Helper()
	var out []string
	for _, f := range blobFiles(t, s) {
		if strings.HasPrefix(f, blob.StagingName+"/") {
			out = append(out, f)
		}
	}
	return out
}

func TestStaging_UploadsWaitUntilABatchReferencesThem(t *testing.T) {
	s := openStore(t)
	upload := heicScreen(t, 0)
	equal(t, "staged before upload", s.HasStagedImage(upload.ref.SHA256, upload.ref.ContentType), false)
	// 批次先到、图像还没传：没有任何改动，传了之后可以再附。
	mustWrite(t, s, surface(0, "o-1"))
	outcome, err := s.AttachImage(ctxBg, "o-1", upload.ref)
	noError(t, err)
	equal(t, "before upload", outcome, ImageAttachOutcome{Result: ImageNotUploaded})
	equal(t, "state", imageState(t, s, "o-1").state, "none")

	staged, err := s.StageImage(ctxBg, upload.ref.SHA256, upload.ref.ContentType, upload.data)
	noError(t, err)
	equal(t, "staged", staged, StagedImage{SHA256: upload.ref.SHA256, ContentType: "image/heic", Width: 400, Height: 300, Bytes: len(upload.data)})
	equal(t, "has staged", s.HasStagedImage(upload.ref.SHA256, upload.ref.ContentType), true)
	// 暂存的文件按内容哈希命名，内容就是上传的字节；数据库里没有它的任何记录。
	equalSlices(t, "files", blobFiles(t, s), []string{"incoming/u-" + upload.ref.SHA256 + ".heic"})
	onDisk, err := os.ReadFile(blobFile(s, blobFiles(t, s)[0]))
	noError(t, err)
	if !bytes.Equal(onDisk, upload.data) {
		t.Fatal("the staged file is not the uploaded bytes")
	}
	equal(t, "blobs", len(storedBlobs(t, s)), 0)
	// 重复上传是幂等的。
	stage(t, s, upload)
	equal(t, "files", len(blobFiles(t, s)), 1)

	// 被引用：转正。暂存里不再有它。
	outcome, err = s.AttachImage(ctxBg, "o-1", upload.ref)
	noError(t, err)
	expectStored(t, outcome)
	equal(t, "has staged", s.HasStagedImage(upload.ref.SHA256, upload.ref.ContentType), false)
	equalSlices(t, "files", blobFiles(t, s), []string{firstBlob(t, s).path})

	// 同一份文件被另一条感知数据引用（另一个面，去重不命中）：上传已经用掉了，要再传一次。
	mustWrite(t, s, surface(10, "o-2", inWindow(5)))
	outcome, err = s.AttachImage(ctxBg, "o-2", upload.ref)
	noError(t, err)
	equal(t, "consumed", outcome.Result, ImageNotUploaded)
	expectStored(t, attach(t, s, "o-2", upload))
	equal(t, "blobs", len(storedBlobs(t, s)), 2)
}

// 上传在入口处校验：哈希、媒体类型、按文件头嗅探的格式、尺寸与字节数的上限。不合格的什么都不留下。
func TestStaging_RejectsUploadsThatAreNotWhatTheyClaim(t *testing.T) {
	s := openStore(t)
	good := screen(0)
	hugeHeader := func() []byte {
		var out bytes.Buffer
		out.WriteString("\x89PNG\r\n\x1a\n")
		ihdr := make([]byte, 13)
		binary.BigEndian.PutUint32(ihdr[0:], 60000)
		binary.BigEndian.PutUint32(ihdr[4:], 60000)
		ihdr[8], ihdr[9] = 8, 2
		chunk := append([]byte("IHDR"), ihdr...)
		_ = binary.Write(&out, binary.BigEndian, uint32(13))
		out.Write(chunk)
		_ = binary.Write(&out, binary.BigEndian, crc32.ChecksumIEEE(chunk))
		return out.Bytes()
	}()
	text := []byte("this is not an image")
	oversized := make([]byte, blob.DefaultLimits().MaxBytes+1)
	cases := []struct {
		name        string
		data        []byte
		sha         string
		contentType string
	}{
		{"hash of other bytes", good.data, screen(1).ref.SHA256, "image/png"},
		{"malformed hash", good.data, "../../../etc/passwd", "image/png"},
		{"uppercase hash", good.data, strings.ToUpper(good.ref.SHA256), "image/png"},
		{"declared as another type", good.data, good.ref.SHA256, "image/jpeg"},
		{"unsupported type", good.data, good.ref.SHA256, "image/webp"},
		{"no type", good.data, good.ref.SHA256, ""},
		{"not an image", text, uploadOf(text, blob.PNG, blobtest.DefaultScreen(0)).ref.SHA256, "image/png"},
		{"absurd dimensions", hugeHeader, uploadOf(hugeHeader, blob.PNG, blobtest.DefaultScreen(0)).ref.SHA256, "image/png"},
		{"too many bytes", oversized, uploadOf(oversized, blob.PNG, blobtest.DefaultScreen(0)).ref.SHA256, "image/png"},
		{"empty", nil, uploadOf(nil, blob.PNG, blobtest.DefaultScreen(0)).ref.SHA256, "image/png"},
	}
	for _, c := range cases {
		_, err := s.StageImage(ctxBg, c.sha, c.contentType, c.data)
		if !errors.Is(err, domain.ErrInvalidWrite) {
			t.Errorf("%s: err = %v, want invalid write", c.name, err)
		}
		equal(t, c.name+": files", len(blobFiles(t, s)), 0)
	}
	// 错误说明里只有种类，没有内容。
	_, err := s.StageImage(ctxBg, uploadOf(text, blob.PNG, blobtest.DefaultScreen(0)).ref.SHA256, "image/png", text)
	if strings.Contains(err.Error(), "not an image") {
		t.Fatalf("the error echoes the upload: %v", err)
	}
	// 已经取消的请求不写。
	cancelled, cancel := context.WithCancel(ctxBg)
	cancel()
	if _, err := s.StageImage(cancelled, good.ref.SHA256, good.ref.ContentType, good.data); err == nil {
		t.Fatal("a cancelled upload was staged")
	}
	equal(t, "files", len(blobFiles(t, s)), 0)
}

// 没用上的上传不留着：去重命中、感知数据不存在、落在墓碑里、图像已有结论。
func TestStaging_UnusedUploadsAreRemovedAtOnce(t *testing.T) {
	s := openStore(t)
	blobID := expectStored(t, add(t, s, 0, "o-1", screen(0)))
	expectReused(t, add(t, s, 10, "o-2", jpegScreen(0)), blobID)
	equal(t, "after reuse", len(stagedFiles(t, s)), 0)
	equal(t, "missing observation", attach(t, s, "missing", screen(1)).Result, ImageObservationMissing)
	equal(t, "after missing", len(stagedFiles(t, s)), 0)
	equal(t, "already resolved", attach(t, s, "o-1", screen(2)).Result, ImageAlreadyResolved)
	equal(t, "after resolved", len(stagedFiles(t, s)), 0)
	mustWrite(t, s, surface(100, "o-3"))
	exec(t, s, "INSERT INTO tombstone (start_time, end_time, created_at) VALUES (?, ?, ?)", toUnix(at(90)), toUnix(at(110)), toUnix(at(200)))
	equal(t, "tombstoned", attach(t, s, "o-3", screen(3)).Result, ImageTombstoned)
	equal(t, "after tombstone", len(stagedFiles(t, s)), 0)

	// 批次被墓碑丢弃时，摄入层明确丢掉它引用的上传。
	upload := screen(4)
	stage(t, s, upload)
	noError(t, s.DiscardStagedImage(upload.ref.SHA256, upload.ref.ContentType))
	noError(t, s.DiscardStagedImage(upload.ref.SHA256, upload.ref.ContentType))
	noError(t, s.DiscardStagedImage("not-a-hash", "image/png"))
	equal(t, "after discard", len(stagedFiles(t, s)), 0)
	equal(t, "files", len(blobFiles(t, s)), 1)
}

// 超时没有被引用的上传由清扫删除；期限从最近一次上传算起。
func TestStaging_UnreferencedUploadsExpire(t *testing.T) {
	s := openStore(t)
	old, fresh := screen(0), screen(1)
	stage(t, s, old)
	stage(t, s, fresh)
	root := filepath.Join(s.Directory(), blob.DirectoryName)
	oldFile := filepath.Join(root, blob.StagingName, "u-"+old.ref.SHA256+".png")
	yesterday := time.Now().Add(-25 * time.Hour)
	noError(t, os.Chtimes(oldFile, yesterday, yesterday))
	// 上传到一半留下的临时文件。
	halfWritten := filepath.Join(root, blob.StagingName, "u-"+fresh.ref.SHA256+".png.0123456789abcdef.tmp")
	writeForeign(t, halfWritten, "half")
	noError(t, os.Chtimes(halfWritten, yesterday, yesterday))

	report := sweepNow(t, s)
	equal(t, "report", report, BlobSweepReport{ExpiredUploads: 1, StaleTemporaryFiles: 1})
	equalSlices(t, "staged", stagedFiles(t, s), []string{"incoming/u-" + fresh.ref.SHA256 + ".png"})
	// 过期的那张之后被引用：没有上传。
	mustWrite(t, s, surface(0, "o-1"))
	outcome, err := s.AttachImage(ctxBg, "o-1", old.ref)
	noError(t, err)
	equal(t, "expired upload", outcome.Result, ImageNotUploaded)
	// 再传一次，期限重新开始。
	stage(t, s, old)
	equal(t, "sweep", sweepNow(t, s), BlobSweepReport{})
	equal(t, "staged", len(stagedFiles(t, s)), 2)
	// 期限可以调；暂存目录本身不会被当成空的日期目录移走。
	report, err = s.SweepBlobs(ctxBg, time.Now().Add(time.Hour), BlobSweepOptions{StagedMaxAge: 30 * time.Minute})
	noError(t, err)
	equal(t, "short limit", report, BlobSweepReport{ExpiredUploads: 2})
	if !fileExists(filepath.Join(root, blob.StagingName)) {
		t.Fatal("the staging directory was removed")
	}
}

// 用户删除之后暂存清空：暂存的图像不带时间，可能正是被删除的那段时间的画面（引用它的批次会被墓碑丢弃，或根本不再发来）。
func TestStaging_AnEraseClearsEveryUnreferencedUpload(t *testing.T) {
	s := openStore(t)
	add(t, s, 0, "kept", screen(0))
	inFlight := heicScreen(t, 1)
	stage(t, s, inFlight)
	stage(t, s, screen(2))
	equal(t, "staged", len(stagedFiles(t, s)), 2)

	erase(t, s, 500, 600, 1000)
	equal(t, "staged after erase", len(stagedFiles(t, s)), 0)
	equalSlices(t, "files", blobFiles(t, s), []string{firstBlob(t, s).path})
	// 与删除无关的在途上传：设备重新上传之后照常入库。
	mustWrite(t, s, surface(10, "later"))
	outcome, err := s.AttachImage(ctxBg, "later", inFlight.ref)
	noError(t, err)
	equal(t, "in flight", outcome.Result, ImageNotUploaded)
	expectStored(t, attach(t, s, "later", inFlight))

	// 到期清理不是用户删除：不动暂存。
	stage(t, s, screen(3))
	_, err = s.PurgeObservations(ctxBg, at(-100))
	noError(t, err)
	_, err = s.PurgeImages(ctxBg, at(-100))
	noError(t, err)
	equal(t, "staged after expiry", len(stagedFiles(t, s)), 1)
}

// 暂存的文件在磁盘上被改坏了：转正之前核对哈希，不把它存下来。
func TestStaging_ADamagedUploadIsNeverPromoted(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, surface(0, "o-1"))
	upload := screen(0)
	stage(t, s, upload)
	noError(t, os.WriteFile(blobFile(s, stagedFiles(t, s)[0]), screen(1).data, 0o600))
	outcome, err := s.AttachImage(ctxBg, "o-1", upload.ref)
	noError(t, err)
	equal(t, "damaged", outcome.Result, ImageNotUploaded)
	equal(t, "state", imageState(t, s, "o-1").state, "none")
	equal(t, "files", len(blobFiles(t, s)), 0)
	expectStored(t, attach(t, s, "o-1", upload))
}

// 用户删除会清空暂存；与它同时进行的上传要么已经到达（随之清掉），要么在之后到达，不会因为临时文件被清掉而失败。
func TestStaging_AnUploadInProgressSurvivesTheEraseCleanup(t *testing.T) {
	s := openStore(t)
	done := make(chan struct{})
	var cleaner sync.WaitGroup
	cleaner.Add(1)
	go func() {
		defer cleaner.Done()
		for {
			select {
			case <-done:
				return
			default:
				if failed, err := s.images().removeUnreferencedUploads(ctxBg); err != nil || failed != 0 {
					t.Errorf("cleanup: %d left, %v", failed, err)
					return
				}
			}
		}
	}()
	var uploads sync.WaitGroup
	for i := range 4 {
		uploads.Add(1)
		go func() {
			defer uploads.Done()
			image := screen(i)
			for range 100 {
				if _, err := s.StageImage(ctxBg, image.ref.SHA256, image.ref.ContentType, image.data); err != nil {
					t.Errorf("upload during the cleanup: %v", err)
					return
				}
			}
		}()
	}
	uploads.Wait()
	close(done)
	cleaner.Wait()
	_, err := s.images().removeUnreferencedUploads(ctxBg)
	noError(t, err)
	listing := s.images().dir.Scan()
	equal(t, "left in staging", len(listing.Staged)+len(listing.Temporaries), 0)
}
