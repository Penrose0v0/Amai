package dirlock

import (
	"errors"
	"fmt"
	"os"

	"golang.org/x/sys/windows"
)

// 整个文件的字节范围。锁文件是空的，LockFileEx 允许锁住文件末尾之后的范围。
const allBytes = ^uint32(0)

// Acquire 给数据目录加一把进程间的排他锁（LockFileEx）：同一个数据目录同时只有一个 Hub（serve、接管、回滚、离线备份与恢复）。
// 进程退出（包括被结束）时系统关掉句柄、放开锁，不会留下需要手工清理的锁。
func Acquire(path string) (unlock func(), err error) {
	file, err := os.OpenFile(path, os.O_RDWR|os.O_CREATE, 0o600)
	if err != nil {
		return nil, fmt.Errorf("lock file: %w", err)
	}
	handle := windows.Handle(file.Fd())
	var position windows.Overlapped
	flags := uint32(windows.LOCKFILE_EXCLUSIVE_LOCK | windows.LOCKFILE_FAIL_IMMEDIATELY)
	if err := windows.LockFileEx(handle, flags, 0, allBytes, allBytes, &position); err != nil {
		_ = file.Close()
		if errors.Is(err, windows.ERROR_LOCK_VIOLATION) {
			return nil, ErrHeld
		}
		return nil, fmt.Errorf("lock the data directory: %w", err)
	}
	return func() {
		// 显式放开：只关句柄时，系统放开锁的时刻没有保证，紧接着再取锁的调用会偶尔失败。
		_ = windows.UnlockFileEx(handle, 0, allBytes, allBytes, &position)
		_ = file.Close()
	}, nil
}
