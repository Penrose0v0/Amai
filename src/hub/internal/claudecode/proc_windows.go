//go:build windows

package claudecode

import (
	"errors"
	"fmt"
	"os/exec"
	"syscall"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
)

// processGroup 是子进程所在的 Job Object：它之后启动的进程自动属于同一个 Job，结束 Job 就结束全部。
// Hub 自己异常退出时系统关闭 Job 的句柄，里面的进程也随之结束，不会留下没人管的 `claude`。
//
// Windows 没有"请退出"的信号：terminate 与 kill 都是立即结束。子进程没有需要收尾的事（不保存会话、没有内置工具）。
type processGroup struct{ job windows.Handle }

// Job 里的进程被结束时的退出码，与 os.Process.Kill 相同。
const terminatedExitCode = 1

// startInGroup 启动子进程，让它（连同它之后启动的进程）属于一个新的 Job。失败时没有任何东西需要清理。
//
// 子进程先以挂起的状态创建，进了 Job 才开始运行：否则它在这之前启动的进程不属于这个 Job。
// 不给它分配控制台窗口：Hub 没有控制台时，控制台程序会弹出一个。
func startInGroup(cmd *exec.Cmd) (*processGroup, error) {
	job, err := newJob()
	if err != nil {
		return nil, err
	}
	cmd.SysProcAttr = &syscall.SysProcAttr{CreationFlags: windows.CREATE_SUSPENDED | windows.CREATE_NO_WINDOW}
	if err := cmd.Start(); err != nil {
		_ = windows.CloseHandle(job)
		return nil, err
	}
	if err := joinAndResume(job, cmd); err != nil {
		// 还没有运行过任何一条指令：结束它并回收。
		_ = cmd.Process.Kill()
		_ = cmd.Wait()
		_ = windows.CloseHandle(job)
		return nil, err
	}
	return &processGroup{job: job}, nil
}

func newJob() (windows.Handle, error) {
	job, err := windows.CreateJobObject(nil, nil)
	if err != nil {
		return 0, fmt.Errorf("create a job object: %w", err)
	}
	var limits windows.JOBOBJECT_EXTENDED_LIMIT_INFORMATION
	limits.BasicLimitInformation.LimitFlags = windows.JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
	if _, err := windows.SetInformationJobObject(job, windows.JobObjectExtendedLimitInformation,
		uintptr(unsafe.Pointer(&limits)), uint32(unsafe.Sizeof(limits))); err != nil {
		_ = windows.CloseHandle(job)
		return 0, fmt.Errorf("limit a job object: %w", err)
	}
	return job, nil
}

func joinAndResume(job windows.Handle, cmd *exec.Cmd) error {
	var assigned error
	if err := cmd.Process.WithHandle(func(process uintptr) {
		assigned = windows.AssignProcessToJobObject(job, windows.Handle(process))
	}); err != nil {
		return err
	}
	if assigned != nil {
		return fmt.Errorf("assign the process to the job object: %w", assigned)
	}
	return resume(uint32(cmd.Process.Pid))
}

// resume 让挂起的进程开始运行。创建进程时得到的主线程句柄已经被标准库关掉，只能按进程号找回它的线程。
func resume(pid uint32) error {
	snapshot, err := windows.CreateToolhelp32Snapshot(windows.TH32CS_SNAPTHREAD, 0)
	if err != nil {
		return fmt.Errorf("list the threads: %w", err)
	}
	defer windows.CloseHandle(snapshot)
	entry := windows.ThreadEntry32{Size: uint32(unsafe.Sizeof(windows.ThreadEntry32{}))}
	resumed := false
	for err = windows.Thread32First(snapshot, &entry); err == nil; err = windows.Thread32Next(snapshot, &entry) {
		if entry.OwnerProcessID != pid {
			continue
		}
		if err := resumeThread(entry.ThreadID); err != nil {
			return fmt.Errorf("resume the process: %w", err)
		}
		resumed = true
	}
	if !errors.Is(err, windows.ERROR_NO_MORE_FILES) {
		return fmt.Errorf("list the threads: %w", err)
	}
	if !resumed {
		return errors.New("resume the process: no thread found")
	}
	return nil
}

func resumeThread(id uint32) error {
	thread, err := windows.OpenThread(windows.THREAD_SUSPEND_RESUME, false, id)
	if err != nil {
		return err
	}
	defer windows.CloseHandle(thread)
	_, err = windows.ResumeThread(thread)
	return err
}

func (g *processGroup) terminate() { g.kill() }

func (g *processGroup) kill() {
	if g.job != 0 {
		_ = windows.TerminateJobObject(g.job, terminatedExitCode)
	}
}

// jobAccounting 是 JOBOBJECT_BASIC_ACCOUNTING_INFORMATION。
type jobAccounting struct {
	totalUserTime             int64
	totalKernelTime           int64
	thisPeriodTotalUserTime   int64
	thisPeriodTotalKernelTime int64
	totalPageFaultCount       uint32
	totalProcesses            uint32
	activeProcesses           uint32
	totalTerminatedProcesses  uint32
}

// waitEmpty 等 Job 里不再有任何进程，最多等 limit：结束 Job 的调用在进程真正退出之前就返回。
func (g *processGroup) waitEmpty(limit time.Duration) bool {
	deadline := time.Now().Add(limit)
	for {
		var accounting jobAccounting
		if g.job == 0 || windows.QueryInformationJobObject(g.job, windows.JobObjectBasicAccountingInformation,
			uintptr(unsafe.Pointer(&accounting)), uint32(unsafe.Sizeof(accounting)), nil) == nil && accounting.activeProcesses == 0 {
			return true
		}
		if !time.Now().Before(deadline) {
			return false
		}
		time.Sleep(5 * time.Millisecond)
	}
}

// release 关闭 Job。里面还有进程时它们随之结束。
func (g *processGroup) release() {
	if g.job != 0 {
		_ = windows.CloseHandle(g.job)
		g.job = 0
	}
}

func exitDescription(cmd *exec.Cmd) (status int, signaled bool) {
	if cmd.ProcessState == nil {
		return -1, false
	}
	return cmd.ProcessState.ExitCode(), false
}
