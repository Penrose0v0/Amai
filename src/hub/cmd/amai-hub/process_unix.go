//go:build unix

package main

import (
	"os"
	"os/exec"
	"syscall"
)

// parentProcess 返回一个报告父进程是否还在的函数。父进程退出后本进程被重新收养，getppid 随之改变（macOS 上变成 launchd 的 1）；
// 一开始就是 1 的，启动它的进程在那之前已经退出。
func parentProcess() (alive func() bool) {
	parent := os.Getppid()
	return func() bool { return parent > 1 && os.Getppid() == parent }
}

func processAlive(pid int) bool {
	return pid > 0 && syscall.Kill(pid, 0) == nil
}

// detach：自己的会话，转发进程（随外部客户端）退出时 Hub 不跟着收到信号；它按空闲时长自己退出。
func detach(cmd *exec.Cmd) {
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
}

// withoutWindow：只在 Windows 上有意义。
func withoutWindow(*exec.Cmd) {}
