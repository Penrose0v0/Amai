//go:build !windows

package memorygen

import "time"

// awakeClock 是不含系统睡眠时间的单调钟。macOS 与 Linux 上 Go 运行时的单调钟本身就不含睡眠
// （mach_absolute_time、CLOCK_MONOTONIC），直接用它；依据与验证情况见 scheduler_sleep.go。
func awakeClock() func() time.Duration { return goMonotonicClock() }
