package app

import (
	"context"
	"encoding/json"
	"net/http"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"connectrpc.com/connect"

	amaiv1 "github.com/Penrose0v0/Amai/src/hub/gen/amai/v1"
	"github.com/Penrose0v0/Amai/src/hub/gen/amai/v1/amaiv1connect"
	"github.com/Penrose0v0/Amai/src/hub/internal/app/apptest"
	"github.com/Penrose0v0/Amai/src/hub/internal/auth"
	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	it "github.com/Penrose0v0/Amai/src/hub/internal/ingest/ingesttest"
)

func (th *testHub) revoke(id string) (int, RevokedDevice) {
	th.t.Helper()
	status, data, err := th.local.Do(http.MethodPost, "/v1/admin/devices/"+id+"/revoke", th.localToken, "", nil)
	if err != nil {
		th.t.Fatal(err)
	}
	var out RevokedDevice
	_ = json.Unmarshal(data, &out)
	return status, out
}

// 吊销经管理端点、对 TLS 上的设备立即生效：令牌、登录、上传、正开着的流都被拒绝；另一台设备照常；已上报的数据保留；
// Hub 重启之后仍然是吊销的。
func TestRevokeDevice_CutsOffThatDeviceOnly(t *testing.T) {
	th := startHub(t, nil)
	lost, lostToken := th.pairDevice(auth.RoleSensor, auth.RoleOwner)
	kept, keptToken := th.pairDevice(auth.RoleSensor)
	submit(t, th.remote, lostToken, "lost", it.Record(1, it.Batch(1, 10, it.SurfaceSpec{Lines: []string{"之前上报的"}})))
	info, err := th.remote.PairingCode(lostToken, auth.RoleOwner)
	if err != nil {
		t.Fatal(err)
	}

	// 开着的流：先收到第一条，之后一直等着。
	ctx, cancel := context.WithTimeout(ctxBg, 20*time.Second)
	defer cancel()
	watcher := amaiv1connect.NewStatusServiceClient(th.remote.HTTP, th.remote.BaseURL, connect.WithInterceptors(headerInterceptor{lostToken}))
	stream, err := watcher.WatchChanges(ctx, connect.NewRequest(&amaiv1.WatchChangesRequest{}))
	if err != nil || !stream.Receive() {
		t.Fatalf("watch: %v %v", err, stream.Err())
	}
	ended := make(chan error, 1)
	go func() {
		for stream.Receive() {
		}
		ended <- stream.Err()
	}()

	status, revoked := th.revoke(lost.ID)
	if status != http.StatusOK || revoked.ID != lost.ID || revoked.RevokedAt == nil || revoked.AlreadyRevoked {
		t.Fatalf("revoke: HTTP %d %+v", status, revoked)
	}
	select {
	case err := <-ended:
		if code(err) != connect.CodeUnauthenticated {
			t.Fatalf("the open stream ended with %v", err)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("an open stream survived the revocation")
	}
	refused := func(when string) {
		t.Helper()
		request := connect.NewRequest(&amaiv1.SubmitRequest{StreamId: "lost", Records: []*amaiv1.StreamRecord{it.Record(2, it.Batch(2, 20))}})
		if _, err := th.remote.Ingest(lostToken).Submit(ctxBg, request); code(err) != connect.CodeUnauthenticated {
			t.Fatalf("%s: submit: %v", when, err)
		}
		if status, _ := th.remote.Upload(lostToken, it.PNG(1)); status != http.StatusUnauthorized {
			t.Fatalf("%s: upload: %d", when, status)
		}
		if _, err := lost.Login(ctxBg, th.remote); code(err) != connect.CodeUnauthenticated {
			t.Fatalf("%s: login: %v", when, err)
		}
	}
	refused("after the revocation")
	// 它签发而没有用掉的配对码也作废。
	fresh, _ := apptest.NewDevice()
	if err := fresh.Pair(ctxBg, th.remote, info.PairingCode, "x"); code(err) != connect.CodePermissionDenied {
		t.Fatalf("a pairing code of the revoked device: %v", err)
	}

	// 另一台：令牌、重新登录、上报都照常。
	submit(t, th.remote, keptToken, "kept", it.Record(1, it.Batch(11, 10, it.SurfaceSpec{Lines: []string{"另一台"}})))
	if _, err := kept.Login(ctxBg, th.remote); err != nil {
		t.Fatalf("the other device cannot log in: %v", err)
	}
	if detail, _ := th.hub.Store.Observation(ctxBg, domain.Owner(), it.SurfaceID(1, 0)); detail == nil {
		t.Fatal("the revocation removed uploaded data")
	}
	// 再次吊销：没有变化，时间是第一次的。
	if status, again := th.revoke(lost.ID); status != http.StatusOK || !again.AlreadyRevoked || !again.RevokedAt.Equal(*revoked.RevokedAt) {
		t.Fatalf("second revoke: HTTP %d %+v", status, again)
	}

	// 重启。
	dir := th.dir
	shutdown(t, th)
	th = startHub(t, func(c *Config) { c.DataDir = dir })
	refused("after a restart")
	token, err := kept.Login(ctxBg, th.remote)
	if err != nil {
		t.Fatalf("the other device after a restart: %v", err)
	}
	submit(t, th.remote, token, "kept", it.Record(2, it.Batch(12, 20, it.SurfaceSpec{Lines: []string{"重启之后"}})))
}

// 只有本机命令行能列出与吊销设备：owner 设备的令牌（socket 与 TLS）、sensor、TLS 上的本地令牌都不行。
func TestRevokeDevice_IsOnlyForTheLocalMachine(t *testing.T) {
	th := startHub(t, nil)
	owner, ownerToken := th.pairDevice(auth.RoleOwner)
	target, targetToken := th.pairDevice(auth.RoleSensor)
	for name, try := range map[string]struct {
		endpoint apptest.Endpoint
		token    string
	}{
		"owner over TLS": {th.remote, ownerToken}, "owner on the socket": {th.local, ownerToken},
		"sensor": {th.remote, targetToken}, "local token over TLS": {th.remote, th.localToken},
	} {
		if status, _, _ := try.endpoint.Do(http.MethodPost, "/v1/admin/devices/"+target.ID+"/revoke", try.token, "", nil); status != http.StatusForbidden {
			t.Fatalf("%s revoking: %d", name, status)
		}
		if status, _, _ := try.endpoint.Do(http.MethodGet, "/v1/admin/devices", try.token, "", nil); status != http.StatusForbidden {
			t.Fatalf("%s listing: %d", name, status)
		}
	}
	if status, _ := th.revoke("dev-nobody"); status != http.StatusNotFound {
		t.Fatalf("unknown device: %d", status)
	}
	if status, _ := th.revoke("local"); status != http.StatusBadRequest {
		t.Fatalf("the local device: %d", status)
	}
	status, data, err := th.local.Do(http.MethodGet, "/v1/admin/devices", th.localToken, "", nil)
	var devices []DeviceView
	if err != nil || status != http.StatusOK || json.Unmarshal(data, &devices) != nil || len(devices) != 3 {
		t.Fatalf("list: %d %s %v", status, data, err)
	}
	for _, d := range devices {
		if d.RevokedAt != nil {
			t.Fatalf("%s was revoked by a refused request", d.ID)
		}
	}
	if !strings.Contains(string(data), owner.ID) || strings.Contains(string(data), "public_key") {
		t.Fatalf("list: %s", data)
	}
}

// 备份里设备还有效，备份之后吊销：恢复不能让它重新可用。
func TestRestore_KeepsDevicesRevokedAfterTheBackup(t *testing.T) {
	backupDir := filepath.Join(t.TempDir(), "backups")
	configure := func(c *Config) { c.Backup.Dir = backupDir }
	th := startHub(t, configure)
	lost, lostToken := th.pairDevice(auth.RoleSensor)
	kept, _ := th.pairDevice(auth.RoleSensor)
	submit(t, th.remote, lostToken, "lost", it.Record(1, it.Batch(1, 10)))
	result, err := th.hub.CreateBackup(ctxBg, backupDir, 0)
	if err != nil {
		t.Fatal(err)
	}
	// 备份之后又上报了一条，然后吊销：恢复之后这一条是缺口。
	submit(t, th.remote, lostToken, "lost", it.Record(2, it.Batch(2, 20)))
	if status, _ := th.revoke(lost.ID); status != http.StatusOK {
		t.Fatalf("revoke: %d", status)
	}
	dir := th.dir
	shutdown(t, th)
	report, err := Restore(ctxBg, RestoreConfig{DataDir: dir, From: result.Path})
	if err != nil || report.RevokedAgain != 1 || report.UnknownDevices != 0 || report.Gaps != 1 {
		t.Fatalf("restore: %+v %v", report, err)
	}
	th = startHub(t, func(c *Config) { configure(c); c.DataDir = dir })
	if _, err := lost.Login(ctxBg, th.remote); code(err) != connect.CodeUnauthenticated {
		t.Fatalf("a restore brought the revoked device back: %v", err)
	}
	if _, err := kept.Login(ctxBg, th.remote); err != nil {
		t.Fatalf("the other device: %v", err)
	}
}

// 令牌记在提出请求的设备名下（经 TLS）；经本机 socket 的都算 Hub 所在的机器，包括同机 App 自己的设备密钥。
// 吊销那台设备不影响它的 Agent 的令牌（ADR-0026：不连带吊销）。
func TestMCPTokens_BelongToTheDeviceThatAsked(t *testing.T) {
	th := startHub(t, nil)
	laptop, laptopToken := th.pairDevice(auth.RoleSensor, auth.RoleOwner)
	issue := func(on apptest.Endpoint, bearer string) IssuedMCPToken {
		t.Helper()
		status, data, err := on.Do(http.MethodPost, "/v1/admin/mcp-tokens", bearer, "application/json", []byte(`{"client":"claude-code"}`))
		if err != nil || status != http.StatusOK {
			t.Fatalf("issue: HTTP %d %v", status, err)
		}
		var out IssuedMCPToken
		if err := json.Unmarshal(data, &out); err != nil {
			t.Fatal(err)
		}
		return out
	}
	remote := issue(th.remote, laptopToken)
	if remote.DeviceID != laptop.ID || remote.Fingerprint == "" {
		t.Fatalf("remote token = %+v", remote.MCPTokenView)
	}
	for name, bearer := range map[string]string{"local token": th.localToken, "device key on the socket": laptopToken} {
		if token := issue(th.local, bearer); token.DeviceID != "" {
			t.Fatalf("%s: recorded device %q", name, token.DeviceID)
		}
	}
	th.revoke(laptop.ID)
	if _, ok, err := th.hub.Store.MCPTokenClient(ctxBg, remote.Token); err != nil || !ok {
		t.Fatalf("revoking the device revoked its agent: %v %v", ok, err)
	}
}
