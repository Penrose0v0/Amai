//go:build windows

package claudecode

import (
	"os/exec"
	"testing"
)

// Hub 自己被强行结束（没有机会收尾）：`claude` 与它启动的进程也随之结束。
func TestProcessGroup_EndsWithTheProcessThatStartedIt(t *testing.T) {
	executable, dir := placeFakeClaude(t, "hang")
	hub := exec.Command(executable, fakeHubArgument)
	if err := hub.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() { _ = hub.Wait() }()
	defer func() { _ = hub.Process.Kill() }()
	pid, grandchild := readPID(t, dir, "pid"), readPID(t, dir, "grandchild")
	if processGone(pid) || processGone(grandchild) {
		t.Fatal("the processes should be running")
	}
	if err := hub.Process.Kill(); err != nil {
		t.Fatal(err)
	}
	expectGone(t, pid, "the claude process")
	expectGone(t, grandchild, "the process started by claude")
}

// 程序启动不了时没有留下任何进程，错误照常返回。
func TestStartChild_ReportsAProgramThatCannotStart(t *testing.T) {
	directory := t.TempDir()
	broken := place(t, directory, "claude.exe") // 内容不是可执行文件
	if _, err := startChild(childSpec{executable: broken, directory: directory}); err == nil {
		t.Fatal("a file that is not a program was started")
	}
}
