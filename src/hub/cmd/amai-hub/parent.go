package main

import (
	"context"
	"errors"
	"io"
	"os"
	"time"
)

// --exit-with-parent：启动 Hub 的进程不再需要它时，Hub 优雅退出。父进程有两种表示的方式，先到的算：
//
//   - 关掉它给的标准输入（管道或 socket）。父进程要 Hub 退出时这样说：Windows 上没有 SIGTERM，那里这是优雅停止的办法，
//     其他平台上同样可用。父进程崩溃、被强行结束时由系统替它关掉。
//   - 父进程不在了。标准输入不是管道时（测试与评测给的是空设备）只靠它：测试进程被杀时来不及结束子进程，Hub 会一直留着。
//
// 按需启动的 Hub（mcp --start-hub，比转发进程活得久）与 macOS 的 App 监管的 Hub（用 SIGTERM）不带这个参数。

// parentWatchInterval 是检查父进程是否还在的间隔。
const parentWatchInterval = 500 * time.Millisecond

var (
	errParentExited = errors.New("the parent process exited")
	errParentLetGo  = errors.New("the parent process closed the standard input")
)

// watchParent 在父进程不再需要本进程时以原因调用 release；ctx 结束后停止检查。stdin 为 nil 时只检查父进程是否还在。
func watchParent(ctx context.Context, stdin io.Reader, alive func() bool, interval time.Duration, release context.CancelCauseFunc) {
	if stdin != nil {
		go func() {
			// 没有约定内容，读到的都丢掉；读到结尾（或出错）说明另一端关了。
			_, _ = io.Copy(io.Discard, stdin)
			release(errParentLetGo)
		}()
	}
	go func() {
		ticker := time.NewTicker(interval)
		defer ticker.Stop()
		for alive() {
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
			}
		}
		release(errParentExited)
	}()
}

// parentPipe 是父进程给的标准输入；它不是管道或 socket（空设备、终端、文件、没有）时返回 nil。
func parentPipe(stdin *os.File) io.Reader {
	info, err := stdin.Stat()
	if err != nil || info.Mode()&(os.ModeNamedPipe|os.ModeSocket) == 0 {
		return nil
	}
	return stdin
}
