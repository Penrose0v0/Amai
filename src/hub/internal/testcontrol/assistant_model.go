//go:build amai_testcontrol

package testcontrol

import (
	"context"
	"iter"
	"strings"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// EnvAssistantModel 选择测试构建里助手用的模型。取值 "scripted" 时助手不按设置选模型，改用 ScriptedAssistantModel
// （不联网、不调用推理服务）；不设置时与正式构建相同。Swift 一侧经 AssistantService 的端到端测试用它。
const EnvAssistantModel = "AMAI_HOST_TEST_ASSISTANT_MODEL"

// HoldMarker：用户消息里含有它时，模型给出第一段文字后一直等到调用被取消（测试"回答到一半时取消"）。
const HoldMarker = "[hold]"

// assistantModelFromEnv 给出环境变量选中的助手模型；没有选时为 nil。
func assistantModelFromEnv(getenv func(string) string) func(store.HostSettings) (llm.Model, error) {
	if getenv(EnvAssistantModel) != "scripted" {
		return nil
	}
	model := ScriptedAssistantModel{}
	return func(store.HostSettings) (llm.Model, error) { return model, nil }
}

// ScriptedAssistantModel 是确定的假模型：把回答分成三段流式给出——"Scripted "、"answer "、"to: <问题>"，
// 问题是最后一条用户消息的最后一行（ContextBuilder 把用户的问题放在最后）。每段之间等 20 毫秒，让流式可以被观察到。
// 消息里有 HoldMarker 时只给出第一段，然后等到 ctx 被取消。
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

func (ScriptedAssistantModel) Stream(ctx context.Context, request llm.Request) iter.Seq2[llm.Event, error] {
	return func(yield func(llm.Event, error) bool) {
		message := ""
		for i := len(request.Messages) - 1; i >= 0; i-- {
			if request.Messages[i].Role == llm.RoleUser {
				message = request.Messages[i].Text
				break
			}
		}
		lines := strings.Split(strings.TrimSpace(message), "\n")
		question := strings.TrimSpace(lines[len(lines)-1])
		deltas := ScriptedDeltas(question)
		hold := strings.Contains(message, HoldMarker)
		for i, delta := range deltas {
			if i > 0 {
				select {
				case <-ctx.Done():
					yield(nil, ctx.Err())
					return
				case <-time.After(20 * time.Millisecond):
				}
			}
			if !yield(llm.TextDelta{Text: delta}, nil) {
				return
			}
			if hold {
				<-ctx.Done()
				yield(nil, ctx.Err())
				return
			}
		}
		yield(llm.Finished{Usage: llm.Usage{InputTokens: len(message), OutputTokens: len(deltas)}}, nil)
	}
}
