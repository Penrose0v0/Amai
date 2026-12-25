package app

import (
	"net/http"
	"slices"
	"time"

	"connectrpc.com/connect"

	"github.com/Penrose0v0/Amai/src/hub/internal/auth"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
	"github.com/Penrose0v0/Amai/src/hub/internal/transport"
)

// DeviceView 是一台登记过的设备（`amai-hub devices`）。名称是设备配对时自报的，不可信。
type DeviceView struct {
	ID         string     `json:"id"`
	Name       string     `json:"name"`
	Platform   string     `json:"platform"`
	Roles      []string   `json:"roles"`
	PairedAt   time.Time  `json:"paired_at"`
	LastSeenAt *time.Time `json:"last_seen_at,omitempty"`
	RevokedAt  *time.Time `json:"revoked_at,omitempty"`
}

// RevokedDevice 是吊销的结果。
type RevokedDevice struct {
	DeviceView
	// AlreadyRevoked：在这次之前就已经吊销，什么都没有改变。
	AlreadyRevoked bool `json:"already_revoked"`
}

// registerDevices 挂上设备的管理端点。只接受本机设备（本地令牌：同机、同一用户），与补角色相同：
// 其他 owner 设备丢失或被攻破时，不能用它吊销别的设备、把用户挡在外面。
func (h *Hub) registerDevices(mux *http.ServeMux, s *transport.Server) {
	local := func(name string, handle func(r *http.Request) transport.AdminReply) http.Handler {
		return s.Admin(name, auth.RoleOwner, func(r *http.Request, caller auth.Caller) transport.AdminReply {
			if !caller.Device.Local {
				return failed(http.StatusForbidden, connect.CodePermissionDenied.String())
			}
			return handle(r)
		})
	}
	mux.Handle("GET /v1/admin/devices", local("GET /v1/admin/devices", func(r *http.Request) transport.AdminReply {
		devices, err := h.Store.Devices(r.Context())
		if err != nil {
			return failed(http.StatusServiceUnavailable, connect.CodeUnavailable.String())
		}
		out := []DeviceView{}
		for _, d := range devices {
			out = append(out, deviceView(d))
		}
		return ok(out)
	}))
	mux.Handle("POST /v1/admin/devices/{id}/revoke", local("POST /v1/admin/devices/revoke", h.revokeDevice))
}

func (h *Hub) revokeDevice(r *http.Request) transport.AdminReply {
	id := r.PathValue("id")
	if id == store.LocalDeviceID {
		// 本机命令行自己就是这台设备：吊销之后再也没有办法管理这个 Hub。
		return failed(http.StatusBadRequest, "local_device")
	}
	find := func() (*store.Device, error) {
		devices, err := h.Store.Devices(r.Context())
		if i := slices.IndexFunc(devices, func(d store.Device) bool { return d.ID == id }); i >= 0 {
			return &devices[i], err
		}
		return nil, err
	}
	before, err := find()
	if err != nil {
		return failed(http.StatusServiceUnavailable, connect.CodeUnavailable.String())
	}
	if before == nil {
		return failed(http.StatusNotFound, connect.CodeNotFound.String())
	}
	if err := h.Auth.Revoke(r.Context(), id); err != nil {
		h.log.Error("a device could not be revoked", "device", id)
		return failed(http.StatusServiceUnavailable, connect.CodeUnavailable.String())
	}
	h.log.Info("device revoked", "device", id, "already_revoked", before.RevokedAt != nil)
	after, err := find()
	if err != nil || after == nil {
		// 已经吊销，只是读不回记录。
		after = before
	}
	return ok(RevokedDevice{DeviceView: deviceView(*after), AlreadyRevoked: before.RevokedAt != nil})
}

func deviceView(d store.Device) DeviceView {
	return DeviceView{
		ID: d.ID, Name: d.Name, Platform: d.Platform, Roles: d.Roles, PairedAt: d.CreatedAt, LastSeenAt: d.LastSeenAt, RevokedAt: d.RevokedAt,
	}
}
