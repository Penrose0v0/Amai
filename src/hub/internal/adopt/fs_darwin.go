//go:build darwin

package adopt

import "golang.org/x/sys/unix"

// cloneFile 用 APFS 的 clonefile 复制：写时复制，不占额外空间。目标已存在、跨文件系统或文件系统不支持时返回错误，调用方改为逐字节复制。
func cloneFile(src, dst string) error {
	return unix.Clonefile(src, dst, unix.CLONE_NOFOLLOW)
}
