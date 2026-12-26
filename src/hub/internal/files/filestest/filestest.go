// Package filestest 是检查文件访问权限的测试用的辅助函数。只在测试里用。
package filestest

import "testing"

// OpenToEveryone 让这台机器上的所有用户都能读一个文件或目录。
func OpenToEveryone(t testing.TB, path string) {
	t.Helper()
	openToEveryone(t, path)
}
