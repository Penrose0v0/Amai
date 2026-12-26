//go:build windows

// E29 的合成窗口。全部内容是编造的；探针只读这些窗口的文字。
//
//	Public    一个多行编辑框（中英日文字）
//	Secret    盖住 Public 右下角的一部分，模拟"被排除的窗口"
//	Affinity  品红色，设了 WDA_EXCLUDEFROMCAPTURE：不应该出现在截图里
//	Hung      属于一个不再处理消息的线程，模拟卡死的应用
//
// 每 500 ms 在 Public 与 Secret 之间切换一次前台，供事件探针计数。
package main

import (
	"os"
	"runtime"
	"strconv"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
)

var (
	user32    = windows.NewLazySystemDLL("user32.dll")
	gdi32     = windows.NewLazySystemDLL("gdi32.dll")
	call      = func(name string, a ...uintptr) uintptr { r, _, _ := user32.NewProc(name).Call(a...); return r }
	brushes   = map[uintptr]uintptr{}
	className = u("AmaiProbeFixture")
)

func u(s string) uintptr { p, _ := windows.UTF16PtrFromString(s); return uintptr(unsafe.Pointer(p)) }

type wndClass struct {
	style                                                   uint32
	proc                                                    uintptr
	clsExtra, wndExtra                                      int32
	instance, icon, cursor, background, menuName, className uintptr
}

type msg struct {
	hwnd           uintptr
	message        uint32
	wParam, lParam uintptr
	time           uint32
	x, y           int32
	private        uint32
}

func proc(hwnd, message, w, l uintptr) uintptr {
	const wmEraseBkgnd = 0x14
	if brush, ok := brushes[hwnd]; ok && message == wmEraseBkgnd {
		var rect [4]int32
		call("GetClientRect", hwnd, uintptr(unsafe.Pointer(&rect)))
		call("FillRect", w, uintptr(unsafe.Pointer(&rect)), brush)
		return 1
	}
	return call("DefWindowProcW", hwnd, message, w, l)
}

func window(title string, x, y, w, h int, color uint32) uintptr {
	const overlappedVisible, topmost = 0x00CF0000 | 0x10000000, 0x8
	hwnd := call("CreateWindowExW", topmost, className, u(title), overlappedVisible, uintptr(x), uintptr(y), uintptr(w), uintptr(h), 0, 0, 0, 0)
	if color != 0 {
		brush, _, _ := gdi32.NewProc("CreateSolidBrush").Call(uintptr(color))
		brushes[hwnd] = brush
		call("InvalidateRect", hwnd, 0, 1)
	}
	return hwnd
}

func edit(parent uintptr, text string, w, h int) {
	const childVisibleMultiline = 0x40000000 | 0x10000000 | 0x4
	child := call("CreateWindowExW", 0, u("EDIT"), u(text), childVisibleMultiline, 10, 10, uintptr(w), uintptr(h), parent, 0, 0, 0)
	font, _, _ := gdi32.NewProc("CreateFontW").Call(28, 0, 0, 0, 400, 0, 0, 0, 1, 0, 0, 5, 0, u("Segoe UI"))
	call("SendMessageW", child, 0x30, font, 1)
}

func pump(until time.Time, tick func()) {
	var m msg
	next := time.Now()
	for time.Now().Before(until) {
		for call("PeekMessageW", uintptr(unsafe.Pointer(&m)), 0, 0, 0, 1) != 0 {
			call("TranslateMessage", uintptr(unsafe.Pointer(&m)))
			call("DispatchMessageW", uintptr(unsafe.Pointer(&m)))
		}
		if tick != nil && time.Now().After(next) {
			tick()
			next = time.Now().Add(500 * time.Millisecond)
		}
		time.Sleep(5 * time.Millisecond)
	}
}

func main() {
	runtime.LockOSThread()
	seconds := 60
	if len(os.Args) > 1 {
		seconds, _ = strconv.Atoi(os.Args[1])
	}
	call("SetProcessDpiAwarenessContext", ^uintptr(3)) // PER_MONITOR_AWARE_V2 = -4
	class := wndClass{proc: windows.NewCallback(proc), background: 6, className: className}
	call("RegisterClassW", uintptr(unsafe.Pointer(&class)))

	public := window("Amai Probe Public", 40, 40, 640, 380, 0)
	edit(public, "Quarterly planning notes for the garden club\r\nMeeting moved to Thursday 14:30 in room 208\r\n"+
		"季度计划：周四下午两点半开会\r\n園芸クラブの予定は木曜日です\r\nInvoice 48213 total 1,250.75", 590, 300)
	affinity := window("Amai Probe Affinity", 720, 40, 260, 200, 0xFF00FF)
	ok := call("SetWindowDisplayAffinity", affinity, 0x11) // WDA_EXCLUDEFROMCAPTURE
	secret := window("Amai Probe Secret", 420, 300, 420, 200, 0)
	edit(secret, "SECRET BANK VAULT 7731", 370, 120)
	go func() {
		runtime.LockOSThread()
		window("Amai Probe Hung", 720, 520, 260, 160, 0)
		pump(time.Now().Add(time.Second), nil)
		time.Sleep(time.Hour)
	}()

	println("ready affinity=", ok)
	front := []uintptr{public, secret}
	n := 0
	pump(time.Now().Add(time.Duration(seconds)*time.Second), func() {
		call("SetForegroundWindow", front[n%2])
		// 前台来回切换，但 Secret 始终画在 Public 上面。
		call("SetWindowPos", secret, 0, 0, 0, 0, 0, 0x1|0x2|0x10)
		n++
	})
}
