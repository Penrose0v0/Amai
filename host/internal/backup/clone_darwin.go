//go:build darwin

package backup

import "golang.org/x/sys/unix"

// cloneFile 用 APFS 的 clonefile 复制：写时复制，不占额外空间、几乎瞬间完成；与接管备份（internal/adopt）同一做法。
// 目标已存在、跨卷或文件系统不支持时返回错误，调用方退回硬链接或复制。
func cloneFile(src, dst string) error {
	return unix.Clonefile(src, dst, unix.CLONE_NOFOLLOW)
}
