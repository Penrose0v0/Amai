//go:build windows

package claudecode

import "golang.org/x/sys/windows"

const executableSuffix = ".exe"

// 没有"请退出"：结束就是立即结束，退出码是 1。
const (
	terminationCanBeIgnored = false
	terminatedDetail        = "status=1 reason=exit"
	killedDetail            = "status=1 reason=exit"
)

func ignoreTermination() {}

// processGone 报告这个进程是否已经结束。进程对象可能还在（有别人握着它的句柄），所以看它是否已经有了结果。
func processGone(pid int) bool {
	process, err := windows.OpenProcess(windows.SYNCHRONIZE, false, uint32(pid))
	if err != nil {
		return err == windows.ERROR_INVALID_PARAMETER
	}
	defer windows.CloseHandle(process)
	state, err := windows.WaitForSingleObject(process, 0)
	return err == nil && state == windows.WAIT_OBJECT_0
}
