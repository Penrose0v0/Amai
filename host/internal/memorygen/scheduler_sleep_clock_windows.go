//go:build windows

package memorygen

import (
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
)

// awakeClock 是不含系统睡眠时间的单调钟。Windows 上 Go 运行时的单调钟读的是含睡眠的中断时间，不能用；
// 改读 QueryUnbiasedInterruptTime（单位 100 纳秒，不含睡眠与休眠）。依据见 scheduler_sleep.go。
// **没有在 Windows 设备上运行过**，只做了交叉编译检查。
//
// 取不到这个函数（或调用失败）时退回 Go 的单调钟：睡眠检测失效，其余不受影响。
func awakeClock() func() time.Duration {
	procedure := windows.NewLazySystemDLL("kernel32.dll").NewProc("QueryUnbiasedInterruptTime")
	if procedure.Find() != nil {
		return goMonotonicClock()
	}
	fallback := goMonotonicClock()
	failed := false
	return func() time.Duration {
		if failed {
			return fallback()
		}
		var ticks uint64
		ok, _, _ := procedure.Call(uintptr(unsafe.Pointer(&ticks)))
		if ok == 0 {
			// 之后一直用退回的时钟：两个起点不同的时钟不能混着读。SleepMeter 把这一次的倒退当作时钟来源更换。
			failed = true
			return fallback()
		}
		return time.Duration(ticks) * 100
	}
}
