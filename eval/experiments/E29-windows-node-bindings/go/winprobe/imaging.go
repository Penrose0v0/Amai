//go:build windows

package main

import (
	"bytes"
	"image"
	"image/jpeg"
)

type frame struct {
	width, height int
	pixels        []byte // BGRA
}

func (f frame) clamp(r rect) (x0, y0, x1, y1 int) {
	c := func(v int32, limit int) int { return min(max(int(v), 0), limit) }
	return c(r[0], f.width), c(r[1], f.height), c(r[2], f.width), c(r[3], f.height)
}

func (f frame) clone() frame { f.pixels = bytes.Clone(f.pixels); return f }

func (f frame) blackout(r rect) {
	x0, y0, x1, y1 := f.clamp(rect{r[0] - 1, r[1] - 1, r[2] + 1, r[3] + 1})
	for y := y0; y < y1; y++ {
		line := f.pixels[(y*f.width+x0)*4 : (y*f.width+x1)*4]
		clear(line)
		for i := 3; i < len(line); i += 4 {
			line[i] = 255
		}
	}
}

func (f frame) crop(r rect) frame {
	x0, y0, x1, y1 := f.clamp(r)
	out := frame{x1 - x0, y1 - y0, make([]byte, 0, (x1-x0)*(y1-y0)*4)}
	for y := y0; y < y1; y++ {
		out.pixels = append(out.pixels, f.pixels[(y*f.width+x0)*4:(y*f.width+x1)*4]...)
	}
	return out
}

func (f frame) fingerprint() []byte {
	const n = 128
	var sum [n * n]uint64
	var count [n * n]uint32
	for y := range f.height {
		gy := y * n / f.height
		row := f.pixels[y*f.width*4 : (y+1)*f.width*4]
		for x := 0; x < f.width; x++ {
			p := row[x*4 : x*4+4 : x*4+4]
			cell := gy*n + x*n/f.width
			sum[cell] += (uint64(p[2])*77 + uint64(p[1])*150 + uint64(p[0])*29) >> 8
			count[cell]++
		}
	}
	out := make([]byte, n*n)
	for i := range out {
		out[i] = byte(sum[i] / uint64(max(count[i], 1)))
	}
	return out
}

func (f frame) countColor(red, green, blue byte, tolerance int) (n int) {
	near := func(a, b byte) bool { d := int(a) - int(b); return d <= tolerance && -d <= tolerance }
	for i := 0; i < len(f.pixels); i += 4 {
		if near(f.pixels[i+2], red) && near(f.pixels[i+1], green) && near(f.pixels[i], blue) {
			n++
		}
	}
	return n
}

func (f frame) jpeg(quality int) []byte {
	img := &image.RGBA{Pix: make([]byte, len(f.pixels)), Stride: f.width * 4, Rect: image.Rect(0, 0, f.width, f.height)}
	for i := 0; i < len(f.pixels); i += 4 {
		img.Pix[i], img.Pix[i+1], img.Pix[i+2], img.Pix[i+3] = f.pixels[i+2], f.pixels[i+1], f.pixels[i], 255
	}
	var out bytes.Buffer
	jpeg.Encode(&out, img, &jpeg.Options{Quality: quality})
	return out.Bytes()
}
