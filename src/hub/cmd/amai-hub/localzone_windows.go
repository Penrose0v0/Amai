package main

import (
	"os"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
)

// Windows 的时区名（Tokyo Standard Time）不是 IANA 名：Go 在这里给出的 time.Local 没有名字，往年的夏令时也按今年的规则推算。
// 没有设置主时区时，"一天"的划分与助手的提示词都要一个具名的时区，所以启动时把它换成对应的 IANA 时区。
// 对应不出来（没有 icu.dll 的旧系统）时保留 Go 的缺省。
func init() {
	name := os.Getenv("TZ") // 与其他平台一样，显式给出的优先
	if name == "" {
		name = systemTimeZone()
	}
	if name == "" {
		return
	}
	if location, err := time.LoadLocation(name); err == nil {
		time.Local = location
	}
}

// systemTimeZone 是系统当前时区的 IANA 名，由系统自带的 ICU（icu.dll，Windows 10 1903 起）按时区与地区对应；得不到时为空。
func systemTimeZone() string {
	proc := windows.NewLazySystemDLL("icu.dll").NewProc("ucal_getDefaultTimeZone")
	if proc.Find() != nil {
		return ""
	}
	var name [128]uint16
	var status int32 // UErrorCode：大于 0 是错误，小于 0 是警告
	length, _, _ := proc.Call(uintptr(unsafe.Pointer(&name[0])), uintptr(len(name)), uintptr(unsafe.Pointer(&status)))
	if status > 0 || int32(length) <= 0 || int(int32(length)) > len(name) {
		return ""
	}
	return windows.UTF16ToString(name[:int32(length)])
}
