package assistantrpc

import (
	"strings"
	"testing"

	"connectrpc.com/connect"

	amaiv1 "github.com/Penrose0v0/Amai/src/hub/gen/amai/v1"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm/llmtest"
)

// 重新生成：撤回最后一条回答、再问同一个问题；问题可以为空；回答带对话记录里的标识，可以按它删除。
func TestRegenerateAndMessageID(t *testing.T) {
	f := newFixture(t, true)
	owner := f.client("dev-a,owner")

	// 没有可以重新生成的回答。
	if _, err := askAll(owner, &amaiv1.AskRequest{SessionId: "r1", Regenerate: true}); connect.CodeOf(err) != connect.CodeFailedPrecondition {
		t.Fatalf("regenerate on an empty conversation: %v", err)
	}

	f.model.turns = []llmtest.Turn{
		{Events: []llm.Event{llm.TextDelta{Text: "第一次"}, llm.Finished{}}},
		{Events: []llm.Event{llm.TextDelta{Text: "第二次"}, llm.Finished{}}},
	}
	events, err := askAll(owner, &amaiv1.AskRequest{SessionId: "r1", Question: "问题一", IncludeMemory: true})
	if err != nil {
		t.Fatal(err)
	}
	first := events[len(events)-1].GetFinished()
	if first.GetText() != "第一次" || first.GetMessageId() == "" {
		t.Fatalf("finished %+v", first)
	}

	events, err = askAll(owner, &amaiv1.AskRequest{SessionId: "r1", Regenerate: true, IncludeMemory: true})
	if err != nil {
		t.Fatalf("regenerate: %v", err)
	}
	second := events[len(events)-1].GetFinished()
	if second.GetText() != "第二次" || second.GetMessageId() == "" || second.GetMessageId() == first.GetMessageId() {
		t.Fatalf("regenerated %+v (first %+v)", second, first)
	}
	transcript, err := owner.GetAssistantTranscript(bg, connect.NewRequest(&amaiv1.GetAssistantTranscriptRequest{SessionId: "r1"}))
	if err != nil {
		t.Fatal(err)
	}
	var lines []string
	for _, m := range transcript.Msg.GetMessages() {
		lines = append(lines, m.GetRole()+":"+m.GetText())
	}
	if strings.Join(lines, "|") != "user:问题一|assistant:第二次" {
		t.Fatalf("transcript %v", lines)
	}
	if transcript.Msg.GetMessages()[1].GetId() != second.GetMessageId() {
		t.Fatalf("message id %q is not the saved one %q", second.GetMessageId(), transcript.Msg.GetMessages()[1].GetId())
	}
	if _, err := owner.DeleteAssistantMessage(bg, connect.NewRequest(&amaiv1.DeleteAssistantMessageRequest{MessageId: second.GetMessageId()})); err != nil {
		t.Fatal(err)
	}

	// 不重新生成时，空问题仍然无效。
	if _, err := askAll(owner, &amaiv1.AskRequest{SessionId: "r1", Question: "  "}); connect.CodeOf(err) != connect.CodeInvalidArgument {
		t.Fatalf("empty question: %v", err)
	}
}
