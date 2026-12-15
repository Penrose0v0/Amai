//go:build unix

package transport

import (
	"net"
	"os"
	"sync"
	"syscall"
)

// umaskMu 串行化对进程 umask 的临时修改。
var umaskMu sync.Mutex

// listenUnixRestricted 创建一个只有当前用户可以连接的 socket 文件。
// 创建时就用收紧的 umask（文件从出现的那一刻起就是 0600，没有"先建好再改权限"的空档），之后再显式改一次权限。
func listenUnixRestricted(path string) (net.Listener, error) {
	umaskMu.Lock()
	old := syscall.Umask(0o177)
	ln, err := net.Listen("unix", path)
	syscall.Umask(old)
	umaskMu.Unlock()
	if err != nil {
		return nil, err
	}
	if err := os.Chmod(path, 0o600); err != nil {
		_ = ln.Close()
		_ = os.Remove(path)
		return nil, err
	}
	// 关闭时由 Shutdown 删除文件；这里不让标准库在 Close 时自动删（重启时另一个进程可能已经在同一路径上重建了它）。
	if unixListener, ok := ln.(*net.UnixListener); ok {
		unixListener.SetUnlinkOnClose(false)
	}
	return ln, nil
}
