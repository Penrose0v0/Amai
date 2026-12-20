//go:build !darwin

package backup

import "errors"

// cloneFile 在这个平台上没有实现写时复制（Linux 的 FICLONE 只有部分文件系统支持，没有接）：调用方退回硬链接或复制。
func cloneFile(string, string) error { return errors.ErrUnsupported }
