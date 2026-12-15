// Package modelconfig 是"用哪个模型"的配置，以及按配置与凭据构造 llm.Model 的工厂。
//
// 对应 Sources/AmaiCloud/ConsolidationModelConfiguration.swift（配置结构与它的容错解码、apiKeyClient），
// 以及 Sources/Amai/MemoryGenerationEngine.swift 里 MemoryGenerationEngineFactory.make 选模型的那一半。
// 配置的 JSON 与 Swift 的相同（`config.json` 的 `consolidationModel` 字段、`assistant.agent.source`）。
// API Key 与 ChatGPT 令牌不在配置里，只在凭据存储里。
//
// 这里只负责"选出模型"。下面这些是上层的事，不在这个包里：
//   - **外发闸门**：返回的是没有包闸门的模型，交给执行器或助手之前必须用 llm.NewGatedModel 包起来
//     （记忆生成用缺省选项；助手有自己的选项与图像过滤器）；
//   - 云端引擎是否已经由用户确认发送范围、存储层的授权（MemoryGenerationEngineFactory.engine / syncGrant）；
//   - Claude 订阅的执行器（见 Selection.ClaudeCode）。
package modelconfig

import (
	"encoding/json"
	"net/http"
	"net/url"
	"strings"
	"time"
	"unicode"

	"github.com/Penrose0v0/Amai/host/internal/llm"
	"github.com/Penrose0v0/Amai/host/internal/llm/anthropic"
	"github.com/Penrose0v0/Amai/host/internal/llm/chatgptplan"
	"github.com/Penrose0v0/Amai/host/internal/llm/inference"
	"github.com/Penrose0v0/Amai/host/internal/llm/openaicompat"
	"github.com/Penrose0v0/Amai/host/internal/secrets"
)

// Mode 是模型的来源。对应 ConsolidationModelConfiguration.Mode。
type Mode string

const (
	// 本机模型（默认，不联网）：经推理服务调用。
	ModeLocal Mode = "local"
	// Anthropic / OpenAI 兼容接口的 API Key（ADR-0004）。
	ModeAPIKey Mode = "apiKey"
	// ChatGPT 订阅额度，经 Sign in with ChatGPT（ADR-0005）。
	ModeChatGPTPlan Mode = "chatgptPlan"
	// Claude 订阅额度，经本机已登录的 Claude Code CLI（ADR-0005）。
	ModeClaudeCode Mode = "claudeCode"
)

// IsCloud：除了本机模型都会把内容发出本机。
func (m Mode) IsCloud() bool { return m != ModeLocal }

// Provider 是 API Key 模式下的云端 Provider。对应 CloudProvider；取值也是凭据存储里 API Key 的条目名。
type Provider string

const (
	ProviderAnthropic Provider = secrets.NameAnthropic
	ProviderOpenAI    Provider = secrets.NameOpenAI
)

// 推荐的模型（2026-11-28，用户确认的统一模型方案）。对应 ConsolidationModelConfiguration.recommended*。
const (
	RecommendedAnthropicModel        = "claude-sonnet-5-5"
	RecommendedClaudeCodeModel       = "sonnet"
	RecommendedChatGPTModel          = "gpt-6.2-sol"
	RecommendedOpenAIReasoningEffort = "low"
)

// Configuration 对应 ConsolidationModelConfiguration。用 Default 取得缺省值。
type Configuration struct {
	Mode            Mode     `json:"mode"`
	Provider        Provider `json:"provider"`
	AnthropicModel  string   `json:"anthropicModel"`
	AnthropicEffort string   `json:"anthropicEffort"`
	OpenAIModel     string   `json:"openaiModel"`
	// 空字符串表示不发送 reasoning_effort（非推理模型不接受该参数）。
	OpenAIReasoningEffort string `json:"openaiReasoningEffort"`
	OpenAIBaseURL         string `json:"openaiBaseURL"`
	// ChatGPT 订阅模型的 slug（来自模型列表）。
	ChatGPTModel string `json:"chatgptModel"`
	// ChatGPT 订阅请求的推理强度；空字符串表示不发送。
	ChatGPTReasoningEffort string `json:"chatgptReasoningEffort"`
	ClaudeCodeModel        string `json:"claudeCodeModel"`
	// Claude Code 程序路径；为空时自动查找。
	ClaudeCodePath string `json:"claudeCodePath"`
}

// Default 对应 ConsolidationModelConfiguration.default。
func Default() Configuration {
	return Configuration{
		Mode: ModeLocal, Provider: ProviderAnthropic,
		AnthropicModel: RecommendedAnthropicModel, AnthropicEffort: anthropic.DefaultEffort,
		OpenAIBaseURL:          openaicompat.DefaultBaseURL,
		ChatGPTReasoningEffort: RecommendedOpenAIReasoningEffort,
		ClaudeCodeModel:        RecommendedClaudeCodeModel,
	}
}

// UnmarshalJSON：缺字段补默认值，未知取值回退默认，避免一处写错导致整份配置失效。
// 兼容 ADR-0004 的旧值：mode 为 `cloud` 时按 apiKey。对应 ConsolidationModelConfiguration.init(from:)。
func (c *Configuration) UnmarshalJSON(data []byte) error {
	var fields map[string]json.RawMessage
	if err := json.Unmarshal(data, &fields); err != nil {
		return err
	}
	*c = Default()
	text := func(key string, into *string) {
		var value string
		if raw, ok := fields[key]; ok && json.Unmarshal(raw, &value) == nil && string(raw) != "null" {
			*into = value
		}
	}
	var mode, provider string
	hasMode, hasProvider := false, false
	if raw, ok := fields["mode"]; ok && string(raw) != "null" && json.Unmarshal(raw, &mode) == nil {
		hasMode = true
	}
	if raw, ok := fields["provider"]; ok && string(raw) != "null" && json.Unmarshal(raw, &provider) == nil {
		hasProvider = true
	}
	if hasMode {
		switch Mode(mode) {
		case ModeLocal, ModeAPIKey, ModeChatGPTPlan, ModeClaudeCode:
			c.Mode = Mode(mode)
		default:
			c.Mode = ModeLocal
			if mode == "cloud" {
				c.Mode = ModeAPIKey
			}
		}
	}
	if hasProvider && (Provider(provider) == ProviderAnthropic || Provider(provider) == ProviderOpenAI) {
		c.Provider = Provider(provider)
	}
	text("anthropicModel", &c.AnthropicModel)
	text("anthropicEffort", &c.AnthropicEffort)
	text("openaiModel", &c.OpenAIModel)
	text("openaiReasoningEffort", &c.OpenAIReasoningEffort)
	text("openaiBaseURL", &c.OpenAIBaseURL)
	text("chatgptModel", &c.ChatGPTModel)
	text("chatgptReasoningEffort", &c.ChatGPTReasoningEffort)
	text("claudeCodeModel", &c.ClaudeCodeModel)
	text("claudeCodePath", &c.ClaudeCodePath)
	return nil
}

// CharacterSet.whitespaces：空格类与制表符，不含换行。
func trim(text string) string {
	return strings.TrimFunc(text, func(r rune) bool { return r == '\t' || unicode.Is(unicode.Zs, r) })
}

// AnthropicConfig 是 API Key 模式下 Anthropic 客户端的配置。对应 apiKeyClient 的 anthropic 分支：
// 模型名去掉首尾空白；推理强度为空就不发送。Anthropic 的 base URL 没有配置项。
func (c Configuration) AnthropicConfig(apiKey string) anthropic.Config {
	return anthropic.Config{APIKey: apiKey, Model: trim(c.AnthropicModel), Effort: c.AnthropicEffort}
}

// OpenAIConfig 是 API Key 模式下 OpenAI 兼容客户端的配置。对应 apiKeyClient 的 openai 分支：
// 模型名与 base URL 去掉首尾空白；base URL 为空或读不成 URL 时用缺省值。
func (c Configuration) OpenAIConfig(apiKey string) openaicompat.Config {
	baseURL := trim(c.OpenAIBaseURL)
	if _, err := url.Parse(baseURL); err != nil || baseURL == "" {
		baseURL = openaicompat.DefaultBaseURL
	}
	return openaicompat.Config{APIKey: apiKey, Model: trim(c.OpenAIModel), ReasoningEffort: c.OpenAIReasoningEffort, BaseURL: baseURL}
}

// Dependencies 是构造模型需要的共享依赖。对应 MemoryGenerationEngineFactory.Context。
type Dependencies struct {
	// API Key 从这里读。
	Secrets secrets.Store
	// Host 里唯一的 ChatGPT 会话（见 chatgptplan.Session）。没有时 ChatGPT 订阅不可用。
	ChatGPT *chatgptplan.Session
	// 本地推理服务的客户端。没有时本机模型不可用。
	Inference *inference.Client
	// 本机模型的标签（不在 Configuration 里：它与别的本地功能共用，另存在配置的其他位置）。
	LocalModelTag string
	// 本机模型请求的优先级。记忆生成用 inference.PriorityBackground（用户在用助手时让路）；为空时是 interactive。
	LocalPriority inference.Priority
	// 云端客户端用的 HTTP 客户端与空闲超时；零值用各客户端的缺省。
	HTTPClient  *http.Client
	IdleTimeout time.Duration
}

// ClaudeCode 表示"用 Claude 订阅"。它不是 llm.Model：Claude Code 自己跑工具调用循环，由 agent 层的执行器
// 启动 CLI 子进程并把内部 MCP 端点交给它（Swift 的 ClaudeCodeExecutor）。这个包不实现它，只把配置带出去。
type ClaudeCode struct {
	// 去掉首尾空白之后的模型名（`sonnet`、`opus` 等）。
	Model string
	// 配置里的程序路径；为空时由执行器自动查找。
	Path string
}

// PrincipalName 是访问主体的名称：`claude-code:<模型>`。
func (c ClaudeCode) PrincipalName() string { return "claude-code:" + c.Model }

// Selection 是按配置选出的模型来源：两个字段里恰好有一个非 nil。
type Selection struct {
	// 经 llm.Model 调用的来源（本机模型、API Key、ChatGPT 订阅）。**还没有包外发闸门。**
	Model llm.Model
	// Claude 订阅：由执行器处理。
	ClaudeCode *ClaudeCode
}

// PrincipalName 是这个来源的访问主体名（云端引擎的确认与授权按它记录）：模型的标识，或 `claude-code:<模型>`。
func (s Selection) PrincipalName() string {
	if s.ClaudeCode != nil {
		return s.ClaudeCode.PrincipalName()
	}
	return s.Model.Identifier()
}

// SendsDataOffDevice 报告这个来源是否会把内容发出本机。
func (s Selection) SendsDataOffDevice() bool {
	if s.ClaudeCode != nil {
		return true
	}
	return s.Model.SendsDataOffDevice()
}

// Unavailable 表示按当前的配置与凭据构造不出模型。Reason 是固定的短说明，不含任何内容
// （与 MemoryGenerationEngineFactory.Resolved.unavailable 的说明相同的写法）。
type Unavailable struct{ Reason string }

func (e *Unavailable) Error() string { return "modelconfig: " + e.Reason }

// Select 按配置与凭据选出模型来源。对应 MemoryGenerationEngineFactory.make 的判断：
//
//	local        → 推理服务上的本机模型（模型是否已下载由服务在调用时判断）
//	apiKey       → 凭据存储里有 Key 时，Anthropic 或 OpenAI 兼容的客户端
//	chatgptPlan  → 选了模型时，ChatGPT 订阅的客户端（不检查是否已登录，调用时才报错——与 Swift 相同）
//	claudeCode   → 由执行器处理的标记
func Select(config Configuration, deps Dependencies) (Selection, error) {
	switch config.Mode {
	case ModeAPIKey:
		if deps.Secrets == nil {
			return Selection{}, &Unavailable{Reason: "no api key"}
		}
		key, ok := secrets.APIKey(deps.Secrets, string(config.Provider))
		if !ok {
			return Selection{}, &Unavailable{Reason: "no api key"}
		}
		if config.Provider == ProviderOpenAI {
			client := config.OpenAIConfig(key)
			client.HTTPClient, client.IdleTimeout = deps.HTTPClient, deps.IdleTimeout
			return Selection{Model: openaicompat.New(client)}, nil
		}
		client := config.AnthropicConfig(key)
		client.HTTPClient, client.IdleTimeout = deps.HTTPClient, deps.IdleTimeout
		return Selection{Model: anthropic.New(client)}, nil
	case ModeChatGPTPlan:
		if config.ChatGPTModel == "" {
			return Selection{}, &Unavailable{Reason: "no chatgpt model"}
		}
		if deps.ChatGPT == nil {
			return Selection{}, &Unavailable{Reason: "no chatgpt session"}
		}
		return Selection{Model: chatgptplan.NewClient(deps.ChatGPT, chatgptplan.ClientConfig{
			Model: config.ChatGPTModel, ReasoningEffort: config.ChatGPTReasoningEffort,
			HTTPClient: deps.HTTPClient, IdleTimeout: deps.IdleTimeout,
		})}, nil
	case ModeClaudeCode:
		return Selection{ClaudeCode: &ClaudeCode{Model: trim(config.ClaudeCodeModel), Path: config.ClaudeCodePath}}, nil
	default:
		if deps.Inference == nil {
			return Selection{}, &Unavailable{Reason: "no inference service"}
		}
		if deps.LocalModelTag == "" {
			return Selection{}, &Unavailable{Reason: "no local model"}
		}
		return Selection{Model: inference.NewModel(deps.Inference, deps.LocalModelTag, deps.LocalPriority)}, nil
	}
}

// DefaultLocalModelTag 对应 LocalInferenceBackend.defaultModelTag（助手选择里缺 localModelTag 时的取值）。
const DefaultLocalModelTag = "mlx-community/gemma-4-e4b-it-4bit"

// AssistantChoice 是助手模型的选择。对应 Swift 的 AssistantModelChoice（JSON 相同：`config.json` 的 `assistant.agent`）：
// 云端来源直接复用记忆模型的配置结构，API Key 与登录状态也与记忆模型共用；来源是本机模型时用 LocalModelTag。
type AssistantChoice struct {
	Source        Configuration `json:"source"`
	LocalModelTag string        `json:"localModelTag"`
}

// UnmarshalJSON：缺 source 时用 Default()，缺 localModelTag 时用 DefaultLocalModelTag（与 Swift 的容错解码相同）。
func (c *AssistantChoice) UnmarshalJSON(data []byte) error {
	var fields map[string]json.RawMessage
	if err := json.Unmarshal(data, &fields); err != nil {
		return err
	}
	*c = AssistantChoice{Source: Default(), LocalModelTag: DefaultLocalModelTag}
	if raw, ok := fields["source"]; ok && string(raw) != "null" {
		if err := json.Unmarshal(raw, &c.Source); err != nil {
			c.Source = Default()
		}
	}
	if raw, ok := fields["localModelTag"]; ok && string(raw) != "null" {
		var tag string
		if json.Unmarshal(raw, &tag) == nil {
			c.LocalModelTag = tag
		}
	}
	return nil
}

// ParseAssistantChoice 解析设置里的助手模型选择。为空、`null` 或解不出来时返回 false（还没有选）——
// 与 Swift 的 `agent = try? decodeIfPresent(...)` 相同。
func ParseAssistantChoice(raw json.RawMessage) (AssistantChoice, bool) {
	trimmed := strings.TrimSpace(string(raw))
	if trimmed == "" || trimmed == "null" {
		return AssistantChoice{}, false
	}
	var choice AssistantChoice
	if err := json.Unmarshal(raw, &choice); err != nil {
		return AssistantChoice{}, false
	}
	return choice, true
}
