//go:build unix

package blob

import (
	"errors"
	"os"

	"golang.org/x/sys/unix"
)

// POSIX 上的文件操作直接用系统调用，与 BlobDirectory.swift 用的是同一组（open O_EXCL|O_NOFOLLOW、fsync、unlink）。

func retryInterrupted[T any](call func() (T, error)) (T, error) {
	for {
		v, err := call()
		if !errors.Is(err, unix.EINTR) {
			return v, err
		}
	}
}

// createExclusive 新建一个只写的文件（0600）。已经存在（包括存在一个同名的符号链接）时失败，不跟随符号链接。
func createExclusive(path string) (*os.File, error) {
	fd, err := retryInterrupted(func() (int, error) {
		return unix.Open(path, unix.O_WRONLY|unix.O_CREAT|unix.O_EXCL|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0o600)
	})
	if err != nil {
		return nil, &os.PathError{Op: "open", Path: path, Err: err}
	}
	return os.NewFile(uintptr(fd), path), nil
}

// openRegular 只读打开一个文件，不跟随符号链接（路径的最后一段是符号链接时失败）。
// O_NONBLOCK：名字合格的管道不会让打开挂住；调用方打开之后再核对它是不是普通文件。
func openRegular(path string) (*os.File, error) {
	fd, err := retryInterrupted(func() (int, error) {
		return unix.Open(path, unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_CLOEXEC|unix.O_NONBLOCK, 0)
	})
	if err != nil {
		return nil, &os.PathError{Op: "open", Path: path, Err: err}
	}
	return os.NewFile(uintptr(fd), path), nil
}

// syncFile 用 fsync，不用 os.File.Sync：后者在 macOS 上是 F_FULLFSYNC，每个文件要多等几十毫秒。
// 断电时丢掉最近写的文件是可以接受的（记录指向不存在的文件，由清扫处理），与 Swift 的取舍相同。
func syncFile(file *os.File) error {
	_, err := retryInterrupted(func() (struct{}, error) { return struct{}{}, unix.Fsync(int(file.Fd())) })
	return err
}

// unlinkFile 删除一个文件或符号链接本身；从不删除目录。
func unlinkFile(path string) error {
	if err := unix.Unlink(path); err != nil {
		return &os.PathError{Op: "unlink", Path: path, Err: err}
	}
	return nil
}
