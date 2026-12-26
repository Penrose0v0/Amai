//go:build unix

package claudecode

import (
	"os/signal"
	"syscall"
)

const executableSuffix = ""

// 子进程可以不理会"请退出"，要等强制结束；两种结局在 `process.exited` 里看得出来。
const (
	terminationCanBeIgnored = true
	terminatedDetail        = "status=15 reason=signal"
	killedDetail            = "status=9 reason=signal"
)

func ignoreTermination() { signal.Ignore(syscall.SIGTERM) }

// processGone 报告这个 pid 是否已经不存在（kill 0 得到 ESRCH）。
func processGone(pid int) bool {
	return syscall.Kill(pid, 0) == syscall.ESRCH
}
