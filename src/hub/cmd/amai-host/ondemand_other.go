//go:build !unix

package main

import "os/exec"

// 按需启动 Host 是 macOS 一体形态的功能（App 的监管者用 flock 声明自己在运行）。其他平台上还没有实现进程间的
// 排他锁（internal/dirlock 的占位），这里只保证能编译：不认为有监管者在运行，不分离会话。

func processAlive(int) bool { return false }

func detach(*exec.Cmd) {}

func heldByOther(string) bool { return false }
