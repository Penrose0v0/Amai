package modelconfig_test

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/url"
	"reflect"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm/anthropic"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm/chatgptplan"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm/internal/clienttest"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm/modelconfig"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm/openaicompat"
	"github.com/Penrose0v0/Amai/src/hub/internal/secrets"
)

// 配置的解码、编码与 API Key 模式下客户端的参数，与 Swift 的 ConsolidationModelConfiguration 对照
// （testdata/spec/llm/model-config.jsonl）。
func TestConfigurationMatchesSwift(t *testing.T) {
	type configCase struct {
		In  string `json:"in"`
		Out struct {
			Config  map[string]string `json:"config"`
			IsCloud bool              `json:"isCloud"`
			Client  map[string]string `json:"client"`
			Encoded string            `json:"encoded"`
		} `json:"out"`
	}
	for _, c := range clienttest.Vectors[configCase](t, "model-config.jsonl") {
		var config modelconfig.Configuration
		if err := json.Unmarshal([]byte(c.In), &config); err != nil {
			t.Fatalf("%s: %v", c.In, err)
		}
		got := map[string]string{
			"mode": string(config.Mode), "provider": string(config.Provider), "anthropicModel": config.AnthropicModel,
			"anthropicEffort": config.AnthropicEffort, "openaiModel": config.OpenAIModel,
			"openaiReasoningEffort": config.OpenAIReasoningEffort, "openaiBaseURL": config.OpenAIBaseURL,
			"chatgptModel": config.ChatGPTModel, "chatgptReasoningEffort": config.ChatGPTReasoningEffort,
			"claudeCodeModel": config.ClaudeCodeModel, "claudeCodePath": config.ClaudeCodePath,
		}
		if !reflect.DeepEqual(got, c.Out.Config) {
			t.Errorf("%s decoded as\n got %v\nwant %v", c.In, got, c.Out.Config)
		}
		if config.IsCloud() != c.Out.IsCloud {
			t.Errorf("%s: isCloud %v", c.In, config.IsCloud())
		}
		encoded, _ := json.Marshal(config)
		clienttest.SameJSON(t, c.In, encoded, []byte(c.Out.Encoded))

		// apiKeyClient(apiKey:) 构造出的客户端：标识、模型名、推理强度、base URL。
		client := map[string]string{}
		if config.Provider == modelconfig.ProviderOpenAI {
			resolved := config.OpenAIConfig("k")
			client = map[string]string{
				"identifier": openaicompat.New(resolved).Identifier(), "model": resolved.Model,
				"effort": resolved.ReasoningEffort, "baseURL": resolved.BaseURL,
			}
		} else {
			resolved := config.AnthropicConfig("k")
			client = map[string]string{
				"identifier": anthropic.New(resolved).Identifier(), "model": resolved.Model,
				"effort": resolved.Effort, "baseURL": anthropic.DefaultBaseURL,
			}
		}
		// 一处不照搬：base URL 写成不是地址的文字（"not a url"）时，Swift 的 URL(string:) 把它转义成一个相对地址
		// （"not%20a%20url"），这里保留原文。两边的请求都发不出去，得到的都是瞬时的网络错误。
		if c.Out.Client["baseURL"] == "not%20a%20url" {
			delete(client, "baseURL")
			delete(c.Out.Client, "baseURL")
		}
		if !reflect.DeepEqual(client, c.Out.Client) {
			t.Errorf("%s: client\n got %v\nwant %v", c.In, client, c.Out.Client)
		}
	}
	if err := json.Unmarshal([]byte(`[1]`), new(modelconfig.Configuration)); err == nil {
		t.Error("a non-object decoded as a configuration")
	}
	if modelconfig.Default().Mode != modelconfig.ModeUnconfigured || modelconfig.Default().IsConfigured() || modelconfig.RecommendedChatGPTModel != "gpt-6.2-sol" {
		t.Error("defaults changed")
	}
}

// rewrite 把发往任何主机的请求改道到假服务端（Anthropic 的 base URL 没有配置项）。
type rewrite struct{ target *url.URL }

func (r rewrite) RoundTrip(request *http.Request) (*http.Response, error) {
	clone := request.Clone(request.Context())
	clone.URL.Scheme, clone.URL.Host = r.target.Scheme, r.target.Host
	return http.DefaultTransport.RoundTrip(clone)
}

func unavailable(t *testing.T, err error) string {
	t.Helper()
	var reason *modelconfig.Unavailable
	if !errors.As(err, &reason) {
		t.Fatalf("expected Unavailable, got %v", err)
	}
	return reason.Reason
}

func TestSelect(t *testing.T) {
	server := clienttest.NewRoutedServer(t, func(_ int, request clienttest.Recorded) clienttest.Response {
		switch request.Path {
		case "/v1/messages":
			return clienttest.Response{Body: clienttest.SSE(
				`{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}`,
				`{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"anthropic"}}`,
				`{"type":"message_stop"}`,
			)}
		case "/compat/chat/completions":
			return clienttest.Response{Body: clienttest.SSE(`{"choices":[{"delta":{"content":"openai"},"finish_reason":"stop"}]}`)}
		case "/v1/responses":
			return clienttest.Response{Body: clienttest.SSE(
				`{"type":"response.output_text.delta","delta":"chatgpt"}`, `{"type":"response.completed","response":{}}`,
			)}
		}
		return clienttest.Response{Status: 404, Body: "{}"}
	})
	target, _ := url.Parse(server.URL)
	store := secrets.NewMemory()
	deps := modelconfig.Dependencies{Secrets: store, HTTPClient: &http.Client{Transport: rewrite{target}}, IdleTimeout: 10 * time.Second}
	ask := func(selection modelconfig.Selection) string {
		t.Helper()
		text, err := llm.Complete(context.Background(), selection.Model, clienttest.Hello)
		if err != nil {
			t.Fatal(err)
		}
		return text
	}

	// API Key：没有 Key 时不可用；有 Key 时按 provider 构造客户端，请求带着这个 Key 与配置里的参数。
	config := modelconfig.Default()
	config.Mode = modelconfig.ModeAPIKey
	if _, err := modelconfig.Select(config, deps); unavailable(t, err) != "no api key" {
		t.Errorf("%v", err)
	}
	_ = secrets.SetAPIKey(store, secrets.NameAnthropic, " sk-ant-test\n")
	selection, err := modelconfig.Select(config, deps)
	if err != nil || selection.PrincipalName() != "anthropic:claude-sonnet-5-5" || !selection.SendsDataOffDevice() || selection.ClaudeCode != nil {
		t.Fatalf("%+v %v", selection, err)
	}
	if ask(selection) != "anthropic" {
		t.Error("the anthropic client was not used")
	}
	sent := server.Requests()[0]
	if sent.Header.Get("x-api-key") != "sk-ant-test" || sent.JSON(t)["model"] != "claude-sonnet-5-5" ||
		!reflect.DeepEqual(sent.JSON(t)["output_config"], map[string]any{"effort": "high"}) {
		t.Errorf("%v %v", sent.Header, sent.JSON(t))
	}

	// OpenAI 的缺省端点：没有 Key 时不可用（不拿 Anthropic 的 Key）。
	config.Provider, config.OpenAIModel = modelconfig.ProviderOpenAI, " gpt-test "
	if _, err := modelconfig.Select(config, deps); unavailable(t, err) != "no api key" {
		t.Errorf("the anthropic key was used for openai: %v", err)
	}
	// 自定义端点（外部模型服务）不强制要求 Key：没有 Key 时请求不带 Authorization。
	config.OpenAIReasoningEffort, config.OpenAIBaseURL = "low", " https://example.test/compat "
	selection, err = modelconfig.Select(config, deps)
	if err != nil || selection.PrincipalName() != "openai:gpt-test" || !selection.SendsDataOffDevice() || ask(selection) != "openai" {
		t.Fatalf("%+v %v", selection, err)
	}
	if sent := server.Requests()[1]; sent.Header.Get("authorization") != "" {
		t.Errorf("a request without a key carried %q", sent.Header.Get("authorization"))
	}
	_ = secrets.SetAPIKey(store, secrets.NameOpenAI, "sk-openai-test")
	selection, err = modelconfig.Select(config, deps)
	if err != nil || selection.PrincipalName() != "openai:gpt-test" || ask(selection) != "openai" {
		t.Fatalf("%+v %v", selection, err)
	}
	sent = server.Requests()[2]
	if sent.Header.Get("authorization") != "Bearer sk-openai-test" || sent.JSON(t)["reasoning_effort"] != "low" || sent.JSON(t)["model"] != "gpt-test" {
		t.Errorf("%v %v", sent.Header, sent.JSON(t))
	}
	// 回环地址上的服务是本机调用：不外发（D9：局域网也算远程）。
	for base, offDevice := range map[string]bool{
		"http://localhost:11434/v1": false, "http://127.0.0.1:8080/v1": false, "http://[::1]:8080/v1": false,
		"http://192.168.1.20:11434/v1": true, "http://ollama.lan:11434/v1": true,
	} {
		local := config
		local.OpenAIBaseURL = base
		selection, err := modelconfig.Select(local, deps)
		if err != nil || selection.SendsDataOffDevice() != offDevice || local.IsCloud() != offDevice {
			t.Errorf("%s: off device %v, IsCloud %v, %v", base, selection.SendsDataOffDevice(), local.IsCloud(), err)
		}
	}

	// ChatGPT 订阅：要选了模型、要有会话；是否已登录在调用时才知道。
	config = modelconfig.Default()
	config.Mode = modelconfig.ModeChatGPTPlan
	if _, err := modelconfig.Select(config, deps); unavailable(t, err) != "no chatgpt model" {
		t.Errorf("%v", err)
	}
	config.ChatGPTModel = "gpt-plan"
	if _, err := modelconfig.Select(config, deps); unavailable(t, err) != "no chatgpt session" {
		t.Errorf("%v", err)
	}
	credential, _ := json.Marshal(chatgptplan.Credential{
		Subject: "u", ClientID: "oaiapp_test", AccessToken: "access-1", RefreshToken: "refresh-1",
		ExpiresAt: chatgptplan.Timestamp{Time: time.Now().Add(time.Hour)}, Scopes: []string{"chatgpt.tokens.use.direct"},
	})
	_ = store.Set(secrets.NameChatGPTCredential, credential)
	deps.ChatGPT = chatgptplan.NewSession(chatgptplan.DefaultConfiguration(), store)
	selection, err = modelconfig.Select(config, deps)
	if err != nil || selection.PrincipalName() != "chatgpt-plan:gpt-plan" || !selection.SendsDataOffDevice() || ask(selection) != "chatgpt" {
		t.Fatalf("%+v %v", selection, err)
	}
	sent = server.Requests()[3]
	if sent.Header.Get("authorization") != "Bearer access-1" || !reflect.DeepEqual(sent.JSON(t)["reasoning"], map[string]any{"effort": "low"}) {
		t.Errorf("%v %v", sent.Header, sent.JSON(t))
	}

	// Claude 订阅：不是 llm.Model，由执行器处理。
	config = modelconfig.Default()
	config.Mode, config.ClaudeCodeModel, config.ClaudeCodePath = modelconfig.ModeClaudeCode, " opus ", "~/bin/claude"
	selection, err = modelconfig.Select(config, deps)
	if err != nil || selection.Model != nil || *selection.ClaudeCode != (modelconfig.ClaudeCode{Model: "opus", Path: "~/bin/claude"}) ||
		selection.PrincipalName() != "claude-code:opus" || !selection.SendsDataOffDevice() {
		t.Errorf("%+v %v", selection, err)
	}

	// 未配置（包括旧配置里已移除的本机模型 `local`）：不可用。
	for _, text := range []string{`{}`, `{"mode":"local"}`, `{"mode":""}`} {
		var config modelconfig.Configuration
		if err := json.Unmarshal([]byte(text), &config); err != nil {
			t.Fatal(err)
		}
		if _, err := modelconfig.Select(config, deps); config.IsConfigured() || unavailable(t, err) != modelconfig.ReasonNotConfigured {
			t.Errorf("%s: %v", text, err)
		}
	}
}
