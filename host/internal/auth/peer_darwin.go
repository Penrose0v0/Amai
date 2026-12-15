//go:build darwin

package auth

import (
	"net"

	"golang.org/x/sys/unix"
)

// PeerOf 取得一条连接的对端信息。只有 Unix socket 的连接才有对端用户。
func PeerOf(conn net.Conn) Peer {
	uc, ok := conn.(*net.UnixConn)
	if !ok {
		return Peer{}
	}
	peer := Peer{Unix: true}
	raw, err := uc.SyscallConn()
	if err != nil {
		return peer
	}
	_ = raw.Control(func(fd uintptr) {
		if cred, err := unix.GetsockoptXucred(int(fd), unix.SOL_LOCAL, unix.LOCAL_PEERCRED); err == nil {
			peer.UID, peer.UIDKnown = cred.Uid, true
		}
	})
	return peer
}
