package app

import (
	"encoding/json"
	"io"
	"net"
	"net/http"

	"connectrpc.com/connect"

	"github.com/Penrose0v0/Amai/src/hub/internal/auth"
	"github.com/Penrose0v0/Amai/src/hub/internal/transport"
)

// NetworkAccess 是 Hub 对网络的监听（`/v1/admin/network`）。
type NetworkAccess struct {
	// Listen 是实际监听的地址；为空表示不接受其他设备的连接。
	Listen      string `json:"listen"`
	Fingerprint string `json:"fingerprint"`
}

// registerNetwork 挂上网络监听的开关：
//
//	GET /v1/admin/network                              现在的监听
//	PUT /v1/admin/network  {"listen": "0.0.0.0:47800"} 改变它；空字符串表示停止。打不开时 409（address_unavailable）
//
// 一体形态下由 App 在 Hub 每次就绪之后设定（"允许其他设备连接"是这台 Mac 的设置，存在 App 里），所以这里不持久化。
// 只接受本机 socket 上的 owner：是否对网络开放由 Hub 所在的机器决定，远程的设备不能打开、也不能关掉它。
func (h *Hub) registerNetwork(mux *http.ServeMux, s *transport.Server) {
	local := func(name string, handle func(r *http.Request) transport.AdminReply) http.Handler {
		return s.Admin(name, auth.RoleOwner, func(r *http.Request, _ auth.Caller) transport.AdminReply {
			if !auth.PeerFrom(r.Context()).Unix {
				return failed(http.StatusForbidden, connect.CodePermissionDenied.String())
			}
			return handle(r)
		})
	}
	mux.Handle("GET /v1/admin/network", local("GET /v1/admin/network", func(*http.Request) transport.AdminReply {
		return ok(h.networkAccess())
	}))
	mux.Handle("PUT /v1/admin/network", local("PUT /v1/admin/network", func(r *http.Request) transport.AdminReply {
		var body struct {
			Listen *string `json:"listen"`
		}
		if err := json.NewDecoder(io.LimitReader(r.Body, 4096)).Decode(&body); err != nil || body.Listen == nil {
			return failed(http.StatusBadRequest, "invalid_body")
		}
		if *body.Listen != "" {
			if _, port, err := net.SplitHostPort(*body.Listen); err != nil || port == "" {
				return failed(http.StatusBadRequest, "invalid_address")
			}
		}
		if err := h.Transport.SetTCP(*body.Listen); err != nil {
			h.log.Error("the hub cannot listen on the requested address")
			return failed(http.StatusConflict, "address_unavailable")
		}
		if err := h.writeRuntimeFile(); err != nil {
			h.log.Error("the runtime file could not be updated")
		}
		h.log.Info("network access changed", "tcp", h.Transport.TCPAddr())
		return ok(h.networkAccess())
	}))
}

func (h *Hub) networkAccess() NetworkAccess {
	return NetworkAccess{Listen: h.Transport.TCPAddr(), Fingerprint: h.Identity.Fingerprint}
}
