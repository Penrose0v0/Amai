//go:build !unix

package adopt

import "errors"

var errInUse = errors.New("adopt: another process has the database open")

// probeExclusive 在这个平台上不拦：这里没有 Swift 应用，能接管的只有从 Mac 拷贝来的目录，没有别的程序打开着它。
func probeExclusive(string) error { return nil }
