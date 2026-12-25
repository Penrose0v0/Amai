package privacy

import (
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/claudecode"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
)

// 按需分类用哪个分类器（ADR-0015 第三次调整）：记忆模型——记忆整理 / 记忆生成共用的那一个，没有独立的分类模型配置。
// 对应 Sources/AmaiPrivacy/MemoryEngineClassifier.swift 的 MemoryEngineClassifierFactory。
//
//	记忆模型                    分类器                                       访问主体（须与记忆生成引擎一致）
//	Claude 订阅（Claude Code）  `claude -p`（一次性调用），按顺序输出          云端引擎 `claude-code:<模型>`
//	API Key / 外部模型服务      该模型，按顺序输出                            云端引擎 <模型标识>；服务在本机（回环地址）时本机，不需要授权
//	ChatGPT 订阅                同上                                         云端引擎 `chatgpt-plan:<模型>`
//	未配置                      没有分类器
//
// 内置的本机模型（MLX）已移除（docs/project-structure-plan.md §5），它原来就没有合格的本地分类器（E11）。
//
// 是否已授权由 Service 在每次分类前向存储层核对，这里只负责构造。

// EngineMode 是记忆模型的来源。取值与 Swift 的 ConsolidationModelConfiguration.Mode 相同。
type EngineMode string

const (
	// 未配置（缺省）。
	EngineUnconfigured EngineMode = ""
	// Anthropic / OpenAI API Key。
	EngineAPIKey EngineMode = "apiKey"
	// ChatGPT 订阅额度。
	EngineChatGPTPlan EngineMode = "chatgptPlan"
	// Claude 订阅额度，经本机已登录的 Claude Code CLI。
	EngineClaudeCode EngineMode = "claudeCode"
)

// EngineConfiguration 是记忆模型配置里与选择分类器有关的部分。对应 ConsolidationModelConfiguration。
type EngineConfiguration struct {
	Mode EngineMode
	// `claude --model` 的取值；只在 EngineClaudeCode 时使用。
	ClaudeCodeModel string
	// Claude Code 程序路径；为空时自动查找。
	ClaudeCodePath string
	// ChatGPT 订阅模型的 slug；只在 EngineChatGPTPlan 时使用。
	ChatGPTModel string
}

// FactoryContext 是构造分类器时由上层提供的东西。API Key 与 ChatGPT 订阅的模型客户端在别的包里
// （llm 的各个 Provider 子包与凭据存储），这里只接收构造好的模型，不依赖它们。
type FactoryContext struct {
	// 用当前配置与钥匙串里的 API Key 构造云端模型；没有 Key 时返回 nil。nil 等同于没有 Key。
	APIKeyModel func() llm.Model
	// 用当前的 ChatGPT 会话构造模型；这里没有会话时返回 nil。nil 等同于没有会话。
	//
	// Swift 里 ChatGPT 订阅只在应用进程里可用（令牌刷新是轮换的，旁路进程刷新会让应用的令牌失效）。
	// Hub 是唯一持有会话的进程，这条限制变成"持有会话的一方才提供这个函数"。
	ChatGPTModel func() llm.Model
	// 用户的主目录（查找 claude 用）；为空时取当前用户的。
	Home string
	// Claude Code 子进程的工作目录的上级；为空时用系统临时目录。
	TemporaryDirectory string
	// WrapModel 包住构造好的模型（外发闸门之内）；nil 时不包。只有测试构建设置它，用来数实际的模型调用次数。
	WrapModel func(llm.Model) llm.Model
}

// 没有可用分类器时的原因，写进事件记录（与 Swift 的字符串相同）。
const (
	ReasonNotConfigured      = "not configured"
	ReasonClaudeNotFound     = "claude not found"
	ReasonNoAPIKey           = "no api key"
	ReasonChatGPTUnavailable = "chatgpt not available here"
)

// classifierProcessTimeout 是分类用的 Claude Code 子进程的时限（Service 的单批时限 60 秒会先到）。
const classifierProcessTimeout = 120 * time.Second

// MakeClassifier 按记忆模型配置给出分类器。对应 MemoryEngineClassifierFactory.make。
func MakeClassifier(configuration EngineConfiguration, context FactoryContext) Availability {
	var model llm.Model
	switch configuration.Mode {
	case EngineClaudeCode:
		executable, ok := claudecode.Locate(configuration.ClaudeCodePath, context.Home)
		if !ok {
			return Unavailable(ReasonClaudeNotFound)
		}
		temporary := context.TemporaryDirectory
		if temporary == "" {
			temporary = os.TempDir()
		}
		directory := filepath.Join(temporary, "amai-privacy-classifier")
		_ = os.MkdirAll(directory, 0o700)
		client := claudecode.NewClaudeCodeClient(executable, strings.Trim(configuration.ClaudeCodeModel, " \t"), directory)
		client.Timeout = classifierProcessTimeout
		// 按顺序输出不用 --json-schema：E11 里 Opus 不约束输出时格式错误 2/62，约束与否差别不大。
		model = &claudecode.OneShotModel{Client: client}
	case EngineAPIKey:
		if context.APIKeyModel != nil {
			model = context.APIKeyModel()
		}
		if model == nil {
			return Unavailable(ReasonNoAPIKey)
		}
	case EngineChatGPTPlan:
		if context.ChatGPTModel != nil && configuration.ChatGPTModel != "" {
			model = context.ChatGPTModel()
		}
		if model == nil {
			return Unavailable(ReasonChatGPTUnavailable)
		}
	default:
		// 未配置（以及认不出来的取值，含已移除的 `local`）。
		return Unavailable(ReasonNotConfigured)
	}
	if context.WrapModel != nil {
		model = context.WrapModel(model)
	}
	// 外发闸门：存进数据库的内容已经脱敏，这里再做一次凭据替换（ADR-0015）；本机服务的请求原样通过。
	gated := llm.NewGatedModel(model)
	principal := ""
	if gated.SendsDataOffDevice() {
		principal = gated.Identifier()
	}
	return Available(NewOrderedClassifier(gated, ModeDirect), principal).WithTopics(NewTopicClassifier(gated))
}
