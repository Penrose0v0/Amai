package auth

import (
	"context"
	"os"
	"os/exec"
	"runtime"
	"strings"
	"time"
)

// machineName 是用户认得的机器名称，配对时显示在新设备上。macOS 上是「系统设置 → 通用 → 关于本机」里的名称
// （主机名把空格与标点都换掉了，例如 "MacBook Pro (7)" 变成 "MacBook-Pro-7"）；取不到时用主机名。
func machineName() string {
	if runtime.GOOS == "darwin" {
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		defer cancel()
		if out, err := exec.CommandContext(ctx, "/usr/sbin/scutil", "--get", "ComputerName").Output(); err == nil {
			if name := strings.TrimSpace(string(out)); name != "" {
				return name
			}
		}
	}
	name, _ := os.Hostname()
	return strings.TrimSuffix(name, ".local")
}
