//go:build windows

package blob

import (
	"io/fs"
	"os"
	"syscall"

	"golang.org/x/sys/windows"

	"github.com/Penrose0v0/Amai/src/hub/internal/files"
)

// 权限位在 Windows 上不表达访问控制：图像目录与文件的访问控制继承自数据目录（files.EnsurePrivateDirectory）。

// createExclusive 新建一个只写的文件。已经存在（包括存在一个同名的符号链接）时失败，不跟随符号链接。
func createExclusive(path string) (*os.File, error) {
	return os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
}

// openRegular 只读打开一个文件。FILE_FLAG_OPEN_REPARSE_POINT：路径的最后一段是符号链接时打开的是链接本身，
// 调用方打开之后核对它是不是普通文件。FILE_SHARE_DELETE：用户删除一张正在读的图时立即生效，不因为文件开着而失败
// （os.Open 不带这一项）。
func openRegular(path string) (*os.File, error) {
	name, err := windows.UTF16PtrFromString(path)
	if err != nil {
		return nil, &fs.PathError{Op: "open", Path: path, Err: err}
	}
	handle, err := windows.CreateFile(name, windows.GENERIC_READ,
		windows.FILE_SHARE_READ|windows.FILE_SHARE_WRITE|windows.FILE_SHARE_DELETE, nil,
		windows.OPEN_EXISTING, windows.FILE_FLAG_OPEN_REPARSE_POINT, 0)
	if err != nil {
		return nil, &fs.PathError{Op: "open", Path: path, Err: err}
	}
	return os.NewFile(uintptr(handle), path), nil
}

func syncFile(file *os.File) error { return file.Sync() }

// unlinkFile 删除一个文件或符号链接本身；从不删除目录。
func unlinkFile(path string) error {
	info, err := os.Lstat(path)
	if err != nil {
		return err
	}
	// os.Remove 会删掉空目录；名字合格的目录不是这里写的东西。
	if info.IsDir() {
		return &fs.PathError{Op: "unlink", Path: path, Err: syscall.EISDIR}
	}
	return files.Remove(path)
}
