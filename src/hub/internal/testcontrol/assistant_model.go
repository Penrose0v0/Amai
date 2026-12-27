//go:build amai_testcontrol

package testcontrol

import (
	"context"
	"iter"
	"strings"

	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
)

// EnvAssistantModel 选择 AskAssistant 的作答模型。取值 "scripted" 时不管请求的模型，用 ScriptedAssistantModel（不联网）。
const EnvAssistantModel = "AMAI_HUB_TEST_ASSISTANT_MODEL"

// ScriptedAssistantModel 是确定的假模型：把回答分成几段流式给出（ScriptedDeltas），
// 问题是最后一条用户消息的最后一行（ContextBuilder 把用户的问题放在最后）。
type ScriptedAssistantModel struct{}

// ScriptedDeltas 是对一个问题给出的各段文字（测试据此断言）。
func ScriptedDeltas(question string) []string {
	return []string{"Scripted ", "answer ", "to: " + question}
}

func (ScriptedAssistantModel) Identifier() string                   { return "test:scripted-assistant" }
func (ScriptedAssistantModel) SendsDataOffDevice() bool             { return false }
func (ScriptedAssistantModel) SupportsImages() bool                 { return false }
func (ScriptedAssistantModel) SupportsTools() bool                  { return false }
func (ScriptedAssistantModel) Prepare(context.Context, llm.Request) {}
func (ScriptedAssistantModel) Reset(context.Context)                {}

func (ScriptedAssistantModel) Stream(_ context.Context, request llm.Request) iter.Seq2[llm.Event, error] {
	return func(yield func(llm.Event, error) bool) {
		message := ""
		for i := len(request.Messages) - 1; i >= 0; i-- {
			if request.Messages[i].Role == llm.RoleUser {
				message = request.Messages[i].Text
				break
			}
		}
		lines := strings.Split(strings.TrimSpace(message), "\n")
		deltas := ScriptedDeltas(strings.TrimSpace(lines[len(lines)-1]))
		for _, delta := range deltas {
			if !yield(llm.TextDelta{Text: delta}, nil) {
				return
			}
		}
		yield(llm.Finished{Usage: llm.Usage{InputTokens: len(message), OutputTokens: len(deltas)}}, nil)
	}
}
