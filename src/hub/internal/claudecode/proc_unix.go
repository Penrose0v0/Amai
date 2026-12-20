//go:build unix

package claudecode

import (
	"errors"
	"os"
	"os/exec"
	"syscall"
	"time"
)

// 子进程放进自己的进程组：结束时连同它启动的进程一起结束（Swift 的 Process.terminate 只给子进程本身发信号）。

func setProcessGroup(cmd *exec.Cmd) {
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
}

// terminateGroup 请整个进程组退出（SIGTERM）。
func terminateGroup(pid int) { _ = syscall.Kill(-pid, syscall.SIGTERM) }

// killGroup 强制结束整个进程组（SIGKILL）。
func killGroup(pid int) { _ = syscall.Kill(-pid, syscall.SIGKILL) }

// groupGone 等进程组里不再有任何进程，最多等 limit。组长退出之后组里可能还有它启动的进程。
func groupGone(pid int, limit time.Duration) bool {
	deadline := time.Now().Add(limit)
	for {
		if err := syscall.Kill(-pid, 0); errors.Is(err, syscall.ESRCH) {
			return true
		}
		if !time.Now().Before(deadline) {
			return false
		}
		time.Sleep(5 * time.Millisecond)
	}
}

// exitDescription：退出码，或结束它的信号的编号（对应 Process.terminationStatus / terminationReason）。
func exitDescription(cmd *exec.Cmd) (status int, signaled bool) {
	if cmd.ProcessState == nil {
		return -1, false
	}
	if ws, ok := cmd.ProcessState.Sys().(syscall.WaitStatus); ok && ws.Signaled() {
		return int(ws.Signal()), true
	}
	return cmd.ProcessState.ExitCode(), false
}

// isExecutableMode 对应 FileManager.isExecutableFile：有任何执行位。
func isExecutableMode(info os.FileInfo) bool { return info.Mode()&0o111 != 0 }
