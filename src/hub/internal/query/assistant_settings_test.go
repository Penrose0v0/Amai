package query

import (
	"context"
	"encoding/json"
	"strings"
	"testing"
	"time"

	"connectrpc.com/connect"
	"google.golang.org/protobuf/types/known/fieldmaskpb"

	amaiv1 "github.com/Penrose0v0/Amai/src/hub/gen/amai/v1"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// 助手设置里还在用的只有 screen_user_input；模型与云端确认属于已经移除的内置助手（ADR-0030）：写了也忽略，原来存的值留着。
func TestE2E_AssistantSettingsKeepOnlyTheInputCheck(t *testing.T) {
	h := newHarness(t)
	c := h.as("owner")
	ctx := context.Background()
	const old = `{"source":{"mode":"apiKey","provider":"anthropic","anthropicModel":"claude-old"}}`
	snap, err := h.store.Settings(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := h.store.UpdateSettings(ctx, snap.Version, func(s *store.HubSettings) error {
		s.Assistant.Agent, s.Assistant.CloudAcknowledged = json.RawMessage(old), true
		return nil
	}, time.Now()); err != nil {
		t.Fatal(err)
	}

	current, err := c.settings.GetSettings(ctx, req(&amaiv1.GetSettingsRequest{}))
	if err != nil {
		t.Fatal(err)
	}
	// 缺省：检查用户输入。
	if a := current.Msg.GetSettings().GetAssistant(); !a.GetScreenUserInput() || a.GetModel() != nil || a.GetCloudAcknowledged() || current.Msg.GetAssistantStatus() != nil {
		t.Fatalf("defaults %+v", current.Msg)
	}
	version := current.Msg.GetVersion()
	update := func(path string, in *amaiv1.AssistantSettings) (bool, error) {
		reply, err := c.settings.UpdateSettings(ctx, req(&amaiv1.UpdateSettingsRequest{
			Settings: &amaiv1.HostSettings{Assistant: in}, UpdateMask: &fieldmaskpb.FieldMask{Paths: []string{path}}, ExpectedVersion: version,
		}))
		if err != nil {
			return false, err
		}
		version = reply.Msg.GetVersion()
		return reply.Msg.GetSettings().GetAssistant().GetScreenUserInput(), nil
	}
	// 旧版 App 整段写入：模型被忽略，不报错。
	if on, err := update("assistant", &amaiv1.AssistantSettings{Model: &amaiv1.MemoryModelSettings{Source: 99}, ScreenUserInput: false}); err != nil || on {
		t.Fatalf("whole section: %v %v", on, err)
	}
	if on, err := update("assistant.screen_user_input", &amaiv1.AssistantSettings{ScreenUserInput: true}); err != nil || !on {
		t.Fatalf("one field: %v %v", on, err)
	}
	if on, err := update("assistant.screen_user_input", nil); err != nil || on {
		t.Fatalf("one field off: %v %v", on, err)
	}
	if on, err := update("assistant", nil); err != nil || !on {
		t.Fatalf("an empty section is the default: %v %v", on, err)
	}
	if _, err := update("assistant.model", nil); connect.CodeOf(err) != connect.CodeInvalidArgument {
		t.Fatalf("assistant.model: %v", err)
	}

	snap, err = h.store.Settings(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(snap.Settings.Assistant.Agent), "claude-old") || !snap.Settings.Assistant.CloudAcknowledged {
		t.Fatalf("the old choice was lost: %+v", snap.Settings.Assistant)
	}
}
