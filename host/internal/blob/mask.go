package blob

import (
	"image"
	"math"
)

// Box 是要涂黑的区域：相对图像归一化，原点左上。对应 OCRBox。
type Box struct {
	X, Y, Width, Height float64
}

// DefaultPadding 是框向外扩的比例（相对图像的宽 / 高）。内容块按位置去重时坐标量化到千分之一，
// 同一个块在不同截图里的实际位置可能差这么多；外扩必须盖过它，否则文字的边缘会露出来。
// 对应 ImageMasking.defaultPadding。
const DefaultPadding = 0.004

// Mask 返回把 boxes 涂成纯黑之后的新图像（不是模糊——模糊可以被还原）。原图不变。
// 任何一步失败都返回 ErrMaskingFailed：调用方必须把它当作"这张图不能提供"，而不是退回原图。
//
// 矩形的算法与 ImageMasking.mask 逐步相同（它在原点位于左下角的坐标系里计算，这里照样算完再翻回左上角）：
// 框向四周外扩 padding，再向外取整到整像素——宁可多遮一行像素。
func Mask(img image.Image, boxes []Box, padding float64) (*image.RGBA, error) {
	bounds := img.Bounds()
	width, height := bounds.Dx(), bounds.Dy()
	if width <= 0 || height <= 0 {
		return nil, ErrMaskingFailed
	}
	// 总是复制一份：原图不变。
	out := image.NewRGBA(image.Rect(0, 0, width, height))
	src := toRGBA(img)
	copy(out.Pix, src.Pix)
	// 输出是不透明的（Swift 画进 noneSkipLast 的位图）。
	for i := 3; i < len(out.Pix); i += 4 {
		out.Pix[i] = 0xFF
	}
	w, h := float64(width), float64(height)
	for _, box := range boxes {
		for _, v := range []float64{box.X, box.Y, box.Width, box.Height} {
			if math.IsNaN(v) || math.IsInf(v, 0) {
				return nil, ErrMaskingFailed
			}
		}
		x := (box.X - padding) * w
		rectWidth := (box.Width + 2*padding) * w
		rectHeight := (box.Height + 2*padding) * h
		// 左下角原点下矩形的下边。
		y := (1 - box.Y - box.Height - padding) * h
		left := math.Floor(x)
		right := left + math.Ceil(rectWidth+1)
		bottom := math.Floor(y)
		top := bottom + math.Ceil(rectHeight+1)
		// 与图像求交（仍在左下角原点的坐标系里）。
		left, right = math.Max(left, 0), math.Min(right, w)
		bottom, top = math.Max(bottom, 0), math.Min(top, h)
		// 框完全落在图像之外：多半是坐标系弄错了。返回一张什么都没遮的"已遮挡"图像比失败更危险。
		if !(right > left) || !(top > bottom) {
			return nil, ErrMaskingFailed
		}
		// 翻回左上角原点：行号 = 高度 − 左下角坐标。
		x0, x1 := int(left), int(right)
		y0, y1 := height-int(top), height-int(bottom)
		for row := y0; row < y1; row++ {
			line := out.Pix[row*out.Stride+x0*4 : row*out.Stride+x1*4]
			for i := 0; i < len(line); i += 4 {
				line[i], line[i+1], line[i+2], line[i+3] = 0, 0, 0, 0xFF
			}
		}
	}
	return out, nil
}
