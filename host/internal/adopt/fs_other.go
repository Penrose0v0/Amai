//go:build !darwin

package adopt

import "errors"

// cloneFile 在这个平台上没有写时复制：调用方逐字节复制。
func cloneFile(string, string) error { return errors.ErrUnsupported }
