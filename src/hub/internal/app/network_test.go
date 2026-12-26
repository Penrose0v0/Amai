package app

import (
	"encoding/json"
	"net"
	"net/http"
	"testing"

	"github.com/Penrose0v0/Amai/src/hub/internal/app/apptest"
	"github.com/Penrose0v0/Amai/src/hub/internal/auth"
)

// 运行中打开、换掉与关掉网络监听；本机 socket 一直可用，地址打不开时 Hub 不受影响，远程的 owner 不能改。
func TestNetworkAccess_ChangesWhileRunning(t *testing.T) {
	th := startHub(t, nil)
	_, ownerToken := th.pairDevice(auth.RoleSensor, auth.RoleOwner)
	set := func(on apptest.Endpoint, token, listen string) (int, NetworkAccess) {
		t.Helper()
		body, _ := json.Marshal(map[string]string{"listen": listen})
		status, reply, err := on.Do(http.MethodPut, "/v1/admin/network", token, "application/json", body)
		if err != nil {
			t.Fatal(err)
		}
		var out NetworkAccess
		_ = json.Unmarshal(reply, &out)
		return status, out
	}
	reachable := func(address string) bool {
		on := apptest.Endpoint{HTTP: apptest.PinnedClient(th.hub.Identity.Fingerprint), BaseURL: "https://" + address}
		status, _, err := on.Do(http.MethodGet, "/v1/admin/status", ownerToken, "", nil)
		return err == nil && status == http.StatusOK
	}

	if status, _ := set(th.remote, ownerToken, ""); status != http.StatusForbidden {
		t.Fatalf("a remote owner changed the listener: %d", status)
	}
	first := th.hub.Transport.TCPAddr()
	if !reachable(first) {
		t.Fatal("not reachable at the configured address")
	}
	// 同机的 App 用自己的设备密钥登录，也经本机 socket。
	if status, access := set(th.local, ownerToken, ""); status != http.StatusOK || access.Listen != "" || access.Fingerprint != th.hub.Identity.Fingerprint {
		t.Fatalf("off: %d %+v", status, access)
	}
	if reachable(first) {
		t.Fatal("still reachable after the listener was closed")
	}
	status, access := set(th.local, th.localToken, "127.0.0.1:0")
	if status != http.StatusOK || !reachable(access.Listen) {
		t.Fatalf("on: %d %+v", status, access)
	}
	if status, again := set(th.local, th.localToken, "127.0.0.1:0"); status != http.StatusOK || again.Listen != access.Listen {
		t.Fatalf("the same address must not reopen the listener: %d %+v", status, again)
	}

	busy, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer busy.Close()
	if status, _ := set(th.local, th.localToken, busy.Addr().String()); status != http.StatusConflict {
		t.Fatalf("a busy address: %d", status)
	}
	if status, _ := set(th.local, th.localToken, "nonsense"); status != http.StatusBadRequest {
		t.Fatalf("an invalid address: %d", status)
	}
	// 失败之后可以再打开。
	if status, access = set(th.local, th.localToken, "127.0.0.1:0"); status != http.StatusOK || !reachable(access.Listen) {
		t.Fatalf("on again: %d %+v", status, access)
	}
}

// 要求 Hub 退出：同机的 owner 可以，重复要求没有影响；远程的 owner 与只能上报的本机设备不行。
func TestShutdownEndpoint_OnlyForOwnersOnTheHubsMachine(t *testing.T) {
	th := startHub(t, nil)
	_, ownerToken := th.pairDevice(auth.RoleSensor, auth.RoleOwner)
	_, sensorToken := th.pairDevice(auth.RoleSensor)
	ask := func(on apptest.Endpoint, token string) int {
		t.Helper()
		status, _, err := on.Do(http.MethodPost, "/v1/admin/shutdown", token, "", nil)
		if err != nil {
			t.Fatal(err)
		}
		return status
	}
	if remote, sensor := ask(th.remote, ownerToken), ask(th.local, sensorToken); remote != http.StatusForbidden || sensor != http.StatusForbidden {
		t.Fatalf("a remote owner got %d, a local sensor got %d", remote, sensor)
	}
	select {
	case <-th.hub.StopRequested():
		t.Fatal("a refused request stopped the hub")
	default:
	}
	for range 2 {
		if status := ask(th.local, th.localToken); status != http.StatusAccepted {
			t.Fatalf("shutdown: %d", status)
		}
	}
	select {
	case <-th.hub.StopRequested():
	default:
		t.Fatal("the request was accepted but nothing was signalled")
	}
}
