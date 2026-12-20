package toolloop

import (
	"context"
	"strconv"

	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
)

// ScriptedCall 是脚本里的一次工具调用。
type ScriptedCall struct {
	Name          string
	ArgumentsJSON string
}

// Call 是参数为 argumentsJSON 的一次调用；不给参数时是 `{}`。
func Call(name string, argumentsJSON ...string) ScriptedCall {
	call := ScriptedCall{Name: name, ArgumentsJSON: "{}"}
	if len(argumentsJSON) > 0 {
		call.ArgumentsJSON = argumentsJSON[0]
	}
	return call
}

// Action 是脚本在一轮里做的事：发出一批工具调用，或者结束。
type Action struct {
	finish  bool
	summary string
	calls   []ScriptedCall
}

// Calls：这一轮发出这些工具调用（按顺序执行）。
func Calls(calls ...ScriptedCall) Action { return Action{calls: calls} }

// FinishWith：结束，并给出最后的说明。
func FinishWith(summary string) Action { return Action{finish: true, summary: summary} }

// Script 决定每一轮做什么。round 从 0 起；previous 是上一轮各工具调用的结果（模型会看到的样子）。
type Script func(ctx context.Context, round int, previous []Invocation) Action

// ScriptedConfig 配置 ScriptedExecutor。用 DefaultScriptedConfig 取得默认值，再按需改字段。
type ScriptedConfig struct {
	PrincipalName string
	// 模拟云端执行器（访问主体变为云端引擎），用来测试存储层在各类主体下的可见范围。
	SendsDataOffDevice       bool
	SupportsImageToolResults bool
	// 每一轮向宿主上报的用量，用来测试 token 预算。
	UsagePerRound llm.Usage
}

// DefaultScriptedConfig：主体名 "scripted"，在本机，支持图像结果，不上报用量。
func DefaultScriptedConfig() ScriptedConfig {
	return ScriptedConfig{PrincipalName: "scripted", SupportsImageToolResults: true}
}

// ScriptedExecutor 是按脚本发出工具调用的假执行器：不需要任何模型，用于管线测试
// （脚本化的一天 → 存储 → 用它写活动与记忆）。对应 Sources/AmaiAgent/ScriptedExecutor.swift。
//
// 它和真正的执行器走同一个 RunHost，所以参数校验、预算、访问主体、结果封装与运行记录都是真的；
// 假的只有"决定下一步做什么"这一环。
type ScriptedExecutor struct {
	config ScriptedConfig
	script Script
}

// NewScriptedExecutor 用一个脚本函数创建执行器。
func NewScriptedExecutor(config ScriptedConfig, script Script) *ScriptedExecutor {
	return &ScriptedExecutor{config: config, script: script}
}

// NewScriptedExecutorWithActions 用固定的脚本创建执行器：每一轮取一项，用完之后以空说明结束。
func NewScriptedExecutorWithActions(config ScriptedConfig, actions ...Action) *ScriptedExecutor {
	return NewScriptedExecutor(config, func(_ context.Context, round int, _ []Invocation) Action {
		if round < len(actions) {
			return actions[round]
		}
		return FinishWith("")
	})
}

func (e *ScriptedExecutor) Identifier() string      { return "scripted" }
func (e *ScriptedExecutor) ModelIdentifier() string { return "scripted" }
func (e *ScriptedExecutor) PrincipalName() string   { return e.config.PrincipalName }

func (e *ScriptedExecutor) Capabilities() Capabilities {
	return Capabilities{
		SupportsImageToolResults: e.config.SupportsImageToolResults,
		RunsOnDevice:             !e.config.SendsDataOffDevice,
		SendsDataOffDevice:       e.config.SendsDataOffDevice,
	}
}

// Run 实现 Executor。
func (e *ScriptedExecutor) Run(ctx context.Context, request RunRequest, onEvent EventHandler) Result {
	host := NewRunHost(request, e, onEvent)
	stopWatching := context.AfterFunc(ctx, host.Cancel)
	defer stopWatching()

	var previous []Invocation
	for round := 0; ; round++ {
		if stop := host.BeginStep(ctx); stop != nil {
			return host.Finish(*stop, "", "")
		}
		action := e.script(ctx, round, previous)
		host.RecordUsage(e.config.UsagePerRound)
		if action.finish {
			return host.Finish(Stop{Status: StatusCompleted}, "", action.summary)
		}
		previous = nil
		for index, call := range action.calls {
			invocation := host.Invoke(ctx, "scripted_"+strconv.Itoa(round)+"_"+strconv.Itoa(index), call.Name, call.ArgumentsJSON)
			previous = append(previous, invocation)
			if invocation.Stop != nil {
				return host.Finish(*invocation.Stop, "", "")
			}
		}
	}
}
