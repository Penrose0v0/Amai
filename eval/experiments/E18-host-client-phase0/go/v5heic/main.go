// V5：纯 Go（github.com/gen2brain/h265）解码 ImageIO 产出的 HEIC；与 ImageIO 自己的解码结果逐像素比较。
// 另测：解码 → 涂黑一个矩形 → 标准库编码 JPEG 的整条路径耗时，以及畸形输入是否会 panic。
package main

import (
	"bytes"
	"fmt"
	"image"
	"image/color"
	"image/draw"
	"image/jpeg"
	"image/png"
	"math"
	"os"
	"path/filepath"
	"time"

	"github.com/gen2brain/h265/heic"
)

func main() {
	files, _ := filepath.Glob(filepath.Join(os.Args[1], "*.heic"))
	for _, p := range files {
		data, _ := os.ReadFile(p)
		t0 := time.Now()
		img, err := heic.Decode(bytes.NewReader(data))
		dt := time.Since(t0)
		if err != nil {
			fmt.Printf("%s: DECODE ERROR %v\n", filepath.Base(p), err)
			continue
		}
		b := img.Bounds()
		rf, _ := os.Open(p[:len(p)-5] + ".ref.png")
		ref, err := png.Decode(rf)
		rf.Close()
		line := fmt.Sprintf("%s: %d bytes, %dx%d, %T, decode %v", filepath.Base(p), len(data), b.Dx(), b.Dy(), img, dt.Round(time.Millisecond))
		if err == nil && ref.Bounds().Dx() == b.Dx() && ref.Bounds().Dy() == b.Dy() {
			var sum float64
			maxd, over8 := 0, 0
			for y := 0; y < b.Dy(); y++ {
				for x := 0; x < b.Dx(); x++ {
					r1, g1, b1, _ := img.At(b.Min.X+x, b.Min.Y+y).RGBA()
					r2, g2, b2, _ := ref.At(ref.Bounds().Min.X+x, ref.Bounds().Min.Y+y).RGBA()
					for _, d := range []int{int(r1>>8) - int(r2>>8), int(g1>>8) - int(g2>>8), int(b1>>8) - int(b2>>8)} {
						if d < 0 {
							d = -d
						}
						if d > maxd {
							maxd = d
						}
						if d > 8 {
							over8++
						}
						sum += float64(d * d)
					}
				}
			}
			mse := sum / float64(b.Dx()*b.Dy()*3)
			psnr := math.Inf(1)
			if mse > 0 {
				psnr = 10 * math.Log10(255*255/mse)
			}
			line += fmt.Sprintf(", vs ImageIO: PSNR %.1f dB, max diff %d, 分量差>8 的比例 %.4f%%", psnr, maxd, 100*float64(over8)/float64(b.Dx()*b.Dy()*3))
		} else {
			line += fmt.Sprintf(", ref mismatch/err: %v", err)
		}
		// 遮挡并输出 JPEG
		t1 := time.Now()
		dst := image.NewRGBA(b)
		draw.Draw(dst, b, img, b.Min, draw.Src)
		draw.Draw(dst, image.Rect(b.Min.X+b.Dx()/4, b.Min.Y+b.Dy()/4, b.Min.X+b.Dx()/2, b.Min.Y+b.Dy()/3), image.NewUniform(color.Black), image.Point{}, draw.Src)
		var out bytes.Buffer
		jpeg.Encode(&out, dst, &jpeg.Options{Quality: 82})
		line += fmt.Sprintf("; mask+JPEG %v → %d bytes", time.Since(t1).Round(time.Millisecond), out.Len())
		fmt.Println(line)

		// 畸形输入：截断与逐段翻转，只看是否 panic 或挂起
		panics, errs, oks := 0, 0, 0
		try := func(d []byte) {
			defer func() {
				if recover() != nil {
					panics++
				}
			}()
			if _, e := heic.Decode(bytes.NewReader(d)); e != nil {
				errs++
			} else {
				oks++
			}
		}
		if len(data) < 400000 {
			for i := 1; i <= 40; i++ {
				try(data[:len(data)*i/41])
				d := append([]byte{}, data...)
				for j := 0; j < 16; j++ {
					d[(i*7919+j*104729)%len(d)] ^= byte(1 << (j % 8))
				}
				try(d)
			}
			fmt.Printf("  畸形输入 80 例：panic %d，返回错误 %d，仍解出图像 %d\n", panics, errs, oks)
		}
	}
}
