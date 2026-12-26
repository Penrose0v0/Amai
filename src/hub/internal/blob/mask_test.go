package blob

import (
	"bytes"
	"context"
	"errors"
	"image"
	"math"
	"testing"

	"github.com/Penrose0v0/Amai/src/hub/internal/blob/blobtest"
)

// 遮挡的像素级测试：被遮的区域全黑，区域之外与原图一致。

// 第二行文字的内容块（与测试夹具里内容块的坐标相同）。
var secondLine = Box{X: 0.1, Y: 0.05, Width: 0.5, Height: 0.03}

// maskedRect 是 400×300 的图上 secondLine 应当被涂黑的像素范围，按 ImageMasking.swift 的算法手算：
// x：(0.1 − 0.004) × 400 = 38.4 → 38；宽 (0.5 + 0.008) × 400 = 203.2 → ⌈204.2⌉ = 205 → [38, 243)
// y（左下角原点）：(1 − 0.05 − 0.03 − 0.004) × 300 = 274.8 → 274；高 (0.03 + 0.008) × 300 = 11.4 → ⌈12.4⌉ = 13
// → 左下角坐标 [274, 287) → 从上往下数的行 [13, 26)
var maskedRect = image.Rect(38, 13, 243, 26)

func TestMask_BlacksOutExactlyThePaddedRectangleAndNothingElse(t *testing.T) {
	source := blobtest.DefaultScreen(1)
	before := append([]byte(nil), source.Pix...)
	masked, err := Mask(source, []Box{secondLine}, DefaultPadding)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(source.Pix, before) {
		t.Fatal("masking modified the source image")
	}
	for y := 0; y < 300; y++ {
		for x := 0; x < 400; x++ {
			got := masked.RGBAAt(x, y)
			if image.Pt(x, y).In(maskedRect) {
				if got.R != 0 || got.G != 0 || got.B != 0 || got.A != 255 {
					t.Fatalf("pixel (%d, %d) inside the mask is %v, want opaque black", x, y, got)
				}
			} else if got != source.RGBAAt(x, y) {
				t.Fatalf("pixel (%d, %d) outside the mask changed: %v, was %v", x, y, got, source.RGBAAt(x, y))
			}
		}
	}
}

// 外扩盖过坐标的量化误差：内容块的位置差千分之一（量化的粒度）时，原来的文字仍然全部被遮住。
func TestMask_PaddingCoversTheCoordinateQuantizationError(t *testing.T) {
	source := blobtest.DefaultScreen(0)
	for _, shift := range []float64{-0.001, 0.001} {
		box := Box{X: secondLine.X + shift, Y: secondLine.Y + shift, Width: secondLine.Width, Height: secondLine.Height}
		masked, err := Mask(source, []Box{box}, DefaultPadding)
		if err != nil {
			t.Fatal(err)
		}
		// 第二行文字实际画在 x 40–239、y 15–23。
		for y := 15; y < 24; y++ {
			for x := 40; x < 240; x++ {
				if blobtest.Gray(masked, x, y) != 0 {
					t.Fatalf("shift %v: text pixel (%d, %d) is still visible", shift, x, y)
				}
			}
		}
	}
}

func TestMask_FailsRatherThanReturningAnUnmaskedImage(t *testing.T) {
	source := blobtest.DefaultScreen(0)
	bad := map[string]Box{
		"nan":            {X: math.NaN(), Y: 0.1, Width: 0.1, Height: 0.1},
		"infinite":       {X: 0.1, Y: 0.1, Width: math.Inf(1), Height: 0.1},
		"right of image": {X: 1.5, Y: 0.1, Width: 0.1, Height: 0.1},
		"below image":    {X: 0.1, Y: 1.2, Width: 0.1, Height: 0.1},
		"above image":    {X: 0.1, Y: -0.5, Width: 0.1, Height: 0.1},
		"negative size":  {X: 0.5, Y: 0.5, Width: -0.5, Height: -0.5},
	}
	for name, box := range bad {
		// 一个好的框加一个坏的框：整张失败，不是"遮了能遮的"。
		if _, err := Mask(source, []Box{secondLine, box}, DefaultPadding); !errors.Is(err, ErrMaskingFailed) {
			t.Errorf("%s: Mask = %v, want ErrMaskingFailed", name, err)
		}
	}
	if _, err := Mask(image.NewRGBA(image.Rect(0, 0, 0, 0)), nil, DefaultPadding); !errors.Is(err, ErrMaskingFailed) {
		t.Errorf("empty image: %v", err)
	}
	// 伸出图像边缘的框裁到图像之内。
	masked, err := Mask(source, []Box{{X: 0.9, Y: 0.9, Width: 0.5, Height: 0.5}}, DefaultPadding)
	if err != nil {
		t.Fatal(err)
	}
	if blobtest.Gray(masked, 399, 299) != 0 || blobtest.Gray(masked, 300, 150) != 255 {
		t.Fatal("a box overlapping the edge was not clipped to the image")
	}
	// 没有框：一份不透明的副本。
	plain, err := Mask(source, nil, DefaultPadding)
	if err != nil || !bytes.Equal(plain.Pix, source.Pix) {
		t.Fatalf("masking nothing changed the image: %v", err)
	}
}

// 没有要遮的、也不需要缩小：交付的就是原文件的字节，不解码也不重新编码。
func TestRender_ReturnsTheStoredBytesWhenThereIsNothingToDo(t *testing.T) {
	ctx := context.Background()
	samples := map[Format][]byte{
		HEIC: fixture(t, "screen-v0.heic"),
		JPEG: blobtest.JPEG(blobtest.DefaultScreen(0), 80),
		PNG:  blobtest.PNG(blobtest.DefaultScreen(0)),
	}
	for format, data := range samples {
		for _, maxHeight := range []int{0, 300, 2000} {
			out, err := testCodec.Render(ctx, data, format, nil, RenderOptions{MaxHeight: maxHeight})
			if err != nil {
				t.Fatalf("%s: %v", format, err)
			}
			if !bytes.Equal(out.Data, data) || out.Format != format || out.Width != 400 || out.Height != 300 {
				t.Fatalf("%s, maxHeight %d: not passed through (%s %dx%d)", format, maxHeight, out.Format, out.Width, out.Height)
			}
		}
		// 记录的格式与内容对不上：不交付。
		for _, wrong := range []Format{HEIC, JPEG, PNG, "gif"} {
			if wrong == format {
				continue
			}
			if _, err := testCodec.Render(ctx, data, wrong, nil, RenderOptions{}); !errors.Is(err, ErrFormatMismatch) {
				t.Fatalf("%s stored as %s: %v", format, wrong, err)
			}
		}
	}
	if _, err := testCodec.Render(ctx, []byte("garbage"), HEIC, nil, RenderOptions{}); !errors.Is(err, ErrFormatMismatch) {
		t.Fatalf("garbage: %v", err)
	}
	if _, err := testCodec.Render(ctx, samples[PNG], PNG, nil, RenderOptions{MaxHeight: -1}); !errors.Is(err, ErrScalingFailed) {
		t.Fatalf("negative maxHeight: %v", err)
	}
}

// 读取方显示不了存储的格式时转成 JPEG（尺寸与内容不变）；显示得了时照样是原文件的字节。
func TestRender_ConvertsToJPEGOnlyWhenTheReaderCannotShowTheStoredFormat(t *testing.T) {
	ctx := context.Background()
	screen := blobtest.DefaultScreen(0)
	samples := map[Format][]byte{HEIC: fixture(t, "screen-v0.heic"), JPEG: blobtest.JPEG(screen, 90), PNG: blobtest.PNG(screen)}
	for _, c := range []struct {
		accepts []Format
		stored  Format
		as      Format
	}{
		{[]Format{JPEG}, HEIC, JPEG}, {[]Format{JPEG}, PNG, JPEG}, {[]Format{JPEG}, JPEG, JPEG},
		{[]Format{JPEG, PNG}, HEIC, JPEG}, {[]Format{JPEG, PNG}, PNG, PNG},
		{[]Format{JPEG, PNG, HEIC}, HEIC, HEIC},
	} {
		data := samples[c.stored]
		out, err := testCodec.Render(ctx, data, c.stored, nil, RenderOptions{MaxHeight: 300, Accepts: c.accepts})
		if err != nil {
			t.Fatalf("%s for %v: %v", c.stored, c.accepts, err)
		}
		if out.Format != c.as || out.Width != 400 || out.Height != 300 || bytes.Equal(out.Data, data) != (c.as == c.stored) {
			t.Fatalf("%s for %v: delivered %s %dx%d", c.stored, c.accepts, out.Format, out.Width, out.Height)
		}
		rendered := mustDecode(t, out.Data, out.Format)
		expectGray(t, rendered, 300, 150, 255, blobtest.CodecTolerance)
		expectGray(t, rendered, 140, 19, 128, blobtest.CodecTolerance)
	}
}

// 遮挡之后的输出是 JPEG：被遮的区域是黑的，区域之外与原图一致到 JPEG 的误差之内。三种存储格式都一样。
func TestRender_MaskedOutputIsBlackInsideAndFaithfulOutside(t *testing.T) {
	ctx := context.Background()
	screen := blobtest.DefaultScreen(1)
	samples := map[Format][]byte{
		HEIC: fixture(t, "screen-v1.heic"),
		JPEG: blobtest.JPEG(screen, 90),
		PNG:  blobtest.PNG(screen),
	}
	for format, data := range samples {
		original := mustDecode(t, data, format)
		out, err := testCodec.Render(ctx, data, format, []Box{secondLine}, RenderOptions{})
		if err != nil {
			t.Fatalf("%s: %v", format, err)
		}
		if out.Format != JPEG || out.Width != 400 || out.Height != 300 {
			t.Fatalf("%s: output is %s %dx%d", format, out.Format, out.Width, out.Height)
		}
		rendered := mustDecode(t, out.Data, JPEG)
		// JPEG 以 8×8 的块为单位：黑白交界所在的块里有振铃。遮挡区域内部（离边界 2 个像素以上）必须是黑的，
		// 边界上的像素也不会比原来的文字（128）亮；区域之外离边界一个块以上的地方与原图一致。
		inner := maskedRect.Inset(2)
		outer := image.Rect(maskedRect.Min.X-8, maskedRect.Min.Y-8, maskedRect.Max.X+8, maskedRect.Max.Y+8)
		for y := 0; y < 300; y++ {
			for x := 0; x < 400; x++ {
				p := image.Pt(x, y)
				got := blobtest.Gray(rendered, x, y)
				switch {
				case p.In(inner):
					if got > 6 {
						t.Fatalf("%s: pixel (%d, %d) inside the mask is %d", format, x, y, got)
					}
				case p.In(maskedRect):
					if got > 60 {
						t.Fatalf("%s: pixel (%d, %d) on the mask edge is %d", format, x, y, got)
					}
				case !p.In(outer):
					if want := blobtest.Gray(original, x, y); !blobtest.Near(got, want, blobtest.CodecTolerance) {
						// 原图自己的明暗交界（文字边缘、色块边缘）在两次有损编码之间允许更大的误差。
						if !nearAnEdge(screen, x, y) {
							t.Fatalf("%s: pixel (%d, %d) outside the mask is %d, was %d", format, x, y, got, want)
						}
					}
				}
			}
		}
	}
}

// nearAnEdge：合成画面上这个像素周围 8 个像素之内有没有明暗变化。
func nearAnEdge(screen *image.RGBA, x, y int) bool {
	center := blobtest.Gray(screen, x, y)
	for dy := -8; dy <= 8; dy++ {
		for dx := -8; dx <= 8; dx++ {
			if p := image.Pt(x+dx, y+dy); p.In(screen.Rect) && blobtest.Gray(screen, p.X, p.Y) != center {
				return true
			}
		}
	}
	return false
}

// 缩小在遮挡之后做：缩小后的图上被遮的区域仍然是黑的。
func TestRender_ScalesAfterMasking(t *testing.T) {
	out, err := testCodec.Render(context.Background(), fixture(t, "screen-v0.heic"), HEIC, []Box{secondLine}, RenderOptions{MaxHeight: 150})
	if err != nil {
		t.Fatal(err)
	}
	if out.Format != JPEG || out.Width != 200 || out.Height != 150 {
		t.Fatalf("output is %s %dx%d", out.Format, out.Width, out.Height)
	}
	small := mustDecode(t, out.Data, JPEG)
	// 第二行在缩小后的图上是 y 6.5–13：中间是黑的。
	if got := blobtest.Gray(small, 70, 9); got >= 8 {
		t.Fatalf("masked row after scaling is %d", got)
	}
	expectGray(t, small, 150, 75, 255, blobtest.CodecTolerance)
	// 只缩小、不遮挡：同样输出 JPEG。
	plain, err := testCodec.Render(context.Background(), fixture(t, "screen-v0.heic"), HEIC, nil, RenderOptions{MaxHeight: 150})
	if err != nil || plain.Format != JPEG || plain.Height != 150 {
		t.Fatalf("scaling only: %+v, %v", plain.Format, err)
	}
	expectGray(t, mustDecode(t, plain.Data, JPEG), 70, 9, 128, blobtest.CodecTolerance)
}
