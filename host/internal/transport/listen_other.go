//go:build !unix

package transport

import "net"

// listenUnixRestricted 占位：Windows 上 AF_UNIX 的 socket 文件没有 POSIX 权限位，也取不到对端用户，
// 这里只是能监听。同机信任在这个平台上不成立——auth 包因此拒绝本地令牌（见 auth/peer_other.go）；
// 正式的做法是换成 named pipe 并用安全描述符限制为当前用户。
func listenUnixRestricted(path string) (net.Listener, error) {
	return net.Listen("unix", path)
}
