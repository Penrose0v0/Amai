package main

import (
	"errors"
	"os"
	"os/exec"
	"syscall"

	"golang.org/x/sys/windows"
)

// parentProcess 返回一个报告父进程是否还在的函数。父进程退出后，本进程记着的父进程号不变，那个号码还会给别的进程用，
// 所以一开始就打开父进程，之后看这个句柄。打不开（父进程的权限更高）时总是报告还在：只能靠标准输入。
func parentProcess() (alive func() bool) {
	parent, err := openProcess(os.Getppid())
	if errors.Is(err, windows.ERROR_INVALID_PARAMETER) {
		return func() bool { return false }
	}
	if err != nil {
		return func() bool { return true }
	}
	// 父进程在这之前已经退出、号码换了主人：新的进程比本进程晚创建。
	if created(parent) > created(windows.CurrentProcess()) {
		_ = windows.CloseHandle(parent)
		return func() bool { return false }
	}
	return func() bool { return running(parent) }
}

func processAlive(pid int) bool {
	process, err := openProcess(pid)
	if err != nil {
		// 没有权限说明它在。
		return errors.Is(err, windows.ERROR_ACCESS_DENIED)
	}
	defer windows.CloseHandle(process)
	return running(process)
}

func openProcess(pid int) (windows.Handle, error) {
	return windows.OpenProcess(windows.SYNCHRONIZE|windows.PROCESS_QUERY_LIMITED_INFORMATION, false, uint32(pid))
}

func running(process windows.Handle) bool {
	state, err := windows.WaitForSingleObject(process, 0)
	return err == nil && state == uint32(windows.WAIT_TIMEOUT)
}

// created 是进程的创建时间；取不到时为 0。
func created(process windows.Handle) int64 {
	var creation, exit, kernel, user windows.Filetime
	if windows.GetProcessTimes(process, &creation, &exit, &kernel, &user) != nil {
		return 0
	}
	return creation.Nanoseconds()
}

// detach：没有控制台、自成一组，转发进程的控制台关闭或收到 Ctrl-C 时 Hub 不受影响；它按空闲时长自己退出。
func detach(cmd *exec.Cmd) {
	cmd.SysProcAttr = &syscall.SysProcAttr{CreationFlags: windows.DETACHED_PROCESS | windows.CREATE_NEW_PROCESS_GROUP}
}

// withoutWindow：外部客户端启动转发进程时常常没有控制台，不加这个标志，子命令会弹出一个控制台窗口。
func withoutWindow(cmd *exec.Cmd) {
	cmd.SysProcAttr = &syscall.SysProcAttr{CreationFlags: windows.CREATE_NO_WINDOW}
}
