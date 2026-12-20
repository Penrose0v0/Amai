package store

import (
	"bytes"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"testing"

	"github.com/Penrose0v0/Amai/src/hub/internal/blob"
	"github.com/Penrose0v0/Amai/src/hub/internal/blob/blobtest"
	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// MARK: ImageWriteTests（ImageStoreTests.swift）

func TestImageWrite_StoredImageReadsBackForTheOwner(t *testing.T) {
	s := openStore(t)
	upload := heicScreen(t, 0)
	outcome := add(t, s, 0, "o-1", upload)
	stored := firstBlob(t, s)
	if outcome != (ImageAttachOutcome{Result: ImageStored, BlobID: stored.id, Bytes: stored.bytes}) {
		t.Fatalf("outcome = %+v", outcome)
	}
	equal(t, "redaction state", stored.state, "none_needed")
	equal(t, "redaction version", stored.version, 1)
	equal(t, "format", stored.format, "heic")
	equal(t, "width", stored.width, 400)
	equal(t, "height", stored.height, 300)
	// 文件在 blobs/<UTC 日期>/ 下，名字是自己的格式；暂存里的那份已经转正，不再留着。
	equalSlices(t, "files", blobFiles(t, s), []string{stored.path})
	if !strings.HasPrefix(stored.path, "2026-10-19/b-") || !strings.HasSuffix(stored.path, ".heic") || !blob.IsValidRelativePath(stored.path) {
		t.Fatalf("path = %q", stored.path)
	}
	// 入库不转码：落盘的就是设备上传的字节。文件名是随机的，不含内容哈希。
	onDisk, err := os.ReadFile(blobFile(s, stored.path))
	noError(t, err)
	if !bytes.Equal(onDisk, upload.data) || len(onDisk) != stored.bytes {
		t.Fatal("the stored file is not the uploaded bytes")
	}
	if strings.Contains(stored.path, upload.ref.SHA256[:16]) {
		t.Fatal("the file name carries the content hash")
	}

	state := imageState(t, s, "o-1")
	equal(t, "image state", state.state, "stored")
	equal(t, "image blob", state.blob.Int64, stored.id)

	result := readImage(t, s, owner, "o-1")
	img := expectUnmasked(t, result)
	if result.Width != 400 || result.Height != 300 || result.Format != blob.HEIC || result.ContentType() != "image/heic" {
		t.Fatalf("delivered %s %dx%d", result.Format, result.Width, result.Height)
	}
	// 没有遮挡也没有缩小：交付的就是落盘的字节。
	if !bytes.Equal(result.Data, upload.data) {
		t.Fatal("the unmasked image is not the stored file")
	}
	expectGray(t, img, 140, 19, 128)
	expectGray(t, img, 300, 150, 255)

	st := imageStats(t, s)
	equal(t, "images", st.Images, 1)
	equal(t, "image bytes", st.ImageBytes, int64(stored.bytes))
	equal(t, "observations with image", st.ObservationsWithImage, 1)
	equal(t, "withheld images", st.WithheldImages, 0)
}

func TestImageWrite_FilesAndDirectoriesArePrivate(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("POSIX permissions")
	}
	s := openStore(t)
	// 先只上传：暂存的文件与目录同样是私有的。
	upload := screen(0)
	stage(t, s, upload)
	root := filepath.Join(s.Directory(), blob.DirectoryName)
	perm := func(path string) os.FileMode {
		info, err := os.Lstat(path)
		noError(t, err)
		return info.Mode().Perm()
	}
	equal(t, "staging directory", perm(filepath.Join(root, blob.StagingName)), os.FileMode(0o700))
	equal(t, "staged file", perm(blobFile(s, blobFiles(t, s)[0])), os.FileMode(0o600))

	add(t, s, 0, "o-1", upload)
	stored := firstBlob(t, s)
	equal(t, "root", perm(root), os.FileMode(0o700))
	equal(t, "day directory", perm(filepath.Join(root, "2026-10-19")), os.FileMode(0o700))
	equal(t, "file", perm(blobFile(s, stored.path)), os.FileMode(0o600))
}

// 同屏去重：同一个面上与上一张已存的图像逐像素相同时复用它，不留文件。
func TestImageWrite_UnchangedScreenReusesTheStoredImage(t *testing.T) {
	s := openStore(t)
	blobID := expectStored(t, add(t, s, 0, "o-1", screen(0)))
	// 独立编码的同一幅画面（一次 JPEG、一次 HEIC）：文件字节不同，像素摘要相同。
	expectReused(t, add(t, s, 10, "o-2", jpegScreen(0)), blobID)
	expectReused(t, add(t, s, 20, "o-3", heicScreen(t, 0)), blobID)
	equal(t, "blobs", len(storedBlobs(t, s)), 1)
	// 没用上的上传不留在暂存里。
	equal(t, "files", len(blobFiles(t, s)), 1)
	equal(t, "observations with image", imageStats(t, s).ObservationsWithImage, 3)
	expectGray(t, expectUnmasked(t, readImage(t, s, owner, "o-3")), 140, 19, 128)

	// 画面变了：新的一张。
	changed := expectStored(t, add(t, s, 30, "o-4", screen(1)))
	if changed == blobID {
		t.Fatal("a changed screen reused the old image")
	}
	// 比的是"上一张"：变回去之后与更早的那张相同也另存一张。
	expectStored(t, add(t, s, 40, "o-5", screen(0)))
	equal(t, "blobs", len(storedBlobs(t, s)), 3)
	equal(t, "files", len(blobFiles(t, s)), 3)
}

// 去重以面为界：另一块显示器、另一个窗口上逐像素相同的画面各存各的。
func TestImageWrite_DifferentSurfacesDoNotShareImages(t *testing.T) {
	s := openStore(t)
	expectStored(t, add(t, s, 0, "d1", screen(0)))
	expectStored(t, add(t, s, 10, "d2", screen(0), onDisplay(2)))
	window7 := expectStored(t, add(t, s, 20, "w7", screen(0), inWindow(7)))
	expectStored(t, add(t, s, 30, "w8", screen(0), inWindow(8)))
	// 同一个窗口再来一次：复用。
	expectReused(t, add(t, s, 40, "w7b", screen(0), inWindow(7)), window7)
	equal(t, "blobs", len(storedBlobs(t, s)), 4)
	equal(t, "files", len(blobFiles(t, s)), 4)
}

// 去重的键里有设备（迁移 0002）：两台设备的 display_id 相同（都是主屏）时不互相当作"同一个面"。
func TestImageWrite_DifferentDevicesDoNotShareImages(t *testing.T) {
	s := openStore(t)
	registerPhone(t, s)
	phone := func(seq int64) surfaceOption {
		return fromDevice(StreamRef{DeviceID: "phone", StreamID: "s1", Seq: seq})
	}
	local := expectStored(t, add(t, s, 0, "local-1", screen(0)))
	onPhone := expectStored(t, add(t, s, 10, "phone-1", screen(0), phone(1)))
	if onPhone == local {
		t.Fatal("another device reused the image")
	}
	expectReused(t, add(t, s, 20, "phone-2", screen(0), phone(2)), onPhone)
	expectReused(t, add(t, s, 30, "local-2", screen(0)), local)
	equal(t, "blobs", len(storedBlobs(t, s)), 2)
	equal(t, "files", len(blobFiles(t, s)), 2)
}

// storedHashIsOfTheRedactedPixels：Host 不解码也不算像素哈希——存下来的就是设备给的像素摘要（对已脱敏的像素计算）。
// 没有给摘要的图像不参与去重。
func TestImageWrite_StoredHashIsTheDevicePixelDigest(t *testing.T) {
	s := openStore(t)
	upload := screen(0)
	add(t, s, 0, "o-1", upload)
	equal(t, "hash", firstBlob(t, s).hash, fmt.Sprintf("%x", upload.ref.PixelDigest))

	// 同一幅画面、没有摘要：另存一张；它自己也不会被之后的图复用。
	without := jpegScreen(0)
	without.ref.PixelDigest = nil
	expectStored(t, add(t, s, 10, "o-2", without))
	expectStored(t, add(t, s, 20, "o-3", without))
	equal(t, "blobs", len(storedBlobs(t, s)), 3)
	equal(t, "empty digest", storedBlobs(t, s)[1].hash, "")
	// 有摘要的那张与"上一张"（没有摘要的）不同：另存。
	expectStored(t, add(t, s, 30, "o-4", screen(0)))
}

// 去重命中时，新图像的规则版本更高，说明按新规则处理的结果与已存的相同：已存的那张算作新版本。
func TestImageWrite_ReuseCarriesTheNewerRedactionVersion(t *testing.T) {
	s := openStore(t)
	blobID := expectStored(t, add(t, s, 0, "o-1", screen(0)))
	expectReused(t, add(t, s, 10, "o-2", screen(0).version(3)), blobID)
	equal(t, "version", firstBlob(t, s).version, 3)
	// 更旧的版本不会把它改回去。
	expectReused(t, add(t, s, 20, "o-3", screen(0).version(2)), blobID)
	equal(t, "version", firstBlob(t, s).version, 3)
}

// 脱敏失败：只记状态与原因，不产生任何文件。
func TestImageWrite_WithheldImagesLeaveNoFile(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, surface(0, "o-1"))
	marked, err := s.MarkImageWithheld(ctxBg, "o-1", ImageWithheldUnlocatedSecret)
	noError(t, err)
	equal(t, "marked", marked, true)
	state := imageState(t, s, "o-1")
	equal(t, "state", state.state, "withheld")
	equal(t, "reason", state.reason.String, "unlocated_secret")
	equal(t, "blob", state.blob.Valid, false)
	equal(t, "files", len(blobFiles(t, s)), 0)
	equal(t, "blobs", len(storedBlobs(t, s)), 0)
	equal(t, "withheld", imageStats(t, s).WithheldImages, 1)
	// 原因只告诉用户本人（不变式 24）。
	expectImageUnavailable(t, readImage(t, s, owner, "o-1"), ImageUnavailableWithheld)
	expectImageUnavailable(t, readImage(t, s, imageEngine, "o-1"), ImageUnavailableNone)
	// 已有结论：之后不能再附图，也不会被第二次标记改写。
	outcome := attach(t, s, "o-1", screen(0))
	if outcome != (ImageAttachOutcome{Result: ImageAlreadyResolved, State: "withheld"}) {
		t.Fatalf("outcome = %+v", outcome)
	}
	for _, id := range []string{"o-1", "missing"} {
		marked, err := s.MarkImageWithheld(ctxBg, id, ImageWithheldMaskingFailed)
		noError(t, err)
		equal(t, "marked again", marked, false)
	}
	equal(t, "reason kept", imageState(t, s, "o-1").reason.String, "unlocated_secret")
	equal(t, "files", len(blobFiles(t, s)), 0)
	// 原因只接受枚举里的值：这一列不能夹带内容。
	mustWrite(t, s, surface(10, "o-2"))
	_, err = s.MarkImageWithheld(ctxBg, "o-2", ImageWithheldReason("the password was hunter2"))
	expectError(t, err, domain.ErrInvalidWrite)
	equal(t, "state", imageState(t, s, "o-2").state, "none")
}

func TestImageWrite_AttachingTwiceChangesNothing(t *testing.T) {
	s := openStore(t)
	add(t, s, 0, "o-1", screen(0))
	outcome := attach(t, s, "o-1", screen(2))
	if outcome != (ImageAttachOutcome{Result: ImageAlreadyResolved, State: "stored"}) {
		t.Fatalf("outcome = %+v", outcome)
	}
	equal(t, "blobs", len(storedBlobs(t, s)), 1)
	equal(t, "files", len(blobFiles(t, s)), 1)
}

// 墓碑：落在用户已删除的时间段内的感知数据不附图；感知数据已不存在时同样不写。两种情况都不留文件。
func TestImageWrite_NothingIsWrittenInsideErasedRangesOrForMissingObservations(t *testing.T) {
	s := openStore(t)
	equal(t, "never written", attach(t, s, "never-written", screen(0)).Result, ImageObservationMissing)

	// 写入之后、附图之前，用户删除了这段时间。
	mustWrite(t, s, surface(0, "o-1"))
	erase(t, s, -5, 5, 1000)
	equal(t, "erased", attach(t, s, "o-1", screen(0)).Result, ImageObservationMissing)

	// 墓碑覆盖、但行还在（正常流程里不会出现，这里直接造出来）：以墓碑为准。
	mustWrite(t, s, surface(100, "o-2"))
	exec(t, s, "INSERT INTO tombstone (start_time, end_time, created_at) VALUES (?, ?, ?)", toUnix(at(90)), toUnix(at(110)), toUnix(at(200)))
	equal(t, "tombstoned", attach(t, s, "o-2", screen(0)).Result, ImageTombstoned)
	equal(t, "state", imageState(t, s, "o-2").state, "none")

	equal(t, "files", len(blobFiles(t, s)), 0)
	equal(t, "blobs", len(storedBlobs(t, s)), 0)
}

// 并发附图：不管谁先提交，每条感知数据都有图，文件与记录一一对应——两个事务之间情况变了而多出来的文件不会留下。
func TestImageWrite_ConcurrentAttachesLeaveNoStrayFiles(t *testing.T) {
	s := openStore(t)
	const n = 8
	uploads := make([]testImage, n)
	for i := 0; i < n; i++ {
		mustWrite(t, s, surface(float64(i), fmt.Sprintf("o-%d", i)))
		// 每条各传各的文件（JPEG 质量不同，字节不同）；画面只有两种，像素摘要也就只有两种。
		pixels := blobtest.DefaultScreen(i % 2)
		uploads[i] = uploadOf(blobtest.JPEG(pixels, 80+i), blob.JPEG, pixels)
		stage(t, s, uploads[i])
	}
	var wg sync.WaitGroup
	errs := make(chan error, n)
	for i := 0; i < n; i++ {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			outcome, err := s.AttachImage(ctxBg, fmt.Sprintf("o-%d", i), uploads[i].ref)
			if err == nil && outcome.Result != ImageStored && outcome.Result != ImageReused {
				err = fmt.Errorf("o-%d: outcome %+v", i, outcome)
			}
			errs <- err
		}(i)
	}
	wg.Wait()
	close(errs)
	for err := range errs {
		noError(t, err)
	}
	blobs := storedBlobs(t, s)
	if len(blobs) < 2 || len(blobs) > n {
		t.Fatalf("%d stored images", len(blobs))
	}
	equalSlices(t, "files match records", blobFiles(t, s), blobPaths(blobs))
	equal(t, "observations with image", imageStats(t, s).ObservationsWithImage, n)
	for i := 0; i < n; i++ {
		expectUnmasked(t, readImage(t, s, owner, fmt.Sprintf("o-%d", i)))
	}
	equal(t, "sweep has nothing to do", sweepLater(t, s), BlobSweepReport{})
}

// upgradingFromTheDerivedSchemaAddsImageSupport：Host 没有"迁移到中间版本"的入口；对应的情形是接管 Swift 时代的数据库——
// 已有的感知数据没有图像，之后可以正常附图。
func TestImageWrite_ASwiftEraDatabaseAcceptsImagesAfterTakeover(t *testing.T) {
	s := openStoreAt(t, fixtureDir(t, "grdb-attribution-window"))
	var id string
	noError(t, s.readDB.QueryRowContext(ctxBg, "SELECT id FROM observation ORDER BY wall_time, id LIMIT 1").Scan(&id))
	equal(t, "state", imageState(t, s, id).state, "none")
	expectImageUnavailable(t, readImage(t, s, owner, id), ImageUnavailableNone)
	before := requireObservation(t, s, owner, id)
	expectStored(t, attach(t, s, id, heicScreen(t, 0)))
	expectUnmasked(t, readImage(t, s, owner, id))
	problems, err := s.IntegrityProblems(ctxBg)
	noError(t, err)
	equal(t, "integrity problems", len(problems), 0)
	after := requireObservation(t, s, owner, id)
	equalSlices(t, "text unchanged", blockTexts(after.Blocks), blockTexts(before.Blocks))
}

// MARK: Host 特有：声明与上传

// 不变式 28 在 Host 上的形式：只接受声明了永久脱敏的版本与状态的图像。
func TestImageWrite_OnlyImagesDeclaredAsRedactedAreAccepted(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, surface(0, "o-1"))
	good := screen(0)
	stage(t, s, good)
	bad := map[string]func(*ImageRef){
		"no redaction state":      func(r *ImageRef) { r.RedactionState = "" },
		"unknown redaction state": func(r *ImageRef) { r.RedactionState = "unredacted" },
		"no redaction version":    func(r *ImageRef) { r.RedactionVersion = 0 },
		"negative version":        func(r *ImageRef) { r.RedactionVersion = -1 },
		"no hash":                 func(r *ImageRef) { r.SHA256 = "" },
		"uppercase hash":          func(r *ImageRef) { r.SHA256 = strings.ToUpper(r.SHA256) },
		"path in the hash": func(r *ImageRef) {
			r.SHA256 = "../../../../../../../../../../../../../../../../../../../etc/passwd0000"
		},
		"unsupported type":       func(r *ImageRef) { r.ContentType = "image/webp" },
		"no type":                func(r *ImageRef) { r.ContentType = "" },
		"oversized pixel digest": func(r *ImageRef) { r.PixelDigest = make([]byte, 65) },
		"negative size":          func(r *ImageRef) { r.Bytes = -1 },
	}
	for name, mutate := range bad {
		ref := good.ref
		mutate(&ref)
		_, err := s.AttachImage(ctxBg, "o-1", ref)
		if !errors.Is(err, domain.ErrInvalidWrite) {
			t.Errorf("%s: err = %v, want invalid write", name, err)
		}
	}
	equal(t, "state", imageState(t, s, "o-1").state, "none")
	equal(t, "blobs", len(storedBlobs(t, s)), 0)
	// 被拒绝的引用不动暂存里的上传：合法的引用之后照常入库。
	outcome, err := s.AttachImage(ctxBg, "o-1", good.masked(2).ref)
	noError(t, err)
	expectStored(t, outcome)
	stored := firstBlob(t, s)
	equal(t, "state", stored.state, "masked")
	equal(t, "regions", stored.regions, 2)

	// "无需遮挡"的图像没有处数（与 RedactedImage.alreadyRedacted 相同）。
	mustWrite(t, s, surface(10, "o-2", inWindow(3)))
	claimed := screen(1)
	claimed.ref.RedactionRegions = 7
	expectStored(t, attach(t, s, "o-2", claimed))
	equal(t, "regions", storedBlobs(t, s)[1].regions, 0)
}

// 引用必须与上传的文件对得上：声明的尺寸、字节数、类型与实际不符的拒绝，什么都不保存。
func TestImageWrite_TheReferenceMustMatchTheUploadedFile(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, surface(0, "o-1"))
	good := screen(0)
	bad := map[string]func(*ImageRef){
		"wrong width":  func(r *ImageRef) { r.Width = 401 },
		"wrong height": func(r *ImageRef) { r.Height = 1 },
		"wrong bytes":  func(r *ImageRef) { r.Bytes++ },
	}
	for name, mutate := range bad {
		stage(t, s, good)
		ref := good.ref
		mutate(&ref)
		_, err := s.AttachImage(ctxBg, "o-1", ref)
		if !errors.Is(err, domain.ErrInvalidWrite) {
			t.Errorf("%s: err = %v, want invalid write", name, err)
		}
	}
	equal(t, "state", imageState(t, s, "o-1").state, "none")
	equal(t, "blobs", len(storedBlobs(t, s)), 0)
	// 声明成别的类型：按那个类型找不到上传（暂存的路径里有格式），没有任何改动。
	ref := good.ref
	ref.ContentType = "image/jpeg"
	outcome, err := s.AttachImage(ctxBg, "o-1", ref)
	noError(t, err)
	equal(t, "wrong type", outcome.Result, ImageNotUploaded)
	// 尺寸与字节数不声明（0）时以文件为准。
	ref = good.ref
	ref.Width, ref.Height, ref.Bytes = 0, 0, 0
	outcome, err = s.AttachImage(ctxBg, "o-1", ref)
	noError(t, err)
	expectStored(t, outcome)
	stored := firstBlob(t, s)
	if stored.width != 400 || stored.height != 300 || stored.bytes != len(good.data) {
		t.Fatalf("stored %dx%d, %d bytes", stored.width, stored.height, stored.bytes)
	}
	equalSlices(t, "files", blobFiles(t, s), []string{stored.path})
}
