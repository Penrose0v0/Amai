// Package e2e 是 Hub 的整体端到端测试：以子进程方式启动真实的 `amai-hub serve`（临时数据目录、Unix socket 与 TLS），
// 用 Node 一侧的协议走完配对、上报、查询、设置与变更、助手、对外 MCP、导出、删除、备份与恢复、kill -9 后的重启。
package e2e

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"connectrpc.com/connect"
	"github.com/modelcontextprotocol/go-sdk/mcp"
	"google.golang.org/protobuf/types/known/fieldmaskpb"
	"google.golang.org/protobuf/types/known/timestamppb"

	amaiv1 "github.com/Penrose0v0/Amai/src/hub/gen/amai/v1"
	"github.com/Penrose0v0/Amai/src/hub/gen/amai/v1/amaiv1connect"
	"github.com/Penrose0v0/Amai/src/hub/internal/app"
	"github.com/Penrose0v0/Amai/src/hub/internal/app/apptest"
	"github.com/Penrose0v0/Amai/src/hub/internal/auth"
	"github.com/Penrose0v0/Amai/src/hub/internal/backup"
	"github.com/Penrose0v0/Amai/src/hub/internal/export"
	it "github.com/Penrose0v0/Amai/src/hub/internal/ingest/ingesttest"
	"github.com/Penrose0v0/Amai/src/hub/internal/localipc"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

var bg = context.Background()

const (
	canaryKeep    = "CANARY-E2E-KEEP-5821"
	canaryErase   = "CANARY-E2E-ERASE-7702"
	canaryMemory  = "CANARY-E2E-MEMORY-3390"
	canaryWindow  = "CANARY-E2E-WINDOW-1187"
	canaryLater   = "CANARY-E2E-LATER-6640"
	canaryKilled  = "CANARY-E2E-KILLED-4096"
	canaryContext = "CANARY-E2E-SCREEN-2233"
)

// client 是一台已配对、已登录的 owner + sensor 设备，经按指纹固定的 TLS 连接。
type client struct {
	endpoint apptest.Endpoint
	token    string
	opts     connect.ClientOption
	device   *apptest.Device
}

func (c client) observation() amaiv1connect.ObservationServiceClient {
	return amaiv1connect.NewObservationServiceClient(c.endpoint.HTTP, c.endpoint.BaseURL, c.opts)
}
func (c client) memory() amaiv1connect.MemoryServiceClient {
	return amaiv1connect.NewMemoryServiceClient(c.endpoint.HTTP, c.endpoint.BaseURL, c.opts)
}
func (c client) settings() amaiv1connect.SettingsServiceClient {
	return amaiv1connect.NewSettingsServiceClient(c.endpoint.HTTP, c.endpoint.BaseURL, c.opts)
}
func (c client) status() amaiv1connect.StatusServiceClient {
	return amaiv1connect.NewStatusServiceClient(c.endpoint.HTTP, c.endpoint.BaseURL, c.opts)
}
func (c client) privacy() amaiv1connect.PrivacyServiceClient {
	return amaiv1connect.NewPrivacyServiceClient(c.endpoint.HTTP, c.endpoint.BaseURL, c.opts)
}
func (c client) assistant() amaiv1connect.AssistantServiceClient {
	return amaiv1connect.NewAssistantServiceClient(c.endpoint.HTTP, c.endpoint.BaseURL, c.opts)
}
func (c client) ingest() amaiv1connect.IngestServiceClient {
	return amaiv1connect.NewIngestServiceClient(c.endpoint.HTTP, c.endpoint.BaseURL, c.opts)
}

// pair 经本机 socket 取配对码（本机命令行的做法），新设备经 TLS 配对并登录。
func pair(t *testing.T, e *environment, p *hubProcess, roles ...string) client {
	t.Helper()
	local := apptest.Endpoint{HTTP: apptest.LocalClient(p.info.Socket), BaseURL: apptest.LocalBaseURL}
	localToken, err := auth.ReadLocalToken(e.dataDir)
	if err != nil {
		t.Fatal(err)
	}
	info, err := local.PairingCode(localToken, roles...)
	if err != nil {
		t.Fatal(err)
	}
	remote := apptest.Endpoint{HTTP: apptest.PinnedClient(p.info.Fingerprint), BaseURL: "https://" + p.info.TCP}
	device, err := apptest.NewDevice()
	if err != nil {
		t.Fatal(err)
	}
	if err := device.Pair(bg, remote, info.PairingCode, "e2e device"); err != nil {
		t.Fatalf("pair: %v", err)
	}
	token, err := device.Login(bg, remote)
	if err != nil {
		t.Fatalf("login: %v", err)
	}
	return client{endpoint: remote, token: token, opts: connect.WithInterceptors(authInterceptor{token: token}), device: device}
}

// at 是"现在"往前 ago 的时刻在合成数据时间轴上的秒数（it.Batch 以 it.Base 为零点）。
func at(ago time.Duration) float64 { return time.Since(it.Base).Seconds() - ago.Seconds() }

func TestEndToEnd_TheWholeHub(t *testing.T) {
	if testing.Short() {
		t.Skip("builds and runs the real binary")
	}
	fake := startFakeModelService(t)
	e := newEnvironment(t)
	p := e.start()
	if _, ok := localipc.ParseURL(p.info.MCP); !ok || p.info.TCP == "" {
		t.Fatalf("runtime info %+v", p.info)
	}

	// 1. 配对 → 登录（owner + sensor）。
	c := pair(t, e, p, auth.RoleSensor, auth.RoleOwner)
	sensorOnly := pair(t, e, p, auth.RoleSensor)

	// 2. 上传图像 → 提交批次（时间在最近一小时里）。
	imgKeep, imgErase := it.PNG(31), it.PNG(32)
	for _, img := range []*it.Image{imgKeep, imgErase} {
		if status, err := c.endpoint.Upload(c.token, img); err != nil || status != http.StatusCreated {
			t.Fatalf("upload: %d %v", status, err)
		}
	}
	keepAt, eraseAt := at(50*time.Minute), at(40*time.Minute)
	submitted, err := c.ingest().Submit(bg, connect.NewRequest(&amaiv1.SubmitRequest{StreamId: "e2e-stream", Records: []*amaiv1.StreamRecord{
		it.Record(1, it.Batch(1, keepAt, it.SurfaceSpec{Title: canaryWindow, Lines: []string{canaryKeep + " 第一行"}, Image: imgKeep})),
		it.Record(2, it.Batch(2, eraseAt, it.SurfaceSpec{Title: canaryErase, Lines: []string{canaryErase + " 第一行"}, Image: imgErase})),
	}}))
	if err != nil || submitted.Msg.GetContiguousAck() != 2 {
		t.Fatalf("submit: %+v %v", submitted, err)
	}
	keepID, eraseID := store.CanonicalID(it.SurfaceID(1, 0)), store.CanonicalID(it.SurfaceID(2, 0))

	// 3. 查询服务读回：检索、详情、图像（owner 读得到；只有 sensor 角色的设备没有读取主体）。
	hits, err := c.observation().SearchObservations(bg, connect.NewRequest(&amaiv1.SearchObservationsRequest{Keywords: canaryKeep}))
	if err != nil || len(hits.Msg.GetHits()) != 1 || hits.Msg.GetHits()[0].GetId() != keepID {
		t.Fatalf("search: %+v %v", hits, err)
	}
	detail, err := c.observation().GetObservation(bg, connect.NewRequest(&amaiv1.GetObservationRequest{Id: keepID}))
	if err != nil || detail.Msg.GetObservation().GetWindowTitle() != canaryWindow {
		t.Fatalf("detail: %+v %v", detail, err)
	}
	status, body, err := c.endpoint.Do(http.MethodGet, "/v1/observations/"+keepID+"/image", c.token, "", nil)
	if err != nil || status != http.StatusOK || !bytes.Equal(body, imgKeep.Data) {
		t.Fatalf("image: %d %v", status, err)
	}
	status, body, _ = c.endpoint.Do(http.MethodGet, "/v1/observations/"+keepID+"/image?max_height=8", c.token, "", nil)
	if status != http.StatusOK || bytes.Equal(body, imgKeep.Data) {
		t.Fatalf("scaled image: %d", status)
	}
	if status, _, _ := sensorOnly.endpoint.Do(http.MethodGet, "/v1/observations/"+keepID+"/image", sensorOnly.token, "", nil); status != http.StatusUnauthorized {
		t.Fatalf("image for a sensor-only device: %d", status)
	}
	if _, err := sensorOnly.observation().GetObservation(bg, connect.NewRequest(&amaiv1.GetObservationRequest{Id: keepID})); connect.CodeOf(err) != connect.CodeUnauthenticated {
		t.Fatalf("query for a sensor-only device: %v", err)
	}
	if status, _, _ := c.endpoint.Do(http.MethodGet, "/v1/observations/"+keepID+"/image", "", "", nil); status != http.StatusUnauthorized {
		t.Fatalf("image without a token: %d", status)
	}

	// 4. WatchChanges 收到之后的变化；设置写入。
	current, err := c.status().GetStatus(bg, connect.NewRequest(&amaiv1.GetStatusRequest{}))
	if err != nil {
		t.Fatal(err)
	}
	watchCtx, stopWatch := context.WithCancel(bg)
	defer stopWatch()
	watch, err := c.status().WatchChanges(watchCtx, connect.NewRequest(&amaiv1.WatchChangesRequest{Cursor: current.Msg.GetChangeCursor()}))
	if err != nil {
		t.Fatal(err)
	}
	changes := make(chan *amaiv1.Change, 64)
	go func() {
		for watch.Receive() {
			for _, change := range watch.Msg().GetChanges() {
				changes <- change
			}
		}
		close(changes)
	}()
	settings, err := c.settings().GetSettings(bg, connect.NewRequest(&amaiv1.GetSettingsRequest{}))
	if err != nil {
		t.Fatal(err)
	}
	updated, err := c.settings().UpdateSettings(bg, connect.NewRequest(&amaiv1.UpdateSettingsRequest{
		Settings: &amaiv1.HostSettings{
			MemoryModel: fake.model(),
			// 助手用自己的模型（没有默认值）：同一个假服务上的模型。
			Assistant: &amaiv1.AssistantSettings{
				Model: fake.model(), ScreenUserInput: true,
			},
			// 向量也来自同一个本机服务：检索是混合检索。
			Embedding: &amaiv1.EmbeddingSettings{BaseUrl: fake.URL, Model: "e2e-embedder"},
		},
		UpdateMask:      &fieldmaskpb.FieldMask{Paths: []string{"memory_model", "assistant", "embedding"}},
		ExpectedVersion: settings.Msg.GetVersion(),
	}))
	if err != nil || updated.Msg.GetSettings().GetMemoryModel().GetOpenaiBaseUrl() != fake.URL ||
		updated.Msg.GetEmbeddingStatus().GetReadiness() != amaiv1.EmbeddingReadiness_EMBEDDING_READINESS_READY ||
		updated.Msg.GetAssistantStatus().GetReadiness() != amaiv1.AssistantReadiness_ASSISTANT_READINESS_READY {
		t.Fatalf("update settings: %+v %v", updated, err)
	}
	waitForChange(t, changes, amaiv1.ChangeKind_CHANGE_KIND_SETTINGS)

	// 5. 助手：一条 L1 的工作记忆，助手有 work 的授权；Prepare → Ask（假模型服务的流式回答）→ 来源。
	created, err := c.memory().CreateMemory(bg, connect.NewRequest(&amaiv1.CreateMemoryRequest{
		Category: "work", Section: ptr("Lumen"), Text: canaryMemory + " Lumen 决定放弃 CloudKit", PrivacyLevel: amaiv1.PrivacyLevel_PRIVACY_LEVEL_L1,
	}))
	if err != nil {
		t.Fatalf("create memory: %v", err)
	}
	waitForChange(t, changes, amaiv1.ChangeKind_CHANGE_KIND_MEMORY)
	for _, principal := range []string{"assistant", "external:mcp:e2e-agent"} {
		if _, err := c.privacy().SetGrant(bg, connect.NewRequest(&amaiv1.SetGrantRequest{
			Principal: principal, Scope: "memory:work", MaxLevel: amaiv1.PrivacyLevel_PRIVACY_LEVEL_L1,
		})); err != nil {
			t.Fatalf("grant %s: %v", principal, err)
		}
	}
	appName := "Xcode"
	screenText := canaryContext + " func merge()"
	prepared, err := c.assistant().PrepareTurn(bg, connect.NewRequest(&amaiv1.PrepareTurnRequest{SessionId: "e2e-session", Context: &amaiv1.ScreenContext{
		TimeZone: "UTC", Focus: &amaiv1.AssistantFocus{AppName: &appName}, ScreenText: &screenText,
	}}))
	if err != nil || prepared.Msg.GetSummary().GetAppName() != "Xcode" {
		t.Fatalf("prepare: %+v %v", prepared, err)
	}
	stream, err := c.assistant().Ask(bg, connect.NewRequest(&amaiv1.AskRequest{
		SessionId: "e2e-session", Question: "为什么放弃 CloudKit？", IncludeLiveContext: true, IncludeMemory: true,
	}))
	if err != nil {
		t.Fatal(err)
	}
	var deltas []string
	var finished *amaiv1.AskFinished
	for stream.Receive() {
		switch {
		case stream.Msg().GetTextDelta() != "":
			deltas = append(deltas, stream.Msg().GetTextDelta())
		case stream.Msg().GetFinished() != nil:
			finished = stream.Msg().GetFinished()
		}
	}
	if err := stream.Err(); err != nil {
		t.Fatalf("ask: %v", err)
	}
	if strings.Join(deltas, "|") != fakeAnswerOne+"|"+fakeAnswerTwo || finished == nil || finished.GetText() != fakeAnswerOne+fakeAnswerTwo ||
		len(finished.GetSources()) != 1 || finished.GetSources()[0].GetFile() != "work.md" || fake.chatCount() == 0 {
		t.Fatalf("answer %v finished %+v", deltas, finished)
	}
	// 问题与记忆都算了向量；本机服务不要 Key，请求里没有 Authorization。
	if fake.embedCount() == 0 || fake.sentAuthorization() {
		t.Fatalf("embeddings %d, authorization sent %v", fake.embedCount(), fake.sentAuthorization())
	}

	// 6. 对外 MCP：总开关与令牌经命令行（管理端点）；外部 Agent 以子进程启动 `amai-hub mcp`，官方 SDK 客户端经它调用。
	if code, _, stderr := e.cli("settings", "--mcp", "on"); code != 0 {
		t.Fatalf("settings --mcp on: %d %s", code, stderr)
	}
	tokenFile := filepath.Join(t.TempDir(), "mcp.token")
	if code, stdout, stderr := e.cli("mcp-token", "issue", "--client", "e2e-agent", "--out", tokenFile); code != 0 || strings.Contains(stdout, "amai-mcp.") {
		t.Fatalf("mcp-token issue: %d %s %s", code, stdout, stderr)
	}
	session := connectMCP(t, e, tokenFile)
	tools, err := session.ListTools(bg, nil)
	if err != nil || len(tools.Tools) != 6 {
		t.Fatalf("tools: %+v %v", tools, err)
	}
	result, err := session.CallTool(bg, &mcp.CallToolParams{Name: "search_memory", Arguments: map[string]any{"query": "CloudKit"}})
	if err != nil || result.IsError || !strings.Contains(toolText(result), canaryMemory) {
		t.Fatalf("search_memory: %+v %v", result, err)
	}
	// 关掉总开关：立即生效，全部工具拒绝。
	if code, _, _ := e.cli("settings", "--mcp", "off"); code != 0 {
		t.Fatal("settings --mcp off")
	}
	if result, err := session.CallTool(bg, &mcp.CallToolParams{Name: "search_memory", Arguments: map[string]any{"query": "CloudKit"}}); err != nil || !result.IsError {
		t.Fatalf("MCP with the switch off: %+v %v", result, err)
	}
	_ = session.Close()

	// 7. 导出到临时目录：Hub 的定时导出（目录来自设置）与直接调用 export 的结果逐字节相同。
	exportDir := filepath.Join(t.TempDir(), "memory")
	if err := os.MkdirAll(exportDir, 0o700); err != nil {
		t.Fatal(err)
	}
	if code, _, stderr := e.cli("settings", "--export-dir", exportDir); code != 0 {
		t.Fatalf("settings --export-dir: %s", stderr)
	}
	runJob(t, e, p, "export.markdown", "ok")
	hubExport := readTree(t, exportDir, export.ConflictsDirectory)
	if len(hubExport) == 0 || !bytes.Contains(hubExport["work.md"], []byte(canaryMemory)) {
		t.Fatalf("hub export: %v", keys(hubExport))
	}
	stopWatch()
	p.stop()
	direct := filepath.Join(t.TempDir(), "direct")
	exportDirectly(t, e.dataDir, direct)
	directExport := readTree(t, direct, export.ConflictsDirectory)
	if len(directExport) != len(hubExport) {
		t.Fatalf("exports differ: %v vs %v", keys(hubExport), keys(directExport))
	}
	for path, data := range hubExport {
		if !bytes.Equal(directExport[path], data) {
			t.Fatalf("export of %s differs", path)
		}
	}

	// 8. 删除时间段 → 备份（命令行，经运行中的 Hub）。
	p = e.start()
	c = reconnect(t, e, p, c)
	erased, err := c.observation().EraseRange(bg, connect.NewRequest(&amaiv1.EraseRangeRequest{
		FromTime: timestamppb.New(it.At(eraseAt - 5)), ToTime: timestamppb.New(it.At(eraseAt + 5)),
	}))
	if err != nil || erased.Msg.GetCounts().GetObservations() != 1 || erased.Msg.GetTombstoneSeq() != 1 {
		t.Fatalf("erase: %+v %v", erased, err)
	}
	code, stdout, stderr := e.cli("backup", "--json")
	if code != 0 {
		t.Fatalf("backup: %d %s", code, stderr)
	}
	var info backup.Info
	if err := json.Unmarshal([]byte(stdout), &info); err != nil || info.Manifest.TombstoneSeq != 1 || len(info.Manifest.Images) != 1 {
		t.Fatalf("backup info %s %v", stdout, err)
	}
	// 备份之后再写一条（恢复后它不在快照里：水位差记为缺口）。
	later, err := c.ingest().Submit(bg, connect.NewRequest(&amaiv1.SubmitRequest{StreamId: "e2e-stream", Records: []*amaiv1.StreamRecord{
		it.Record(3, it.Batch(3, at(10*time.Minute), it.SurfaceSpec{Title: canaryLater, Lines: []string{canaryLater}})),
	}}))
	if err != nil || later.Msg.GetContiguousAck() != 3 {
		t.Fatalf("submit later: %+v %v", later, err)
	}
	// 诊断状态里有后台任务与备份；GetStatus 的响应头里没有失败的任务。
	code, stdout, _ = e.cli("doctor")
	if code != 0 || !strings.Contains(stdout, "export.markdown") || !strings.Contains(stdout, "备份：") {
		t.Fatalf("doctor: %d %s", code, stdout)
	}
	statusResponse, err := c.status().GetStatus(bg, connect.NewRequest(&amaiv1.GetStatusRequest{}))
	if err != nil || statusResponse.Header().Get(app.JobErrorsHeader) != "" {
		t.Fatalf("status: %v %q", err, statusResponse.Header().Get(app.JobErrorsHeader))
	}

	// 9. 恢复：Hub 运行时拒绝；停掉之后恢复；再次启动后数据正确。
	if code, _, _ := e.cli("restore", "--from", info.Path); code == 0 {
		t.Fatal("restore while the hub is running")
	}
	p.stop()
	if code, stdout, stderr := e.cli("restore", "--from", info.Path); code != 0 {
		t.Fatalf("restore: %d %s %s", code, stdout, stderr)
	}
	if found := scan(t, e.dataDir, []byte(canaryErase), imgErase.Data); len(found) > 0 {
		t.Fatalf("erased data in the data directory after the restore: %v", found)
	}
	p = e.start()
	c = reconnect(t, e, p, c)
	if _, err := c.observation().GetObservation(bg, connect.NewRequest(&amaiv1.GetObservationRequest{Id: eraseID})); connect.CodeOf(err) != connect.CodeNotFound {
		t.Fatalf("erased observation after the restore: %v", err)
	}
	if status, body, _ := c.endpoint.Do(http.MethodGet, "/v1/observations/"+keepID+"/image", c.token, "", nil); status != http.StatusOK || !bytes.Equal(body, imgKeep.Data) {
		t.Fatalf("kept image after the restore: %d", status)
	}
	memories, err := c.memory().GetMemory(bg, connect.NewRequest(&amaiv1.GetMemoryRequest{Id: created.Msg.GetId()}))
	if err != nil || !strings.Contains(memories.Msg.GetMemory().GetText(), canaryMemory) {
		t.Fatalf("memory after the restore: %v", err)
	}
	// 设备补传被删时段的批次：被墓碑丢弃。
	late, err := c.ingest().Submit(bg, connect.NewRequest(&amaiv1.SubmitRequest{StreamId: "e2e-stream", Records: []*amaiv1.StreamRecord{
		it.Record(4, it.Batch(4, eraseAt+1, it.SurfaceSpec{Title: canaryErase, Lines: []string{canaryErase + " 补传"}})),
	}}))
	if err != nil || late.Msg.GetResults()[0].GetDisposition() != amaiv1.RecordResult_DISPOSITION_DROPPED_TOMBSTONE {
		t.Fatalf("late upload into the erased range: %+v %v", late, err)
	}

	// 10. kill -9 后重启：已确认的数据都在，水位一致，完整性正常。
	killed, err := c.ingest().Submit(bg, connect.NewRequest(&amaiv1.SubmitRequest{StreamId: "e2e-stream", Records: []*amaiv1.StreamRecord{
		it.Record(5, it.Batch(5, at(5*time.Minute), it.SurfaceSpec{Title: canaryKilled, Lines: []string{canaryKilled}})),
	}}))
	if err != nil || killed.Msg.GetContiguousAck() != 5 {
		t.Fatalf("submit before kill: %+v %v", killed, err)
	}
	p.kill()
	p = e.start()
	c = reconnect(t, e, p, c)
	state, err := c.ingest().GetStreamState(bg, connect.NewRequest(&amaiv1.GetStreamStateRequest{StreamId: "e2e-stream"}))
	if err != nil || state.Msg.GetContiguousAck() != 5 {
		t.Fatalf("watermark after kill -9: %+v %v", state, err)
	}
	if _, err := c.observation().GetObservation(bg, connect.NewRequest(&amaiv1.GetObservationRequest{Id: store.CanonicalID(it.SurfaceID(5, 0))})); err != nil {
		t.Fatalf("acknowledged observation after kill -9: %v", err)
	}
	if code, stdout, _ := e.cli("doctor", "--json"); code != 0 || !strings.Contains(stdout, `"integrity_problems": []`) {
		t.Fatalf("doctor after kill -9: %d %s", code, stdout)
	}
	p.stop()

	// 日志里没有内容（标题、文字、记忆、屏幕上下文、回答）与令牌。
	logs := e.logs.String()
	for _, canary := range []string{canaryKeep, canaryErase, canaryMemory, canaryWindow, canaryLater, canaryKilled, canaryContext, fakeAnswerOne, c.token} {
		if strings.Contains(logs, canary) {
			t.Fatalf("%q leaked into the hub log", canary)
		}
	}
}

func ptr[T any](v T) *T { return &v }

func keys(m map[string][]byte) []string {
	var out []string
	for k := range m {
		out = append(out, k)
	}
	return out
}

func waitForChange(t *testing.T, changes <-chan *amaiv1.Change, kind amaiv1.ChangeKind) {
	t.Helper()
	timeout := time.After(10 * time.Second)
	for {
		select {
		case change, ok := <-changes:
			if !ok {
				t.Fatalf("the change stream ended before a %v change", kind)
			}
			if change.GetKind() == kind {
				return
			}
		case <-timeout:
			t.Fatalf("no %v change arrived", kind)
		}
	}
}

// reconnect 在 Hub 重新启动之后让同一台设备重新登录：访问令牌只在一次运行里有效，设备与公钥在数据库里；
// TLS 的端口是重新分配的，证书（Hub 身份）不变。
func reconnect(t *testing.T, e *environment, p *hubProcess, old client) client {
	t.Helper()
	remote := apptest.Endpoint{HTTP: apptest.PinnedClient(p.info.Fingerprint), BaseURL: "https://" + p.info.TCP}
	token, err := old.device.Login(bg, remote)
	if err != nil {
		t.Fatalf("login after restart: %v", err)
	}
	return client{endpoint: remote, token: token, opts: connect.WithInterceptors(authInterceptor{token: token}), device: old.device}
}

// runJob 经管理端点立即运行一个后台任务，检查它的结果。
func runJob(t *testing.T, e *environment, p *hubProcess, name, want string) {
	t.Helper()
	local := apptest.Endpoint{HTTP: apptest.LocalClient(p.info.Socket), BaseURL: apptest.LocalBaseURL}
	token, err := auth.ReadLocalToken(e.dataDir)
	if err != nil {
		t.Fatal(err)
	}
	status, body, err := local.Do(http.MethodPost, "/v1/admin/jobs/"+name+"/run", token, "application/json", nil)
	if err != nil || status != http.StatusOK {
		t.Fatalf("run %s: %d %v %s", name, status, err, body)
	}
	var result struct {
		LastResult string `json:"last_result"`
	}
	if err := json.Unmarshal(body, &result); err != nil || result.LastResult != want {
		t.Fatalf("job %s: %s", name, body)
	}
}

// exportDirectly 在 Hub 停着时打开数据目录，直接调用 export 导出到 dir（与 Hub 相同的语言与时区：都是缺省）。
func exportDirectly(t *testing.T, dataDir, dir string) {
	t.Helper()
	st, err := store.Open(bg, dataDir, store.Options{})
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	snap, err := st.Settings(bg)
	if err != nil {
		t.Fatal(err)
	}
	location := time.Local
	if snap.Settings.PrimaryTimeZone != "" {
		location, _ = time.LoadLocation(snap.Settings.PrimaryTimeZone)
	}
	exporter := export.New(st, export.Options{Language: export.ParseLanguage(snap.Settings.MemoryLanguage), Location: location})
	if _, err := exporter.Run(bg, dir, export.RunOptions{}); err != nil {
		t.Fatal(err)
	}
}

// connectMCP：官方 SDK 的客户端以子进程启动 `amai-hub mcp --token-file`（端点从数据目录里运行中的 Hub 的运行信息取）。
func connectMCP(t *testing.T, e *environment, tokenFile string) *mcp.ClientSession {
	t.Helper()
	command := exec.Command(hubBinary(t), "mcp", "--token-file", tokenFile)
	command.Env = e.env
	command.Stderr = e.logs
	client := mcp.NewClient(&mcp.Implementation{Name: "amai-e2e", Version: "1"}, nil)
	ctx, cancel := context.WithTimeout(bg, 30*time.Second)
	defer cancel()
	session, err := client.Connect(ctx, &mcp.CommandTransport{Command: command, TerminateDuration: 2 * time.Second}, nil)
	if err != nil {
		t.Fatalf("mcp connect: %v", err)
	}
	t.Cleanup(func() { _ = session.Close() })
	return session
}

func toolText(result *mcp.CallToolResult) string {
	var parts []string
	for _, content := range result.Content {
		if text, ok := content.(*mcp.TextContent); ok {
			parts = append(parts, text.Text)
		}
	}
	return strings.Join(parts, "")
}
