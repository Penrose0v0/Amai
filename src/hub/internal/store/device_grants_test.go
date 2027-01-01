package store

import (
	"testing"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 设备操控的授权：默认没有；按设备、按能力设置与撤销；命令不能设成直接执行；吊销设备时一并删除。
func TestDeviceGrants_SetChangeRevoke(t *testing.T) {
	s := openStore(t)
	agent, other := domain.External("mcp:amai-agent"), domain.External("mcp:other")
	for _, id := range []string{"dev-a", "dev-b"} {
		noError(t, s.RegisterDevice(ctxBg, Device{ID: id, Name: id, Platform: "macos", Roles: []string{"sensor"}}, at(0)))
	}
	grants, err := s.DeviceGrants(ctxBg)
	noError(t, err)
	equal(t, "grants of a new database", len(grants), 0)

	noError(t, s.SetDeviceGrant(ctxBg, agent, "dev-a", domain.DeviceView, domain.DeviceAllow, at(1)))
	noError(t, s.SetDeviceGrant(ctxBg, agent, "dev-a", domain.DeviceCommand, domain.DeviceAsk, at(1)))
	noError(t, s.SetDeviceGrant(ctxBg, agent, "dev-b", domain.DeviceView, domain.DeviceAsk, at(1)))
	noError(t, s.SetDeviceGrant(ctxBg, other, "dev-a", domain.DeviceView, domain.DeviceAsk, at(1)))
	noError(t, s.SetDeviceGrant(ctxBg, agent, "dev-a", domain.DeviceView, domain.DeviceAsk, at(2)))
	grants, err = s.DeviceGrants(ctxBg)
	noError(t, err)
	equalSlices(t, "grants", grants, []DeviceGrant{
		{"external:mcp:amai-agent", "dev-a", domain.DeviceCommand, domain.DeviceAsk},
		{"external:mcp:amai-agent", "dev-a", domain.DeviceView, domain.DeviceAsk},
		{"external:mcp:amai-agent", "dev-b", domain.DeviceView, domain.DeviceAsk},
		{"external:mcp:other", "dev-a", domain.DeviceView, domain.DeviceAsk},
	})

	expectError(t, s.SetDeviceGrant(ctxBg, agent, "dev-a", domain.DeviceCommand, domain.DeviceAllow, at(3)), domain.ErrInvalidGrant)
	noError(t, s.SetDeviceGrant(ctxBg, agent, "dev-a", domain.DeviceCommand, domain.DeviceAgent, at(3)))
	decides, err := s.DeviceGrantMode(ctxBg, "external:mcp:amai-agent", "dev-a", domain.DeviceCommand)
	noError(t, err)
	equal(t, "a command the agent decides on", decides, domain.DeviceAgent)
	expectError(t, s.SetDeviceGrant(ctxBg, agent, "dev-a", "everything", domain.DeviceAsk, at(3)), domain.ErrInvalidGrant)
	expectError(t, s.SetDeviceGrant(ctxBg, domain.Assistant(), "dev-a", domain.DeviceView, domain.DeviceAsk, at(3)), domain.ErrInvalidGrant)
	expectError(t, s.SetDeviceGrant(ctxBg, agent, "dev-missing", domain.DeviceView, domain.DeviceAsk, at(3)), domain.ErrNotFound)

	expectError(t, s.SetDeviceGrant(ctxBg, agent, "dev-a", domain.DeviceView, "sometimes", at(3)), domain.ErrInvalidGrant)

	// 输入以查看为前提。
	noError(t, s.SetDeviceGrant(ctxBg, agent, "dev-b", domain.DeviceInput, domain.DeviceAsk, at(3)))
	noError(t, s.SetDeviceGrant(ctxBg, agent, "dev-b", domain.DeviceView, "", at(3)))
	mode, err := s.DeviceGrantMode(ctxBg, "external:mcp:amai-agent", "dev-b", domain.DeviceInput)
	noError(t, err)
	equal(t, "input after view was revoked", mode, "")
	expectError(t, s.SetDeviceGrant(ctxBg, agent, "dev-b", domain.DeviceInput, domain.DeviceAsk, at(3)), domain.ErrInvalidGrant)
	noError(t, s.SetDeviceGrant(ctxBg, agent, "dev-b", domain.DeviceView, domain.DeviceAsk, at(3)))
	mode, err = s.DeviceGrantMode(ctxBg, "external:mcp:amai-agent", "dev-b", domain.DeviceView)
	noError(t, err)
	equal(t, "view", mode, domain.DeviceAsk)

	noError(t, s.SetDeviceGrant(ctxBg, agent, "dev-a", domain.DeviceCommand, "", at(4)))
	noError(t, s.RevokeDevice(ctxBg, "dev-b", at(5)))
	grants, err = s.DeviceGrants(ctxBg)
	noError(t, err)
	equalSlices(t, "grants after revoking", grants, []DeviceGrant{
		{"external:mcp:amai-agent", "dev-a", domain.DeviceView, domain.DeviceAsk},
		{"external:mcp:other", "dev-a", domain.DeviceView, domain.DeviceAsk},
	})
	expectError(t, s.SetDeviceGrant(ctxBg, agent, "dev-b", domain.DeviceView, domain.DeviceAsk, at(6)), domain.ErrNotFound)
}
