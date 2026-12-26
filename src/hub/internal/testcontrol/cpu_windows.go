//go:build amai_testcontrol && windows

package testcontrol

import "golang.org/x/sys/windows"

// cpuSeconds 是这个进程的处理器时间（用户态 + 内核态）。Windows 不替父进程累计子进程的时间，children 总是 0。
func cpuSeconds() (self, children float64, err error) {
	var creation, exit, kernel, user windows.Filetime
	if err := windows.GetProcessTimes(windows.CurrentProcess(), &creation, &exit, &kernel, &user); err != nil {
		return 0, 0, err
	}
	// 这里的 Filetime 是一段时长（单位 100 纳秒），不是日期，不能用 Nanoseconds（它换算成 1970 年起的时刻）。
	ticks := func(t windows.Filetime) int64 { return int64(t.HighDateTime)<<32 | int64(t.LowDateTime) }
	return float64(ticks(kernel)+ticks(user)) / 1e7, 0, nil
}
