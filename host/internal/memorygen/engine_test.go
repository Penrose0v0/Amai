package memorygen

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"testing"

	"github.com/Penrose0v0/Amai/host/internal/agent"
	"github.com/Penrose0v0/Amai/host/internal/agentmcp"
	"github.com/Penrose0v0/Amai/host/internal/llm"
	"github.com/Penrose0v0/Amai/host/internal/llm/inference"
	"github.com/Penrose0v0/Amai/host/internal/llm/llmtest"
	"github.com/Penrose0v0/Amai/host/internal/llm/modelconfig"
	"github.com/Penrose0v0/Amai/host/internal/secrets"
)

// 引擎工厂与"云端引擎只有确认过才运行"。对应 Sources/Amai/MemoryGenerationEngine.swift（Swift 没有单独的测试）。
// 不构造任何会真的发出请求的调用：只看选出的执行器与主体。

func TestEngine_cloudEnginesRunOnlyWhenConfirmed(t *testing.T) {
	local := sgScripted(func(context.Context, int, []agent.Invocation) agent.Action { return agent.FinishWith("") })
	cloudConfig := sgExecutorConfig()
	cloudConfig.PrincipalName = "anthropic:claude-sonnet-5-5"
	cloudConfig.SendsDataOffDevice = true
	cloud := agent.NewScriptedExecutor(cloudConfig, func(context.Context, int, []agent.Invocation) agent.Action { return agent.FinishWith("") })

	// 本机引擎不需要确认。
	if engine := AgentEngine(local).Confirmed(""); engine.IsFallback() {
		t.Fatalf("a local engine needs confirmation")
	}
	for _, confirmed := range []string{"", "anthropic:other"} {
		engine := AgentEngine(cloud).Confirmed(confirmed)
		if !engine.IsFallback() || engine.Reason != CloudEngineNotConfirmedReason {
			t.Fatalf("confirmed %q: engine = %+v", confirmed, engine)
		}
	}
	if engine := AgentEngine(cloud).Confirmed("anthropic:claude-sonnet-5-5"); engine.IsFallback() {
		t.Fatalf("a confirmed cloud engine fell back")
	}
	if engine := ConfirmedEngine(nil, "no api key", "x"); !engine.IsFallback() || engine.Reason != "no api key" {
		t.Fatalf("engine = %+v", engine)
	}
	if engine := FallbackEngine("disabled").Confirmed("x"); engine.Reason != "disabled" {
		t.Fatalf("engine = %+v", engine)
	}
}

func TestEngine_factoryPicksTheExecutorForEachSource(t *testing.T) {
	keys := secrets.NewMemory()
	client := inference.NewClient(inference.UnixSocket(filepath.Join(t.TempDir(), "inference.sock")), "token")
	factory := EngineFactory{
		Models: modelconfig.Dependencies{Secrets: keys, Inference: client, LocalModelTag: "gemma-4"},
		Home:   t.TempDir(),
	}
	config := modelconfig.Default()

	// 本机模型：原生循环，经推理服务、本机主体，不需要确认。
	config.Mode = modelconfig.ModeLocal
	engine := factory.Engine(wtCtx, config, "")
	if engine.IsFallback() || engine.Executor.Identifier() != "native-loop" || engine.Executor.Capabilities().SendsDataOffDevice || engine.ModelFailures == nil {
		t.Fatalf("local engine = %+v", engine)
	}
	// 推理服务说模型没装：兜底。
	notInstalled := factory
	notInstalled.LocalModelInstalled = func(context.Context, string) (bool, error) { return false, nil }
	if engine := notInstalled.Engine(wtCtx, config, ""); engine.Reason != "local model not installed" {
		t.Fatalf("engine = %+v", engine)
	}
	unknown := factory
	unknown.LocalModelInstalled = func(context.Context, string) (bool, error) { return false, errors.New("down") }
	if engine := unknown.Engine(wtCtx, config, ""); engine.IsFallback() {
		t.Fatalf("an unreachable inference service blocked the engine")
	}
	if engine := (EngineFactory{}).Engine(wtCtx, config, ""); engine.Reason != "no inference service" {
		t.Fatalf("engine = %+v", engine)
	}

	// API Key：没有 Key 时兜底；有 Key 时是外发的原生循环，没有确认就不运行。
	config.Mode = modelconfig.ModeAPIKey
	config.Provider = modelconfig.ProviderAnthropic
	if engine := factory.Engine(wtCtx, config, ""); engine.Reason != "no api key" {
		t.Fatalf("engine = %+v", engine)
	}
	if err := keys.Set(string(modelconfig.ProviderAnthropic), []byte("sk-test")); err != nil {
		t.Fatal(err)
	}
	name, offDevice, ok := factory.Principal(wtCtx, config)
	if !ok || !offDevice || name == "" {
		t.Fatalf("principal = %q %v %v", name, offDevice, ok)
	}
	if engine := factory.Engine(wtCtx, config, ""); engine.Reason != CloudEngineNotConfirmedReason {
		t.Fatalf("engine = %+v", engine)
	}
	engine = factory.Engine(wtCtx, config, name)
	if engine.IsFallback() || engine.Executor.Identifier() != "native-loop" || engine.Executor.PrincipalName() != name {
		t.Fatalf("engine = %+v", engine)
	}

	// ChatGPT 订阅：没有选模型时兜底。
	config.Mode = modelconfig.ModeChatGPTPlan
	config.ChatGPTModel = ""
	if engine := factory.Engine(wtCtx, config, ""); engine.Reason != "no chatgpt model" {
		t.Fatalf("engine = %+v", engine)
	}

	// Claude 订阅：找不到 `claude` 时兜底；找到时是 Claude Code 执行器，主体 claude-code:<模型>，要确认。
	config.Mode = modelconfig.ModeClaudeCode
	config.ClaudeCodeModel = " sonnet "
	config.ClaudeCodePath = filepath.Join(t.TempDir(), "missing-claude")
	if engine := factory.Engine(wtCtx, config, ""); engine.Reason != "claude not found" {
		t.Fatalf("engine = %+v", engine)
	}
	executable := filepath.Join(t.TempDir(), "claude")
	if err := os.WriteFile(executable, []byte("#!/bin/sh\nexit 1\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	config.ClaudeCodePath = executable
	if engine := factory.Engine(wtCtx, config, ""); engine.Reason != CloudEngineNotConfirmedReason {
		t.Fatalf("engine = %+v", engine)
	}
	engine = factory.Engine(wtCtx, config, "claude-code:sonnet")
	claude, isClaude := engine.Executor.(*agentmcp.ClaudeCodeExecutor)
	if !isClaude || claude.Executable != executable || claude.Model != "sonnet" || claude.PrincipalName() != "claude-code:sonnet" {
		t.Fatalf("engine = %+v", engine)
	}
}

// ModelFailureRecorder 只认让运行结束的那一次失败。
func TestEngine_modelFailureOfMatchesTheRecordedError(t *testing.T) {
	recorder := &ModelFailureRecorder{}
	recorder.note(&llm.CallError{Kind: llm.KindRateLimited, StatusCode: 429})
	failed := agent.Record{Status: agent.StatusFailed, Failure: agent.FailureModelError, ErrorType: "CallError"}
	if category, transient := modelFailureOf(failed, recorder); category != "rate_limited" || transient == nil || !*transient {
		t.Fatalf("got %q %v", category, transient)
	}
	// 运行因为别的错误结束：不拿之前那次失败充数。
	other := failed
	other.ErrorType = "SomethingElse"
	if _, transient := modelFailureOf(other, recorder); transient != nil {
		t.Fatalf("a stale failure was used")
	}
	if category, transient := modelFailureOf(agent.Record{Status: agent.StatusFailed, Failure: agent.FailureModelTimeout}, nil); category != "timeout" || !*transient {
		t.Fatalf("timeout = %q %v", category, transient)
	}
	if category, transient := modelFailureOf(agent.Record{Status: agent.StatusFailed, Failure: agent.FailureModelError, ErrorType: "IncompleteStream"}, nil); category != "incomplete_stream" || !*transient {
		t.Fatalf("incomplete stream = %q %v", category, transient)
	}
	if _, transient := modelFailureOf(agent.Record{Status: agent.StatusFailed, Failure: agent.FailureInvalidToolCalls}, recorder); transient != nil {
		t.Fatalf("not a model failure")
	}
	// 取消不是模型给出的失败。
	recorder.reset()
	recorder.note(context.Canceled)
	if _, _, _, ok := recorder.Last(); ok {
		t.Fatalf("a cancellation was recorded")
	}
	// 引擎里的模型经过外发闸门之后仍然原样报告标识与能力。
	model := llmtest.New(llmtest.Turns(), llmtest.WithIdentifier("cloud:x"), llmtest.OffDevice())
	engine := NativeLoopEngine(model, "", agent.DefaultNativeLoopConfig())
	if engine.Executor.ModelIdentifier() != "cloud:x" || engine.Executor.PrincipalName() != "cloud:x" || !engine.Executor.Capabilities().SendsDataOffDevice {
		t.Fatalf("engine = %+v", engine)
	}
}
