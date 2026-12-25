package app

import (
	"crypto/rand"
	"encoding/hex"
	"net/http"
	"strings"
	"testing"

	"connectrpc.com/connect"

	amaiv1 "github.com/Penrose0v0/Amai/src/hub/gen/amai/v1"
	"github.com/Penrose0v0/Amai/src/hub/gen/amai/v1/amaiv1connect"
	"github.com/Penrose0v0/Amai/src/hub/internal/app/apptest"
	"github.com/Penrose0v0/Amai/src/hub/internal/auth"
	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

func pairing(on apptest.Endpoint, bearer string) amaiv1connect.PairingServiceClient {
	return amaiv1connect.NewPairingServiceClient(on.HTTP, on.BaseURL, connect.WithInterceptors(headerInterceptor{bearer}))
}

// 整个流程经 TLS：新设备请求、另一台 owner 设备确认、输入验证码、登录、被吊销（ADR-0027）。
func TestPairing_RequestApproveCompleteRevoke(t *testing.T) {
	th := startHub(t, nil)
	_, ownerToken := th.pairDevice(auth.RoleSensor, auth.RoleOwner)
	_, sensorToken := th.pairDevice(auth.RoleSensor)
	owner, anonymous := pairing(th.remote, ownerToken), pairing(th.remote, "")

	device, _ := apptest.NewDevice()
	nonce := make([]byte, 32)
	_, _ = rand.Read(nonce)
	offer, err := anonymous.RequestPairing(ctxBg, connect.NewRequest(&amaiv1.RequestPairingRequest{
		DeviceName: "Air", Platform: "macos", DevicePublicKey: device.PublicKey(), DeviceNonce: nonce,
	}))
	if err != nil {
		t.Fatal(err)
	}
	id := offer.Msg.GetRequestId()

	// 只有 owner 能看、能确认、能管理设备。
	for name, c := range map[string]amaiv1connect.PairingServiceClient{"sensor": pairing(th.remote, sensorToken), "anonymous": anonymous} {
		want := connect.CodePermissionDenied
		if name == "anonymous" {
			want = connect.CodeUnauthenticated
		}
		_, listErr := c.ListPairingRequests(ctxBg, connect.NewRequest(&amaiv1.ListPairingRequestsRequest{}))
		_, approveErr := c.ApprovePairingRequest(ctxBg, connect.NewRequest(&amaiv1.ApprovePairingRequestRequest{RequestId: id}))
		_, denyErr := c.DenyPairingRequest(ctxBg, connect.NewRequest(&amaiv1.DenyPairingRequestRequest{RequestId: id}))
		_, devicesErr := c.ListDevices(ctxBg, connect.NewRequest(&amaiv1.ListDevicesRequest{}))
		_, revokeErr := c.RevokeDevice(ctxBg, connect.NewRequest(&amaiv1.RevokeDeviceRequest{DeviceId: "x"}))
		for method, err := range map[string]error{"list": listErr, "approve": approveErr, "deny": denyErr, "devices": devicesErr, "revoke": revokeErr} {
			if code(err) != want {
				t.Errorf("%s %s: %v", name, method, err)
			}
		}
	}

	requests, err := owner.ListPairingRequests(ctxBg, connect.NewRequest(&amaiv1.ListPairingRequestsRequest{}))
	if err != nil || len(requests.Msg.GetRequests()) != 1 || requests.Msg.GetRequests()[0].GetDeviceName() != "Air" {
		t.Fatalf("requests: %v %v", requests, err)
	}
	approved, err := owner.ApprovePairingRequest(ctxBg, connect.NewRequest(&amaiv1.ApprovePairingRequestRequest{RequestId: id}))
	if err != nil {
		t.Fatal(err)
	}
	state, err := anonymous.GetPairingRequest(ctxBg, connect.NewRequest(&amaiv1.GetPairingRequestRequest{RequestId: id}))
	if err != nil || state.Msg.GetState() != amaiv1.PairingState_PAIRING_STATE_APPROVED {
		t.Fatalf("state: %v %v", state, err)
	}
	seen, _ := hex.DecodeString(th.hub.Identity.Fingerprint)
	proof, verify, err := auth.DevicePairingProofs(approved.Msg.GetCode(), seen, device.PublicKey(), id, nonce, offer.Msg.GetHubNonce())
	if err != nil {
		t.Fatal(err)
	}
	rejected, err := anonymous.CompletePairing(ctxBg, connect.NewRequest(&amaiv1.CompletePairingRequest{RequestId: id, DeviceProof: proof[1:]}))
	if err != nil || rejected.Msg.GetAccepted() || rejected.Msg.GetAttemptsLeft() != 2 || rejected.Msg.GetDeviceId() != "" {
		t.Fatalf("a wrong proof: %v %v", rejected, err)
	}
	done, err := anonymous.CompletePairing(ctxBg, connect.NewRequest(&amaiv1.CompletePairingRequest{RequestId: id, DeviceProof: proof}))
	if err != nil || !done.Msg.GetAccepted() || !verify(done.Msg.GetDeviceId(), done.Msg.GetHubProof()) {
		t.Fatalf("complete: %v %v", done, err)
	}
	device.ID = done.Msg.GetDeviceId()
	token, err := device.Login(ctxBg, th.remote)
	if err != nil {
		t.Fatal(err)
	}

	// 新设备也是 owner：看得到设备表，认得出自己；Hub 自己的身份不能吊销。
	fresh := pairing(th.remote, token)
	devices, err := fresh.ListDevices(ctxBg, connect.NewRequest(&amaiv1.ListDevicesRequest{}))
	if err != nil || len(devices.Msg.GetDevices()) != 4 {
		t.Fatalf("devices: %v %v", devices, err)
	}
	for _, d := range devices.Msg.GetDevices() {
		if d.GetIsCaller() != (d.GetId() == device.ID) || d.GetIsHub() != (d.GetId() == store.LocalDeviceID) {
			t.Fatalf("device %v", d)
		}
	}
	if _, err := fresh.RevokeDevice(ctxBg, connect.NewRequest(&amaiv1.RevokeDeviceRequest{DeviceId: store.LocalDeviceID})); code(err) != connect.CodeFailedPrecondition {
		t.Fatalf("revoking the hub: %v", err)
	}
	if _, err := owner.RevokeDevice(ctxBg, connect.NewRequest(&amaiv1.RevokeDeviceRequest{DeviceId: "dev-none"})); code(err) != connect.CodeNotFound {
		t.Fatalf("revoking an unknown device: %v", err)
	}
	if _, err := owner.RevokeDevice(ctxBg, connect.NewRequest(&amaiv1.RevokeDeviceRequest{DeviceId: device.ID})); err != nil {
		t.Fatal(err)
	}
	if _, err := fresh.ListDevices(ctxBg, connect.NewRequest(&amaiv1.ListDevicesRequest{})); code(err) != connect.CodeUnauthenticated {
		t.Fatalf("after the revocation: %v", err)
	}
	// 验证码与证明不进日志。
	if logs := th.logs.String(); strings.Contains(logs, approved.Msg.GetCode()) {
		t.Fatal("the code was logged")
	}
}

// 对外 MCP 经 TLS：凭据是 MCP 令牌，不是设备令牌；本机 socket 上的主服务不提供它；带 Origin 的请求拒绝。
func TestMCP_OverTheNetworkListener(t *testing.T) {
	th := startHub(t, nil)
	_, deviceToken := th.pairDevice(auth.RoleSensor, auth.RoleOwner)
	settings, err := th.hub.Store.Settings(ctxBg)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := th.hub.Store.UpdateSettings(ctxBg, settings.Version, func(s *store.HubSettings) error {
		s.MCP = &store.MCPSettings{Enabled: true}
		return nil
	}, th.hub.now()); err != nil {
		t.Fatal(err)
	}
	mcpToken, _, err := th.hub.Store.IssueMCPToken(ctxBg, "claude-code-air", "laptop", th.hub.now())
	if err != nil {
		t.Fatal(err)
	}
	if err := th.hub.Store.SetGrant(ctxBg, domain.External("mcp:claude-code-air"), domain.ScopeMemory("work"), domain.Personal, store.GrantOptions{}, th.hub.now()); err != nil {
		t.Fatal(err)
	}
	post := func(on apptest.Endpoint, bearer, origin string) (int, string) {
		t.Helper()
		body := `{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"get_memory","arguments":{"category":"work"}}}`
		request, _ := http.NewRequest(http.MethodPost, on.BaseURL+"/mcp", strings.NewReader(body))
		request.Header.Set("Content-Type", "application/json")
		request.Header.Set("Accept", "application/json, text/event-stream")
		request.Header.Set("MCP-Protocol-Version", "2025-11-25")
		request.Header.Set("Authorization", "Bearer "+bearer)
		if origin != "" {
			request.Header.Set("Origin", origin)
		}
		response, err := on.HTTP.Do(request)
		if err != nil {
			t.Fatal(err)
		}
		defer response.Body.Close()
		data := make([]byte, 4096)
		n, _ := response.Body.Read(data)
		return response.StatusCode, string(data[:n])
	}
	if status, body := post(th.remote, mcpToken, ""); status != http.StatusOK || !strings.Contains(body, `"result"`) || strings.Contains(body, `"isError":true`) {
		t.Fatalf("over TLS: %d %s", status, body)
	}
	if status, _ := post(th.remote, deviceToken, ""); status != http.StatusUnauthorized {
		t.Fatalf("a device token: %d", status)
	}
	if status, _ := post(th.remote, mcpToken, "https://example.com"); status != http.StatusForbidden {
		t.Fatalf("a browser origin: %d", status)
	}
	if status, _ := post(th.local, mcpToken, ""); status != http.StatusNotFound {
		t.Fatalf("on the local socket: %d", status)
	}
}
