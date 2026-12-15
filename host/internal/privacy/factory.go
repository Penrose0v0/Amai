package privacy

import (
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/Penrose0v0/Amai/host/internal/agentmcp"
	"github.com/Penrose0v0/Amai/host/internal/llm"
)

// 按需分类用哪个分类器（ADR-0015 第三次调整）：记忆模型——记忆整理 / 记忆生成共用的那一个，没有独立的分类模型配置。
// 对应 Sources/AmaiPrivacy/MemoryEngineClassifier.swift 的 MemoryEngineClassifierFactory。
//
//	记忆模型                    分类器                                       访问主体（须与记忆生成引擎一致）
//	Claude 订阅（Claude Code）  `claude -p`（一次性调用），按顺序输出          云端引擎 `claude-code:<模型>`
//	API Key                     该云端模型，按顺序输出                        云端引擎 <模型标识>
//	ChatGPT 订阅                同上                                         云端引擎 `chatgpt-plan:<模型>`
//	本机模型                    只有接入了合格的本地分类器时才可用            本机，不需要授权
//	                            （E11：目前没有合格的，所以本机模式不自动分类）
//
// 是否已授权由 Service 在每次分类前向存储层核对，这里只负责构造。

// EngineMode 是记忆模型的来源。取值与 Swift 的 ConsolidationModelConfiguration.Mode 相同。
type EngineMode string

const (
	// 本机模型（默认，不联网）。
	EngineLocal EngineMode = "local"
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
	// 合格的本地分类器（将来）。nil、或返回 nil，表示本机模式下没有可用的分类器。
	LocalClassifier func() Classifier
	// 用当前配置与钥匙串里的 API Key 构造云端模型；没有 Key 时返回 nil。nil 等同于没有 Key。
	APIKeyModel func() llm.Model
	// 用当前的 ChatGPT 会话构造模型；这里没有会话时返回 nil。nil 等同于没有会话。
	//
	// Swift 里 ChatGPT 订阅只在应用进程里可用（令牌刷新是轮换的，旁路进程刷新会让应用的令牌失效）。
	// Host 是唯一持有会话的进程，这条限制变成"持有会话的一方才提供这个函数"。
	ChatGPTModel func() llm.Model
	// 用户的主目录（查找 claude 用）；为空时取当前用户的。
	Home string
	// Claude Code 子进程的工作目录的上级；为空时用系统临时目录。
	TemporaryDirectory string
}

// 没有可用分类器时的原因，写进事件记录（与 Swift 的字符串相同）。
const (
	ReasonNoLocalClassifier  = "no qualified local classifier"
	ReasonClaudeNotFound     = "claude not found"
	ReasonNoAPIKey           = "no api key"
	ReasonChatGPTUnavailable = "chatgpt not available here"
)

// classifierProcessTimeout 是分类用的 Claude Code 子进程的时限（Service 的单批时限 60 秒会先到）。
const classifierProcessTimeout = 120 * time.Second

// MakeClassifier 按记忆模型配置给出分类器。对应 MemoryEngineClassifierFactory.make。
func MakeClassifier(configuration EngineConfiguration, context FactoryContext) Availability {
	var cloud llm.Model
	switch configuration.Mode {
	case EngineClaudeCode:
		executable, ok := agentmcp.Locate(configuration.ClaudeCodePath, context.Home)
		if !ok {
			return Unavailable(ReasonClaudeNotFound)
		}
		temporary := context.TemporaryDirectory
		if temporary == "" {
			temporary = os.TempDir()
		}
		directory := filepath.Join(temporary, "amai-privacy-classifier")
		_ = os.MkdirAll(directory, 0o700)
		client := agentmcp.NewClaudeCodeClient(executable, strings.Trim(configuration.ClaudeCodeModel, " \t"), directory)
		client.Timeout = classifierProcessTimeout
		// 按顺序输出不用 --json-schema：E11 里 Opus 不约束输出时格式错误 2/62，约束与否差别不大。
		cloud = &agentmcp.OneShotModel{Client: client}
	case EngineAPIKey:
		if context.APIKeyModel != nil {
			cloud = context.APIKeyModel()
		}
		if cloud == nil {
			return Unavailable(ReasonNoAPIKey)
		}
	case EngineChatGPTPlan:
		if context.ChatGPTModel != nil && configuration.ChatGPTModel != "" {
			cloud = context.ChatGPTModel()
		}
		if cloud == nil {
			return Unavailable(ReasonChatGPTUnavailable)
		}
	default:
		// 本机模式（以及认不出来的取值，Swift 解码时也归为本机）。
		if context.LocalClassifier != nil {
			if classifier := context.LocalClassifier(); classifier != nil {
				return Available(classifier, "")
			}
		}
		return Unavailable(ReasonNoLocalClassifier)
	}
	// 外发闸门：存进数据库的内容已经脱敏，这里再做一次凭据替换（ADR-0015）。
	gated := llm.NewGatedModel(cloud)
	return Available(NewOrderedClassifier(gated, ModeDirect), gated.Identifier())
}
