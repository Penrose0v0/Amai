package store

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/binary"
	"encoding/hex"
	"image"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/blob"
	"github.com/Penrose0v0/Amai/src/hub/internal/blob/blobtest"
	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 图像测试的夹具，与 Tests/AmaiStoreTests/ImageStoreTests.swift 开头的辅助函数对应。
// 全部是合成画面（blobtest.Screen）。Swift 把像素交给存储层去编码；这里扮演设备：把画面编码成文件、
// 算出像素摘要、先上传再引用。

// MARK: 合成画面

// testImage 是"设备上传的一张图像"：文件字节，与批次里对它的引用。
type testImage struct {
	data []byte
	ref  ImageRef
}

// pixelDigest 扮演设备对已脱敏像素算的摘要：尺寸加全部像素的 SHA-256（与 ImageCodec.pixelHash 的做法相同）。
// 对 Host 不透明：存储层只比较它是否相等。
func pixelDigest(img *image.RGBA) []byte {
	h := sha256.New()
	_ = binary.Write(h, binary.LittleEndian, uint64(img.Rect.Dx()))
	_ = binary.Write(h, binary.LittleEndian, uint64(img.Rect.Dy()))
	h.Write(img.Pix)
	return h.Sum(nil)
}

func uploadOf(data []byte, format blob.Format, pixels *image.RGBA) testImage {
	sum := sha256.Sum256(data)
	return testImage{data: data, ref: ImageRef{
		SHA256: hex.EncodeToString(sum[:]), ContentType: format.ContentType(),
		Width: pixels.Rect.Dx(), Height: pixels.Rect.Dy(), Bytes: int64(len(data)),
		RedactionVersion: 1, RedactionState: ImageRedactionNoneNeeded, PixelDigest: pixelDigest(pixels),
	}}
}

// screen 是合成画面的 PNG：无损，像素检查最严格。lines 是文字的行数。
func screenLines(lines, variant int) testImage {
	pixels := blobtest.Screen(lines, variant, 400, 300)
	return uploadOf(blobtest.PNG(pixels), blob.PNG, pixels)
}

func screen(variant int) testImage { return screenLines(3, variant) }

// jpegScreen 是同一幅画面的 JPEG。
func jpegScreen(variant int) testImage {
	pixels := blobtest.DefaultScreen(variant)
	return uploadOf(blobtest.JPEG(pixels, 90), blob.JPEG, pixels)
}

// heicScreen 是同一幅画面的 HEIC：internal/blob/testdata 里用 sips（ImageIO）从合成画面生成的样本，
// 也就是 macOS 设备实际会上传的格式。只有 variant 0 与 1。
func heicScreen(t *testing.T, variant int) testImage {
	t.Helper()
	name := map[int]string{0: "screen-v0.heic", 1: "screen-v1.heic"}[variant]
	data, err := os.ReadFile(filepath.Join("..", "blob", "testdata", name))
	noError(t, err)
	return uploadOf(data, blob.HEIC, blobtest.DefaultScreen(variant))
}

func (i testImage) version(v int) testImage {
	i.ref.RedactionVersion = v
	return i
}

func (i testImage) masked(regions int) testImage {
	i.ref.RedactionState, i.ref.RedactionRegions = ImageRedactionMasked, regions
	return i
}

// MARK: 数据

type surfaceSpec struct {
	scope      string
	display    *uint32
	window     *uint32
	app        string
	text       *string
	levels     []*domain.PrivacyLevel
	boxes      bool
	appLevel   *domain.PrivacyLevel
	title      *string
	titleLevel *domain.PrivacyLevel
	ocrState   string
	truncated  bool
	focused    bool
	stream     StreamRef
	edit       func(*ObservationWrite)
}

type surfaceOption func(*surfaceSpec)

func onDisplay(n uint32) surfaceOption { return func(s *surfaceSpec) { s.display = u32(n) } }
func inWindow(n uint32) surfaceOption {
	return func(s *surfaceSpec) { s.scope, s.window = "window", u32(n) }
}
func surfaceApp(app string) surfaceOption { return func(s *surfaceSpec) { s.app = app } }
func noText() surfaceOption               { return func(s *surfaceSpec) { s.text = nil } }
func noBoxes() surfaceOption              { return func(s *surfaceSpec) { s.boxes = false } }
func truncatedText() surfaceOption        { return func(s *surfaceSpec) { s.truncated = true } }
func unfocused() surfaceOption            { return func(s *surfaceSpec) { s.focused = false } }
func ocrState(state string) surfaceOption { return func(s *surfaceSpec) { s.ocrState = state } }
func surfaceText(text string) surfaceOption {
	return func(s *surfaceSpec) { s.text = &text }
}
func blockLevels(levels ...*domain.PrivacyLevel) surfaceOption {
	return func(s *surfaceSpec) { s.levels = levels }
}
func appLevel(l *domain.PrivacyLevel) surfaceOption { return func(s *surfaceSpec) { s.appLevel = l } }
func titled(title string, level *domain.PrivacyLevel) surfaceOption {
	return func(s *surfaceSpec) { s.title, s.titleLevel = &title, level }
}
func fromDevice(ref StreamRef) surfaceOption { return func(s *surfaceSpec) { s.stream = ref } }
func editObservation(edit func(*ObservationWrite)) surfaceOption {
	return func(s *surfaceSpec) { s.edit = edit }
}

// surface 是一次感知，一个面。感知数据的 id 就是 id。
//
// 注意：内容块与上下文按（应用，标题）去重，已存在时沿用原有的等级。要给同样的文字不同的等级，换一个应用。
func surface(t float64, id string, opts ...surfaceOption) SealedBatch {
	spec := surfaceSpec{scope: "display", display: u32(1), app: "Notes", text: Str("第一行\n第二行\n第三行"), boxes: true, focused: true}
	for _, o := range opts {
		o(&spec)
	}
	o := ObservationWrite{
		ID: id, Scope: spec.scope, DisplayID: spec.display, WindowID: spec.window,
		Context: ContextWrite{
			AppName: &spec.app, BundleID: Str("com.example." + spec.app), WindowTitle: spec.title,
			AppPrivacy: verdict(spec.appLevel), TitlePrivacy: verdict(spec.titleLevel), CloudCheck: "test",
		},
		IsFocused: spec.focused, Truncated: spec.truncated, OCRState: "empty", RedactionVersion: 1,
	}
	if spec.text != nil {
		o.OCRState = "fresh"
		o.Blocks = blocks(*spec.text, spec.levels, spec.boxes)
	}
	if spec.ocrState != "" {
		o.OCRState = spec.ocrState
	}
	if spec.edit != nil {
		spec.edit(&o)
	}
	return SealedBatch{
		Capture: CaptureWrite{
			ID: "c-" + id, WallTime: at(t), MonoTime: uint64(t*1e9) + 1, TriggerKind: "timer", Origin: "test",
			Observations: []ObservationWrite{o},
		},
		Stream: spec.stream,
	}
}

// stage 把图像上传进暂存。
func stage(t *testing.T, s *Store, img testImage) {
	t.Helper()
	if _, err := s.StageImage(ctxBg, img.ref.SHA256, img.ref.ContentType, img.data); err != nil {
		t.Fatalf("stage image: %v", err)
	}
}

// attach 上传并附图：设备先传图像，再发引用它的批次。
func attach(t *testing.T, s *Store, id string, img testImage) ImageAttachOutcome {
	t.Helper()
	stage(t, s, img)
	outcome, err := s.AttachImage(ctxBg, id, img.ref)
	if err != nil {
		t.Fatalf("attach image to %s: %v", id, err)
	}
	return outcome
}

// add 写入一个面并附上图像。
func add(t *testing.T, s *Store, when float64, id string, img testImage, opts ...surfaceOption) ImageAttachOutcome {
	t.Helper()
	mustWrite(t, s, surface(when, id, opts...))
	return attach(t, s, id, img)
}

func expectStored(t *testing.T, outcome ImageAttachOutcome) int64 {
	t.Helper()
	if outcome.Result != ImageStored || outcome.BlobID == 0 {
		t.Fatalf("outcome = %+v, want stored", outcome)
	}
	return outcome.BlobID
}

func expectReused(t *testing.T, outcome ImageAttachOutcome, blobID int64) {
	t.Helper()
	if outcome.Result != ImageReused || outcome.BlobID != blobID {
		t.Fatalf("outcome = %+v, want reused(%d)", outcome, blobID)
	}
}

type storedBlob struct {
	id      int64
	hash    string
	path    string
	bytes   int
	width   int
	height  int
	format  string
	state   string
	version int
	regions int
}

func storedBlobs(t *testing.T, s *Store) []storedBlob {
	t.Helper()
	rows, err := s.readDB.QueryContext(ctxBg,
		"SELECT id, hash, path, bytes, width, height, format, redaction_state, redaction_version, redaction_regions FROM blob ORDER BY id")
	noError(t, err)
	defer rows.Close()
	var out []storedBlob
	for rows.Next() {
		var b storedBlob
		var hash []byte
		noError(t, rows.Scan(&b.id, &hash, &b.path, &b.bytes, &b.width, &b.height, &b.format, &b.state, &b.version, &b.regions))
		b.hash = hex.EncodeToString(hash)
		out = append(out, b)
	}
	noError(t, rows.Err())
	return out
}

func firstBlob(t *testing.T, s *Store) storedBlob {
	t.Helper()
	all := storedBlobs(t, s)
	if len(all) == 0 {
		t.Fatal("no stored image")
	}
	return all[0]
}

func blobPaths(blobs []storedBlob) []string {
	out := make([]string, len(blobs))
	for i, b := range blobs {
		out[i] = b.path
	}
	slices.Sort(out)
	return out
}

type imageStateRow struct {
	state  string
	blob   sql.NullInt64
	reason sql.NullString
}

// imageState 读出一条感知数据的图像状态；感知数据不存在时测试失败。
func imageState(t *testing.T, s *Store, id string) imageStateRow {
	t.Helper()
	var row imageStateRow
	noError(t, s.readDB.QueryRowContext(ctxBg,
		"SELECT image_state, image_blob_id, image_withheld_reason FROM observation WHERE id = ?", id,
	).Scan(&row.state, &row.blob, &row.reason))
	return row
}

// blobFiles 是图像目录下的全部文件（相对路径，用 / 分隔），递归、排好序。暂存目录里的也算。
func blobFiles(t *testing.T, s *Store) []string {
	t.Helper()
	root := filepath.Join(s.Directory(), blob.DirectoryName)
	files := []string{}
	err := filepath.WalkDir(root, func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			if path == root {
				return fs.SkipAll
			}
			return err
		}
		if !d.IsDir() {
			rel, _ := filepath.Rel(root, path)
			files = append(files, filepath.ToSlash(rel))
		}
		return nil
	})
	noError(t, err)
	slices.Sort(files)
	return files
}

func blobFile(s *Store, relative string) string {
	return filepath.Join(s.Directory(), blob.DirectoryName, filepath.FromSlash(relative))
}

func fileExists(path string) bool {
	_, err := os.Lstat(path)
	return err == nil
}

func imageStats(t *testing.T, s *Store) ImageStatistics {
	t.Helper()
	st, err := s.ImageStatistics(ctxBg)
	noError(t, err)
	return st
}

var (
	imageAgent  = domain.External("mcp:test")
	imageEngine = domain.OnDevice("memory-engine")
	testDecoder = blob.NewCodec(blob.Limits{})
)

// readImage 读取一条感知数据的图像（不缩小）。
func readImage(t *testing.T, s *Store, principal domain.Principal, id string) *ObservationImage {
	t.Helper()
	return readImageScaled(t, s, principal, id, 0)
}

func readImageScaled(t *testing.T, s *Store, principal domain.Principal, id string, maxHeight int) *ObservationImage {
	t.Helper()
	result, err := s.ObservationImage(ctxBg, principal, id, ImageReadOptions{MaxHeight: maxHeight})
	if err != nil {
		t.Fatalf("observation image %s for %s: %v", id, principal.Identifier(), err)
	}
	return result
}

// expectImage 核对结果是一张图像，返回解码后的像素与结果本身。
func expectImage(t *testing.T, result *ObservationImage) (image.Image, *ObservationImage) {
	t.Helper()
	if result == nil || result.Status != ImageAvailable {
		t.Fatalf("expected an image, got %s", describeImage(result))
	}
	decoded, err := testDecoder.Decode(context.Background(), result.Data, result.Format)
	if err != nil {
		t.Fatalf("the delivered image cannot be decoded: %v", err)
	}
	if decoded.Bounds().Dx() != result.Width || decoded.Bounds().Dy() != result.Height {
		t.Fatalf("delivered image is %v, reported as %dx%d", decoded.Bounds(), result.Width, result.Height)
	}
	return decoded, result
}

// expectUnmasked：拿到了图像，而且没有任何遮挡。
func expectUnmasked(t *testing.T, result *ObservationImage) image.Image {
	t.Helper()
	decoded, r := expectImage(t, result)
	if r.Masked != 0 {
		t.Fatalf("masked = %d, want 0", r.Masked)
	}
	return decoded
}

func describeImage(result *ObservationImage) string {
	switch {
	case result == nil:
		return "nil"
	case result.Status == ImageDenied:
		return "denied(" + string(result.Denial) + ")"
	case result.Status == ImageUnavailable:
		return "unavailable(" + string(result.Unavailable) + ")"
	default:
		return "image"
	}
}

func expectImageDenied(t *testing.T, result *ObservationImage, reason ImageDenial) {
	t.Helper()
	if result == nil || result.Status != ImageDenied || result.Denial != reason {
		t.Fatalf("expected denied(%s), got %s", reason, describeImage(result))
	}
	if result.Data != nil {
		t.Fatal("a denied result carries image bytes")
	}
}

func expectImageUnavailable(t *testing.T, result *ObservationImage, reason ImageUnavailableReason) {
	t.Helper()
	if result == nil || result.Status != ImageUnavailable || result.Unavailable != reason {
		t.Fatalf("expected unavailable(%s), got %s", reason, describeImage(result))
	}
}

func expectNoImage(t *testing.T, result *ObservationImage) {
	t.Helper()
	if result != nil {
		t.Fatalf("expected nil, got %s", describeImage(result))
	}
}

func expectGray(t *testing.T, img image.Image, x, y, want int) {
	t.Helper()
	if got := blobtest.Gray(img, x, y); !blobtest.Near(got, want, blobtest.CodecTolerance) {
		t.Fatalf("pixel (%d, %d) = %d, want %d ± %d", x, y, got, want, blobtest.CodecTolerance)
	}
}

// expectBlack：遮挡之后的输出是 JPEG，纯黑的区域解码后在 0 附近（块边界上有几个灰度的振铃）。
// 遮挡本身的逐像素检查在 internal/blob 的测试里。
func expectBlack(t *testing.T, img image.Image, x, y int) {
	t.Helper()
	if got := blobtest.Gray(img, x, y); got > 16 {
		t.Fatalf("pixel (%d, %d) = %d, want black", x, y, got)
	}
}

func disclosureOf(max *domain.PrivacyLevel, unclassified bool) Disclosure {
	return Disclosure{MaxLevel: max, IncludesUnclassified: unclassified}
}

func expectDisclosure(t *testing.T, got Disclosure, want Disclosure) {
	t.Helper()
	if levelInt(got.MaxLevel) != levelInt(want.MaxLevel) || got.IncludesUnclassified != want.IncludesUnclassified {
		t.Fatalf("disclosure = {max %d, unclassified %v}, want {max %d, unclassified %v}",
			levelInt(got.MaxLevel), got.IncludesUnclassified, levelInt(want.MaxLevel), want.IncludesUnclassified)
	}
}

// 清扫拿文件的修改时间与 now 比较；测试里的文件是真实时间写下的，所以这里用真实时间。
// sweepNow 对应 Swift 的 sweepBlobs()，sweepLater 对应 sweepBlobs(now: later)（一小时之后：刚写的文件都"够旧"了），
// sweepRegardlessOfAge 对应 sweepBlobs(now: later, minimumAge: 0)。
func sweepNow(t *testing.T, s *Store) BlobSweepReport {
	t.Helper()
	report, err := s.SweepBlobs(ctxBg, time.Now(), BlobSweepOptions{})
	noError(t, err)
	return report
}

func sweepLater(t *testing.T, s *Store) BlobSweepReport {
	t.Helper()
	report, err := s.SweepBlobs(ctxBg, time.Now().Add(time.Hour), BlobSweepOptions{})
	noError(t, err)
	return report
}

func sweepRegardlessOfAge(t *testing.T, s *Store) BlobSweepReport {
	t.Helper()
	report, err := s.SweepBlobs(ctxBg, time.Now().Add(time.Hour), BlobSweepOptions{MinimumAge: -1})
	noError(t, err)
	return report
}

func writeForeign(t *testing.T, path, content string) {
	t.Helper()
	noError(t, os.MkdirAll(filepath.Dir(path), 0o755))
	noError(t, os.WriteFile(path, []byte(content), 0o644))
}
