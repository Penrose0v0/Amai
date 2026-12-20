package transport

import (
	"errors"
	"fmt"
	"net"
	"os"
	"runtime"
	"time"
)

// MaxSocketPathBytes 返回这个系统上 Unix socket 路径的字节数上限（sockaddr_un.sun_path 减去结尾的 NUL）：
// macOS 与各 BSD 是 104 字节的缓冲区，Linux 是 108。E19 的原型第一次启动就因为路径太深而失败。
func MaxSocketPathBytes() int {
	switch runtime.GOOS {
	case "linux", "android", "windows":
		return 107
	default:
		return 103
	}
}

// ErrSocketPathTooLong：Unix socket 的路径超过了系统上限。
var ErrSocketPathTooLong = errors.New("transport: unix socket path is too long")

// CheckSocketPath 检查路径长度。超过上限时返回带说明的错误：换一个短路径（配置里的 socket 一项）。
func CheckSocketPath(path string) error {
	if limit := MaxSocketPathBytes(); len(path) > limit {
		return fmt.Errorf("%w: %d bytes, the limit on %s is %d; set a shorter socket path in the configuration (socket = \"…\")",
			ErrSocketPathTooLong, len(path), runtime.GOOS, limit)
	}
	return nil
}

// listenUnix 在 path 上监听，权限 0600。
//
// path 上已经有东西时：是一个还有人在听的 socket → 拒绝（另一个 Host 正在运行）；是一个没人听的 socket
// （上次没有正常退出留下的）→ 删掉重建；是别的东西 → 拒绝，不删除。
func listenUnix(path string) (net.Listener, error) {
	if err := CheckSocketPath(path); err != nil {
		return nil, err
	}
	if info, err := os.Lstat(path); err == nil {
		if info.Mode()&os.ModeSocket == 0 {
			return nil, fmt.Errorf("transport: %s exists and is not a socket", path)
		}
		if conn, err := net.DialTimeout("unix", path, 500*time.Millisecond); err == nil {
			_ = conn.Close()
			return nil, fmt.Errorf("transport: another host is already listening on %s", path)
		}
		if err := os.Remove(path); err != nil {
			return nil, fmt.Errorf("transport: remove the stale socket: %w", err)
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return nil, fmt.Errorf("transport: %w", err)
	}
	ln, err := listenUnixRestricted(path)
	if err != nil {
		return nil, fmt.Errorf("transport: listen on %s: %w", path, err)
	}
	return ln, nil
}
