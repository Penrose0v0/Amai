package blob

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"image"
	"image/draw"
	"image/jpeg"
	"image/png"
	"math"
	"runtime"
	"slices"
	"time"

	"github.com/gen2brain/h265/heic"
)

// 图像的格式识别、解码、缩小与输出编码。对应 ImageCodec.swift，差别在于 Hub 不编码 HEIC、不算像素哈希：
// 图像由设备永久脱敏并编码好之后上传，Hub 入库不转码（docs/host-client-architecture.md §6.7）；
// 读取时需要遮挡、缩小，或读取方不认识存储的格式的，结果统一用标准库编码成 JPEG。
// 解码器都是纯 Go 的：哪个平台上的 Hub 都能存、能显示其他设备上传的 HEIC。
// 任何一步失败都返回错误：调用方必须把它当作"做不到"，这里不会悄悄换一种做法或退回原图。

// Format 是图像文件的格式。取值就是数据库 blob.format 里存的字符串（与 Swift 的 ImageCodec.Format 相同）。
type Format string

const (
	HEIC Format = "heic"
	JPEG Format = "jpeg"
	PNG  Format = "png"
)

// Valid 报告是不是这里能存、能解的格式。
func (f Format) Valid() bool { return f == HEIC || f == JPEG || f == PNG }

// Extension 是存储文件的扩展名。
func (f Format) Extension() string {
	switch f {
	case HEIC:
		return "heic"
	case JPEG:
		return "jpg"
	case PNG:
		return "png"
	default:
		return ""
	}
}

// ContentType 是这个格式的媒体类型（proto 的 ImageRef.content_type）。
func (f Format) ContentType() string {
	if !f.Valid() {
		return ""
	}
	return "image/" + string(f)
}

// FormatForContentType 把媒体类型换成格式。image/webp 在协议里列出了，但这里没有它的解码器：不接受。
func FormatForContentType(contentType string) (Format, bool) {
	switch contentType {
	case "image/heic":
		return HEIC, true
	case "image/jpeg":
		return JPEG, true
	case "image/png":
		return PNG, true
	default:
		return "", false
	}
}

func formatForExtension(ext string) (Format, bool) {
	for _, f := range []Format{HEIC, JPEG, PNG} {
		if f.Extension() == ext {
			return f, true
		}
	}
	return "", false
}

// heicBrands 是 ftyp 里表明"这是 HEVC 编码的 HEIF 静态图像"的品牌。ImageIO 写出的主品牌是 heic。
var heicBrands = [][]byte{[]byte("heic"), []byte("heix"), []byte("heim"), []byte("heis")}

// Sniff 按文件开头的字节判断格式；认不出时 ok 为 false。声明的格式必须与它一致才会被存下或解码。
func Sniff(data []byte) (Format, bool) {
	switch {
	case len(data) >= 3 && data[0] == 0xFF && data[1] == 0xD8 && data[2] == 0xFF:
		return JPEG, true
	case len(data) >= 8 && bytes.Equal(data[:8], []byte("\x89PNG\r\n\x1a\n")):
		return PNG, true
	case len(data) >= 16 && bytes.Equal(data[4:8], []byte("ftyp")):
		// ftyp：4 字节长度、"ftyp"、主品牌、次版本，之后是兼容品牌，每个 4 字节。
		size := int(data[0])<<24 | int(data[1])<<16 | int(data[2])<<8 | int(data[3])
		if size < 16 || size > len(data) {
			size = min(len(data), 64)
		}
		for offset := 8; offset+4 <= size; offset += 4 {
			if offset == 12 {
				continue // 次版本号，不是品牌
			}
			for _, brand := range heicBrands {
				if bytes.Equal(data[offset:offset+4], brand) {
					return HEIC, true
				}
			}
		}
	}
	return "", false
}

var (
	// ErrFormatMismatch：数据的实际格式与记录（或声明）的格式对不上，或根本认不出来。
	ErrFormatMismatch = errors.New("blob: image data does not match its declared format")
	// ErrUndecodable：格式对，但解不出来（损坏、截断、解码器不支持）。
	ErrUndecodable = errors.New("blob: image cannot be decoded")
	// ErrDecodeTimeout：解码超过了时限。
	ErrDecodeTimeout = errors.New("blob: image decoding timed out")
	// ErrMaskingFailed：涂黑这一步失败。调用方不得退回原图。
	ErrMaskingFailed = errors.New("blob: masking failed")
	// ErrScalingFailed：缩小失败。
	ErrScalingFailed = errors.New("blob: scaling failed")
)

// Limits 是解析外来图像字节时的上限：恶意或损坏的文件不能拖垮 Hub。
type Limits struct {
	// MaxBytes：文件字节数的上限。
	MaxBytes int
	// MaxDimension：宽、高各自的上限（像素）。
	MaxDimension int
	// MaxPixels：宽 × 高的上限。解码一张图占用的内存与它成正比（RGBA 每像素 4 字节，解码器内部另有同量级的平面）。
	MaxPixels int
	// DecodeTimeout：一次解码的时限。
	DecodeTimeout time.Duration
	// ConcurrentDecodes：同时进行的解码数上限。超时的解码停不下来（解码器不接受取消），
	// 它在跑完之前一直占着名额：失控的解码不会越积越多。
	ConcurrentDecodes int
}

// DefaultLimits：设备上传的是缩到"整屏 1080 高"的窗口画面，旧库里最大的是整屏截图；这里留了一个数量级的余量。
func DefaultLimits() Limits {
	return Limits{
		MaxBytes:          32 << 20,
		MaxDimension:      16384,
		MaxPixels:         40_000_000,
		DecodeTimeout:     20 * time.Second,
		ConcurrentDecodes: max(1, min(4, runtime.GOMAXPROCS(0)/2)),
	}
}

// Codec 按给定的上限解码与渲染图像。并发安全。
type Codec struct {
	limits Limits
	slots  chan struct{}
}

// NewCodec 返回一个编解码器；上限里为 0 的项取 DefaultLimits 的值。
func NewCodec(limits Limits) *Codec {
	defaults := DefaultLimits()
	if limits.MaxBytes <= 0 {
		limits.MaxBytes = defaults.MaxBytes
	}
	if limits.MaxDimension <= 0 {
		limits.MaxDimension = defaults.MaxDimension
	}
	if limits.MaxPixels <= 0 {
		limits.MaxPixels = defaults.MaxPixels
	}
	if limits.DecodeTimeout <= 0 {
		limits.DecodeTimeout = defaults.DecodeTimeout
	}
	if limits.ConcurrentDecodes <= 0 {
		limits.ConcurrentDecodes = defaults.ConcurrentDecodes
	}
	return &Codec{limits: limits, slots: make(chan struct{}, limits.ConcurrentDecodes)}
}

// Limits 返回生效的上限。
func (c *Codec) Limits() Limits { return c.limits }

// Info 是不解码像素就能读到的信息。
type Info struct {
	Format        Format
	Width, Height int
}

// guarded 执行一段解析代码，把 panic 变成错误：解码器是第三方或标准库的代码，输入是外来的字节。
func guarded[T any](parse func() (T, error)) (value T, err error) {
	defer func() {
		if recover() != nil {
			var zero T
			value, err = zero, ErrUndecodable
		}
	}()
	return parse()
}

// Probe 只读文件头：核对格式与 expecting 一致，取出尺寸并检查上限。不解码像素，开销很小。
func (c *Codec) Probe(data []byte, expecting Format) (Info, error) {
	if len(data) == 0 {
		return Info{}, ErrFormatMismatch
	}
	if len(data) > c.limits.MaxBytes {
		return Info{}, ErrTooLarge
	}
	actual, ok := Sniff(data)
	if !ok || !expecting.Valid() || actual != expecting {
		return Info{}, ErrFormatMismatch
	}
	config, err := guarded(func() (image.Config, error) {
		switch actual {
		case JPEG:
			return jpeg.DecodeConfig(bytes.NewReader(data))
		case PNG:
			return png.DecodeConfig(bytes.NewReader(data))
		default:
			return heic.DecodeConfig(bytes.NewReader(data))
		}
	})
	if err != nil || config.Width <= 0 || config.Height <= 0 {
		return Info{}, ErrUndecodable
	}
	if config.Width > c.limits.MaxDimension || config.Height > c.limits.MaxDimension ||
		config.Width > c.limits.MaxPixels/config.Height {
		return Info{}, ErrTooLarge
	}
	return Info{Format: actual, Width: config.Width, Height: config.Height}, nil
}

// Decode 解码一张图像。数据的实际格式必须与 expecting 一致（存储里记的格式与文件内容对不上时不解码）。
// 尺寸先从文件头检查；解码在单独的 goroutine 里做，受时限、并发名额与 ctx 约束，解码器的 panic 变成错误。
func (c *Codec) Decode(ctx context.Context, data []byte, expecting Format) (image.Image, error) {
	info, err := c.Probe(data, expecting)
	if err != nil {
		return nil, err
	}
	select {
	case c.slots <- struct{}{}:
	case <-ctx.Done():
		return nil, ctx.Err()
	}
	type result struct {
		img image.Image
		err error
	}
	done := make(chan result, 1)
	go func() {
		defer func() { <-c.slots }()
		img, err := guarded(func() (image.Image, error) {
			switch info.Format {
			case JPEG:
				return jpeg.Decode(bytes.NewReader(data))
			case PNG:
				return png.Decode(bytes.NewReader(data))
			default:
				// FrameSizeLimit：码流里声明的帧面积也受同一个上限约束（文件头里的尺寸可以与码流不一致）。
				// Threads: 1：一次解码只占一个核，并发由名额控制。
				return heic.Decode(bytes.NewReader(data), heic.Options{FrameSizeLimit: c.limits.MaxPixels, Threads: 1})
			}
		})
		done <- result{img, err}
	}()
	timer := time.NewTimer(c.limits.DecodeTimeout)
	defer timer.Stop()
	select {
	case r := <-done:
		if r.err != nil || r.img == nil {
			return nil, ErrUndecodable
		}
		// 解出来的尺寸必须就是文件头里说的：上限是按文件头检查的。
		if b := r.img.Bounds(); b.Dx() != info.Width || b.Dy() != info.Height {
			return nil, ErrUndecodable
		}
		return r.img, nil
	case <-timer.C:
		return nil, ErrDecodeTimeout
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}

// Downscaled 按最大高度等比缩小。本来就不超过 maxHeight 时返回原图；不放大。
// 缩小用面积平均（每个目标像素取它覆盖的源像素的平均值）：只做缩小时不产生锯齿，也不需要额外的依赖。
func Downscaled(img image.Image, maxHeight int) (image.Image, error) {
	bounds := img.Bounds()
	width, height := bounds.Dx(), bounds.Dy()
	if maxHeight <= 0 || width <= 0 || height <= 0 {
		return nil, ErrScalingFailed
	}
	if height <= maxHeight {
		return img, nil
	}
	scale := float64(maxHeight) / float64(height)
	scaledWidth := max(1, int(math.Round(float64(width)*scale)))
	src := toRGBA(img)
	dst := image.NewRGBA(image.Rect(0, 0, scaledWidth, maxHeight))
	for y := 0; y < maxHeight; y++ {
		y0 := y * height / maxHeight
		y1 := max(y0+1, (y+1)*height/maxHeight)
		for x := 0; x < scaledWidth; x++ {
			x0 := x * width / scaledWidth
			x1 := max(x0+1, (x+1)*width/scaledWidth)
			var r, g, b, a, n uint32
			for sy := y0; sy < y1; sy++ {
				row := src.Pix[sy*src.Stride+x0*4 : sy*src.Stride+x1*4]
				for i := 0; i < len(row); i += 4 {
					r += uint32(row[i])
					g += uint32(row[i+1])
					b += uint32(row[i+2])
					a += uint32(row[i+3])
					n++
				}
			}
			offset := y*dst.Stride + x*4
			dst.Pix[offset] = uint8((r + n/2) / n)
			dst.Pix[offset+1] = uint8((g + n/2) / n)
			dst.Pix[offset+2] = uint8((b + n/2) / n)
			dst.Pix[offset+3] = uint8((a + n/2) / n)
		}
	}
	return dst, nil
}

// toRGBA 把任意图像变成原点在 (0, 0) 的 *image.RGBA；已经是的原样返回。
func toRGBA(img image.Image) *image.RGBA {
	if rgba, ok := img.(*image.RGBA); ok && rgba.Rect.Min == (image.Point{}) {
		return rgba
	}
	bounds := img.Bounds()
	dst := image.NewRGBA(image.Rect(0, 0, bounds.Dx(), bounds.Dy()))
	draw.Draw(dst, dst.Rect, img, bounds.Min, draw.Src)
	return dst
}

// OutputJPEGQuality 是重新编码的输出的 JPEG 质量。
const OutputJPEGQuality = 85

// EncodeJPEG 把图像编码成 JPEG（标准库）。透明的像素按铺在黑底上处理。
func EncodeJPEG(img image.Image) ([]byte, error) {
	bounds := img.Bounds()
	if bounds.Dx() <= 0 || bounds.Dy() <= 0 {
		return nil, fmt.Errorf("blob: encode: empty image")
	}
	switch img.(type) {
	case *image.RGBA, *image.YCbCr, *image.Gray:
	default:
		// 标准库的编码器只对上面几种有快速路径，其余逐个像素经接口取色（HEIC 解出来的是 NRGBA），慢一倍、每像素一次分配。
		img = toRGBA(img)
	}
	var out bytes.Buffer
	if err := jpeg.Encode(&out, img, &jpeg.Options{Quality: OutputJPEGQuality}); err != nil {
		return nil, fmt.Errorf("blob: encode: %w", err)
	}
	return out.Bytes(), nil
}

// Rendered 是一次读取交付的图像。
type Rendered struct {
	Data          []byte
	Format        Format
	Width, Height int
}

// RenderOptions 是读取方对交付的图像的要求。
type RenderOptions struct {
	// MaxHeight：大于 0 时按这个高度等比缩小；0 表示不缩小；负数是错误。
	MaxHeight int
	// Accepts：读取方能显示的格式，其中必须有 JPEG（重新编码的输出总是 JPEG）；为空表示都能显示。
	Accepts []Format
}

// Render 是读取一张已存图像的完整流程：按记录的格式校验 → 把 boxes 涂黑 → 按要求缩小 → 编码。
//
//   - 没有要遮的、不需要缩小、读取方也能显示存储的格式时，**直接返回原文件的字节**
//     （只读文件头做格式与尺寸的校验，不解码也不重新编码）；
//   - 否则解码，结果统一编码成 JPEG。
//
// 错误：ErrFormatMismatch / ErrUndecodable / ErrTooLarge / ErrDecodeTimeout（读不出来）、
// ErrMaskingFailed（遮挡失败——不退回原图）、ErrScalingFailed。
func (c *Codec) Render(ctx context.Context, data []byte, stored Format, boxes []Box, opts RenderOptions) (Rendered, error) {
	if opts.MaxHeight < 0 {
		return Rendered{}, ErrScalingFailed
	}
	info, err := c.Probe(data, stored)
	if err != nil {
		return Rendered{}, err
	}
	if len(boxes) == 0 && (opts.MaxHeight == 0 || info.Height <= opts.MaxHeight) &&
		(len(opts.Accepts) == 0 || slices.Contains(opts.Accepts, info.Format)) {
		return Rendered{Data: data, Format: info.Format, Width: info.Width, Height: info.Height}, nil
	}
	img, err := c.Decode(ctx, data, stored)
	if err != nil {
		return Rendered{}, err
	}
	if len(boxes) > 0 {
		masked, err := Mask(img, boxes, DefaultPadding)
		if err != nil {
			return Rendered{}, err
		}
		img = masked
	}
	if opts.MaxHeight > 0 {
		if img, err = Downscaled(img, opts.MaxHeight); err != nil {
			return Rendered{}, err
		}
	}
	encoded, err := EncodeJPEG(img)
	if err != nil {
		// 遮挡之后编码不出来：同样不能退回原图。
		if len(boxes) > 0 {
			return Rendered{}, ErrMaskingFailed
		}
		return Rendered{}, ErrScalingFailed
	}
	return Rendered{Data: encoded, Format: JPEG, Width: img.Bounds().Dx(), Height: img.Bounds().Dy()}, nil
}
