//go:build !unix

// Package diskspace 查询文件系统的可用空间：接管与数据库升级之前先确认放得下。
package diskspace

// Free 在这个平台上还没有实现：返回一个足够大的数，不拦。
func Free(string) (int64, error) { return 1 << 62, nil }
