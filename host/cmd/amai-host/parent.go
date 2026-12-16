package main

import (
	"context"
	"time"
)

// parentWatchInterval 是 --exit-with-parent 检查父进程的间隔。
const parentWatchInterval = 500 * time.Millisecond

// watchParent 在启动本进程的父进程退出之后关闭返回的通道（只给 serve --exit-with-parent 用）。
//
// 用途是测试与评测：它们以子进程起 Host，测试进程被 SIGKILL、崩溃或被超时杀掉时来不及结束子进程，Host 会一直留着。
// 父进程退出后本进程被重新收养，getppid 随之改变（macOS 上变成 launchd 的 1），据此判断；轮询，不依赖平台特有的进程事件。
// 按需启动的 Host（mcp --start-host，自己的会话、比转发进程活得久）与 App 监管的 Host 不带这个参数。
//
// parent 是启动时读到的父进程号：在 serve 一开始就读，Host 初始化期间父进程退出也能发现。
// 一开始父进程就已经是 1（启动它的进程在它读 getppid 之前就退出了）时，通道立即关闭。
func watchParent(ctx context.Context, parent int, interval time.Duration, getppid func() int) <-chan struct{} {
	gone := make(chan struct{})
	if parent <= 1 {
		close(gone)
		return gone
	}
	go func() {
		ticker := time.NewTicker(interval)
		defer ticker.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
				if getppid() != parent {
					close(gone)
					return
				}
			}
		}
	}()
	return gone
}
