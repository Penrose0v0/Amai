//go:build unix

package claudecode

import (
	"errors"
	"os/exec"
	"syscall"
	"time"
)

// processGroup 是子进程所在的进程组（组号就是子进程的 pid）：结束时连同它启动的进程一起结束
// （Swift 的 Process.terminate 只给子进程本身发信号）。
type processGroup struct{ leader int }

// startInGroup 启动子进程，让它自成一组。失败时没有任何东西需要清理。
func startInGroup(cmd *exec.Cmd) (*processGroup, error) {
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	if err := cmd.Start(); err != nil {
		return nil, err
	}
	return &processGroup{leader: cmd.Process.Pid}, nil
}

// terminate 请整个组退出（SIGTERM）。
func (g *processGroup) terminate() { _ = syscall.Kill(-g.leader, syscall.SIGTERM) }

// kill 强制结束整个组（SIGKILL）。
func (g *processGroup) kill() { _ = syscall.Kill(-g.leader, syscall.SIGKILL) }

// waitEmpty 等组里不再有任何进程，最多等 limit。组长退出之后组里可能还有它启动的进程。
func (g *processGroup) waitEmpty(limit time.Duration) bool {
	deadline := time.Now().Add(limit)
	for {
		if err := syscall.Kill(-g.leader, 0); errors.Is(err, syscall.ESRCH) {
			return true
		}
		if !time.Now().Before(deadline) {
			return false
		}
		time.Sleep(5 * time.Millisecond)
	}
}

// release 不再需要这个组。
func (g *processGroup) release() {}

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
