package blob

import (
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"flag"
	"hash/crc32"
	"image"
	"os"
	"os/exec"
	"path/filepath"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/blob/blobtest"
)

// 编解码的测试。对应 Tests/AmaiStoreTests/ImageStoreTests.swift 的 ImageCodecTests；
// Hub 不编码 HEIC，HEIC 的输入是 testdata 里用 sips（ImageIO）从合成画面生成的样本。

var updateFixtures = flag.Bool("update-fixtures", false, "用 sips 从合成画面重新生成 testdata 里的 HEIC 样本（只在 macOS 上可用）")

// heicFixtures：样本名 → 它的合成画面。全部是 blobtest.Screen 画出来的，没有任何真实内容。
var heicFixtures = map[string]func() *image.RGBA{
	"screen-v0.heic": func() *image.RGBA { return blobtest.DefaultScreen(0) },
	"screen-v1.heic": func() *image.RGBA { return blobtest.DefaultScreen(1) },
	// 宽高都是奇数：HEVC 的编码尺寸是 8 的倍数，解码器必须按文件里的裁剪信息裁回来。
	"screen-odd.heic": func() *image.RGBA { return blobtest.Screen(3, 2, 401, 301) },
}

func fixture(t *testing.T, name string) []byte {
	t.Helper()
	data, err := os.ReadFile(filepath.Join("testdata", name))
	if err != nil {
		t.Fatalf("fixture %s: %v", name, err)
	}
	return data
}

var testCodec = NewCodec(Limits{})

func mustDecode(t *testing.T, data []byte, format Format) image.Image {
	t.Helper()
	img, err := testCodec.Decode(context.Background(), data, format)
	if err != nil {
		t.Fatalf("decode %s: %v", format, err)
	}
	return img
}

func expectGray(t *testing.T, img image.Image, x, y, want, tolerance int) {
	t.Helper()
	if got := blobtest.Gray(img, x, y); !blobtest.Near(got, want, tolerance) {
		t.Fatalf("pixel (%d, %d) = %d, want %d ± %d", x, y, got, want, tolerance)
	}
}

// 样本就是合成画面：每个样本解码后与它的来源逐点接近。加 -update-fixtures 时先用 sips 重新生成。
func TestFixtures_HEICSamplesAreTheSyntheticScreens(t *testing.T) {
	for name, draw := range heicFixtures {
		source := draw()
		if *updateFixtures {
			sips, err := exec.LookPath("sips")
			if err != nil {
				t.Fatalf("sips is not available: %v", err)
			}
			png := filepath.Join(t.TempDir(), "source.png")
			if err := os.WriteFile(png, blobtest.PNG(source), 0o600); err != nil {
				t.Fatal(err)
			}
			out, err := exec.Command(sips, "-s", "format", "heic", "-s", "formatOptions", "50", png, "--out", filepath.Join("testdata", name)).CombinedOutput()
			if err != nil {
				t.Fatalf("sips: %v: %s", err, out)
			}
		}
		decoded := mustDecode(t, fixture(t, name), HEIC)
		if decoded.Bounds().Dx() != source.Rect.Dx() || decoded.Bounds().Dy() != source.Rect.Dy() {
			t.Fatalf("%s: decoded %v, want %v", name, decoded.Bounds(), source.Rect)
		}
		// 每 7 个像素取一个点；有损编码在明暗交界处的误差大，只统计而不逐点要求。
		far, total := 0, 0
		for y := 0; y < source.Rect.Dy(); y += 7 {
			for x := 0; x < source.Rect.Dx(); x += 7 {
				total++
				if !blobtest.Near(blobtest.Gray(decoded, x, y), blobtest.Gray(source, x, y), blobtest.CodecTolerance) {
					far++
				}
			}
		}
		if far*100 > total {
			t.Fatalf("%s: %d of %d sampled pixels differ from the synthetic source", name, far, total)
		}
	}
}

// heicRoundTripKeepsSizeAndContent：Hub 只解码。尺寸与内容保持；记录的格式与实际内容对不上时不解码。
func TestImageCodec_HEICDecodesWithSizeAndContent(t *testing.T) {
	data := fixture(t, "screen-v0.heic")
	decoded := mustDecode(t, data, HEIC)
	if decoded.Bounds().Dx() != 400 || decoded.Bounds().Dy() != 300 {
		t.Fatalf("size = %v", decoded.Bounds())
	}
	expectGray(t, decoded, 300, 150, 255, blobtest.CodecTolerance)
	expectGray(t, decoded, 140, 19, 128, blobtest.CodecTolerance)
	ctx := context.Background()
	if _, err := testCodec.Decode(ctx, data, JPEG); !errors.Is(err, ErrFormatMismatch) {
		t.Fatalf("decoding HEIC as JPEG: %v", err)
	}
	if _, err := testCodec.Decode(ctx, []byte("not an image"), HEIC); !errors.Is(err, ErrFormatMismatch) {
		t.Fatalf("decoding text: %v", err)
	}
	if _, err := testCodec.Decode(ctx, nil, HEIC); !errors.Is(err, ErrFormatMismatch) {
		t.Fatalf("decoding nothing: %v", err)
	}
	odd := mustDecode(t, fixture(t, "screen-odd.heic"), HEIC)
	if odd.Bounds().Dx() != 401 || odd.Bounds().Dy() != 301 {
		t.Fatalf("odd-sized sample decoded as %v", odd.Bounds())
	}
}

// jpegAndPngEncodeForToolResults：设备也可以上传 JPEG / PNG；PNG 无损，JPEG 在误差之内。输出编码是 JPEG。
func TestImageCodec_JPEGAndPNGDecodeAndTheOutputEncodingIsJPEG(t *testing.T) {
	screen := blobtest.DefaultScreen(0)
	fromPNG := mustDecode(t, blobtest.PNG(screen), PNG)
	if blobtest.Gray(fromPNG, 140, 19) != blobtest.Gray(screen, 140, 19) || blobtest.Gray(fromPNG, 300, 150) != 255 {
		t.Fatal("PNG is not lossless")
	}
	jpeg, err := EncodeJPEG(screen)
	if err != nil {
		t.Fatal(err)
	}
	if format, ok := Sniff(jpeg); !ok || format != JPEG {
		t.Fatalf("output sniffed as %q", format)
	}
	fromJPEG := mustDecode(t, jpeg, JPEG)
	if fromJPEG.Bounds().Dx() != 400 {
		t.Fatalf("width = %d", fromJPEG.Bounds().Dx())
	}
	expectGray(t, fromJPEG, 140, 19, 128, blobtest.CodecTolerance)
	if _, err := testCodec.Decode(context.Background(), jpeg, HEIC); !errors.Is(err, ErrFormatMismatch) {
		t.Fatalf("decoding JPEG as HEIC: %v", err)
	}
	if _, err := testCodec.Decode(context.Background(), jpeg, PNG); !errors.Is(err, ErrFormatMismatch) {
		t.Fatalf("decoding JPEG as PNG: %v", err)
	}
}

func TestImageCodec_DownscalingKeepsTheAspectRatioAndNeverEnlarges(t *testing.T) {
	screen := blobtest.DefaultScreen(0)
	small, err := Downscaled(screen, 150)
	if err != nil {
		t.Fatal(err)
	}
	if small.Bounds().Dy() != 150 || small.Bounds().Dx() != 200 {
		t.Fatalf("size = %v", small.Bounds())
	}
	expectGray(t, small, 150, 75, 255, blobtest.CodecTolerance)
	expectGray(t, small, 70, 9, 128, blobtest.CodecTolerance)
	for _, maxHeight := range []int{300, 1000} {
		same, err := Downscaled(screen, maxHeight)
		if err != nil || same.Bounds().Dx() != 400 || same.Bounds().Dy() != 300 {
			t.Fatalf("maxHeight %d: %v, %v", maxHeight, same, err)
		}
	}
	if _, err := Downscaled(screen, 0); !errors.Is(err, ErrScalingFailed) {
		t.Fatalf("maxHeight 0: %v", err)
	}
	// 极窄的图缩小后宽度至少是 1。
	narrow, err := Downscaled(blobtest.Screen(0, 0, 2, 1000), 10)
	if err != nil || narrow.Bounds().Dx() != 1 || narrow.Bounds().Dy() != 10 {
		t.Fatalf("narrow: %v, %v", narrow, err)
	}
}

func TestSniff_RecognizesOnlyItsThreeFormats(t *testing.T) {
	screen := blobtest.DefaultScreen(0)
	cases := []struct {
		name string
		data []byte
		want Format
		ok   bool
	}{
		{"heic", fixture(t, "screen-v0.heic"), HEIC, true},
		{"jpeg", blobtest.JPEG(screen, 80), JPEG, true},
		{"png", blobtest.PNG(screen), PNG, true},
		{"empty", nil, "", false},
		{"text", []byte("GIF89a not really"), "", false},
		{"webp", []byte("RIFF\x00\x00\x00\x00WEBPVP8 "), "", false},
		// 别的 ISO BMFF 文件（视频、AVIF）不是 HEIC。
		{"mp4", []byte("\x00\x00\x00\x18ftypisom\x00\x00\x00\x00isommp41"), "", false},
		{"avif", []byte("\x00\x00\x00\x1cftypavif\x00\x00\x00\x00avifmif1miaf"), "", false},
		{"heic by compatible brand", []byte("\x00\x00\x00\x18ftypmif1\x00\x00\x00\x00mif1heic"), HEIC, true},
	}
	for _, c := range cases {
		got, ok := Sniff(c.data)
		if got != c.want || ok != c.ok {
			t.Errorf("%s: Sniff = (%q, %v), want (%q, %v)", c.name, got, ok, c.want, c.ok)
		}
	}
	for content, want := range map[string]Format{"image/heic": HEIC, "image/jpeg": JPEG, "image/png": PNG} {
		if got, ok := FormatForContentType(content); !ok || got != want || got.ContentType() != content {
			t.Errorf("FormatForContentType(%q) = %q, %v", content, got, ok)
		}
	}
	for _, content := range []string{"image/webp", "image/gif", "", "heic", "IMAGE/HEIC"} {
		if _, ok := FormatForContentType(content); ok {
			t.Errorf("FormatForContentType(%q) was accepted", content)
		}
	}
}

// 畸形输入：截断与位翻转。不 panic、不挂起；要么返回错误，要么解出一张尺寸与文件头一致的图。
func TestCodec_MalformedInputsNeverPanic(t *testing.T) {
	screen := blobtest.DefaultScreen(1)
	samples := map[Format][]byte{
		HEIC: fixture(t, "screen-v1.heic"),
		JPEG: blobtest.JPEG(screen, 80),
		PNG:  blobtest.PNG(screen),
	}
	codec := NewCodec(Limits{DecodeTimeout: 30 * time.Second})
	for format, data := range samples {
		failures := 0
		try := func(d []byte) {
			img, err := codec.Decode(context.Background(), d, format)
			if err != nil {
				failures++
				return
			}
			if img.Bounds().Dx() != 400 || img.Bounds().Dy() != 300 {
				t.Fatalf("%s: malformed input decoded to %v", format, img.Bounds())
			}
		}
		for i := 1; i <= 40; i++ {
			try(data[:len(data)*i/41])
			flipped := append([]byte(nil), data...)
			for j := 0; j < 16; j++ {
				flipped[(i*7919+j*104729)%len(flipped)] ^= byte(1 << (j % 8))
			}
			try(flipped)
		}
		if failures == 0 {
			t.Errorf("%s: none of the 80 malformed inputs was rejected", format)
		}
	}
}

// pngHeader 造一个只有文件头的 PNG：声明任意的尺寸，没有像素数据。
func pngHeader(width, height uint32) []byte {
	var out bytes.Buffer
	out.WriteString("\x89PNG\r\n\x1a\n")
	ihdr := make([]byte, 13)
	binary.BigEndian.PutUint32(ihdr[0:], width)
	binary.BigEndian.PutUint32(ihdr[4:], height)
	ihdr[8], ihdr[9] = 8, 2 // 8 位，真彩色
	chunk := append([]byte("IHDR"), ihdr...)
	_ = binary.Write(&out, binary.BigEndian, uint32(len(ihdr)))
	out.Write(chunk)
	_ = binary.Write(&out, binary.BigEndian, crc32.ChecksumIEEE(chunk))
	return out.Bytes()
}

// 超大的图像在解码之前就被拒绝：文件头声明的尺寸、像素总数、文件字节数各有上限。
func TestCodec_OversizedImagesAreRefusedBeforeAnyPixelIsDecoded(t *testing.T) {
	codec := NewCodec(Limits{MaxBytes: 1 << 20, MaxDimension: 4096, MaxPixels: 1_000_000})
	ctx := context.Background()
	cases := map[string][]byte{
		// 几十个字节，声明 6 万 × 6 万：照文件头分配就是十几个 GB。
		"huge header":    pngHeader(60000, 60000),
		"too wide":       pngHeader(5000, 10),
		"too many pixel": pngHeader(2000, 2000),
		// 压缩炸弹：单色的大图压缩后很小，展开后超过像素上限。
		"bomb": blobtest.PNG(blobtest.Screen(0, 0, 1500, 1500)),
		// 超过字节上限。
		"too many bytes": append(blobtest.PNG(blobtest.DefaultScreen(0)), make([]byte, 1<<20)...),
	}
	for name, data := range cases {
		if _, err := codec.Probe(data, PNG); !errors.Is(err, ErrTooLarge) {
			t.Errorf("%s: Probe = %v, want ErrTooLarge", name, err)
		}
		if _, err := codec.Decode(ctx, data, PNG); !errors.Is(err, ErrTooLarge) {
			t.Errorf("%s: Decode = %v, want ErrTooLarge", name, err)
		}
		if _, err := codec.Render(ctx, data, PNG, []Box{{X: 0, Y: 0, Width: 1, Height: 1}}, RenderOptions{}); !errors.Is(err, ErrTooLarge) {
			t.Errorf("%s: Render = %v, want ErrTooLarge", name, err)
		}
	}
	// 上限之内的照常解码。
	if _, err := codec.Decode(ctx, blobtest.PNG(blobtest.DefaultScreen(0)), PNG); err != nil {
		t.Fatal(err)
	}
	// 零尺寸不是图像。
	if _, err := codec.Probe(pngHeader(0, 10), PNG); !errors.Is(err, ErrUndecodable) {
		t.Errorf("zero width: %v", err)
	}
}

// 解码有时限与并发名额：超时返回错误；停不下来的解码在跑完之前占着名额，跑完之后名额归还。
func TestCodec_DecodingIsBoundedInTimeAndConcurrency(t *testing.T) {
	data := blobtest.PNG(blobtest.Screen(3, 1, 2000, 1500))
	impatient := NewCodec(Limits{DecodeTimeout: time.Nanosecond, ConcurrentDecodes: 1})
	if _, err := impatient.Decode(context.Background(), data, PNG); !errors.Is(err, ErrDecodeTimeout) {
		t.Fatalf("Decode with a 1ns limit = %v, want ErrDecodeTimeout", err)
	}
	deadline := time.Now().Add(10 * time.Second)
	for len(impatient.slots) != 0 {
		if time.Now().After(deadline) {
			t.Fatal("the abandoned decode never released its slot")
		}
		time.Sleep(time.Millisecond)
	}
	// 名额被占满时，等待的一方随 ctx 取消而返回。
	busy := NewCodec(Limits{ConcurrentDecodes: 1})
	busy.slots <- struct{}{}
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Millisecond)
	defer cancel()
	if _, err := busy.Decode(ctx, data, PNG); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("Decode while saturated = %v, want deadline exceeded", err)
	}
	<-busy.slots
	if _, err := busy.Decode(context.Background(), data, PNG); err != nil {
		t.Fatal(err)
	}
}
