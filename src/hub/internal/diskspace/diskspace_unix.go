//go:build unix

// Package diskspace 查询文件系统的可用空间：接管与数据库升级之前先确认放得下。
package diskspace

import "golang.org/x/sys/unix"

// Free 是 path 所在文件系统上当前用户可用的字节数。
func Free(path string) (int64, error) {
	var st unix.Statfs_t
	if err := unix.Statfs(path, &st); err != nil {
		return 0, err
	}
	return int64(st.Bavail) * int64(st.Bsize), nil
}
