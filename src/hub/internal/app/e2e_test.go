package app

import (
	"bytes"
	"compress/gzip"
	"context"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"connectrpc.com/connect"

	amaiv1 "github.com/Penrose0v0/Amai/src/hub/gen/amai/v1"
	"github.com/Penrose0v0/Amai/src/hub/gen/amai/v1/amaiv1connect"
	"github.com/Penrose0v0/Amai/src/hub/internal/app/apptest"
	"github.com/Penrose0v0/Amai/src/hub/internal/auth"
	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/ingest"
	it "github.com/Penrose0v0/Amai/src/hub/internal/ingest/ingesttest"
	"github.com/Penrose0v0/Amai/src/hub/internal/localipc"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
	"github.com/Penrose0v0/Amai/src/hub/internal/textrules"
	"github.com/Penrose0v0/Amai/src/hub/internal/transport"
)

// 端到端测试：在测试里启动完整的 Hub（临时数据目录，Unix socket 与 TLS 两种监听），用 connect-go 的客户端
// 走"配对 → 登录 → 握手 → 上传图像 → 提交批次 → 查询水位"，再直接经存储层以用户本人读回核对。

var ctxBg = context.Background()

type lockedBuffer struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (b *lockedBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.Write(p)
}

func (b *lockedBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.String()
}

type testHub struct {
	t    *testing.T
	hub  *Hub
	logs *lockedBuffer
	dir  string
	// local：本机 socket；remote：TLS。
	local, remote apptest.Endpoint
	localToken    string
}

func startHub(t *testing.T, configure func(*Config)) *testHub {
	t.Helper()
	th := &testHub{t: t, logs: &lockedBuffer{}, dir: t.TempDir()}
	cfg := Config{
		DataDir:    th.dir,
		SocketPath: apptest.LocalEndpoint(t),
		TCPAddr:    "127.0.0.1:0",
		Logger:     slog.New(slog.NewJSONHandler(th.logs, &slog.HandlerOptions{Level: slog.LevelDebug})),
	}
	if configure != nil {
		configure(&cfg)
	}
	th.dir = cfg.DataDir
	hub, err := Start(ctxBg, cfg)
	if err != nil {
		t.Fatalf("start: %v", err)
	}
	th.hub = hub
	t.Cleanup(func() {
		ctx, cancel := context.WithTimeout(ctxBg, 10*time.Second)
		defer cancel()
		if th.hub != nil {
			_ = th.hub.Shutdown(ctx)
		}
	})
	th.local = apptest.Endpoint{HTTP: apptest.LocalClient(hub.Transport.SocketPath()), BaseURL: apptest.LocalBaseURL}
	th.remote = apptest.Endpoint{HTTP: apptest.PinnedClient(hub.Identity.Fingerprint), BaseURL: "https://" + hub.Transport.TCPAddr()}
	th.localToken, err = auth.ReadLocalToken(th.dir)
	if err != nil {
		t.Fatalf("local token: %v", err)
	}
	return th
}

// pairDevice 走完整的配对与登录：本机命令行的做法取配对码，新设备经 TLS 配对并登录。
func (th *testHub) pairDevice(roles ...string) (*apptest.Device, string) {
	th.t.Helper()
	if len(roles) == 0 {
		roles = []string{auth.RoleSensor}
	}
	info, err := th.local.PairingCode(th.localToken, roles...)
	if err != nil {
		th.t.Fatalf("pairing code: %v", err)
	}
	device, err := apptest.NewDevice()
	if err != nil {
		th.t.Fatal(err)
	}
	if err := device.Pair(ctxBg, th.remote, info.PairingCode, "测试设备"); err != nil {
		th.t.Fatalf("pair: %v", err)
	}
	token, err := device.Login(ctxBg, th.remote)
	if err != nil {
		th.t.Fatalf("login: %v", err)
	}
	return device, token
}

func submit(t *testing.T, e apptest.Endpoint, token, stream string, records ...*amaiv1.StreamRecord) *amaiv1.SubmitResponse {
	t.Helper()
	response, err := e.Ingest(token).Submit(ctxBg, connect.NewRequest(&amaiv1.SubmitRequest{StreamId: stream, Records: records}))
	if err != nil {
		t.Fatalf("submit: %v", err)
	}
	return response.Msg
}

const (
	dStored    = amaiv1.RecordResult_DISPOSITION_STORED
	dDuplicate = amaiv1.RecordResult_DISPOSITION_DUPLICATE
	dRetry     = amaiv1.RecordResult_DISPOSITION_RETRY_LATER
)

func code(err error) connect.Code { return connect.CodeOf(err) }

// MARK: 主流程

func TestEndToEnd_PairLoginHelloUploadSubmitAndReadBack(t *testing.T) {
	th := startHub(t, nil)
	canaries := []string{"CANARY-E2E-TITLE-4471", "CANARY-E2E-TEXT-9920", "CANARY-E2E-AX-1183", "CANARY-E2E-DEVICE-7752"}

	// 配对：本机命令行经 socket 取配对码；新设备经按指纹固定的 TLS 连接提交配对码与自己的公钥。
	info, err := th.local.PairingCode(th.localToken, auth.RoleSensor)
	if err != nil {
		t.Fatal(err)
	}
	if info.Fingerprint != th.hub.Identity.Fingerprint || len(info.Addresses) != 1 || info.Addresses[0] != th.hub.Transport.TCPAddr() ||
		info.ExpiresInSeconds <= 0 {
		t.Fatalf("pairing info %+v", info)
	}
	device, _ := apptest.NewDevice()
	if err := device.Pair(ctxBg, th.remote, info.PairingCode, canaries[3]); err != nil {
		t.Fatalf("pair: %v", err)
	}
	if !strings.HasPrefix(device.ID, "dev-") || len(device.Roles) != 1 || device.Roles[0] != auth.RoleSensor {
		t.Fatalf("paired device %+v", device)
	}
	// 配对码只能用一次。
	second, _ := apptest.NewDevice()
	if err := second.Pair(ctxBg, th.remote, info.PairingCode, "second"); code(err) != connect.CodePermissionDenied {
		t.Fatalf("reused pairing code: %v", err)
	}
	token, err := device.Login(ctxBg, th.remote)
	if err != nil {
		t.Fatalf("login: %v", err)
	}

	// 握手。
	hello, err := th.remote.Session().Hello(ctxBg, connect.NewRequest(&amaiv1.HelloRequest{
		ProtocolVersion: transport.ProtocolVersion, ClientName: "e2e", Platform: "macos",
	}))
	if err != nil {
		t.Fatalf("hello: %v", err)
	}
	if h := hello.Msg; h.GetProtocolVersion() != transport.ProtocolVersion || h.GetMinClientProtocolVersion() != transport.MinClientProtocolVersion ||
		h.GetMinRedactionVersion() != textrules.RedactionVersion || h.GetL4RulesVersion() != textrules.L4RulesVersion ||
		h.GetHostVersion() != Version || len(h.GetCapabilities()) == 0 || time.Since(h.GetHostTime().AsTime()) > time.Minute {
		t.Fatalf("hello %+v", h)
	}

	// 图像先于引用它的批次上传。
	img := it.PNG(1)
	if status, _, _ := th.remote.Do(http.MethodHead, "/v1/blobs/"+img.SHA256, token, "", nil); status != http.StatusNotFound {
		t.Fatalf("HEAD before upload: %d", status)
	}
	if status, err := th.remote.Upload(token, img); err != nil || status != http.StatusCreated {
		t.Fatalf("upload: %d %v", status, err)
	}
	if status, _, _ := th.remote.Do(http.MethodHead, "/v1/blobs/"+img.SHA256, token, "", nil); status != http.StatusOK {
		t.Fatalf("HEAD after upload: %d", status)
	}
	// Hub 已有：直接成功。
	if status, err := th.remote.Upload(token, img); err != nil || status != http.StatusOK {
		t.Fatalf("repeated upload: %d %v", status, err)
	}

	// 提交批次。
	batch := it.Batch(1, 10, it.SurfaceSpec{Title: canaries[0], Lines: []string{canaries[1], "第二行"}, AX: []string{canaries[2]}, Image: img})
	response := submit(t, th.remote, token, "stream-1", it.Record(1, batch), it.Record(2, it.Batch(2, 20, it.SurfaceSpec{Lines: []string{"another"}})))
	if len(response.GetResults()) != 2 || response.GetResults()[0].GetDisposition() != dStored || response.GetResults()[1].GetDisposition() != dStored ||
		response.GetContiguousAck() != 2 {
		t.Fatalf("submit response %+v", response)
	}
	// 重发：重复。
	if again := submit(t, th.remote, token, "stream-1", it.Record(1, batch)); again.GetResults()[0].GetDisposition() != dDuplicate {
		t.Fatalf("resend %+v", again)
	}
	// 查询水位。
	state, err := th.remote.Ingest(token).GetStreamState(ctxBg, connect.NewRequest(&amaiv1.GetStreamStateRequest{StreamId: "stream-1"}))
	if err != nil || state.Msg.GetContiguousAck() != 2 {
		t.Fatalf("stream state %+v %v", state, err)
	}

	// 直接经存储层以用户本人读回。
	detail, err := th.hub.Store.Observation(ctxBg, domain.Owner(), it.SurfaceID(1, 0))
	if err != nil || detail == nil {
		t.Fatalf("read back: %+v %v", detail, err)
	}
	if detail.DeviceID != device.ID || *detail.WindowTitle != canaries[0] || detail.Blocks[0].Text != canaries[1] || detail.AXBlocks[0].Text != canaries[2] {
		t.Fatalf("stored observation %+v", detail)
	}
	image, err := th.hub.Store.ObservationImage(ctxBg, domain.Owner(), it.SurfaceID(1, 0), store.ImageReadOptions{})
	if err != nil || image == nil || image.Status != store.ImageAvailable || !bytes.Equal(image.Data, img.Data) {
		t.Fatalf("stored image %+v %v", image, err)
	}

	// 诊断状态：有设备与水位，没有任何内容。
	status, data, err := th.local.Do(http.MethodGet, "/v1/admin/status", th.localToken, "", nil)
	if err != nil || status != http.StatusOK {
		t.Fatalf("status: %d %v", status, err)
	}
	var report Status
	if err := json.Unmarshal(data, &report); err != nil {
		t.Fatal(err)
	}
	found := false
	for _, d := range report.Devices {
		if d.ID == device.ID {
			found = len(d.Streams) == 1 && d.Streams[0].ID == "stream-1" && d.Streams[0].AckedSeq == 2
		}
	}
	if !found || len(report.IntegrityProblems) != 0 || report.Store.Captures != 2 || report.Store.Images != 1 || report.Counters["records.stored"] != 2 {
		t.Fatalf("status report %s", data)
	}

	// 日志 canary：走完上面的流程之后，日志里有请求记录，但没有任何内容（标题、文字、设备名）。
	logs := th.logs.String()
	for _, expected := range []string{`"method":"/amai.v1.IngestService/Submit"`, `"method":"PUT /v1/blobs"`, `"device":"` + device.ID + `"`, `"result":"ok"`, `"request_bytes"`} {
		if !strings.Contains(logs, expected) {
			t.Fatalf("the log is missing %s:\n%s", expected, logs)
		}
	}
	for _, canary := range canaries {
		if strings.Contains(logs, canary) || bytes.Contains(data, []byte(canary)) {
			t.Fatalf("content %q leaked into the log or the status report", canary)
		}
	}
	if strings.Contains(logs, token) || strings.Contains(logs, th.localToken) || strings.Contains(logs, info.PairingCode) {
		t.Fatal("a secret leaked into the log")
	}
}

// 同机：经本机通道出示本地令牌的连接是自动登记的本机设备（sensor + owner），不需要配对。
func TestEndToEnd_TheLocalSocketNeedsNoPairing(t *testing.T) {
	th := startHub(t, nil)
	if runtime.GOOS != "windows" {
		info, err := os.Stat(th.hub.Transport.SocketPath())
		if err != nil {
			t.Fatal(err)
		}
		if info.Mode().Perm() != 0o600 {
			t.Fatalf("socket mode %v, want 0600", info.Mode().Perm())
		}
	}
	img := it.PNG(2)
	if status, err := th.local.Upload(th.localToken, img); err != nil || status != http.StatusCreated {
		t.Fatalf("upload over the socket: %d %v", status, err)
	}
	response := submit(t, th.local, th.localToken, "local-stream", it.Record(1, it.Batch(1, 10, it.SurfaceSpec{Lines: []string{"本机采集"}, Image: img})))
	if response.GetResults()[0].GetDisposition() != dStored {
		t.Fatalf("submit %+v", response)
	}
	detail, _ := th.hub.Store.Observation(ctxBg, domain.Owner(), it.SurfaceID(1, 0))
	if detail == nil || detail.DeviceID != store.LocalDeviceID {
		t.Fatalf("local observation %+v", detail)
	}

	// 本地令牌在本机通道之外一律拒绝：经 TLS 出示它，值是对的也不行。
	_, err := th.remote.Ingest(th.localToken).Submit(ctxBg, connect.NewRequest(&amaiv1.SubmitRequest{StreamId: "x"}))
	if code(err) != connect.CodePermissionDenied {
		t.Fatalf("local token over TLS: %v", err)
	}
	if status, _, _ := th.remote.Do(http.MethodPost, "/v1/admin/pairing-codes", th.localToken, "application/json", nil); status != http.StatusForbidden {
		t.Fatalf("local token over TLS on the admin endpoint: %d", status)
	}
	// 设备令牌在 socket 上照常可用（同机的 Node 也可以配对后用设备密钥）。
	_, token := th.pairDevice()
	if got := submit(t, th.local, token, "paired-over-socket", it.Record(1, it.Batch(5, 50, it.SurfaceSpec{Lines: []string{"x"}}))); got.GetResults()[0].GetDisposition() != dStored {
		t.Fatalf("device token over the socket %+v", got)
	}
}

// MARK: 认证与身份

func TestEndToEnd_RequestsWithoutAValidIdentityAreRefused(t *testing.T) {
	th := startHub(t, nil)
	device, token := th.pairDevice()
	// 每次调用一个新的请求对象：客户端的拦截器把请求头写在请求对象上，复用会把上一次的头带过来。
	request := func() *connect.Request[amaiv1.SubmitRequest] {
		return connect.NewRequest(&amaiv1.SubmitRequest{StreamId: "s", Records: []*amaiv1.StreamRecord{it.Record(1, it.Batch(1, 10))}})
	}

	// 没有令牌、乱写的令牌。
	for _, bad := range []string{"", "not-a-token"} {
		if _, err := th.remote.Ingest(bad).Submit(ctxBg, request()); code(err) != connect.CodeUnauthenticated {
			t.Fatalf("token %q: %v", bad, err)
		}
		if status, _ := th.remote.Upload(bad, it.PNG(1)); status != http.StatusUnauthorized {
			t.Fatalf("upload with token %q: %d", bad, status)
		}
	}
	// 没有协议版本头；版本头不是数字。Hello 不受此限。
	if _, err := th.remote.IngestWithVersion(token, 0).Submit(ctxBg, request()); code(err) != connect.CodeFailedPrecondition {
		t.Fatalf("missing protocol version: %v", err)
	}
	for value, want := range map[string]int{"": http.StatusPreconditionFailed, "abc": http.StatusBadRequest, "0": http.StatusBadRequest} {
		req, _ := http.NewRequest(http.MethodHead, th.remote.BaseURL+"/v1/blobs/"+it.PNG(1).SHA256, nil)
		req.Header.Set("Authorization", "Bearer "+token)
		if value != "" {
			req.Header.Set(transport.ProtocolVersionHeader, value)
		}
		resp, err := th.remote.HTTP.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		resp.Body.Close()
		if resp.StatusCode != want {
			t.Fatalf("protocol version header %q: HTTP %d, want %d", value, resp.StatusCode, want)
		}
	}
	if _, err := th.remote.Session().Hello(ctxBg, connect.NewRequest(&amaiv1.HelloRequest{})); err != nil {
		t.Fatalf("hello without credentials: %v", err)
	}
	// 证书指纹不对的客户端连不上。
	wrong := apptest.Endpoint{HTTP: apptest.PinnedClient(strings.Repeat("0", 64)), BaseURL: th.remote.BaseURL}
	if _, err := wrong.Session().Hello(ctxBg, connect.NewRequest(&amaiv1.HelloRequest{})); err == nil {
		t.Fatal("a client pinning another fingerprint connected")
	}
	// TLS 端口上不接受明文。
	plain := &http.Client{Timeout: 5 * time.Second}
	if resp, err := plain.Get("http://" + th.hub.Transport.TCPAddr() + "/v1/admin/status"); err == nil {
		resp.Body.Close()
		if resp.StatusCode == http.StatusOK {
			t.Fatal("the TLS listener answered a plaintext request")
		}
	}

	// 登录时冒用别的设备的标识：用自己的密钥签名、声称是另一台设备。
	impostor, _ := th.pairDevice()
	victimID := device.ID
	forged := &apptest.Device{Key: impostor.Key, ID: victimID}
	if _, err := forged.Login(ctxBg, th.remote); code(err) != connect.CodeUnauthenticated {
		t.Fatalf("login as another device: %v", err)
	}

	// 吊销之后令牌立即失效。
	if err := th.hub.Auth.Revoke(ctxBg, device.ID); err != nil {
		t.Fatal(err)
	}
	if _, err := th.remote.Ingest(token).Submit(ctxBg, request()); code(err) != connect.CodeUnauthenticated {
		t.Fatalf("revoked device: %v", err)
	}
	if _, err := device.Login(ctxBg, th.remote); code(err) != connect.CodeUnauthenticated {
		t.Fatalf("revoked device login: %v", err)
	}
}

// 请求体里的任何身份声明都不被信任：数据总是落在令牌对应的设备名下。
func TestEndToEnd_IdentityClaimsInTheRequestAreIgnored(t *testing.T) {
	th := startHub(t, nil)
	alice, aliceToken := th.pairDevice()
	bob, bobToken := th.pairDevice()

	// Bob 往 Alice 的流里写。
	submit(t, th.remote, aliceToken, "alice-stream", it.Record(1, it.Batch(1, 10, it.SurfaceSpec{Lines: []string{"alice"}})))
	_, err := th.remote.Ingest(bobToken).Submit(ctxBg, connect.NewRequest(&amaiv1.SubmitRequest{
		StreamId: "alice-stream", Records: []*amaiv1.StreamRecord{it.Record(2, it.Batch(2, 20, it.SurfaceSpec{Lines: []string{"bob"}}))},
	}))
	if code(err) != connect.CodePermissionDenied {
		t.Fatalf("writing into another device's stream: %v", err)
	}

	// Bob 用 Connect 的 JSON 编码手写请求体，夹带各种"我是 Alice / 我是本机 / 我是 owner"的字段与请求头。
	body := `{
	  "streamId": "bob-stream",
	  "deviceId": "` + alice.ID + `", "device_id": "local", "principal": "owner", "roles": ["owner"],
	  "records": [{"seq": 1, "deviceId": "local", "batch": {
	    "batchId": "` + it.BatchID(3) + `", "deviceId": "` + alice.ID + `",
	    "time": {"wallTime": "2026-10-19T03:00:30Z", "timeZone": "Asia/Tokyo"},
	    "trigger": {"kind": "timer"}, "redactionVersion": 2, "l4RulesVersion": "rules-2", "modality": "MODALITY_SCREEN",
	    "surfaces": [{"surfaceId": "` + it.SurfaceID(3, 0) + `", "scope": "SCOPE_WINDOW", "deviceId": "local",
	      "app": {"platform": "macos", "appId": "com.example.Forged", "name": "Forged"},
	      "text": {"state": "STATE_FRESH", "blocks": [{"text": "forged identity"}]}}]}}]}`
	req, _ := http.NewRequest(http.MethodPost, th.remote.BaseURL+"/amai.v1.IngestService/Submit", strings.NewReader(body))
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Authorization", "Bearer "+bobToken)
	req.Header.Set(transport.ProtocolVersionHeader, "1")
	req.Header.Set("X-Device-Id", alice.ID)
	req.Header.Set("X-Amai-Principal", "owner")
	resp, err := th.remote.HTTP.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	data, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	// 不认识的字段被忽略（Connect 的 JSON 编码对未知字段宽容）：请求成功，数据落在 Bob 名下。
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("forged request: HTTP %d %s", resp.StatusCode, data)
	}
	detail, _ := th.hub.Store.Observation(ctxBg, domain.Owner(), it.SurfaceID(3, 0))
	if detail == nil || detail.DeviceID != bob.ID || detail.Blocks[0].Text != "forged identity" {
		t.Fatalf("a forged identity was honoured, or the batch was not stored under the caller: %+v", detail)
	}
	streams, _ := th.hub.Store.StreamStates(ctxBg)
	for _, s := range streams {
		if s.StreamID == "bob-stream" && s.DeviceID == alice.ID {
			t.Fatal("the forged request created a stream under another device")
		}
		if s.StreamID == "alice-stream" && s.AckedSeq != 1 {
			t.Fatalf("another device advanced this stream: %+v", s)
		}
	}
}

// sensor 角色只能上报：没有读取主体，管理端点对它关闭；只有 owner 角色的设备不能上报。
func TestEndToEnd_RolesLimitWhatADeviceCanDo(t *testing.T) {
	th := startHub(t, nil)
	_, sensorToken := th.pairDevice(auth.RoleSensor)
	_, ownerToken := th.pairDevice(auth.RoleOwner)

	for _, path := range []string{"/v1/admin/status", "/v1/admin/pairing-codes"} {
		method := http.MethodGet
		if strings.HasSuffix(path, "pairing-codes") {
			method = http.MethodPost
		}
		if status, _, _ := th.remote.Do(method, path, sensorToken, "application/json", nil); status != http.StatusForbidden {
			t.Fatalf("sensor on %s: %d", path, status)
		}
	}
	caller, err := th.hub.Auth.Authenticate(sensorToken, auth.Peer{})
	if err != nil {
		t.Fatal(err)
	}
	if caller.HasPrincipal || caller.Principal.IsValid() {
		t.Fatalf("a sensor has a read principal: %+v", caller)
	}
	// 没有主体的读取在存储层被拒绝：sensor 即使拿到了读接口也读不到任何东西。
	submit(t, th.remote, sensorToken, "s", it.Record(1, it.Batch(1, 10, it.SurfaceSpec{Lines: []string{"sensor 上报的"}})))
	if detail, err := th.hub.Store.Observation(ctxBg, caller.Principal, it.SurfaceID(1, 0)); err == nil && detail != nil {
		t.Fatalf("a read without a principal returned data: %+v", detail)
	}

	// owner：可以发起配对、看诊断；不能上报、不能上传图像。
	if _, err := th.remote.PairingCode(ownerToken, auth.RoleSensor); err != nil {
		t.Fatalf("owner creating a pairing code over TLS: %v", err)
	}
	_, err = th.remote.Ingest(ownerToken).Submit(ctxBg, connect.NewRequest(&amaiv1.SubmitRequest{StreamId: "o"}))
	if code(err) != connect.CodePermissionDenied {
		t.Fatalf("owner-only submit: %v", err)
	}
	if status, _ := th.remote.Upload(ownerToken, it.PNG(1)); status != http.StatusForbidden {
		t.Fatalf("owner-only upload: %d", status)
	}
	// 配对码不能授予不存在的角色。
	if status, _, _ := th.remote.Do(http.MethodPost, "/v1/admin/pairing-codes", ownerToken, "application/json", []byte(`{"roles":["admin"]}`)); status != http.StatusBadRequest {
		t.Fatalf("unknown role: %d", status)
	}
}

// 设备删除自己上报的一段时间（ADR-0025）：经 TLS 只要 sensor；另一台设备同一时间段的数据不动，删除全部设备的 EraseRange 仍然不给它。
func TestEndToEnd_ASensorErasesOnlyItsOwnRange(t *testing.T) {
	th := startHub(t, nil)
	_, tokenA := th.pairDevice(auth.RoleSensor)
	_, tokenB := th.pairDevice(auth.RoleSensor)
	for n := 1; n <= 3; n++ {
		at := float64(n * 10)
		submit(t, th.remote, tokenA, "a", it.Record(int64(n), it.Batch(n, at, it.SurfaceSpec{Lines: []string{"两台都有的内容"}})))
		submit(t, th.remote, tokenB, "b", it.Record(int64(n), it.Batch(100+n, at, it.SurfaceSpec{Lines: []string{"两台都有的内容"}})))
	}
	left := func() (batches []int) {
		for _, n := range []int{1, 2, 3, 101, 102, 103} {
			if detail, _ := th.hub.Store.Observation(ctxBg, domain.Owner(), it.SurfaceID(n, 0)); detail != nil {
				batches = append(batches, n)
			}
		}
		return batches
	}
	body := func(from, to float64) []byte {
		encoded, _ := json.Marshal(map[string]string{
			"fromTime": it.At(from).UTC().Format(time.RFC3339Nano), "toTime": it.At(to).UTC().Format(time.RFC3339Nano),
		})
		return encoded
	}
	if status, _, _ := th.remote.Do(http.MethodPost, "/amai.v1.ObservationService/EraseRange", tokenA, "application/json", body(0, 100)); status < 400 {
		t.Fatalf("a sensor erased data of all devices: HTTP %d", status)
	}
	if got := left(); len(got) != 6 {
		t.Fatalf("a refused erase removed data: %v", got)
	}
	status, data, err := th.remote.Do(http.MethodPost, "/amai.v1.IngestService/EraseDeviceRange", tokenA, "application/json", body(15, 25))
	if err != nil || status != http.StatusOK {
		t.Fatalf("erase: HTTP %d %s %v", status, data, err)
	}
	if got := left(); !slices.Equal(got, []int{1, 3, 101, 102, 103}) {
		t.Fatalf("left after dev-a erased its range: %v", got)
	}
	// 重传：A 的不再出现；B 在同一时刻的新数据照常保存。
	if got := submit(t, th.remote, tokenA, "a", it.Record(4, it.Batch(2, 20, it.SurfaceSpec{Lines: []string{"两台都有的内容"}}))); got.GetResults()[0].GetDisposition() == dStored {
		t.Fatalf("an erased batch came back: %+v", got)
	}
	if got := submit(t, th.remote, tokenB, "b", it.Record(4, it.Batch(104, 21, it.SurfaceSpec{Lines: []string{"B"}}))); got.GetResults()[0].GetDisposition() != dStored {
		t.Fatalf("the other device is blocked: %+v", got)
	}
	if got := left(); !slices.Equal(got, []int{1, 3, 101, 102, 103}) {
		t.Fatalf("left after resending: %v", got)
	}
}

// 只有 owner 的设备（旧版本机 Node 的配对）经本地令牌补上 sensor 之后，同一个令牌就能上报；设备不变。
// 补角色只接受本机 socket 上的本地令牌：owner 设备的令牌、TLS 上的本地令牌都不行。
func TestEndToEnd_TheLocalTokenCanGrantAMissingRole(t *testing.T) {
	th := startHub(t, nil)
	owner, ownerToken := th.pairDevice(auth.RoleOwner)
	_, sensorToken := th.pairDevice(auth.RoleSensor)
	path := "/v1/admin/devices/" + owner.ID + "/roles"
	body := []byte(`{"roles":["sensor"]}`)

	_, err := th.local.Ingest(ownerToken).Submit(ctxBg, connect.NewRequest(&amaiv1.SubmitRequest{StreamId: "o"}))
	if code(err) != connect.CodePermissionDenied {
		t.Fatalf("owner-only submit before granting: %v", err)
	}
	for name, try := range map[string]struct {
		endpoint apptest.Endpoint
		token    string
	}{"owner device": {th.local, ownerToken}, "sensor device": {th.local, sensorToken}, "local token over TLS": {th.remote, th.localToken}} {
		if status, _, _ := try.endpoint.Do(http.MethodPost, path, try.token, "application/json", body); status != http.StatusForbidden {
			t.Fatalf("%s granting roles: %d", name, status)
		}
	}
	if status, _, _ := th.local.Do(http.MethodPost, "/v1/admin/devices/dev-nobody/roles", th.localToken, "application/json", body); status != http.StatusNotFound {
		t.Fatalf("unknown device: %d", status)
	}
	if status, _, _ := th.local.Do(http.MethodPost, path, th.localToken, "application/json", []byte(`{"roles":["admin"]}`)); status != http.StatusBadRequest {
		t.Fatalf("unknown role: %d", status)
	}

	status, data, err := th.local.Do(http.MethodPost, path, th.localToken, "application/json", body)
	if err != nil || status != http.StatusOK {
		t.Fatalf("grant: %d %s %v", status, data, err)
	}
	var info transport.DeviceRolesInfo
	if err := json.Unmarshal(data, &info); err != nil || info.DeviceID != owner.ID || strings.Join(info.Roles, ",") != "sensor,owner" {
		t.Fatalf("grant reply %s (%v)", data, err)
	}
	// 已签发的令牌立即带上新角色。
	if got := submit(t, th.local, ownerToken, "o", it.Record(1, it.Batch(1, 10, it.SurfaceSpec{Lines: []string{"补角色之后"}}))); got.GetResults()[0].GetDisposition() != dStored {
		t.Fatalf("submit after granting %+v", got)
	}
	devices, _ := th.hub.Auth.Devices()
	if len(devices) != 3 {
		t.Fatalf("devices after granting: %d", len(devices))
	}
}

// MARK: 上限

func TestEndToEnd_OversizedRequestsAndUploadsAreRefused(t *testing.T) {
	th := startHub(t, func(c *Config) {
		c.MaxRequestBytes = 64 << 10
		c.MaxBlobBytes = 8 << 10
	})
	_, token := th.pairDevice()

	huge := it.Batch(1, 10, it.SurfaceSpec{AX: []string{strings.Repeat("a", 100<<10)}})
	_, err := th.remote.Ingest(token).Submit(ctxBg, connect.NewRequest(&amaiv1.SubmitRequest{StreamId: "s", Records: []*amaiv1.StreamRecord{it.Record(1, huge)}}))
	if code(err) != connect.CodeResourceExhausted {
		t.Fatalf("oversized request: %v", err)
	}
	if stats, _ := th.hub.Store.Statistics(ctxBg); stats.Captures != 0 {
		t.Fatal("an oversized request was stored")
	}
	// 上限之内的照常。
	if got := submit(t, th.remote, token, "s", it.Record(1, it.Batch(1, 10, it.SurfaceSpec{Lines: []string{"small"}}))); got.GetResults()[0].GetDisposition() != dStored {
		t.Fatalf("a normal request after the oversized one: %+v", got)
	}

	// 图像：超过上限（声明了长度的、与没有声明长度流式发来的）。
	big := bytes.Repeat([]byte{0x89}, 9<<10)
	sha := strings.Repeat("ab", 32)
	if status, _, _ := th.remote.Do(http.MethodPut, "/v1/blobs/"+sha, token, "image/png", big); status != http.StatusRequestEntityTooLarge {
		t.Fatalf("oversized upload: %d", status)
	}
	req, _ := http.NewRequest(http.MethodPut, th.remote.BaseURL+"/v1/blobs/"+sha, io.NopCloser(bytes.NewReader(big)))
	req.Header.Set("Authorization", "Bearer "+token)
	req.Header.Set(transport.ProtocolVersionHeader, "1")
	req.Header.Set("Content-Type", "image/png")
	req.ContentLength = -1
	resp, err := th.remote.HTTP.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusRequestEntityTooLarge {
		t.Fatalf("oversized streamed upload: %d", resp.StatusCode)
	}

	// 内容与路径里的哈希不符、不是图像、不支持的类型、哈希格式不对。
	img := it.PNG(1)
	other := it.PNG(2)
	cases := []struct {
		name, sha, contentType string
		body                   []byte
		want                   int
	}{
		{"hash mismatch", other.SHA256, "image/png", img.Data, http.StatusBadRequest},
		{"unsupported type", img.SHA256, "image/webp", img.Data, http.StatusUnsupportedMediaType},
		{"wrong format for the declared type", img.SHA256, "image/jpeg", img.Data, http.StatusUnprocessableEntity},
		{"bad sha in the path", "xyz", "image/png", img.Data, http.StatusBadRequest},
		{"empty body", img.SHA256, "image/png", []byte{}, http.StatusBadRequest},
	}
	for _, c := range cases {
		if status, _, _ := th.remote.Do(http.MethodPut, "/v1/blobs/"+c.sha, token, c.contentType, c.body); status != c.want {
			t.Errorf("%s: HTTP %d, want %d", c.name, status, c.want)
		}
	}
	if th.hub.Store.HasStagedImage(img.SHA256, "image/png") || th.hub.Store.HasStagedImage(other.SHA256, "image/png") {
		t.Fatal("a refused upload was kept")
	}
}

// MARK: 并发

// blockingStore 让 Write 停在一个闸门前，用来制造"在途的请求"。
type blockingStore struct {
	ingest.Store
	entered chan struct{}
	release chan struct{}
	panicOn string
}

func (b *blockingStore) Write(ctx context.Context, batch store.SealedBatch) (store.WriteOutcome, error) {
	if b.panicOn != "" && batch.Stream.StreamID == b.panicOn {
		panic("boom: " + *batch.Capture.Observations[0].Context.WindowTitle)
	}
	if strings.HasPrefix(batch.Stream.StreamID, "blocked") {
		b.entered <- struct{}{}
		<-b.release
	}
	return b.Store.Write(ctx, batch)
}

func TestEndToEnd_PerDeviceConcurrencyLimitDoesNotAffectOtherDevices(t *testing.T) {
	gate := &blockingStore{entered: make(chan struct{}, 16), release: make(chan struct{})}
	th := startHub(t, func(c *Config) {
		c.PerDeviceConcurrency = 2
		c.WrapIngestStore = func(inner ingest.Store) ingest.Store { gate.Store = inner; return gate }
	})
	_, busy := th.pairDevice()
	_, other := th.pairDevice()

	// 占满这台设备的两个位置：两个请求各在一个流上，都停在存储的闸门前（同一个流的请求是串行的，所以用两个流）。
	results := make(chan error, 2)
	for n := 1; n <= 2; n++ {
		go func() {
			request := connect.NewRequest(&amaiv1.SubmitRequest{StreamId: "blocked-" + string(rune('0'+n)), Records: []*amaiv1.StreamRecord{
				it.Record(1, it.Batch(n, float64(n)*10, it.SurfaceSpec{Lines: []string{"x"}})),
			}})
			_, err := th.remote.Ingest(busy).Submit(ctxBg, request)
			results <- err
		}()
		<-gate.entered
	}
	// 第三个并发请求被立即拒绝（可重试），不排队。
	_, err := th.remote.Ingest(busy).GetStreamState(ctxBg, connect.NewRequest(&amaiv1.GetStreamStateRequest{StreamId: "warm"}))
	if code(err) != connect.CodeResourceExhausted {
		t.Fatalf("the third concurrent request of one device was not refused: %v", err)
	}
	// 图像端点同样受限。
	if status, _ := th.remote.Upload(busy, it.PNG(1)); status != http.StatusTooManyRequests {
		t.Fatalf("upload while saturated: %d", status)
	}
	// 另一台设备不受影响。
	if got := submit(t, th.remote, other, "free", it.Record(1, it.Batch(100, 1000, it.SurfaceSpec{Lines: []string{"y"}}))); got.GetResults()[0].GetDisposition() != dStored {
		t.Fatalf("another device was blocked: %+v", got)
	}
	close(gate.release)
	for i := 0; i < 2; i++ {
		if err := <-results; err != nil {
			t.Fatalf("a blocked request failed: %v", err)
		}
	}
	// 位置放开之后恢复正常。
	if _, err := th.remote.Ingest(busy).GetStreamState(ctxBg, connect.NewRequest(&amaiv1.GetStreamStateRequest{StreamId: "blocked-1"})); err != nil {
		t.Fatalf("after the release: %v", err)
	}
}

func TestEndToEnd_ManyDevicesSubmitConcurrentlyOverBothTransports(t *testing.T) {
	th := startHub(t, nil)
	const devices, batches = 6, 12
	type client struct {
		id       string
		token    string
		endpoint apptest.Endpoint
	}
	clients := make([]client, devices)
	for i := range clients {
		device, token := th.pairDevice()
		clients[i] = client{id: device.ID, token: token, endpoint: th.remote}
		if i%2 == 1 {
			clients[i].endpoint = th.local
		}
	}
	var wg sync.WaitGroup
	for i, c := range clients {
		wg.Add(1)
		go func() {
			defer wg.Done()
			ingestClient := c.endpoint.Ingest(c.token)
			for n := 1; n <= batches; n++ {
				id := i*1000 + n
				img := it.PNG(id)
				// 重试到成功：并发上限会让一部分请求被暂时拒绝，这正是 Node 应有的行为。
				for attempt := 0; ; attempt++ {
					if attempt > 200 {
						t.Errorf("device %d batch %d never went through", i, n)
						return
					}
					status, err := c.endpoint.Upload(c.token, img)
					if err == nil && (status == http.StatusCreated || status == http.StatusOK) {
						break
					}
					time.Sleep(5 * time.Millisecond)
				}
				record := it.Record(int64(n), it.Batch(id, float64(id), it.SurfaceSpec{Lines: []string{"设备", c.id}, Image: img, WindowID: uint32(i + 1)}))
				for attempt := 0; ; attempt++ {
					if attempt > 200 {
						t.Errorf("device %d batch %d never went through", i, n)
						return
					}
					response, err := ingestClient.Submit(ctxBg, connect.NewRequest(&amaiv1.SubmitRequest{StreamId: "s-" + c.id, Records: []*amaiv1.StreamRecord{record}}))
					if err == nil && response.Msg.GetResults()[0].GetDisposition() != dRetry {
						break
					}
					if err != nil && code(err) != connect.CodeResourceExhausted && code(err) != connect.CodeUnavailable {
						t.Errorf("device %d batch %d: %v", i, n, err)
						return
					}
					time.Sleep(5 * time.Millisecond)
				}
			}
		}()
	}
	wg.Wait()
	if t.Failed() {
		return
	}
	stats, _ := th.hub.Store.Statistics(ctxBg)
	images, _ := th.hub.Store.ImageStatistics(ctxBg)
	if stats.Captures != devices*batches || images.Images != devices*batches {
		t.Fatalf("captures %d images %d, want %d", stats.Captures, images.Images, devices*batches)
	}
	streams, _ := th.hub.Store.StreamStates(ctxBg)
	if len(streams) != devices {
		t.Fatalf("%d streams", len(streams))
	}
	for _, s := range streams {
		if s.AckedSeq != batches || "s-"+s.DeviceID != s.StreamID {
			t.Fatalf("stream %+v", s)
		}
	}
	// 每条感知数据在它自己的设备名下。
	for i, c := range clients {
		detail, _ := th.hub.Store.Observation(ctxBg, domain.Owner(), it.SurfaceID(i*1000+1, 0))
		if detail == nil || detail.DeviceID != c.id || detail.Blocks[1].Text != c.id {
			t.Fatalf("device %d: %+v", i, detail)
		}
	}
	if problems, _ := th.hub.Store.IntegrityProblems(ctxBg); len(problems) != 0 {
		t.Fatalf("integrity problems: %v", problems)
	}
}

// MARK: 恢复与关闭

// 处理器里的 panic 不让 Hub 崩溃，也不把 panic 的值（可能带内容）写进日志。
func TestEndToEnd_APanicInAHandlerIsContained(t *testing.T) {
	gate := &blockingStore{panicOn: "explode"}
	th := startHub(t, func(c *Config) {
		c.WrapIngestStore = func(inner ingest.Store) ingest.Store { gate.Store = inner; return gate }
	})
	_, token := th.pairDevice()
	_, err := th.remote.Ingest(token).Submit(ctxBg, connect.NewRequest(&amaiv1.SubmitRequest{
		StreamId: "explode", Records: []*amaiv1.StreamRecord{it.Record(1, it.Batch(1, 10, it.SurfaceSpec{Title: "CANARY-PANIC-3391", Lines: []string{"x"}}))},
	}))
	if code(err) != connect.CodeInternal {
		t.Fatalf("panic: %v", err)
	}
	if strings.Contains(th.logs.String(), "CANARY-PANIC-3391") {
		t.Fatal("the panic value reached the log")
	}
	// Hub 还活着，这台设备的并发位置也放开了。
	for i := 0; i < 8; i++ {
		got := submit(t, th.remote, token, "fine", it.Record(int64(i+1), it.Batch(10+i, float64(100+i), it.SurfaceSpec{Lines: []string{"ok"}})))
		if got.GetResults()[0].GetDisposition() != dStored {
			t.Fatalf("after the panic: %+v", got)
		}
	}
}

// 优雅关闭：停止接收新的连接，在途的请求做完；之后数据目录可以被另一个 Hub 打开，数据都在。
func TestEndToEnd_GracefulShutdownFinishesInFlightRequests(t *testing.T) {
	gate := &blockingStore{entered: make(chan struct{}, 1), release: make(chan struct{})}
	th := startHub(t, func(c *Config) {
		c.WrapIngestStore = func(inner ingest.Store) ingest.Store { gate.Store = inner; return gate }
	})
	_, token := th.pairDevice()
	inFlight := make(chan error, 1)
	go func() {
		_, err := th.remote.Ingest(token).Submit(ctxBg, connect.NewRequest(&amaiv1.SubmitRequest{
			StreamId: "blocked", Records: []*amaiv1.StreamRecord{it.Record(1, it.Batch(1, 10, it.SurfaceSpec{Lines: []string{"在途"}}))},
		}))
		inFlight <- err
	}()
	<-gate.entered

	shutdown := make(chan error, 1)
	go func() {
		ctx, cancel := context.WithTimeout(ctxBg, 10*time.Second)
		defer cancel()
		shutdown <- th.hub.Shutdown(ctx)
	}()
	// 关闭开始之后新的连接进不来。
	deadline := time.Now().Add(5 * time.Second)
	for {
		conn, err := net.DialTimeout("tcp", th.hub.Transport.TCPAddr(), 200*time.Millisecond)
		if err != nil {
			break
		}
		conn.Close()
		if time.Now().After(deadline) {
			t.Fatal("the listener kept accepting connections during shutdown")
		}
		time.Sleep(10 * time.Millisecond)
	}
	select {
	case err := <-shutdown:
		t.Fatalf("shutdown returned while a request was in flight: %v", err)
	case <-time.After(100 * time.Millisecond):
	}
	close(gate.release)
	if err := <-inFlight; err != nil {
		t.Fatalf("the in-flight request failed: %v", err)
	}
	if err := <-shutdown; err != nil {
		t.Fatalf("shutdown: %v", err)
	}
	dir, socket := th.dir, th.hub.cfg.SocketPath
	th.hub = nil
	for _, leftover := range []string{socket, filepath.Join(dir, RuntimeFileName), filepath.Join(dir, auth.LocalTokenFileName)} {
		if _, err := os.Stat(leftover); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("%s was left behind", leftover)
		}
	}

	// 重新启动：数据在，设备不需要重新配对。
	restarted, err := Start(ctxBg, Config{DataDir: dir, SocketPath: socket, Logger: slog.New(slog.NewTextHandler(io.Discard, nil))})
	if err != nil {
		t.Fatalf("restart: %v", err)
	}
	defer restarted.Shutdown(ctxBg)
	detail, _ := restarted.Store.Observation(ctxBg, domain.Owner(), it.SurfaceID(1, 0))
	if detail == nil || detail.Blocks[0].Text != "在途" {
		t.Fatalf("the in-flight batch is missing after the restart: %+v", detail)
	}
}

// 订阅变更的流会一直开着（每台连着的设备都有）：关闭时马上结束它，不等到时限。
func TestEndToEnd_ShutdownEndsOpenStreams(t *testing.T) {
	th := startHub(t, nil)
	_, token := th.pairDevice(auth.RoleSensor, auth.RoleOwner)
	watch := amaiv1connect.NewStatusServiceClient(th.remote.HTTP, th.remote.BaseURL, connect.WithInterceptors(headerInterceptor{token}))
	stream, err := watch.WatchChanges(ctxBg, connect.NewRequest(&amaiv1.WatchChangesRequest{}))
	if err != nil || !stream.Receive() {
		t.Fatalf("watch: %v %v", err, stream.Err())
	}
	ctx, cancel := context.WithTimeout(ctxBg, 10*time.Second)
	defer cancel()
	started := time.Now()
	err = th.hub.Shutdown(ctx)
	th.hub = nil
	if elapsed := time.Since(started); err != nil || elapsed > 5*time.Second {
		t.Fatalf("shutdown with an open stream: %v after %v", err, elapsed)
	}
	for stream.Receive() {
	}
	if code(stream.Err()) != connect.CodeUnavailable {
		t.Fatalf("the stream ended with %v", stream.Err())
	}
}

// 关闭的总时限：在途的请求迟迟不结束时，到期强行关闭并报告。
func TestEndToEnd_ShutdownGivesUpAfterTheDeadline(t *testing.T) {
	gate := &blockingStore{entered: make(chan struct{}, 1), release: make(chan struct{})}
	th := startHub(t, func(c *Config) {
		c.WrapIngestStore = func(inner ingest.Store) ingest.Store { gate.Store = inner; return gate }
	})
	_, token := th.pairDevice()
	go func() {
		_, _ = th.remote.Ingest(token).Submit(ctxBg, connect.NewRequest(&amaiv1.SubmitRequest{
			StreamId: "blocked", Records: []*amaiv1.StreamRecord{it.Record(1, it.Batch(1, 10, it.SurfaceSpec{Lines: []string{"x"}}))},
		}))
	}()
	<-gate.entered
	ctx, cancel := context.WithTimeout(ctxBg, 200*time.Millisecond)
	defer cancel()
	started := time.Now()
	err := th.hub.Shutdown(ctx)
	th.hub = nil
	close(gate.release)
	if err == nil {
		t.Fatal("shutdown reported success although a request never finished")
	}
	if elapsed := time.Since(started); elapsed > 5*time.Second {
		t.Fatalf("shutdown took %v despite the deadline", elapsed)
	}
}

// MARK: 启动时的检查

func quietConfig(dir, socket string) Config {
	return Config{DataDir: dir, SocketPath: socket, Logger: slog.New(slog.NewTextHandler(io.Discard, nil))}
}

func TestStart_AnUnusableLocalEndpointFailsBeforeTouchingTheDataDirectory(t *testing.T) {
	dir := t.TempDir()
	// 端点太长：超过 Unix socket 路径与管道名的上限。
	_, err := Start(ctxBg, quietConfig(dir, apptest.LocalEndpoint(t)+strings.Repeat("d", 300)))
	if !errors.Is(err, localipc.ErrInvalidAddress) {
		t.Fatalf("got %v", err)
	}
	// 什么都没有创建。
	if entries, _ := os.ReadDir(dir); len(entries) != 0 {
		t.Fatalf("a refused start left files behind: %v", entries)
	}
	if _, err := Start(ctxBg, Config{DataDir: dir}); err == nil {
		t.Fatal("started with nothing to listen on")
	}
}

func TestStart_OneHubPerDataDirectory(t *testing.T) {
	th := startHub(t, nil)
	_, err := Start(ctxBg, quietConfig(th.dir, apptest.LocalEndpoint(t)))
	if !errors.Is(err, ErrAlreadyRunning) {
		t.Fatalf("second hub on the same data directory: %v", err)
	}
	// 第一个不受影响。
	if _, err := th.local.PairingCode(th.localToken, auth.RoleSensor); err != nil {
		t.Fatalf("the running hub was disturbed: %v", err)
	}
	// 同一个端点上已经有人在听：拒绝，不抢占。
	_, err = Start(ctxBg, quietConfig(t.TempDir(), th.hub.Transport.SocketPath()))
	if err == nil || !strings.Contains(err.Error(), "already listening") {
		t.Fatalf("second hub on the same socket: %v", err)
	}
	if _, err := th.local.PairingCode(th.localToken, auth.RoleSensor); err != nil {
		t.Fatalf("the running hub lost its socket: %v", err)
	}
}

// swiftDatabase 把存储层测试用的 Swift 时代数据库（合成数据）解到一个临时目录里。
func swiftDatabase(t *testing.T) string {
	t.Helper()
	in, err := os.Open(filepath.Join("..", "store", "testdata", "grdb-attribution-window.sqlite.gz"))
	if err != nil {
		t.Fatal(err)
	}
	defer in.Close()
	reader, err := gzip.NewReader(in)
	if err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	out, err := os.Create(filepath.Join(dir, store.DatabaseFileName))
	if err != nil {
		t.Fatal(err)
	}
	if _, err := io.Copy(out, reader); err != nil {
		t.Fatal(err)
	}
	if err := out.Close(); err != nil {
		t.Fatal(err)
	}
	return dir
}

// 数据目录里是 Swift 应用的数据库：没有显式要求接管时拒绝启动，文件一个字节都不变。
func TestStart_ASwiftDatabaseIsNotTouchedWithoutTheAdoptFlag(t *testing.T) {
	dir := swiftDatabase(t)
	file := filepath.Join(dir, store.DatabaseFileName)
	before, _ := os.ReadFile(file)
	socket := apptest.LocalEndpoint(t)

	_, err := Start(ctxBg, quietConfig(dir, socket))
	if !errors.Is(err, ErrSwiftDatabase) {
		t.Fatalf("got %v", err)
	}
	after, _ := os.ReadFile(file)
	if !bytes.Equal(before, after) {
		t.Fatal("the Swift database was modified")
	}
	entries, _ := os.ReadDir(dir)
	for _, entry := range entries {
		// SQLite 只读打开 WAL 模式的库时可能留下 -shm / -wal；除此之外不应有任何新文件（身份、令牌、锁、日志）。
		if name := entry.Name(); name != store.DatabaseFileName && !strings.HasPrefix(name, store.DatabaseFileName+"-") {
			t.Fatalf("a refused start created %s", name)
		}
	}

	// 显式接管：启动，原有的数据可读。
	cfg := quietConfig(dir, socket)
	cfg.AdoptSwiftDatabase = true
	hub, err := Start(ctxBg, cfg)
	if err != nil {
		t.Fatalf("adopt: %v", err)
	}
	defer hub.Shutdown(ctxBg)
	stats, _ := hub.Store.Statistics(ctxBg)
	if stats.Captures != 40 {
		t.Fatalf("adopted database has %d captures, want 40", stats.Captures)
	}
}

// 数据库打不开：报错退出，原文件原样保留。
func TestStart_AnUnusableDatabaseIsPreserved(t *testing.T) {
	dir := t.TempDir()
	file := filepath.Join(dir, store.DatabaseFileName)
	garbage := bytes.Repeat([]byte("this is not a database. "), 64)
	if err := os.WriteFile(file, garbage, 0o600); err != nil {
		t.Fatal(err)
	}
	_, err := Start(ctxBg, quietConfig(dir, apptest.LocalEndpoint(t)))
	if !errors.Is(err, domain.ErrUnusable) || !strings.Contains(err.Error(), "left as it is") {
		t.Fatalf("got %v", err)
	}
	after, _ := os.ReadFile(file)
	if !bytes.Equal(after, garbage) {
		t.Fatal("the unusable database file was modified")
	}
	// 锁已经放开：修好之后可以再启动（这里换一个空目录验证锁文件不碍事）。
	if _, err := os.Stat(filepath.Join(dir, RuntimeFileName)); !errors.Is(err, os.ErrNotExist) {
		t.Fatal("a failed start left a runtime file")
	}
}

// 只开 TLS、不开本机 socket 也能工作；运行信息文件如实记录。
func TestStart_TLSOnlyAndTheRuntimeFile(t *testing.T) {
	dir := t.TempDir()
	hub, err := Start(ctxBg, Config{DataDir: dir, TCPAddr: "127.0.0.1:0", AdvertisedAddresses: []string{"hub.example:47800"},
		Logger: slog.New(slog.NewTextHandler(io.Discard, nil))})
	if err != nil {
		t.Fatal(err)
	}
	defer hub.Shutdown(ctxBg)
	info, err := ReadRuntimeInfo(dir)
	if err != nil {
		t.Fatal(err)
	}
	if info.Socket != "" || info.TCP != hub.Transport.TCPAddr() || info.Fingerprint != hub.Identity.Fingerprint || info.PID != os.Getpid() {
		t.Fatalf("runtime info %+v", info)
	}
	if stat, _ := os.Stat(filepath.Join(dir, RuntimeFileName)); runtime.GOOS != "windows" && stat.Mode().Perm() != 0o600 {
		t.Fatalf("runtime file mode %v", stat.Mode().Perm())
	}
	remote := apptest.Endpoint{HTTP: apptest.PinnedClient(hub.Identity.Fingerprint), BaseURL: "https://" + hub.Transport.TCPAddr()}
	if _, err := remote.Session().Hello(ctxBg, connect.NewRequest(&amaiv1.HelloRequest{})); err != nil {
		t.Fatalf("hello over TLS: %v", err)
	}
	// 配对信息里是配置的对外地址。配对码由进程内的认证服务生成（没有本机 socket 时命令行用不了）。
	code, _, err := hub.Auth.CreatePairingCode(store.LocalDeviceID, []string{auth.RoleOwner})
	if err != nil {
		t.Fatal(err)
	}
	owner, _ := apptest.NewDevice()
	if err := owner.Pair(ctxBg, remote, code, "owner"); err != nil {
		t.Fatal(err)
	}
	token, err := owner.Login(ctxBg, remote)
	if err != nil {
		t.Fatal(err)
	}
	pairing, err := remote.PairingCode(token, auth.RoleSensor)
	if err != nil || len(pairing.Addresses) != 1 || pairing.Addresses[0] != "hub.example:47800" {
		t.Fatalf("pairing info %+v %v", pairing, err)
	}
}
