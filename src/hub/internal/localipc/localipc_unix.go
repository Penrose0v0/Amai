//go:build unix

package localipc

import (
	"context"
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"syscall"
	"time"
)

// Network 是监听的 net.Addr.Network()，也是 [URL] 的前缀。
const Network = "unix"

// Default 是数据目录里缺省的端点。
func Default(dataDir string) string { return filepath.Join(dataDir, "host.sock") }

// DefaultMCP 是对外 MCP 缺省的端点：与 address 放在一起；没有 address 时在数据目录里。
func DefaultMCP(dataDir, address string) string {
	if address == "" {
		return filepath.Join(dataDir, "mcp.sock")
	}
	return strings.TrimSuffix(address, filepath.Ext(address)) + "-mcp.sock"
}

// Resolve 把配置里写的端点变成绝对路径。
func Resolve(address string) (string, error) { return filepath.Abs(address) }

// maxPathBytes 是 Unix socket 路径的字节数上限（sockaddr_un.sun_path 减去结尾的 NUL）：macOS 与各 BSD 是 104 字节的缓冲区，
// Linux 是 108。
func maxPathBytes() int {
	switch runtime.GOOS {
	case "linux", "android":
		return 107
	default:
		return 103
	}
}

// Check 检查端点能不能用。路径超过上限时说明怎么换一个短的（配置里的 socket 一项）。
func Check(address string) error {
	if !filepath.IsAbs(address) {
		return fmt.Errorf("%w: the socket path must be absolute", ErrInvalidAddress)
	}
	if limit := maxPathBytes(); len(address) > limit {
		return fmt.Errorf("%w: the socket path is %d bytes, the limit on %s is %d; set a shorter one in the configuration (socket = \"…\")",
			ErrInvalidAddress, len(address), runtime.GOOS, limit)
	}
	return nil
}

// Listen 在 address 上监听，权限 0600。
//
// 路径上已经有东西时：是一个还有人在听的 socket → 拒绝（另一个 Hub 正在运行）；是一个没人听的 socket
// （上次没有正常退出留下的）→ 删掉重建；是别的东西 → 拒绝，不删除。
func Listen(address string) (net.Listener, error) {
	if err := Check(address); err != nil {
		return nil, err
	}
	if info, err := os.Lstat(address); err == nil {
		if info.Mode()&os.ModeSocket == 0 {
			return nil, fmt.Errorf("localipc: %s exists and is not a socket", address)
		}
		if conn, err := net.DialTimeout(Network, address, 500*time.Millisecond); err == nil {
			_ = conn.Close()
			return nil, fmt.Errorf("localipc: another process is already listening on %s", address)
		}
		if err := os.Remove(address); err != nil {
			return nil, fmt.Errorf("localipc: remove the stale socket: %w", err)
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return nil, fmt.Errorf("localipc: %w", err)
	}
	ln, err := listenRestricted(address)
	if err != nil {
		return nil, fmt.Errorf("localipc: listen on %s: %w", address, err)
	}
	return ln, nil
}

// Dial 连接一个端点。
func Dial(ctx context.Context, address string) (net.Conn, error) {
	var dialer net.Dialer
	return dialer.DialContext(ctx, Network, address)
}

// PrepareDirectory 建好端点所在的目录。
func PrepareDirectory(address string) error { return os.MkdirAll(filepath.Dir(address), 0o700) }

// Remove 在监听关闭之后删掉 socket 文件。
func Remove(address string) { _ = os.Remove(address) }

// CurrentUser 是本进程的用户，写法与 [PeerUser] 相同。
func CurrentUser() string { return strconv.Itoa(os.Getuid()) }

// PeerUser 是 [Listen] 接受的连接的对端用户；取不到时 user 为空。不是本机通道的连接（TCP）时 local 为 false。
func PeerUser(conn net.Conn) (user string, local bool) {
	uc, ok := conn.(*net.UnixConn)
	if !ok {
		return "", false
	}
	raw, err := uc.SyscallConn()
	if err != nil {
		return "", true
	}
	_ = raw.Control(func(fd uintptr) {
		if uid, ok := peerUID(int(fd)); ok {
			user = strconv.FormatUint(uint64(uid), 10)
		}
	})
	return user, true
}

// listenRestricted 创建一个只有当前用户可以连接的 socket 文件，且文件出现在 path 上的那一刻就已经是 0600。
//
// 不改进程的 umask：umask 是整个进程共享的，改它的那段时间里别的 goroutine 新建的目录与文件（图像、备份、导出）
// 也会拿到收紧的权限（目录没有执行位，之后在里面写文件就失败）。做法是在 path 旁边建一个 0700 的私有临时目录，
// 在里面 bind、chmod 成 0600，再用硬链接原子地放到 path（path 已存在时失败，与直接 bind 的语义相同），最后删掉临时名。
// 临时路径放不进 sun_path 时退回直接在 path 上 bind 再 chmod：此时 socket 所在目录本身应是 0700（数据目录与
// 监管器的 /tmp/amai-<uid>-… 都是），空档里别的用户也连不进来。
func listenRestricted(path string) (net.Listener, error) {
	dir := filepath.Dir(path)
	tmpDir, err := os.MkdirTemp(dir, ".sock-")
	if err != nil {
		return nil, err
	}
	defer os.RemoveAll(tmpDir)
	tmpPath := filepath.Join(tmpDir, "s")
	if len(tmpPath) > maxPathBytes() {
		return listenThenChmod(path)
	}
	ln, err := net.Listen(Network, tmpPath)
	if err != nil {
		return nil, err
	}
	keepOnClose(ln)
	if err := os.Chmod(tmpPath, 0o600); err != nil {
		_ = ln.Close()
		return nil, err
	}
	if err := os.Link(tmpPath, path); err != nil {
		_ = ln.Close()
		if errors.Is(err, os.ErrExist) {
			// 与直接 bind 到已存在的路径相同的错误。
			return nil, &net.OpError{Op: "listen", Net: Network, Addr: &net.UnixAddr{Name: path, Net: Network}, Err: syscall.EADDRINUSE}
		}
		return nil, err
	}
	return ln, nil
}

func listenThenChmod(path string) (net.Listener, error) {
	ln, err := net.Listen(Network, path)
	if err != nil {
		return nil, err
	}
	keepOnClose(ln)
	if err := os.Chmod(path, 0o600); err != nil {
		_ = ln.Close()
		_ = os.Remove(path)
		return nil, err
	}
	return ln, nil
}

// keepOnClose：关闭时由 [Remove] 删除文件；不让标准库在 Close 时自动删（重启时另一个进程可能已经在同一路径上重建了它）。
func keepOnClose(ln net.Listener) {
	if unixListener, ok := ln.(*net.UnixListener); ok {
		unixListener.SetUnlinkOnClose(false)
	}
}
