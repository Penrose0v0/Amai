package app

import (
	"context"
	"encoding/json"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"connectrpc.com/connect"

	amaiv1 "github.com/Penrose0v0/Amai/src/hub/gen/amai/v1"
	"github.com/Penrose0v0/Amai/src/hub/gen/amai/v1/amaiv1connect"
	"github.com/Penrose0v0/Amai/src/hub/internal/auth"
	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/jobs"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm/llmtest"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
	"github.com/Penrose0v0/Amai/src/hub/internal/transport"
)

// 装配的测试（进程内）：查询服务与助手 RPC 经传输层的认证、后台任务的状态与失败类别、设置变化立即生效。
// 整个进程的端到端测试在 e2e。

type headerInterceptor struct{ token string }

func (h headerInterceptor) set(header http.Header) {
	header.Set("Authorization", "Bearer "+h.token)
	header.Set(transport.ProtocolVersionHeader, strconv.Itoa(transport.ProtocolVersion))
}

func (h headerInterceptor) WrapUnary(next connect.UnaryFunc) connect.UnaryFunc {
	return func(ctx context.Context, req connect.AnyRequest) (connect.AnyResponse, error) {
		h.set(req.Header())
		return next(ctx, req)
	}
}

func (h headerInterceptor) WrapStreamingClient(next connect.StreamingClientFunc) connect.StreamingClientFunc {
	return func(ctx context.Context, spec connect.Spec) connect.StreamingClientConn {
		conn := next(ctx, spec)
		h.set(conn.RequestHeader())
		return conn
	}
}

func (h headerInterceptor) WrapStreamingHandler(next connect.StreamingHandlerFunc) connect.StreamingHandlerFunc {
	return next
}

func TestAssembly_JobFailuresAreVisibleWithoutContent(t *testing.T) {
	// 备份目录是一个文件：定时备份失败，状态里只有类别。
	blocker := filepath.Join(t.TempDir(), "not-a-directory")
	if err := os.WriteFile(blocker, []byte("x"), 0o600); err != nil {
		t.Fatal(err)
	}
	th := startHost(t, func(c *Config) {
		c.Jobs.Disabled = true
		c.Backup.Dir = blocker
		c.Backup.DefaultEnabled = true
	})
	if err := th.host.Jobs.RunNow(ctxBg, jobBackup); err == nil {
		t.Fatal("a backup into a file succeeded")
	}
	status := map[string]jobs.Status{}
	for _, st := range th.host.Jobs.Status() {
		status[st.Name] = st
	}
	if st := status[jobBackup]; st.LastResult != "failed" || st.LastErrorCategory != "backup_directory_unavailable" {
		t.Fatalf("backup job %+v", st)
	}
	// 导出目录没有设置：跳过，不算失败。
	if err := th.host.Jobs.RunNow(ctxBg, jobMarkdownExport); err == nil {
		t.Fatal("export without a directory did not report a skip")
	}
	if st := th.host.Jobs.Status(); len(st) == 0 {
		t.Fatal("no jobs")
	}

	// StatusService.GetStatus 的响应头带上失败的任务与类别（契约里还没有这一项）。
	statusClient := amaiv1connect.NewStatusServiceClient(th.local.HTTP, th.local.BaseURL, connect.WithInterceptors(headerInterceptor{th.localToken}))
	response, err := statusClient.GetStatus(ctxBg, connect.NewRequest(&amaiv1.GetStatusRequest{}))
	if err != nil {
		t.Fatal(err)
	}
	if got := response.Header().Get(JobErrorsHeader); got != jobBackup+"=backup_directory_unavailable" {
		t.Fatalf("job errors header %q", got)
	}
	// doctor 的状态里也有。
	code, data, err := th.local.Do(http.MethodGet, "/v1/admin/status", th.localToken, "", nil)
	if err != nil || code != http.StatusOK {
		t.Fatalf("status: %d %v", code, err)
	}
	var report Status
	if err := json.Unmarshal(data, &report); err != nil {
		t.Fatal(err)
	}
	found := false
	for _, st := range report.Jobs {
		if st.Name == jobMarkdownExport && st.LastResult == "skipped" && st.LastSkipReason == "not_configured" {
			found = true
		}
	}
	if !found || report.Backup.Dir != blocker || report.MCP.Address == "" || !report.MemoryGenerationInstalled {
		t.Fatalf("status report %s", data)
	}
}

func TestAssembly_SettingsChangesTakeEffectImmediately(t *testing.T) {
	exportDir := t.TempDir()
	th := startHost(t, func(c *Config) { c.Jobs.InitialDelay = time.Hour })
	if _, err := th.host.Store.CreateMemory(ctxBg, store.MemoryWrite{
		Category: "work", Text: "导出用的记忆",
		Privacy: store.FixedPrivacy(domain.PrivacyVerdict{Level: domain.Level(domain.Personal), Basis: domain.BasisRule("test")}),
	}, nil, domain.AuthorImporter(), time.Now()); err != nil {
		t.Fatal(err)
	}
	settings := amaiv1connect.NewSettingsServiceClient(th.local.HTTP, th.local.BaseURL, connect.WithInterceptors(headerInterceptor{th.localToken}))
	current, err := settings.GetSettings(ctxBg, connect.NewRequest(&amaiv1.GetSettingsRequest{}))
	if err != nil {
		t.Fatal(err)
	}
	// 经管理端点设置导出目录：导出任务立即运行（不等 600 秒）。
	body, _ := json.Marshal(HostSettingsPatch{MemoryExportDirectory: &exportDir})
	if code, data, err := th.local.Do(http.MethodPatch, "/v1/admin/host-settings", th.localToken, "application/json", body); err != nil || code != http.StatusOK {
		t.Fatalf("patch: %d %v %s", code, err, data)
	}
	deadline := time.Now().Add(10 * time.Second)
	for {
		if _, err := os.Stat(filepath.Join(exportDir, "work.md")); err == nil {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("the export did not run after the directory was set: %+v", th.host.Jobs.Status())
		}
		time.Sleep(20 * time.Millisecond)
	}
	// 契约里的设置版本照常推进（管理端点的修改也是一次设置修改）。
	after, err := settings.GetSettings(ctxBg, connect.NewRequest(&amaiv1.GetSettingsRequest{}))
	if err != nil || after.Msg.GetVersion() != current.Msg.GetVersion()+1 {
		t.Fatalf("settings version %v", err)
	}
	// 相对路径被拒绝。
	relative := "relative/path"
	body, _ = json.Marshal(HostSettingsPatch{MemoryExportDirectory: &relative})
	if code, _, _ := th.local.Do(http.MethodPatch, "/v1/admin/host-settings", th.localToken, "application/json", body); code != http.StatusBadRequest {
		t.Fatalf("relative export directory: %d", code)
	}
}

func TestAssembly_AssistantAndQueryGoThroughTheTransport(t *testing.T) {
	model := llmtest.New(llmtest.Turns(llmtest.Say("你好，")), llmtest.WithIdentifier("test:assembly"))
	th := startHost(t, func(c *Config) {
		c.Jobs.Disabled = true
		c.AssistantModel = func(store.HostSettings) (llm.Model, error) { return model, nil }
	})
	// 助手没有默认模型：先选一个本机的外部服务（测试模型取代它）。
	selectOnDeviceAssistant(t, th.host.Store)
	owner := connect.WithInterceptors(headerInterceptor{th.localToken})
	assistantClient := amaiv1connect.NewAssistantServiceClient(th.local.HTTP, th.local.BaseURL, owner)
	stream, err := assistantClient.Ask(ctxBg, connect.NewRequest(&amaiv1.AskRequest{SessionId: "s", Question: "在吗"}))
	if err != nil {
		t.Fatal(err)
	}
	var text strings.Builder
	for stream.Receive() {
		text.WriteString(stream.Msg().GetTextDelta())
	}
	if err := stream.Err(); err != nil || text.String() != "你好，" {
		t.Fatalf("ask: %q %v", text.String(), err)
	}
	list, err := assistantClient.ListAssistantSessions(ctxBg, connect.NewRequest(&amaiv1.ListAssistantSessionsRequest{}))
	if err != nil || len(list.Msg.GetSessions()) != 1 || list.Msg.GetSessions()[0].GetId() != "s" {
		t.Fatalf("sessions %+v %v", list, err)
	}

	// 模型账户服务经同一个传输层：Host 有唯一的 ChatGPT 会话（未登录）；助手授权的整体同步。
	accounts := amaiv1connect.NewModelAccountServiceClient(th.local.HTTP, th.local.BaseURL, owner)
	if account, err := accounts.GetChatGPTAccount(ctxBg, connect.NewRequest(&amaiv1.GetChatGPTAccountRequest{})); err != nil ||
		account.Msg.GetAccount().GetSignedIn() || account.Msg.GetManageUsageUrl() == "" {
		t.Fatalf("chatgpt account: %+v %v", account, err)
	}
	if _, err := amaiv1connect.NewPrivacyServiceClient(th.local.HTTP, th.local.BaseURL, owner).SyncAssistantGrants(ctxBg,
		connect.NewRequest(&amaiv1.SyncAssistantGrantsRequest{Ceilings: []*amaiv1.AssistantGrantCeiling{
			{Scope: "memory:work", MaxLevel: amaiv1.PrivacyLevel_PRIVACY_LEVEL_L1},
		}})); err != nil {
		t.Fatalf("sync assistant grants: %v", err)
	}

	// 只有 sensor 角色的设备：助手 PERMISSION_DENIED，查询没有读取主体（UNAUTHENTICATED），图像端点 401。
	_, sensorToken := th.pairDevice(auth.RoleSensor)
	sensor := connect.WithInterceptors(headerInterceptor{sensorToken})
	if _, err := amaiv1connect.NewAssistantServiceClient(th.remote.HTTP, th.remote.BaseURL, sensor).
		ListAssistantSessions(ctxBg, connect.NewRequest(&amaiv1.ListAssistantSessionsRequest{})); connect.CodeOf(err) != connect.CodePermissionDenied {
		t.Fatalf("assistant for a sensor: %v", err)
	}
	if _, err := amaiv1connect.NewMemoryServiceClient(th.remote.HTTP, th.remote.BaseURL, sensor).
		SearchMemories(ctxBg, connect.NewRequest(&amaiv1.SearchMemoriesRequest{})); connect.CodeOf(err) != connect.CodeUnauthenticated {
		t.Fatalf("query for a sensor: %v", err)
	}
	// 没有令牌：拦截器在查询服务之前拒绝。
	if _, err := amaiv1connect.NewMemoryServiceClient(th.remote.HTTP, th.remote.BaseURL).
		SearchMemories(ctxBg, connect.NewRequest(&amaiv1.SearchMemoriesRequest{})); connect.CodeOf(err) != connect.CodeUnauthenticated {
		t.Fatalf("query without a token: %v", err)
	}
	// owner 设备经 TLS 查询。
	_, ownerToken := th.pairDevice(auth.RoleOwner)
	if _, err := amaiv1connect.NewMemoryServiceClient(th.remote.HTTP, th.remote.BaseURL, connect.WithInterceptors(headerInterceptor{ownerToken})).
		SearchMemories(ctxBg, connect.NewRequest(&amaiv1.SearchMemoriesRequest{})); err != nil {
		t.Fatalf("query for an owner device: %v", err)
	}
	// 日志里有助手与查询的请求记录（方法名），没有内容。
	logs := th.logs.String()
	if !strings.Contains(logs, "/amai.v1.MemoryService/SearchMemories") || strings.Contains(logs, "在吗") || strings.Contains(logs, "你好") {
		t.Fatalf("logs:\n%s", logs)
	}
}

// selectOnDeviceAssistant 把助手模型设成本机（回环地址）上的外部模型服务（测试里由测试模型取代它）。
func selectOnDeviceAssistant(t *testing.T, st *store.Store) {
	t.Helper()
	snap, err := st.Settings(ctxBg)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := st.UpdateSettings(ctxBg, snap.Version, func(h *store.HostSettings) error {
		h.Assistant.Agent = json.RawMessage(`{"source":{"mode":"apiKey","provider":"openai","openaiModel":"test","openaiBaseURL":"http://127.0.0.1:9/v1"}}`)
		return nil
	}, time.Now()); err != nil {
		t.Fatal(err)
	}
}
