//go:build !unix

package adopt

import "errors"

var errInUse = errors.New("adopt: another process has the database open")

// probeExclusive 在这个平台上还没有实现（Windows 应当试探 SQLite 的 LockFileEx 区域）：不拦。
func probeExclusive(string) error { return nil }

// freeBytes 在这个平台上还没有实现：返回一个足够大的数，不拦。
func freeBytes(string) (int64, error) { return 1 << 62, nil }
