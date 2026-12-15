//go:build !unix

package blob

import (
	"io/fs"
	"os"
	"syscall"
)

// 非 POSIX 平台（Windows）上的实现：只用标准库。这里没有 O_NOFOLLOW 与 POSIX 权限位的等价物：
//   - 新建文件靠 O_EXCL（CREATE_NEW）：已经存在任何同名的东西（包括符号链接）时失败，这一点与 POSIX 相同；
//   - 读取时先 Lstat 确认是普通文件，打开之后再核对打开的就是刚才看到的那个文件（两次检查之间被换成符号链接会被发现）；
//   - 0600 / 0700 在 Windows 上没有意义：文件的访问控制继承自数据目录的 ACL，由安装与部署负责。

func createExclusive(path string) (*os.File, error) {
	return os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
}

func openRegular(path string) (*os.File, error) {
	before, err := os.Lstat(path)
	if err != nil {
		return nil, err
	}
	if !before.Mode().IsRegular() {
		return nil, &fs.PathError{Op: "open", Path: path, Err: syscall.EINVAL}
	}
	file, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	after, err := file.Stat()
	if err != nil || !os.SameFile(before, after) {
		_ = file.Close()
		return nil, &fs.PathError{Op: "open", Path: path, Err: syscall.EINVAL}
	}
	return file, nil
}

func syncFile(file *os.File) error { return file.Sync() }

func unlinkFile(path string) error {
	info, err := os.Lstat(path)
	if err != nil {
		return err
	}
	// os.Remove 会删掉空目录；名字合格的目录不是这里写的东西。
	if info.IsDir() {
		return &fs.PathError{Op: "unlink", Path: path, Err: syscall.EISDIR}
	}
	return os.Remove(path)
}
