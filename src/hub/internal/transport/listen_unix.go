//go:build unix

package transport

import (
	"errors"
	"net"
	"os"
	"path/filepath"
	"syscall"
)

// listenUnixRestricted 创建一个只有当前用户可以连接的 socket 文件，且文件出现在 path 上的那一刻就已经是 0600。
//
// 不改进程的 umask：umask 是整个进程共享的，改它的那段时间里别的 goroutine 新建的目录与文件（图像、备份、导出）
// 也会拿到收紧的权限（目录没有执行位，之后在里面写文件就失败）。做法是在 path 旁边建一个 0700 的私有临时目录，
// 在里面 bind、chmod 成 0600，再用硬链接原子地放到 path（path 已存在时失败，与直接 bind 的语义相同），最后删掉临时名。
// 临时路径放不进 sun_path 时退回直接在 path 上 bind 再 chmod：此时 socket 所在目录本身应是 0700（数据目录与
// 监管器的 /tmp/amai-<uid>-… 都是），空档里别的用户也连不进来。
func listenUnixRestricted(path string) (net.Listener, error) {
	dir := filepath.Dir(path)
	tmpDir, err := os.MkdirTemp(dir, ".sock-")
	if err != nil {
		return nil, err
	}
	defer os.RemoveAll(tmpDir)
	tmpPath := filepath.Join(tmpDir, "s")
	if len(tmpPath) > MaxSocketPathBytes() {
		return listenThenChmod(path)
	}
	ln, err := net.Listen("unix", tmpPath)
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
			return nil, &net.OpError{Op: "listen", Net: "unix", Addr: &net.UnixAddr{Name: path, Net: "unix"}, Err: syscall.EADDRINUSE}
		}
		return nil, err
	}
	return ln, nil
}

func listenThenChmod(path string) (net.Listener, error) {
	ln, err := net.Listen("unix", path)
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

// keepOnClose：关闭时由 Shutdown 删除文件；不让标准库在 Close 时自动删（重启时另一个进程可能已经在同一路径上重建了它）。
func keepOnClose(ln net.Listener) {
	if unixListener, ok := ln.(*net.UnixListener); ok {
		unixListener.SetUnlinkOnClose(false)
	}
}
