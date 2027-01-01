//go:build windows

package main

import (
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
)

var foreground, rawKeys, rawMouse int

var (
	onEvent = windows.NewCallback(func(hook, event, hwnd, object, child, thread, at uintptr) uintptr { foreground++; return 0 })
	onInput = windows.NewCallback(func(hwnd, message, w, l uintptr) uintptr {
		if message == 0xFF { // WM_INPUT
			var header struct {
				kind, size     uint32
				device, wParam uintptr
			}
			size := uint32(unsafe.Sizeof(header))
			// 只取头部（RID_HEADER）：键值不会读进本进程。
			call(user32, "GetRawInputData", l, 0x10000005, uintptr(unsafe.Pointer(&header)), uintptr(unsafe.Pointer(&size)), uintptr(size))
			switch header.kind {
			case 1:
				rawKeys++
			case 0:
				rawMouse++
			}
		}
		return call(user32, "DefWindowProcW", hwnd, message, w, l)
	})
)

func runEvents() (map[string]any, error) {
	// 主线程已锁定：窗口、钩子与消息循环必须在同一个系统线程上。
	hook := call(user32, "SetWinEventHook", 3, 3, 0, onEvent, 0, 0, 0)
	name, _ := windows.UTF16PtrFromString("AmaiProbeInput")
	class := struct {
		style                                                   uint32
		proc                                                    uintptr
		clsExtra, wndExtra                                      int32
		instance, icon, cursor, background, menuName, className uintptr
	}{proc: onInput, className: uintptr(unsafe.Pointer(name))}
	call(user32, "RegisterClassW", uintptr(unsafe.Pointer(&class)))
	const messageOnly = ^uintptr(2) // HWND_MESSAGE = -3
	hwnd := call(user32, "CreateWindowExW", 0, uintptr(unsafe.Pointer(name)), 0, 0, 0, 0, 0, 0, messageOnly, 0, 0, 0)
	type rawDevice struct {
		page, usage uint16
		flags       uint32
		target      uintptr
	}
	devices := []rawDevice{{1, 2, 0x100, hwnd}, {1, 6, 0x100, hwnd}}
	if hwnd == 0 || call(user32, "RegisterRawInputDevices", uintptr(unsafe.Pointer(&devices[0])), 2, unsafe.Sizeof(devices[0])) == 0 {
		return nil, windows.GetLastError()
	}
	// INPUT 是 40 字节的联合体，字段位置手工对齐。
	type mouseInput struct {
		kind, _           uint32
		dx, dy            int32
		data, flags, time uint32
		_                 uint32
		extra             uintptr
	}
	type keyInput struct {
		kind, _     uint32
		vk, scan    uint16
		flags, time uint32
		_           uint32
		extra       uintptr
		_           [8]byte
	}
	mouse := mouseInput{dx: 1, flags: 1}
	down, up := keyInput{kind: 1, vk: 0x7E}, keyInput{kind: 1, vk: 0x7E, flags: 2}
	sent := call(user32, "SendInput", 1, uintptr(unsafe.Pointer(&mouse)), unsafe.Sizeof(mouse)) +
		call(user32, "SendInput", 1, uintptr(unsafe.Pointer(&down)), unsafe.Sizeof(down)) +
		call(user32, "SendInput", 1, uintptr(unsafe.Pointer(&up)), unsafe.Sizeof(up))
	var m [64]byte
	for until := time.Now().Add(1800 * time.Millisecond); time.Now().Before(until); time.Sleep(5 * time.Millisecond) {
		for call(user32, "PeekMessageW", uintptr(unsafe.Pointer(&m)), 0, 0, 0, 1) != 0 {
			call(user32, "DispatchMessageW", uintptr(unsafe.Pointer(&m)))
		}
	}
	last := struct{ size, at uint32 }{size: 8}
	call(user32, "GetLastInputInfo", uintptr(unsafe.Pointer(&last)))
	idle := uint32(call(kernel32, "GetTickCount")) - last.at
	call(user32, "UnhookWinEvent", hook)
	call(user32, "DestroyWindow", hwnd)
	return map[string]any{"foreground": foreground, "sent": sent, "raw_keys": rawKeys, "raw_mouse": rawMouse, "idle_ms": idle}, nil
}
