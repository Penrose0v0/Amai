//go:build windows

package claudecode

import (
	"os"
	"os/exec"
	"time"
)

// Windows 上没有进程组信号：只能结束子进程本身（它启动的进程不随之结束）。Hub 目前不在 Windows 上运行
// Claude Code，这里只保证能编译；真正支持时应改用 Job Object。

func setProcessGroup(*exec.Cmd) {}

func terminateGroup(pid int) { killGroup(pid) }

func killGroup(pid int) {
	if process, err := os.FindProcess(pid); err == nil {
		_ = process.Kill()
	}
}

func groupGone(int, time.Duration) bool { return true }

func exitDescription(cmd *exec.Cmd) (status int, signaled bool) {
	if cmd.ProcessState == nil {
		return -1, false
	}
	return cmd.ProcessState.ExitCode(), false
}

func isExecutableMode(os.FileInfo) bool { return true }
