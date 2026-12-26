package app

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"path/filepath"
	"time"

	"connectrpc.com/connect"

	"github.com/Penrose0v0/Amai/src/hub/internal/auth"
	"github.com/Penrose0v0/Amai/src/hub/internal/backup"
	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/jobs"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
	"github.com/Penrose0v0/Amai/src/hub/internal/transport"
)

// 管理端点（契约里还没有对应的 RPC；给本机命令行与已认证的 owner 用）。全部要求 owner 角色；两个设备端点只接受本机设备（本地令牌）。
//
//	GET    /v1/admin/devices              列出登记过的设备（含已吊销的）
//	POST   /v1/admin/devices/{id}/revoke  吊销一台设备（立即生效，可以重复执行）；本机设备不能吊销
//	GET    /v1/admin/backups              列出备份（只有清单里的路径、哈希、序号与时间）
//	POST   /v1/admin/backups              开始一份手动备份（写到启动配置里的备份目录；不受定时备份的开关影响）：202 与任务（BackupTask）；
//	                                      已有一份在进行时返回那一个
//	GET    /v1/admin/backups/tasks/{id}   查询手动备份任务：running | succeeded（带备份的清单）| failed（带错误类别）
//	GET    /v1/admin/mcp-tokens           列出对外 MCP 的令牌（不含令牌原文）
//	POST   /v1/admin/mcp-tokens           为一个客户端签发令牌：{"client": "<名称>"}；令牌原文只在这次响应里出现
//	DELETE /v1/admin/mcp-tokens/{id}      吊销一个令牌（立即生效）
//	GET    /v1/admin/host-settings        契约里还没有的 Hub 设置（MCP 总开关、Hub 本机的导出目录），以及定时备份的开关与目录
//	PATCH  /v1/admin/host-settings        修改它们：{"mcp_enabled": true, "memory_export_directory": "/abs/path", "backup_enabled": false}
//	POST   /v1/admin/jobs/{name}/run      立即运行一个后台任务并返回它的状态
//	POST   /v1/admin/shutdown             让 Hub 优雅退出（与 SIGTERM 相同，Windows 上没有 SIGTERM）；只接受本机通道：202

// HubSettingsView 是管理端点读写的 Hub 设置。
type HubSettingsView struct {
	MCPEnabled            bool   `json:"mcp_enabled"`
	MemoryExportDirectory string `json:"memory_export_directory"`
	// BackupEnabled：定时备份是否开启（生效的取值）；BackupDirectory：启动配置里的备份目录（只读）。
	BackupEnabled   bool   `json:"backup_enabled"`
	BackupDirectory string `json:"backup_directory"`
	Version         int64  `json:"version"`
}

// HubSettingsPatch 是对它们的修改；没有给出的字段不变。
type HubSettingsPatch struct {
	MCPEnabled            *bool   `json:"mcp_enabled,omitempty"`
	MemoryExportDirectory *string `json:"memory_export_directory,omitempty"`
	// BackupEnabled：定时备份的开关（与 SettingsService 的 backup.enabled 是同一项）。
	BackupEnabled *bool `json:"backup_enabled,omitempty"`
}

// MCPTokenView 是一个令牌的记录（不含令牌原文）。
type MCPTokenView struct {
	ID        string     `json:"id"`
	Client    string     `json:"client"`
	CreatedAt time.Time  `json:"created_at"`
	RevokedAt *time.Time `json:"revoked_at,omitempty"`
	// DeviceID 是签发给哪台设备；没有表示 Hub 所在的机器。App 只补签、替换自己设备的令牌。
	DeviceID string `json:"device_id,omitempty"`
	// Fingerprint 让持有令牌的 App 认出哪一条记录是自己手里的（store.MCPToken）。
	Fingerprint string `json:"fingerprint"`
}

func tokenView(t store.MCPToken) MCPTokenView {
	return MCPTokenView{ID: t.ID, Client: t.Client, CreatedAt: t.CreatedAt, RevokedAt: t.RevokedAt,
		DeviceID: t.DeviceID, Fingerprint: t.Fingerprint}
}

// issuedTo 是令牌记在哪台设备名下。经本机 socket 来的请求在 Hub 所在的机器上，不记设备 ID：同机的 App 用自己的设备密钥
// 登录，`amai-hub mcp-token` 用本机令牌，说的都是这台机器；App 重新配对之后设备 ID 会变，机器没有变。
func issuedTo(r *http.Request, caller auth.Caller) string {
	if auth.PeerFrom(r.Context()).Local {
		return ""
	}
	return caller.Device.ID
}

// IssuedMCPToken 是签发的结果：令牌原文只在这里出现一次。
type IssuedMCPToken struct {
	MCPTokenView
	Token string `json:"token"`
	// URL 是 `amai-hub mcp --url` 的取值。
	URL string `json:"url"`
}

func ok(body any) transport.AdminReply {
	return transport.AdminReply{Status: http.StatusOK, Body: body}
}

func failed(status int, category string) transport.AdminReply {
	return transport.AdminReply{Status: status, Category: category}
}

func readJSON(r *http.Request, out any) bool {
	data, err := io.ReadAll(io.LimitReader(r.Body, 64<<10))
	if err != nil {
		return false
	}
	if len(bytes.TrimSpace(data)) == 0 {
		return true
	}
	return json.Unmarshal(data, out) == nil
}

// localAdmin 是只给本机通道上的 owner 用的管理端点：它管的是 Hub 所在的机器上的事，远程的设备即使是 owner 也不能用。
func localAdmin(s *transport.Server, name string, handle func(r *http.Request) transport.AdminReply) http.Handler {
	return s.Admin(name, auth.RoleOwner, func(r *http.Request, _ auth.Caller) transport.AdminReply {
		if !auth.PeerFrom(r.Context()).Local {
			return failed(http.StatusForbidden, connect.CodePermissionDenied.String())
		}
		return handle(r)
	})
}

func (h *Hub) registerAdmin(mux *http.ServeMux, s *transport.Server) {
	h.registerSecretImport(mux, s)
	h.registerDevices(mux, s)
	h.registerNetwork(mux, s)
	owner := auth.RoleOwner
	mux.Handle("GET /v1/admin/backups", s.Admin("GET /v1/admin/backups", owner, func(*http.Request, auth.Caller) transport.AdminReply {
		if h.cfg.Backup.Dir == "" {
			return ok([]backup.Info{})
		}
		list, err := backup.List(h.cfg.Backup.Dir)
		if err != nil {
			return failed(http.StatusServiceUnavailable, "backup_directory_unavailable")
		}
		if list == nil {
			list = []backup.Info{}
		}
		return ok(list)
	}))
	mux.Handle("POST /v1/admin/backups", s.Admin("POST /v1/admin/backups", owner, func(r *http.Request, _ auth.Caller) transport.AdminReply {
		if h.cfg.Backup.Dir == "" {
			return failed(http.StatusPreconditionFailed, "backup_not_configured")
		}
		dir, keep := h.cfg.Backup.Dir, h.backupKeep()
		task := h.backupTasks.start(h.now(), func(ctx context.Context) (backup.Result, error) {
			return h.CreateBackup(ctx, dir, keep)
		})
		return transport.AdminReply{Status: http.StatusAccepted, Body: task}
	}))
	mux.Handle("GET /v1/admin/backups/tasks/{id}", s.Admin("GET /v1/admin/backups/tasks", owner, func(r *http.Request, _ auth.Caller) transport.AdminReply {
		task, found := h.backupTasks.get(r.PathValue("id"))
		if !found {
			return failed(http.StatusNotFound, connect.CodeNotFound.String())
		}
		return ok(task)
	}))

	mux.Handle("GET /v1/admin/mcp-tokens", s.Admin("GET /v1/admin/mcp-tokens", owner, func(r *http.Request, _ auth.Caller) transport.AdminReply {
		tokens, err := h.Store.MCPTokens(r.Context())
		if err != nil {
			return failed(http.StatusServiceUnavailable, connect.CodeUnavailable.String())
		}
		out := []MCPTokenView{}
		for _, t := range tokens {
			out = append(out, tokenView(t))
		}
		return ok(out)
	}))
	mux.Handle("POST /v1/admin/mcp-tokens", s.Admin("POST /v1/admin/mcp-tokens", owner, func(r *http.Request, caller auth.Caller) transport.AdminReply {
		var request struct {
			Client string `json:"client"`
		}
		if !readJSON(r, &request) {
			return failed(http.StatusBadRequest, connect.CodeInvalidArgument.String())
		}
		token, record, err := h.Store.IssueMCPToken(r.Context(), request.Client, issuedTo(r, caller), h.now())
		if errors.Is(err, domain.ErrInvalidWrite) {
			return failed(http.StatusBadRequest, "invalid_client_name")
		}
		if err != nil {
			return failed(http.StatusServiceUnavailable, connect.CodeUnavailable.String())
		}
		h.log.Info("mcp token issued", "id", record.ID)
		return ok(IssuedMCPToken{
			MCPTokenView: tokenView(record),
			Token:        token, URL: h.mcpAddress,
		})
	}))
	mux.Handle("DELETE /v1/admin/mcp-tokens/{id}", s.Admin("DELETE /v1/admin/mcp-tokens", owner, func(r *http.Request, _ auth.Caller) transport.AdminReply {
		revoked, err := h.Store.RevokeMCPToken(r.Context(), r.PathValue("id"), h.now())
		if err != nil {
			return failed(http.StatusServiceUnavailable, connect.CodeUnavailable.String())
		}
		if !revoked {
			return failed(http.StatusNotFound, connect.CodeNotFound.String())
		}
		h.log.Info("mcp token revoked", "id", r.PathValue("id"))
		return ok(map[string]bool{"revoked": true})
	}))

	mux.Handle("GET /v1/admin/host-settings", s.Admin("GET /v1/admin/host-settings", owner, func(r *http.Request, _ auth.Caller) transport.AdminReply {
		snap, err := h.Store.Settings(r.Context())
		if err != nil {
			return failed(http.StatusServiceUnavailable, connect.CodeUnavailable.String())
		}
		return ok(h.hubSettingsView(snap))
	}))
	mux.Handle("PATCH /v1/admin/host-settings", s.Admin("PATCH /v1/admin/host-settings", owner, func(r *http.Request, _ auth.Caller) transport.AdminReply {
		var patch HubSettingsPatch
		if !readJSON(r, &patch) {
			return failed(http.StatusBadRequest, connect.CodeInvalidArgument.String())
		}
		snap, err := h.UpdateHubSettings(r, patch)
		if errors.Is(err, store.ErrInvalidSettings) {
			return failed(http.StatusBadRequest, "invalid_settings")
		}
		if err != nil {
			return failed(http.StatusServiceUnavailable, connect.CodeUnavailable.String())
		}
		return ok(h.hubSettingsView(snap))
	}))

	// 立即查看一次记忆生成：该跑就跑一段（与定时运行互斥），返回不含内容的结局。诊断与测试用。
	mux.Handle("POST /v1/admin/memory-generation/run", s.Admin("POST /v1/admin/memory-generation/run", owner, func(r *http.Request, _ auth.Caller) transport.AdminReply {
		tick, err := h.memgen.RunNow(r.Context())
		if errors.Is(err, ErrMemoryGenerationUnavailable) {
			return failed(http.StatusNotImplemented, connect.CodeUnimplemented.String())
		}
		if err != nil {
			return failed(http.StatusServiceUnavailable, jobs.Category(err))
		}
		return ok(tick)
	}))

	mux.Handle("POST /v1/admin/jobs/{name}/run", s.Admin("POST /v1/admin/jobs/run", owner, func(r *http.Request, _ auth.Caller) transport.AdminReply {
		name := r.PathValue("name")
		err := h.Jobs.RunNow(r.Context(), name)
		if errors.Is(err, jobs.ErrUnknownJob) {
			return failed(http.StatusNotFound, connect.CodeNotFound.String())
		}
		for _, st := range h.Jobs.Status() {
			if st.Name == name {
				return ok(st)
			}
		}
		return failed(http.StatusNotFound, connect.CodeNotFound.String())
	}))

	mux.Handle("POST /v1/admin/shutdown", localAdmin(s, "POST /v1/admin/shutdown", func(*http.Request) transport.AdminReply {
		h.stopOnce.Do(func() { close(h.stopRequested) })
		return transport.AdminReply{Status: http.StatusAccepted, Body: map[string]bool{"stopping": true}}
	}))
}

func (h *Hub) hubSettingsView(snap store.SettingsSnapshot) HubSettingsView {
	return HubSettingsView{
		MCPEnabled: snap.Settings.MCPEnabled(), MemoryExportDirectory: snap.Settings.MemoryExportDirectory,
		BackupEnabled: snap.Settings.Backup.Resolve(h.backupFallback()).Enabled, BackupDirectory: h.cfg.Backup.Dir,
		Version: snap.Version,
	}
}

// UpdateHubSettings 修改契约里还没有的 Hub 设置，并让它们立即生效（与 UpdateSettings 一样通知 Hub 的其他部分）。
// 别人同时改了设置时重读再改（这几项与其他设置互不相干）。
func (h *Hub) UpdateHubSettings(r *http.Request, patch HubSettingsPatch) (store.SettingsSnapshot, error) {
	ctx := r.Context()
	if patch.MemoryExportDirectory != nil && *patch.MemoryExportDirectory != "" {
		cleaned := filepath.Clean(*patch.MemoryExportDirectory)
		patch.MemoryExportDirectory = &cleaned
	}
	for attempt := 0; ; attempt++ {
		current, err := h.Store.Settings(ctx)
		if err != nil {
			return current, err
		}
		snap, err := h.Store.UpdateSettings(ctx, current.Version, func(s *store.HubSettings) error {
			if patch.MCPEnabled != nil {
				s.MCP = &store.MCPSettings{Enabled: *patch.MCPEnabled}
			}
			if patch.MemoryExportDirectory != nil {
				s.MemoryExportDirectory = *patch.MemoryExportDirectory
			}
			if patch.BackupEnabled != nil {
				enabled := *patch.BackupEnabled
				s.Backup.Enabled = &enabled
			}
			return nil
		}, h.now())
		if errors.Is(err, store.ErrSettingsVersionConflict) && attempt < 3 {
			continue
		}
		if err != nil {
			return snap, err
		}
		h.settingsChanged(snap)
		return snap, nil
	}
}
