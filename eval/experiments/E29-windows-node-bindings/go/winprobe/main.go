//go:build windows

// E29：Windows 原生感知探针（Go，winrt-go 生成的绑定 + 手写虚表）。与 ../rust 的探针做同样的事、输出同样的 JSON。
package main

import (
	"encoding/json"
	"fmt"
	"os"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/go-ole/go-ole"
	"github.com/saltosystems/winrt-go/windows/media/ocr"
)

type object = map[string]any

func ms(t time.Time) float64 { return float64(time.Since(t).Microseconds()) / 1000 }

func main() {
	runtime.LockOSThread()
	call(user32, "SetProcessDpiAwarenessContext", ^uintptr(3))
	if err := ole.RoInitialize(1); err != nil {
		panic(err)
	}
	loops := 100
	if len(os.Args) > 1 {
		loops, _ = strconv.Atoi(os.Args[1])
	}
	out := object{"impl": "go", "arch": runtime.GOARCH}
	step := func(name string, f func() (object, error)) {
		defer func() {
			if p := recover(); p != nil {
				out[name] = object{"panic": fmt.Sprint(p)}
			}
		}()
		if v, err := f(); err != nil {
			out[name] = object{"error": err.Error()}
		} else {
			out[name] = v
		}
	}
	defer func() {
		text, _ := json.MarshalIndent(out, "", "  ")
		fmt.Println(string(text))
	}()

	t := time.Now()
	list, monitors, err := snapshot()
	if err != nil {
		out["windows"] = object{"error": err.Error()}
		return
	}
	listMS := ms(t)
	find := func(title string) *window {
		if i := slices.IndexFunc(list, func(w window) bool { return strings.HasPrefix(w.title, title) }); i >= 0 {
			return &list[i]
		}
		return nil
	}
	public, secret, affinity, hung := find("Amai Probe Public"), find("Amai Probe Secret"), find("Amai Probe Affinity"), find("Amai Probe Hung")
	fixtures, screens := []object{}, []object{}
	for _, w := range []*window{public, secret, affinity, hung} {
		if w != nil {
			fixtures = append(fixtures, object{"title": w.title, "z": w.z, "rect": w.rect, "exe": w.exe[strings.LastIndex(w.exe, `\`)+1:], "cloaked": w.cloaked})
		}
	}
	for _, m := range monitors {
		screens = append(screens, object{"rect": m.rect, "dpi": m.dpi})
	}
	out["windows"] = object{"ms": listMS, "count": len(list), "monitors": screens, "fixtures": fixtures}

	// 只截合成窗口所在的显示器；合成窗口不齐就不截图。
	if public == nil || secret == nil {
		out["error"] = "fixture windows not found; nothing captured"
		return
	}
	at := slices.IndexFunc(monitors, func(m monitor) bool {
		return m.rect[0] <= public.rect[0] && public.rect[0] < m.rect[2] && m.rect[1] <= public.rect[1] && public.rect[1] < m.rect[3]
	})
	if at < 0 {
		out["error"] = "no monitor contains the fixture; nothing captured"
		return
	}
	screen := monitors[at]
	origin := screen.rect
	local := func(r rect) rect { return rect{r[0] - origin[0], r[1] - origin[1], r[2] - origin[0], r[3] - origin[1]} }
	var first frame
	step("capture", func() (object, error) {
		g, err := newGrabber(screen)
		if err != nil {
			return nil, err
		}
		defer g.close()
		t := time.Now()
		if first, err = g.grab(); err != nil {
			return nil, err
		}
		firstMS := ms(t)
		var times []float64
		for range 10 {
			t := time.Now()
			if _, err := grabOnce(newGrabber(screen)); err != nil {
				return nil, err
			}
			times = append(times, ms(t))
		}
		slices.Sort(times)
		return object{"size": []int{first.width, first.height}, "first_ms": firstMS, "one_shot_median_ms": times[5], "one_shot_max_ms": times[9],
			"border_disabled": g.borderDisabled, "affinity_magenta_pixels": first.countColor(255, 0, 255, 4)}, nil
	})

	if first.pixels != nil {
		step("redaction", func() (object, error) {
			masked := first.clone()
			t := time.Now()
			masked.blackout(local(secret.rect))
			blackoutMS := ms(t)
			t = time.Now()
			masked.fingerprint()
			fingerprintMS := ms(t)
			t = time.Now()
			encoded := masked.jpeg(80)
			v := object{"blackout_ms": blackoutMS, "fingerprint_ms": fingerprintMS, "jpeg_ms": ms(t), "jpeg_bytes": len(encoded)}
			for name, f := range map[string]frame{"secret_readable_before": first, "secret_readable_after": masked} {
				r, err := recognize(f.crop(local(secret.rect)), "en-US")
				if err != nil {
					return nil, err
				}
				v[name] = strings.Contains(strings.ToUpper(r.text), "SECRET")
			}
			return v, nil
		})
	}

	// 识别出的文字会写进结果，所以图像只来自逐窗口截取：盖在上面的真实窗口不会进来。
	step("ocr", func() (object, error) {
		image, err := grabOnce(newWindowGrabber(public.hwnd))
		if err != nil {
			return nil, err
		}
		languages, err := ocrLanguages()
		if err != nil {
			return nil, err
		}
		limit, err := ocr.OcrEngineGetMaxImageDimension()
		v := object{"languages": languages, "max_dimension": limit}
		for _, language := range []string{"en-US", "zh-Hans-CN", "ja"} {
			t := time.Now()
			if r, err := recognize(image, language); err != nil {
				v[language] = object{"error": err.Error()}
			} else {
				v[language] = object{"ms": ms(t), "lines": r.lines, "words": r.words, "text": r.text}
			}
		}
		return v, err
	})

	step("window_capture", func() (object, error) {
		var image frame
		var times []float64
		for range 10 {
			t := time.Now()
			var err error
			if image, err = grabOnce(newWindowGrabber(public.hwnd)); err != nil {
				return nil, err
			}
			times = append(times, ms(t))
		}
		slices.Sort(times)
		r, err := recognize(image, "en-US")
		text := strings.ToUpper(r.text)
		return object{"size": []int{image.width, image.height}, "one_shot_median_ms": times[5], "one_shot_max_ms": times[9],
			"own_text": strings.Contains(text, "GARDEN"), "secret_leaked": strings.Contains(text, "SECRET")}, err
	})

	step("uia", func() (object, error) {
		reader, err := newUIAReader(250)
		if err != nil {
			return nil, err
		}
		v := object{}
		if public != nil {
			t := time.Now()
			result, err := reader.read(public.hwnd, 2000)
			if err != nil {
				return nil, err
			}
			v["public"] = object{"ms": ms(t), "nodes": result.nodes, "chars": utf8.RuneCountInString(result.text), "text": result.text}
		}
		if hung != nil {
			t := time.Now()
			result, err := reader.read(hung.hwnd, 2000)
			outcome := fmt.Sprintf("ok nodes=%d", result.nodes)
			if err != nil {
				outcome = err.Error()
			}
			v["hung"] = object{"ms": ms(t), "outcome": outcome}
		}
		return v, nil
	})

	step("events", runEvents)

	step("soak", func() (object, error) {
		before := processStats()
		t := time.Now()
		for range loops {
			f, err := grabOnce(newGrabber(screen))
			if err != nil {
				return nil, err
			}
			recognize(f.crop(local(public.rect)), "en-US")
		}
		wall := ms(t)
		after := processStats()
		n := float64(loops)
		return object{"loops": loops, "wall_ms_per_loop": wall / n, "cpu_ms_per_loop": (after.cpuMS - before.cpuMS) / n,
			"private_mb_before": before.privateMB, "private_mb_after": after.privateMB, "peak_working_set_mb": after.peakMB,
			"go_runtime_mb_after": after.goSysMB, "handles_before": before.handles, "handles_after": after.handles}, nil
	})
}
