// Package blobtest 提供图像测试用的合成画面，供 internal/blob 与 internal/store 的测试共用。只含合成内容。
//
// 与 Tests/AmaiStoreTests/ImageStoreTests.swift 开头的 syntheticScreen / gray / near 对应：
// Swift 用 CoreGraphics 画，这里直接填像素，得到同样布局的画面。
package blobtest

import (
	"bytes"
	"image"
	"image/color"
	"image/draw"
	"image/jpeg"
	"image/png"
	"math"
)

// Screen 画一张白底的"屏幕"：每一行文字的位置（x 10%–60%，第 i 行 y 从 5i% 起、高 3%）上是一条灰色（128）的"文字"，
// 与测试里内容块的坐标一致。variant 大于 0 时在右下角画一块深浅随 variant 变化的色块，用来得到内容不同的画面。
// 400×300 时第 i 行占 x 40–239、y 15i–15i+8。
func Screen(lines, variant, width, height int) *image.RGBA {
	img := image.NewRGBA(image.Rect(0, 0, width, height))
	draw.Draw(img, img.Rect, image.NewUniform(color.White), image.Point{}, draw.Src)
	w, h := float64(width), float64(height)
	px := func(v float64) int { return int(math.Round(v)) }
	text := image.NewUniform(color.RGBA{128, 128, 128, 255})
	for line := 0; line < lines; line++ {
		top := 0.05 * float64(line) * h
		draw.Draw(img, image.Rect(px(0.1*w), px(top), px(0.6*w), px(top+0.03*h)), text, image.Point{}, draw.Src)
	}
	if variant > 0 {
		v := uint8(math.Round(255 * (0.2 + 0.1*float64(variant%6))))
		draw.Draw(img, image.Rect(px(0.7*w), px(0.8*h), px(0.9*w), height), image.NewUniform(color.RGBA{v, v, v, 255}), image.Point{}, draw.Src)
	}
	return img
}

// DefaultScreen 是三行文字、400×300 的画面。
func DefaultScreen(variant int) *image.RGBA { return Screen(3, variant, 400, 300) }

// Gray 返回 (x, y) 处的红色分量（画面都是灰度的），y 从上往下数。
func Gray(img image.Image, x, y int) int {
	b := img.Bounds()
	r, _, _, _ := img.At(b.Min.X+x, b.Min.Y+y).RGBA()
	return int(r >> 8)
}

// CodecTolerance 是有损编码之后的像素与预期值的允许误差。
const CodecTolerance = 12

// Near 报告 value 是否在 expected 的 tolerance 之内。
func Near(value, expected, tolerance int) bool {
	d := value - expected
	return d >= -tolerance && d <= tolerance
}

// PNG 把图像编码成 PNG（无损）。
func PNG(img image.Image) []byte {
	var out bytes.Buffer
	if err := png.Encode(&out, img); err != nil {
		panic(err)
	}
	return out.Bytes()
}

// JPEG 把图像编码成 JPEG。
func JPEG(img image.Image, quality int) []byte {
	var out bytes.Buffer
	if err := jpeg.Encode(&out, img, &jpeg.Options{Quality: quality}); err != nil {
		panic(err)
	}
	return out.Bytes()
}

// MustDecode 解码 PNG 或 JPEG（测试里用来检查交付的图像）。
func MustDecode(data []byte) image.Image {
	img, _, err := image.Decode(bytes.NewReader(data))
	if err != nil {
		panic(err)
	}
	return img
}
