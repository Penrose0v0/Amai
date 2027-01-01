//go:build windows

package main

import (
	"runtime"
	"unsafe"

	"golang.org/x/sys/windows"
)

type rect [4]int32

type window struct {
	hwnd    uintptr
	z       int
	title   string
	exe     string
	rect    rect
	cloaked bool
}

type monitor struct {
	handle uintptr
	rect   rect
	dpi    uint32
}

// 回调只能建立有限个且不释放，所以是包级变量。
var (
	enumHandles  []uintptr
	enumMonitors []monitor
	onWindow     = windows.NewCallback(func(hwnd, _ uintptr) uintptr { enumHandles = append(enumHandles, hwnd); return 1 })
	onMonitor    = windows.NewCallback(func(handle, _ uintptr, r *rect, _ uintptr) uintptr {
		var x, y uint32
		call(shcore, "GetDpiForMonitor", handle, 0, uintptr(unsafe.Pointer(&x)), uintptr(unsafe.Pointer(&y)))
		enumMonitors = append(enumMonitors, monitor{handle, *r, x})
		return 1
	})
)

func snapshot() ([]window, []monitor, error) {
	enumHandles, enumMonitors = nil, nil
	if call(user32, "EnumWindows", onWindow, 0) == 0 || call(user32, "EnumDisplayMonitors", 0, 0, onMonitor, 0) == 0 {
		return nil, nil, windows.GetLastError()
	}
	const extendedFrameBounds, cloakedAttribute = 9, 14
	var list []window
	for _, hwnd := range enumHandles {
		if call(user32, "IsWindowVisible", hwnd) == 0 || call(user32, "IsIconic", hwnd) != 0 {
			continue
		}
		w := window{hwnd: hwnd, z: len(list), exe: exeOf(hwnd)}
		var cloaked uint32
		call(dwmapi, "DwmGetWindowAttribute", hwnd, cloakedAttribute, uintptr(unsafe.Pointer(&cloaked)), 4)
		w.cloaked = cloaked != 0
		if err := check(call(dwmapi, "DwmGetWindowAttribute", hwnd, extendedFrameBounds, uintptr(unsafe.Pointer(&w.rect)), 16)); err != nil {
			return nil, nil, err
		}
		var title [512]uint16
		n := call(user32, "GetWindowTextW", hwnd, uintptr(unsafe.Pointer(&title)), 512)
		w.title = windows.UTF16ToString(title[:n])
		list = append(list, w)
	}
	return list, enumMonitors, nil
}

func exeOf(hwnd uintptr) string {
	var pid uint32
	call(user32, "GetWindowThreadProcessId", hwnd, uintptr(unsafe.Pointer(&pid)))
	process, err := windows.OpenProcess(windows.PROCESS_QUERY_LIMITED_INFORMATION, false, pid)
	if err != nil {
		return ""
	}
	defer windows.CloseHandle(process)
	var path [1024]uint16
	n := uint32(len(path))
	if windows.QueryFullProcessImageName(process, 0, &path[0], &n) != nil {
		return ""
	}
	return windows.UTF16ToString(path[:n])
}

type stats struct {
	privateMB, peakMB, cpuMS, goSysMB float64
	handles                           uint32
}

func processStats() (s stats) {
	me := windows.CurrentProcess()
	var mem struct {
		cb, pageFaults                                                          uint32
		peakWorkingSet, workingSet, a, b, c, d, pagefile, peakPagefile, private uintptr
	}
	mem.cb = uint32(unsafe.Sizeof(mem))
	call(kernel32, "K32GetProcessMemoryInfo", uintptr(me), uintptr(unsafe.Pointer(&mem)), uintptr(mem.cb))
	var a, b, kernel, user windows.Filetime
	windows.GetProcessTimes(me, &a, &b, &kernel, &user)
	ticks := func(f windows.Filetime) float64 {
		return float64(uint64(f.HighDateTime)<<32|uint64(f.LowDateTime)) / 10000
	}
	call(kernel32, "GetProcessHandleCount", uintptr(me), uintptr(unsafe.Pointer(&s.handles)))
	var m runtime.MemStats
	runtime.ReadMemStats(&m)
	s.privateMB, s.peakMB, s.cpuMS = float64(mem.private)/1048576, float64(mem.peakWorkingSet)/1048576, ticks(kernel)+ticks(user)
	s.goSysMB = float64(m.Sys-m.HeapReleased) / 1048576
	return s
}
