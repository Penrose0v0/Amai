//go:build unix

package main

import (
	"errors"
	"os"
	"os/exec"
	"syscall"
)

func processAlive(pid int) bool {
	return pid > 0 && syscall.Kill(pid, 0) == nil
}

// detach：自己的会话，转发进程（随外部客户端）退出时 Host 不跟着收到信号；它按空闲时长自己退出。
func detach(cmd *exec.Cmd) {
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
}

// heldByOther：别的进程持有这个文件的 flock（App 的监管者在运行）。试着拿一下就放开；路径为空时为 false。
func heldByOther(path string) bool {
	if path == "" {
		return false
	}
	f, err := os.OpenFile(path, os.O_RDWR|os.O_CREATE, 0o600)
	if err != nil {
		return false
	}
	defer f.Close()
	if err := syscall.Flock(int(f.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		return errors.Is(err, syscall.EWOULDBLOCK)
	}
	_ = syscall.Flock(int(f.Fd()), syscall.LOCK_UN)
	return false
}
