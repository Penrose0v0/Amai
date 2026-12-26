//go:build windows

package main

import (
	"fmt"
	"runtime"
	"syscall"
	"unsafe"

	"github.com/go-ole/go-ole"
	"golang.org/x/sys/windows"
)

var (
	user32   = windows.NewLazySystemDLL("user32.dll")
	kernel32 = windows.NewLazySystemDLL("kernel32.dll")
	dwmapi   = windows.NewLazySystemDLL("dwmapi.dll")
	shcore   = windows.NewLazySystemDLL("shcore.dll")
	d3d11    = windows.NewLazySystemDLL("d3d11.dll")
	oleaut32 = windows.NewLazySystemDLL("oleaut32.dll")
)

func call(dll *windows.LazyDLL, name string, a ...uintptr) uintptr {
	r, _, _ := dll.NewProc(name).Call(a...)
	return r
}

type hresult uint32

func (h hresult) Error() string { return fmt.Sprintf("%#08x", uint32(h)) }

func check(r uintptr) error {
	if int32(r) < 0 {
		return hresult(r)
	}
	return nil
}

// com 是没有现成绑定的 COM 对象：按虚表序号调用。序号与参数写错时编译器不会发现。
type com struct{ vtable *[128]uintptr }

func (c *com) call(index int, a ...uintptr) error {
	r, _, _ := syscall.SyscallN(c.vtable[index], append([]uintptr{uintptr(unsafe.Pointer(c))}, a...)...)
	runtime.KeepAlive(c)
	return check(r)
}

func (c *com) release() {
	if c != nil {
		syscall.SyscallN(c.vtable[2], uintptr(unsafe.Pointer(c)))
	}
}

func (c *com) query(iid string) (*com, error) {
	var out *com
	err := c.call(0, uintptr(unsafe.Pointer(ole.NewGUID(iid))), uintptr(unsafe.Pointer(&out)))
	return out, err
}

func asCOM(u *ole.IUnknown) *com { return (*com)(unsafe.Pointer(u)) }
