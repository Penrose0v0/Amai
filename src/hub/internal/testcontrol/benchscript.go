//go:build amai_testcontrol

package testcontrol

import (
	"context"
	"encoding/json"
	"regexp"

	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
	"github.com/Penrose0v0/Amai/src/hub/internal/toolloop"
)

// EnvGenerationEngine 选择测试构建里记忆生成用的引擎。取值 "scripted" 时 RunGeneration 不管请求的引擎是什么，
// 一律用 BenchScriptExecutor（不调用任何模型）；不设置时按请求的引擎（与正式构建同一套执行器）。
// amai-bench 的测试用它在两种驱动上跑同一个假引擎（Swift 一侧是同一份脚本，见 Tests/AmaiBenchmarkTests/HubModelItemsTests.swift）。
const EnvGenerationEngine = "AMAI_HUB_TEST_GENERATION_ENGINE"

// BenchScriptUsagePerRound 是脚本每一轮上报的用量（两种驱动相同）。
var BenchScriptUsagePerRound = llm.Usage{InputTokens: 1200, OutputTokens: 80}

// 任务提示词里的时间范围（memorygen.TaskPrompt：FormatToolTime(start) + " 到 " + FormatToolTime(end)）。
var benchScriptRange = regexp.MustCompile(`(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}) 到 (\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})`)

// 概览里可以引用的内容块。
var benchScriptBlock = regexp.MustCompile(`b:\d+`)

// NewBenchScriptExecutor 是评测用的假引擎：按固定的脚本发出工具调用，走真实的宿主（校验、预算、访问主体、运行记录都是真的）。
// 主体与 Claude Code 相同（claude-code，云端，不支持图像结果），所以授权与可见范围也与 `--engine claude` 相同。
//
// 脚本（与 Swift 一侧的 BenchScript 逐字相同）：
//
//	第 0 轮：读这次运行的时间范围的概览（get_perception_overview，范围取自任务提示词）。
//	第 1 轮：概览里有 b:数字 时，检索一次，再以第一个 b:数字 为证据写一条活动与一条工作记忆；没有时结束。
//	之后：结束。
func NewBenchScriptExecutor() toolloop.Executor {
	return benchScriptExecutor{}
}

type benchScriptExecutor struct{}

func benchScriptConfig() toolloop.ScriptedConfig {
	return toolloop.ScriptedConfig{
		PrincipalName: claudeCodePrincipal, SendsDataOffDevice: true, SupportsImageToolResults: false, UsagePerRound: BenchScriptUsagePerRound,
	}
}

func (benchScriptExecutor) inner(script toolloop.Script) *toolloop.ScriptedExecutor {
	return toolloop.NewScriptedExecutor(benchScriptConfig(), script)
}

func (e benchScriptExecutor) Identifier() string      { return e.inner(nil).Identifier() }
func (e benchScriptExecutor) ModelIdentifier() string { return e.inner(nil).ModelIdentifier() }
func (e benchScriptExecutor) PrincipalName() string   { return e.inner(nil).PrincipalName() }
func (e benchScriptExecutor) Capabilities() toolloop.Capabilities {
	return e.inner(nil).Capabilities()
}

func (e benchScriptExecutor) Run(ctx context.Context, request toolloop.RunRequest, onEvent toolloop.EventHandler) toolloop.Result {
	return e.inner(BenchScript(request.Task)).Run(ctx, request, onEvent)
}

func jsonArguments(value map[string]any) string {
	raw, err := json.Marshal(value)
	if err != nil {
		return "{}"
	}
	return string(raw)
}

// BenchScript 是给定任务提示词的脚本。
func BenchScript(task string) toolloop.Script {
	match := benchScriptRange.FindStringSubmatch(task)
	return func(_ context.Context, round int, previous []toolloop.Invocation) toolloop.Action {
		switch round {
		case 0:
			if match == nil {
				return toolloop.FinishWith("任务里没有时间范围")
			}
			return toolloop.Calls(toolloop.Call("get_perception_overview", jsonArguments(map[string]any{"from": match[1], "to": match[2]})))
		case 1:
			text := ""
			if len(previous) > 0 {
				text = previous[0].Text
			}
			ref := benchScriptBlock.FindString(text)
			if ref == "" {
				return toolloop.FinishWith("概览里没有可以引用的内容")
			}
			return toolloop.Calls(
				toolloop.Call("search_observations", jsonArguments(map[string]any{"keywords": "Orion"})),
				toolloop.Call("upsert_activity", jsonArguments(map[string]any{
					"start": match[1], "end": match[2], "title": "脚本化的活动", "summary": "脚本化的记忆生成写下的活动",
					"privacy_level": 1, "evidence": []string{ref},
				})),
				toolloop.Call("create_memory", jsonArguments(map[string]any{
					"category": "work", "section": "脚本", "text": "脚本化的记忆生成写下的一条记忆", "privacy_level": 1, "evidence": []string{ref},
				})),
			)
		default:
			return toolloop.FinishWith("完成")
		}
	}
}
