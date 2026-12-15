package app

import (
	"context"
	"encoding/json"
	"errors"
	"iter"
	"path/filepath"
	"strings"
	"testing"

	"connectrpc.com/connect"
	"google.golang.org/protobuf/types/known/fieldmaskpb"

	amaiv1 "github.com/Penrose0v0/Amai/host/gen/amai/v1"
	"github.com/Penrose0v0/Amai/host/gen/amai/v1/amaiv1connect"
	"github.com/Penrose0v0/Amai/host/internal/agentmcp"
	"github.com/Penrose0v0/Amai/host/internal/assistantrpc"
	"github.com/Penrose0v0/Amai/host/internal/llm"
	"github.com/Penrose0v0/Amai/host/internal/llm/inference"
	"github.com/Penrose0v0/Amai/host/internal/llm/llmtest"
	"github.com/Penrose0v0/Amai/host/internal/llm/modelconfig"
	"github.com/Penrose0v0/Amai/host/internal/secrets"
	"github.com/Penrose0v0/Amai/host/internal/store"
)

// 助手用自己的模型选择（AssistantConfiguration.agent），与记忆模型无关。不发起任何模型调用：只检查选出的模型。

func assistantSettings(agent string, acknowledged bool) store.HostSettings {
	h := store.DefaultHostSettings()
	if agent != "" {
		h.Assistant.Agent = json.RawMessage(agent)
	}
	h.Assistant.CloudAcknowledged = acknowledged
	return h
}

func testModelDeps(t *testing.T) assistantModelDeps {
	t.Helper()
	keys := secrets.NewFile(t.TempDir())
	return assistantModelDeps{
		models: modelconfig.Dependencies{
			Secrets: keys, Inference: inference.NewClient(inference.UnixSocket(filepath.Join(t.TempDir(), "none.sock")), ""),
		},
		localInstalled: func(_ context.Context, tag string) (bool, error) { return tag == "mlx/installed", nil },
		locateClaude:   func(string) (string, bool) { return "", false },
		claudeWorkdir:  t.TempDir(),
	}
}

func readinessOf(err error) amaiv1.AssistantReadiness { return assistantStatus(err).GetReadiness() }

const anthropicAgent = `{"source":{"mode":"apiKey","provider":"anthropic","anthropicModel":"claude-sonnet-5-5"},"localModelTag":"unused"}`

func TestAssistantModel_NotSelectedIsUnavailable(t *testing.T) {
	deps := testModelDeps(t)
	// 记忆模型是本机模型、确认过云端引擎都无关：没有选助手模型就不可用（没有默认值）。
	h := assistantSettings("", false)
	confirmed := "anthropic:claude-sonnet-5-5"
	h.ConfirmedCloudEngine = &confirmed
	_, err := selectAssistantModel(ctxBg, h, deps)
	if readinessOf(err) != amaiv1.AssistantReadiness_ASSISTANT_READINESS_NO_MODEL || !errors.Is(err, assistantrpc.ErrUnavailable) {
		t.Fatalf("no model: %v", err)
	}
	// 存的是 null 或坏掉的 JSON 时也是"没有选"（Swift 的 try? 解码）。
	for _, raw := range []string{"null", `{"source": 3`} {
		h.Assistant.Agent = json.RawMessage(raw)
		if _, err := selectAssistantModel(ctxBg, h, deps); readinessOf(err) != amaiv1.AssistantReadiness_ASSISTANT_READINESS_NO_MODEL {
			t.Fatalf("%s: %v", raw, err)
		}
	}
	// 测试模型也不绕过这一步。
	deps.testModel = func(store.HostSettings) (llm.Model, error) { return llmtest.New(llmtest.Turns(llmtest.Say("x"))), nil }
	if _, err := selectAssistantModel(ctxBg, assistantSettings("", false), deps); readinessOf(err) != amaiv1.AssistantReadiness_ASSISTANT_READINESS_NO_MODEL {
		t.Fatalf("test model without a choice: %v", err)
	}
}

func TestAssistantModel_LocalUsesTheInferenceServiceAtInteractivePriority(t *testing.T) {
	deps := testModelDeps(t)
	model, err := selectAssistantModel(ctxBg, assistantSettings(`{"source":{"mode":"local"},"localModelTag":"mlx/installed"}`, false), deps)
	if err != nil {
		t.Fatal(err)
	}
	local, ok := model.(*inference.Model)
	if !ok || model.SendsDataOffDevice() || local.ModelTag() != "mlx/installed" {
		t.Fatalf("local model %T %q", model, model.Identifier())
	}
	if local.Priority() != inference.PriorityInteractive {
		t.Fatalf("priority %v", local.Priority())
	}
	// 本机模型不需要云端确认；推理服务上没有这个模型时与 Swift 一样是"本地模型尚未下载"。
	_, err = selectAssistantModel(ctxBg, assistantSettings(`{"source":{"mode":"local"},"localModelTag":"mlx/missing"}`, false), deps)
	if readinessOf(err) != amaiv1.AssistantReadiness_ASSISTANT_READINESS_LOCAL_MODEL_MISSING {
		t.Fatalf("missing local model: %v", err)
	}
	// 缺 localModelTag 时是 Swift 的缺省标签。
	choice, ok := modelconfig.ParseAssistantChoice(json.RawMessage(`{"source":{"mode":"local"}}`))
	if !ok || choice.LocalModelTag != modelconfig.DefaultLocalModelTag || choice.Source.Mode != modelconfig.ModeLocal {
		t.Fatalf("choice %+v", choice)
	}
	// 没有推理服务时同样不可用。
	deps.models.Inference = nil
	if _, err := selectAssistantModel(ctxBg, assistantSettings(`{"source":{"mode":"local"},"localModelTag":"mlx/installed"}`, false), deps); readinessOf(err) != amaiv1.AssistantReadiness_ASSISTANT_READINESS_LOCAL_MODEL_MISSING {
		t.Fatalf("no inference service: %v", err)
	}
}

func TestAssistantModel_CloudNeedsTheAssistantsOwnAcknowledgement(t *testing.T) {
	deps := testModelDeps(t)
	if err := secrets.SetAPIKey(deps.models.Secrets, secrets.NameAnthropic, "sk-ant-test-0000"); err != nil {
		t.Fatal(err)
	}
	// 没有确认：记忆引擎确认过同一个模型也不算（两个确认分开）。
	h := assistantSettings(anthropicAgent, false)
	confirmed := "anthropic:claude-sonnet-5-5"
	h.ConfirmedCloudEngine = &confirmed
	if _, err := selectAssistantModel(ctxBg, h, deps); readinessOf(err) != amaiv1.AssistantReadiness_ASSISTANT_READINESS_CLOUD_NOT_ACKNOWLEDGED {
		t.Fatalf("not acknowledged: %v", err)
	}
	// 确认之后可用；记忆引擎没有确认也不影响。
	model, err := selectAssistantModel(ctxBg, assistantSettings(anthropicAgent, true), deps)
	if err != nil || model.Identifier() != "anthropic:claude-sonnet-5-5" || !model.SendsDataOffDevice() {
		t.Fatalf("acknowledged: %v %v", model, err)
	}
	// 没有 API Key 时的原因与测试连接同一套类别（界面据此显示 CloudError.missingAPIKey）。
	if err := secrets.DeleteAPIKey(deps.models.Secrets, secrets.NameAnthropic); err != nil {
		t.Fatal(err)
	}
	_, err = selectAssistantModel(ctxBg, assistantSettings(anthropicAgent, true), deps)
	if status := assistantStatus(err); status.GetReadiness() != amaiv1.AssistantReadiness_ASSISTANT_READINESS_UNAVAILABLE ||
		status.GetFailureKind() != string(llm.KindMissingAPIKey) {
		t.Fatalf("no key: %+v", status)
	}
	// ChatGPT 订阅：没有选模型。
	_, err = selectAssistantModel(ctxBg, assistantSettings(`{"source":{"mode":"chatgptPlan","chatgptModel":""}}`, true), deps)
	if status := assistantStatus(err); status.GetFailureKind() != string(llm.KindMissingModel) {
		t.Fatalf("chatgpt without a model: %+v", status)
	}
}

// Swift 允许 Claude 订阅当助手（ClaudeCodeClient 实现 ChatModel：无工具，检索由助手先做）。Host 照做。
func TestAssistantModel_ClaudeCodeIsAToollessChatModel(t *testing.T) {
	deps := testModelDeps(t)
	agent := `{"source":{"mode":"claudeCode","claudeCodeModel":" opus ","claudeCodePath":"/opt/claude"}}`
	if _, err := selectAssistantModel(ctxBg, assistantSettings(agent, false), deps); readinessOf(err) != amaiv1.AssistantReadiness_ASSISTANT_READINESS_CLOUD_NOT_ACKNOWLEDGED {
		t.Fatalf("claude code is a cloud model: %v", err)
	}
	_, err := selectAssistantModel(ctxBg, assistantSettings(agent, true), deps)
	if status := assistantStatus(err); status.GetFailureKind() != "tool_not_found" || status.GetFailureDetail() != "/opt/claude" {
		t.Fatalf("claude not found: %+v", status)
	}
	var asked string
	deps.locateClaude = func(configured string) (string, bool) { asked = configured; return "/opt/claude", true }
	model, err := selectAssistantModel(ctxBg, assistantSettings(agent, true), deps)
	if err != nil {
		t.Fatal(err)
	}
	client, ok := model.(*agentmcp.ClaudeCodeClient)
	if !ok || asked != "/opt/claude" || client.Executable != "/opt/claude" || client.Model != "opus" || model.Identifier() != "claude-code:opus" ||
		model.SupportsTools() || client.WorkingDirectory != deps.claudeWorkdir {
		t.Fatalf("claude code client %+v", model)
	}
}

// 经 Host：设置 RPC 写入助手段，GetSettings 带回 assistant_status；改记忆模型不影响助手；输入检测开关进入助手的提示词。
func TestAssistantSettingsThroughTheSettingsService(t *testing.T) {
	var seen []string
	model := llmtest.New(llmtest.Turns(llmtest.Say("好"), llmtest.Say("好"), llmtest.Say("好")), llmtest.WithIdentifier("test:assistant"))
	th := startHost(t, func(c *Config) {
		c.Jobs.Disabled = true
		c.AssistantModel = func(store.HostSettings) (llm.Model, error) {
			return observedModel{Model: model, seen: &seen}, nil
		}
	})
	owner := connect.WithInterceptors(headerInterceptor{th.localToken})
	settings := amaiv1connect.NewSettingsServiceClient(th.local.HTTP, th.local.BaseURL, owner)
	assistantClient := amaiv1connect.NewAssistantServiceClient(th.local.HTTP, th.local.BaseURL, owner)

	current, err := settings.GetSettings(ctxBg, connect.NewRequest(&amaiv1.GetSettingsRequest{}))
	if err != nil {
		t.Fatal(err)
	}
	// 缺省：没有模型、没有确认、检测用户输入。
	a := current.Msg.GetSettings().GetAssistant()
	if a == nil || a.Model != nil || a.GetCloudAcknowledged() || !a.GetScreenUserInput() ||
		current.Msg.GetAssistantStatus().GetReadiness() != amaiv1.AssistantReadiness_ASSISTANT_READINESS_NO_MODEL {
		t.Fatalf("defaults %+v %+v", a, current.Msg.GetAssistantStatus())
	}
	ask := func(question string) error {
		stream, err := assistantClient.Ask(ctxBg, connect.NewRequest(&amaiv1.AskRequest{SessionId: "s", Question: question, IncludeMemory: false}))
		if err != nil {
			return err
		}
		for stream.Receive() {
		}
		return stream.Err()
	}
	if err := ask("在吗"); connect.CodeOf(err) != connect.CodeUnavailable {
		t.Fatalf("ask without a model: %v", err)
	}

	update := func(paths []string, in *amaiv1.HostSettings) *amaiv1.UpdateSettingsResponse {
		t.Helper()
		got, err := settings.GetSettings(ctxBg, connect.NewRequest(&amaiv1.GetSettingsRequest{}))
		if err != nil {
			t.Fatal(err)
		}
		reply, err := settings.UpdateSettings(ctxBg, connect.NewRequest(&amaiv1.UpdateSettingsRequest{
			Settings: in, UpdateMask: &fieldmaskpb.FieldMask{Paths: paths}, ExpectedVersion: got.Msg.GetVersion(),
		}))
		if err != nil {
			t.Fatalf("update %v: %v", paths, err)
		}
		return reply.Msg
	}
	cloud := &amaiv1.MemoryModelSettings{
		Source: amaiv1.ModelSource_MODEL_SOURCE_API_KEY, Provider: amaiv1.ModelProvider_MODEL_PROVIDER_ANTHROPIC, AnthropicModel: "claude-sonnet-5-5",
	}
	// 选云端模型、没有确认：不可用。
	reply := update([]string{"assistant"}, &amaiv1.HostSettings{Assistant: &amaiv1.AssistantSettings{Model: cloud, ScreenUserInput: true}})
	if reply.GetAssistantStatus().GetReadiness() != amaiv1.AssistantReadiness_ASSISTANT_READINESS_CLOUD_NOT_ACKNOWLEDGED ||
		reply.GetSettings().GetAssistant().GetModel().GetAnthropicModel() != "claude-sonnet-5-5" {
		t.Fatalf("cloud unacknowledged %+v", reply)
	}
	if err := ask("在吗"); connect.CodeOf(err) != connect.CodeUnavailable {
		t.Fatalf("ask before the acknowledgement: %v", err)
	}
	// 只改确认这一项。
	reply = update([]string{"assistant.cloud_acknowledged"}, &amaiv1.HostSettings{Assistant: &amaiv1.AssistantSettings{CloudAcknowledged: true}})
	if reply.GetAssistantStatus().GetReadiness() != amaiv1.AssistantReadiness_ASSISTANT_READINESS_READY {
		t.Fatalf("acknowledged %+v", reply.GetAssistantStatus())
	}
	if err := ask("my password is hunter2"); err != nil {
		t.Fatalf("ask: %v", err)
	}
	// 改记忆模型（换成另一个云端模型、确认它）不改变助手的设置与可用性。
	reply = update([]string{"memory_model", "confirmed_cloud_engine"}, &amaiv1.HostSettings{
		MemoryModel:          &amaiv1.MemoryModelSettings{Source: amaiv1.ModelSource_MODEL_SOURCE_CLAUDE_CODE, ClaudeCodeModel: "opus"},
		ConfirmedCloudEngine: strPtr("claude-code:opus"),
	})
	if reply.GetAssistantStatus().GetReadiness() != amaiv1.AssistantReadiness_ASSISTANT_READINESS_READY ||
		reply.GetSettings().GetAssistant().GetModel().GetSource() != amaiv1.ModelSource_MODEL_SOURCE_API_KEY ||
		!reply.GetSettings().GetAssistant().GetCloudAcknowledged() {
		t.Fatalf("memory model change touched the assistant %+v", reply.GetSettings().GetAssistant())
	}
	// 关掉用户输入的检测：问题原样进入提示词。
	reply = update([]string{"assistant.screen_user_input"}, &amaiv1.HostSettings{Assistant: &amaiv1.AssistantSettings{ScreenUserInput: false}})
	if reply.GetSettings().GetAssistant().GetScreenUserInput() || !reply.GetSettings().GetAssistant().GetCloudAcknowledged() {
		t.Fatalf("screen_user_input off %+v", reply.GetSettings().GetAssistant())
	}
	if err := ask("my password is hunter2"); err != nil {
		t.Fatalf("ask: %v", err)
	}
	if len(seen) != 2 {
		t.Fatalf("model saw %d turns", len(seen))
	}
	if strings.Contains(seen[0], "hunter2") || !strings.Contains(seen[0], llm.WithheldLine) {
		t.Fatalf("screened question reached the model: %q", lastLine(seen[0]))
	}
	if !strings.HasSuffix(strings.TrimSpace(seen[1]), "my password is hunter2") {
		t.Fatalf("unscreened question: %q", lastLine(seen[1]))
	}
	// 整段替换时没有给出的段等于缺省值。
	reply = update([]string{"assistant"}, &amaiv1.HostSettings{})
	if a := reply.GetSettings().GetAssistant(); a.Model != nil || a.GetCloudAcknowledged() || !a.GetScreenUserInput() {
		t.Fatalf("reset %+v", a)
	}
	// 来源认不出来时 INVALID_ARGUMENT。
	got, _ := settings.GetSettings(ctxBg, connect.NewRequest(&amaiv1.GetSettingsRequest{}))
	_, err = settings.UpdateSettings(ctxBg, connect.NewRequest(&amaiv1.UpdateSettingsRequest{
		Settings:   &amaiv1.HostSettings{Assistant: &amaiv1.AssistantSettings{Model: &amaiv1.MemoryModelSettings{Source: 99}}},
		UpdateMask: &fieldmaskpb.FieldMask{Paths: []string{"assistant.model"}}, ExpectedVersion: got.Msg.GetVersion(),
	}))
	if connect.CodeOf(err) != connect.CodeInvalidArgument || !strings.Contains(err.Error(), "assistant.model") {
		t.Fatalf("unknown source: %v", err)
	}
	// 设置表里的写法与 Swift 的 config.json 相同（assistant.agent / cloudAcknowledged / screenUserInput）。
	reply = update([]string{"assistant"}, &amaiv1.HostSettings{Assistant: &amaiv1.AssistantSettings{
		Model: &amaiv1.MemoryModelSettings{Source: amaiv1.ModelSource_MODEL_SOURCE_LOCAL, LocalModelTag: "mlx/x"}, ScreenUserInput: true,
	}})
	snap, err := th.host.Store.Settings(ctxBg)
	if err != nil {
		t.Fatal(err)
	}
	document, _ := json.Marshal(snap.Settings)
	if !strings.Contains(string(document), `"assistant":{"agent":{"source":{"mode":"local"`) ||
		!strings.Contains(string(document), `"localModelTag":"mlx/x"},"cloudAcknowledged":false,"screenUserInput":true}`) {
		t.Fatalf("stored %s", document)
	}
}

// observedModel 记下每一轮最后一条用户消息（测试问题是否经过检测）。
type observedModel struct {
	llm.Model
	seen *[]string
}

func (m observedModel) Stream(ctx context.Context, request llm.Request) iter.Seq2[llm.Event, error] {
	for i := len(request.Messages) - 1; i >= 0; i-- {
		if request.Messages[i].Role == llm.RoleUser {
			*m.seen = append(*m.seen, request.Messages[i].Text)
			break
		}
	}
	return m.Model.Stream(ctx, request)
}

func lastLine(text string) string {
	lines := strings.Split(strings.TrimSpace(text), "\n")
	return lines[len(lines)-1]
}

func strPtr(s string) *string { return &s }
