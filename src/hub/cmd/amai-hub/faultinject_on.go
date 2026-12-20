//go:build amai_faultinject

package main

import (
	"os"
	"syscall"
)

// 故障注入的测试构建（go build -tags amai_faultinject）：环境变量 AMAI_ADOPT_KILL_AT 指定一个接管的检查点
// （adopt.Checkpoints），走到那里时 kill -9 自己——不是返回错误，是真的被杀：没有 defer、没有收尾、锁由内核放开。
// 正式构建不编译这个文件（打包脚本检查二进制的构建标签）。

const faultInjectionBuild = true

func init() {
	adoptionHook = func(checkpoint string) error {
		if checkpoint == os.Getenv("AMAI_ADOPT_KILL_AT") {
			_ = syscall.Kill(os.Getpid(), syscall.SIGKILL)
			select {}
		}
		return nil
	}
}
