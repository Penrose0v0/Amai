package memorygen

import "github.com/Penrose0v0/Amai/src/hub/internal/toolloop"

// IncompleteReason 是一次"模型自己正常结束"的运行没有做完的原因；空表示做完了。
// 对应 GenerationCompletion.Reason（MemoryGenerationTask.swift:25-30）。
type IncompleteReason string

const (
	// 没有成功读过任何输入。
	IncompleteInputNotRead IncompleteReason = "input_not_read"
	// 最后一次写入尝试没写成，模型没有改对就结束了。
	IncompleteUnresolvedWrite IncompleteReason = "unresolved_write"
)

// Completion 是模型自己"正常结束"的一次运行有没有真的把任务做完。零值表示做完了。
// 对应 GenerationCompletion（MemoryGenerationTask.swift:8-74）。
//
// 只用**这次运行实际做过什么**来判断，不读模型最后说的话：
//   - 没有成功读过这次运行的输入：没法完成任务。
//   - 最后一次写入尝试是**没写成的**（参数不合 schema、证据引用写错或没给、时间写错……）：模型想写而没写成就结束了。
//
// 其余情况算完成，包括一次写入都没有，以及写入因为"这条不该写"（重复、受保护、规则不允许）而被拒绝。
type Completion struct {
	Reason IncompleteReason
}

// IsComplete 报告任务是否做完。
func (c Completion) IsComplete() bool { return c.Reason == "" }

// unformedWriteReasons 是"没写成"的拒绝原因：调用本身没有形成一次合格的写入（MemoryGenerationTask.swift:35-39）。
var unformedWriteReasons = map[string]bool{
	"invalid_arguments": true, "invalid_evidence_ref": true, "missing_evidence": true, "evidence_not_found": true,
	"invalid_time": true, "invalid_time_range": true, "invalid_privacy_level": true,
	"unknown_category": true, "unknown_section": true, "unknown_activity_category": true, "invalid_text": true, "empty_text": true,
}

// inputTools 是各种运行的"输入"由哪些读取工具给出（MemoryGenerationTask.swift:42-49）。
func inputTools(mode Mode) map[string]bool {
	switch mode {
	case ModeDayClose:
		return map[string]bool{
			"get_perception_overview": true, "search_observations": true, "get_observation": true,
			"search_activities": true, "get_activity": true,
		}
	case ModePeople:
		return map[string]bool{
			"search_memories": true, "get_memory": true, "get_memory_evidence": true, "search_person": true, "get_person": true,
		}
	default:
		return map[string]bool{"get_perception_overview": true, "search_observations": true, "get_observation": true}
	}
}

// assessCompletion 按这次运行逐步的工具调用来判断。只在执行器报告 completed 时有意义。
// readTools 是工具目录里读取类工具的名字；其余的调用——写入类工具，以及目录里没有的名字——都按写入尝试算。
// 对应 GenerationCompletion.assess（MemoryGenerationTask.swift:55-73）。
func assessCompletion(steps []toolloop.StepTrace, mode Mode, readTools map[string]bool) Completion {
	inputs := inputTools(mode)
	readInput := false
	var last *toolloop.StepToolCall
	for i := range steps {
		for j := range steps[i].ToolCalls {
			call := &steps[i].ToolCalls[j]
			if inputs[call.Tool] && call.Outcome == toolloop.OutcomeOK {
				readInput = true
			}
			if !readTools[call.Tool] {
				last = call
			}
		}
	}
	if !readInput {
		return Completion{Reason: IncompleteInputNotRead}
	}
	if last != nil && last.Outcome != toolloop.OutcomeOK {
		switch last.Outcome {
		case toolloop.OutcomeInvalidArguments, toolloop.OutcomeUnknownTool:
			return Completion{Reason: IncompleteUnresolvedWrite}
		case toolloop.OutcomeToolError:
			if last.RejectReason != "" && unformedWriteReasons[last.RejectReason] {
				return Completion{Reason: IncompleteUnresolvedWrite}
			}
		default:
			// 超时、被拒绝执行、被取消：运行本身不会以 completed 结束，这里不另作判断。
		}
	}
	return Completion{}
}

// Outcome 是一次记忆生成运行的结果。对应 MemoryGenerationOutcome（MemoryGenerationTask.swift:77-107）。
type Outcome struct {
	// agent_run.id：运行记录、审计记录与这次运行写入的数据（origin = agent:<id>）都按它关联。
	RunID string
	Run   Run
	// 执行器给出的结果（状态、步数、用量、工具调用统计）。
	Result toolloop.Result
	// 被接受 / 被拒绝的写入次数（进入了 Writer 校验的那些）。
	WritesAccepted int
	WritesRejected int
	// 执行器报告 completed 时，这次运行是否真的做完了。其他状态下是零值（完成），不参与判断。
	Completion Completion
	// 运行因模型调用失败而结束时：失败的类别（固定的短代码），以及它是瞬时失败（重试用尽）还是不可重试的失败。
	// 不是因此结束、或不知道（脚本、Claude Code）时 Transient 为 nil。对应 AgentRunRecord.modelFailureCategory /
	// modelFailureTransient（AgentRunRecord.swift:83-86）。
	ModelFailureCategory  string
	ModelFailureTransient *bool
}

// IsComplete 报告这次运行算不算做完：模型自己正常结束，并且不是"没读输入"或"没写成就停了"。
func (o Outcome) IsComplete() bool {
	return o.Result.Status() == toolloop.StatusCompleted && o.Completion.IsComplete()
}

// StatusLabel 是给日志与界面的状态名：执行器的状态；正常结束但没做完时是 `incomplete`。
func (o Outcome) StatusLabel() string {
	if o.Result.Status() == toolloop.StatusCompleted && !o.Completion.IsComplete() {
		return "incomplete"
	}
	return string(o.Result.Status())
}

// AdvancesCursor：只有做完了才可以把对应的游标推进到 Run.End。
//
// 其他情况（超限、超时、取消、失败、没做完）下游标不动，下次会得到同一段时间。这次已经写入的活动与记忆**保留**——
// 重跑时与已有活动是同一件事的新活动被拒绝，文字相同的记忆并入已有的那条，近似相同的被拒绝。
func (o Outcome) AdvancesCursor() bool { return o.IsComplete() }
