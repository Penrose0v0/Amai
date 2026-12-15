package auth

import (
	"context"
	"os"
)

// Peer 是一条连接的对端信息，由传输层在建立连接时取得。
type Peer struct {
	// Unix：连接来自同机的 Unix socket。
	Unix bool
	// UIDKnown：取到了对端进程的用户标识（macOS 的 LOCAL_PEERCRED、Linux 的 SO_PEERCRED）。
	UIDKnown bool
	UID      uint32
}

// SameUser 报告对端是不是与 Host 同一个用户的进程。取不到对端凭据时为 false（fail-closed）。
func (p Peer) SameUser() bool {
	uid := os.Getuid()
	return p.Unix && p.UIDKnown && uid >= 0 && p.UID == uint32(uid)
}

type peerKey struct{}

// WithPeer 把对端信息放进连接的 context（http.Server.ConnContext 里调用）。
func WithPeer(ctx context.Context, p Peer) context.Context {
	return context.WithValue(ctx, peerKey{}, p)
}

// PeerFrom 取出对端信息；没有时返回零值（不是 Unix socket、不知道用户）。
func PeerFrom(ctx context.Context) Peer {
	p, _ := ctx.Value(peerKey{}).(Peer)
	return p
}
