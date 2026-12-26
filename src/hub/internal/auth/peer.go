package auth

import (
	"context"
	"net"

	"github.com/Penrose0v0/Amai/src/hub/internal/localipc"
)

// Peer 是一条连接的对端信息，由传输层在建立连接时取得。
type Peer struct {
	// Local：连接来自本机通道（internal/localipc：Unix socket 或 Windows 的命名管道）。
	Local bool
	// User 是对端进程的用户（uid 或 SID）；取不到时为空。
	User string
}

// PeerOf 取得一条连接的对端信息。
func PeerOf(conn net.Conn) Peer {
	user, local := localipc.PeerUser(conn)
	return Peer{Local: local, User: user}
}

// SameUser 报告对端是不是与 Hub 同一个用户的进程。取不到对端用户时为 false（fail-closed）。
func (p Peer) SameUser() bool {
	return p.Local && p.User != "" && p.User == localipc.CurrentUser()
}

type peerKey struct{}

// WithPeer 把对端信息放进连接的 context（http.Server.ConnContext 里调用）。
func WithPeer(ctx context.Context, p Peer) context.Context {
	return context.WithValue(ctx, peerKey{}, p)
}

// PeerFrom 取出对端信息；没有时返回零值（不是本机通道、不知道用户）。
func PeerFrom(ctx context.Context) Peer {
	p, _ := ctx.Value(peerKey{}).(Peer)
	return p
}
