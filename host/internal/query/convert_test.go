package query

import (
	"encoding/json"
	"errors"
	"testing"
	"time"

	"connectrpc.com/connect"
	"google.golang.org/protobuf/types/known/timestamppb"

	amaiv1 "github.com/Penrose0v0/Amai/host/gen/amai/v1"
	"github.com/Penrose0v0/Amai/host/internal/domain"
	"github.com/Penrose0v0/Amai/host/internal/llm/modelconfig"
	"github.com/Penrose0v0/Amai/host/internal/secrets"
	"github.com/Penrose0v0/Amai/host/internal/store"
)

func TestConvert_PrivacyLevelsRoundTripAndUnclassifiedIsUnspecified(t *testing.T) {
	if got := levelToProto(nil); got != amaiv1.PrivacyLevel_PRIVACY_LEVEL_UNSPECIFIED {
		t.Fatalf("nil level = %v", got)
	}
	for l := domain.Shareable; l <= domain.CloudProhibited; l++ {
		p := levelToProto(&l)
		back, ok := levelFromProto(p)
		if !ok || back != l {
			t.Fatalf("level %d → %v → %d", l, p, back)
		}
	}
	if got := levelToProto(domain.Level(domain.CloudProhibited)); got != amaiv1.PrivacyLevel_PRIVACY_LEVEL_L4 {
		t.Fatalf("L4 = %v", got)
	}
	if _, ok := levelFromProto(amaiv1.PrivacyLevel_PRIVACY_LEVEL_UNSPECIFIED); ok {
		t.Fatal("UNSPECIFIED must not be a writable level")
	}
	if _, ok := levelFromProto(amaiv1.PrivacyLevel(42)); ok {
		t.Fatal("unknown enum values must not be levels")
	}
	if _, err := requireLevel(amaiv1.PrivacyLevel_PRIVACY_LEVEL_UNSPECIFIED, "level"); connect.CodeOf(err) != connect.CodeInvalidArgument {
		t.Fatalf("requireLevel error = %v", err)
	}
}

func TestConvert_MemoryRecordFieldByField(t *testing.T) {
	created := time.Date(2026, 10, 19, 3, 0, 0, 0, time.UTC)
	confirmed := created.Add(time.Hour)
	section, merged := "习惯", "m-2"
	basis := domain.BasisUser
	record := store.MemoryRecord{
		ID: "m-1", Category: "general", Section: &section, Text: "喜欢绿茶", Attributes: map[string]string{"k": "v"},
		SourceDays: []string{"2026-10-19"}, Position: 3, Status: store.MemoryMerged, MergedInto: &merged, Origin: "agent:r1",
		ConfirmedAt: &confirmed, PrivacyLevel: domain.Level(domain.Personal), PrivacyBasis: &basis,
		CreatedAt: created, UpdatedAt: confirmed,
	}
	got := memoryToProto(record)
	if got.GetId() != "m-1" || got.GetCategory() != "general" || got.GetSection() != "习惯" || got.GetText() != "喜欢绿茶" ||
		got.GetAttributes()["k"] != "v" || got.GetSourceDays()[0] != "2026-10-19" || got.GetPosition() != 3 ||
		got.GetStatus() != amaiv1.MemoryStatus_MEMORY_STATUS_MERGED || got.GetMergedInto() != "m-2" || got.GetOrigin() != "agent:r1" ||
		!got.GetConfirmTime().AsTime().Equal(confirmed) || got.GetUserEditedAt() != nil ||
		got.GetPrivacyLevel() != amaiv1.PrivacyLevel_PRIVACY_LEVEL_L1 || got.GetPrivacyBasis() != "user" ||
		!got.GetCreateTime().AsTime().Equal(created) || !got.GetUserProtected() {
		t.Fatalf("memory = %v", got)
	}
}

func TestConvert_ActivityInput(t *testing.T) {
	start := timestamppb.New(time.Date(2026, 10, 19, 3, 0, 0, 0, time.UTC))
	end := timestamppb.New(time.Date(2026, 10, 19, 4, 0, 0, 0, time.UTC))
	_, err := activityFromProto(&amaiv1.ActivityInput{Day: "2026-10-19", StartTime: start, EndTime: end, Title: "x"})
	if connect.CodeOf(err) != connect.CodeInvalidArgument {
		t.Fatalf("a new activity without a level must be rejected, got %v", err)
	}
	w, err := activityFromProto(&amaiv1.ActivityInput{
		Day: "2026-10-19", StartTime: start, EndTime: end, Title: "写代码", Category: "work", Apps: []string{"Xcode"},
		PrivacyLevel: amaiv1.PrivacyLevel_PRIVACY_LEVEL_L2,
	})
	if err != nil {
		t.Fatal(err)
	}
	if w.ID != nil || w.Status != store.ActivityClosed || w.Title != "写代码" || !w.Start.Equal(start.AsTime()) || w.Apps[0] != "Xcode" {
		t.Fatalf("write = %+v", w)
	}
	// 更新已有记录时可以不给等级（存储层不改变它的等级）。
	if _, err := activityFromProto(&amaiv1.ActivityInput{Id: "a-1", Day: "2026-10-19", StartTime: start, EndTime: end}); err != nil {
		t.Fatal(err)
	}
	if _, err := activityFromProto(&amaiv1.ActivityInput{Id: "a-1", StartTime: start, EndTime: end, Status: "paused"}); connect.CodeOf(err) != connect.CodeInvalidArgument {
		t.Fatalf("unknown status must be rejected, got %v", err)
	}
	if _, err := activityFromProto(&amaiv1.ActivityInput{Id: "a-1", StartTime: start}); connect.CodeOf(err) != connect.CodeInvalidArgument {
		t.Fatalf("missing end_time must be rejected, got %v", err)
	}
}

func TestConvert_EvidenceTargetsAndNoteScopes(t *testing.T) {
	for _, target := range []store.EvidenceTarget{store.ActivityTarget("a-1"), store.ObservationTarget("o-1"), store.BlockTarget(42)} {
		back, err := targetFromProto(targetToProto(target))
		if err != nil || back != target {
			t.Fatalf("target %v → %v (%v)", target, back, err)
		}
	}
	if _, err := targetFromProto(&amaiv1.EvidenceTarget{}); connect.CodeOf(err) != connect.CodeInvalidArgument {
		t.Fatal("an empty target must be rejected")
	}
	for _, scope := range []store.NoteScope{store.CategoryNotes("work"), store.DayNotes("2026-10-19")} {
		back, err := noteScopeFromProto(noteScopeToProto(scope))
		if err != nil || back != scope {
			t.Fatalf("scope %v → %v (%v)", scope, back, err)
		}
	}
	if _, err := noteScopeFromProto(&amaiv1.NoteScope{Scope: &amaiv1.NoteScope_Day{}}); connect.CodeOf(err) != connect.CodeInvalidArgument {
		t.Fatal("an empty day must be rejected")
	}
}

func TestConvert_TokensAreOpaqueAndValidated(t *testing.T) {
	for _, offset := range []int{0, 1, 500, 123456} {
		got, err := decodePageToken(encodePageToken(offset))
		if err != nil || got != offset {
			t.Fatalf("page token %d → %d (%v)", offset, got, err)
		}
	}
	for _, bad := range []string{"!!", "eDE", encodeCursor(5)} {
		if _, err := decodePageToken(bad); connect.CodeOf(err) != connect.CodeInvalidArgument {
			t.Fatalf("page token %q accepted", bad)
		}
	}
	seq, ok, err := decodeCursor(encodeCursor(77))
	if err != nil || !ok || seq != 77 {
		t.Fatalf("cursor → %d %v %v", seq, ok, err)
	}
	if _, ok, err := decodeCursor(""); ok || err != nil {
		t.Fatal("an empty cursor means 'from now'")
	}
	if _, _, err := decodeCursor(encodePageToken(3)); connect.CodeOf(err) != connect.CodeInvalidArgument {
		t.Fatal("a page token is not a cursor")
	}
}

func TestConvert_SettingsModelRoundTripAndEngineName(t *testing.T) {
	in := &amaiv1.MemoryModelSettings{
		Source: amaiv1.ModelSource_MODEL_SOURCE_API_KEY, Provider: amaiv1.ModelProvider_MODEL_PROVIDER_ANTHROPIC,
		AnthropicModel: "claude-sonnet-5-5", AnthropicEffort: "high", OpenaiBaseUrl: "https://example.invalid/v1",
		ClaudeCodeModel: "sonnet", LocalModelTag: "gemma",
	}
	config, tag, err := modelFromProto(in)
	if err != nil {
		t.Fatal(err)
	}
	raw, err := json.Marshal(config)
	if err != nil {
		t.Fatal(err)
	}
	h := store.DefaultHostSettings()
	h.MemoryModel, h.LocalModelTag = raw, tag
	out := settingsToProto(h).GetMemoryModel()
	if out.GetSource() != in.GetSource() || out.GetAnthropicModel() != "claude-sonnet-5-5" || out.GetLocalModelTag() != "gemma" ||
		out.GetOpenaiBaseUrl() != "https://example.invalid/v1" {
		t.Fatalf("model = %v", out)
	}

	// 推出来的主体名与真正构造出的客户端的标识相同（授权按它记录）。
	keys := secrets.NewMemory()
	if err := secrets.SetAPIKey(keys, secrets.NameAnthropic, "sk-test"); err != nil {
		t.Fatal(err)
	}
	if err := secrets.SetAPIKey(keys, secrets.NameOpenAI, "sk-test"); err != nil {
		t.Fatal(err)
	}
	for _, c := range []modelconfig.Configuration{
		config,
		func() modelconfig.Configuration {
			c := config
			c.Provider, c.OpenAIModel = modelconfig.ProviderOpenAI, " gpt-x "
			return c
		}(),
		func() modelconfig.Configuration { c := config; c.Mode = modelconfig.ModeClaudeCode; return c }(),
	} {
		selection, err := modelconfig.Select(c, modelconfig.Dependencies{Secrets: keys})
		if err != nil {
			t.Fatal(err)
		}
		if got, want := enginePrincipalName(c), selection.PrincipalName(); got != want {
			t.Fatalf("engine name %q, client identifier %q", got, want)
		}
	}
	if enginePrincipalName(modelconfig.Default()) != "" {
		t.Fatal("the local model has no engine principal")
	}
	if _, _, err := modelFromProto(&amaiv1.MemoryModelSettings{Source: amaiv1.ModelSource(99)}); connect.CodeOf(err) != connect.CodeInvalidArgument {
		t.Fatal("an unknown source must be rejected")
	}
}

func TestConvert_StoreErrorsMapToConnectCodes(t *testing.T) {
	s := &server{log: discardLogger()}
	cases := []struct {
		err  error
		code connect.Code
	}{
		{domain.NotFound("memory", "m-1"), connect.CodeNotFound},
		{domain.LinkTargetMissing("memory", "m-1"), connect.CodeNotFound},
		{domain.AccessDenied(domain.External("x"), "activity"), connect.CodePermissionDenied},
		{domain.InvalidGrant("l3"), connect.CodeInvalidArgument},
		{domain.InvalidWrite("text"), connect.CodeInvalidArgument},
		{domain.UserProtected("m-1", "user edit"), connect.CodeFailedPrecondition},
		{store.ErrSettingsVersionConflict, connect.CodeAborted},
		{errors.Join(store.ErrInvalidSettings, errors.New("x")), connect.CodeInvalidArgument},
		{domain.Unusable("open", nil), connect.CodeUnavailable},
		{errors.New("SELECT secret FROM block"), connect.CodeInternal},
	}
	for _, c := range cases {
		got := s.fail("Test", c.err)
		if connect.CodeOf(got) != c.code {
			t.Fatalf("%v → %v, want %v", c.err, connect.CodeOf(got), c.code)
		}
	}
	// 不认识的错误不把底层文字带出去。
	var ce *connect.Error
	if !errors.As(s.fail("Test", errors.New("SELECT secret FROM block")), &ce) || ce.Message() != "internal error" {
		t.Fatalf("internal error leaks its text: %v", ce)
	}
}
