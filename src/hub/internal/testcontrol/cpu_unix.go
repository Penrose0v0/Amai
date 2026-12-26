//go:build amai_testcontrol && unix

package testcontrol

import (
	"syscall"
	"time"
)

// cpuSeconds 是这个进程与它已经回收的子进程各自的处理器时间（用户态 + 内核态）。
func cpuSeconds() (self, children float64, err error) {
	read := func(who int) (float64, error) {
		var usage syscall.Rusage
		if err := syscall.Getrusage(who, &usage); err != nil {
			return 0, err
		}
		return time.Duration(usage.Utime.Nano() + usage.Stime.Nano()).Seconds(), nil
	}
	if self, err = read(syscall.RUSAGE_SELF); err != nil {
		return 0, 0, err
	}
	children, err = read(syscall.RUSAGE_CHILDREN)
	return self, children, err
}
