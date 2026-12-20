package query

import (
	"context"
	"encoding/json"
	"errors"
	"net/url"
	"strings"
	"time"
	"unicode"

	"connectrpc.com/connect"

	amaiv1 "github.com/Penrose0v0/Amai/src/hub/gen/amai/v1"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm/modelconfig"
	"github.com/Penrose0v0/Amai/src/hub/internal/secrets"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// settingsService 是 Host 侧的设置（docs/host-client-architecture.md §5.7）。密钥只经 SetSecret 写入，读取只给掩码。
type settingsService struct{ *server }

// memoryLanguages 与 Swift 的 MemoryLanguage.allCases 相同。
var memoryLanguages = map[string]bool{"zh-Hans": true, "en": true, "ja": true}

func (s settingsService) GetSettings(
	ctx context.Context, _ *connect.Request[amaiv1.GetSettingsRequest],
) (*connect.Response[amaiv1.GetSettingsResponse], error) {
	if err := s.owner(ctx); err != nil {
		return nil, err
	}
	snap, err := s.store.Settings(ctx)
	if err != nil {
		return nil, s.fail("GetSettings", err)
	}
	return connectResponse(&amaiv1.GetSettingsResponse{
		Settings: s.settingsToProto(snap.Settings), Version: snap.Version, UpdateTime: tsPtr(snap.UpdatedAt),
		MemoryEngine: memoryEngine(snap.Settings), AssistantStatus: s.assistantStatus(ctx, snap.Settings),
		EmbeddingStatus: embeddingStatus(snap.Settings.Embedding),
	}), nil
}

func (s settingsService) UpdateSettings(
	ctx context.Context, req *connect.Request[amaiv1.UpdateSettingsRequest],
) (*connect.Response[amaiv1.UpdateSettingsResponse], error) {
	if err := s.owner(ctx); err != nil {
		return nil, err
	}
	paths := req.Msg.GetUpdateMask().GetPaths()
	if len(paths) == 0 {
		return nil, invalid("update_mask is required")
	}
	in := req.Msg.GetSettings()
	if in == nil {
		in = &amaiv1.HostSettings{}
	}
	snap, err := s.store.UpdateSettings(ctx, req.Msg.GetExpectedVersion(), func(h *store.HostSettings) error {
		for _, path := range paths {
			if err := applySettingsField(h, in, path); err != nil {
				return err
			}
		}
		return nil
	}, s.now())
	if err != nil {
		return nil, s.fail("UpdateSettings", err)
	}
	if err := s.afterSettingsSaved(ctx, snap); err != nil {
		return nil, err
	}
	return connectResponse(&amaiv1.UpdateSettingsResponse{
		Settings: s.settingsToProto(snap.Settings), Version: snap.Version, MemoryEngine: memoryEngine(snap.Settings),
		AssistantStatus: s.assistantStatus(ctx, snap.Settings), EmbeddingStatus: embeddingStatus(snap.Settings.Embedding),
	}), nil
}

// embeddingStatus 是语义检索此刻的状态（只由设置推出）。
func embeddingStatus(e store.EmbeddingSettings) *amaiv1.EmbeddingStatus {
	switch {
	case !e.IsConfigured():
		return &amaiv1.EmbeddingStatus{Readiness: amaiv1.EmbeddingReadiness_EMBEDDING_READINESS_NOT_CONFIGURED}
	case !e.Usable():
		return &amaiv1.EmbeddingStatus{Readiness: amaiv1.EmbeddingReadiness_EMBEDDING_READINESS_REMOTE_NOT_CONFIRMED, Remote: true}
	default:
		return &amaiv1.EmbeddingStatus{Readiness: amaiv1.EmbeddingReadiness_EMBEDDING_READINESS_READY, Remote: e.Remote()}
	}
}

// assistantStatus 是助手此刻能不能用；Host 没有接入助手时为 nil（不设置）。
func (s *server) assistantStatus(ctx context.Context, h store.HostSettings) *amaiv1.AssistantStatus {
	if s.assistant == nil {
		return nil
	}
	return s.assistant(ctx, h)
}

// afterSettingsSaved 让云端引擎的授权与设置一致，并通知 Host 的其他部分（例如保留期限立即生效）。
func (s *server) afterSettingsSaved(ctx context.Context, snap store.SettingsSnapshot) error {
	if err := s.syncEngineGrant(ctx, snap.Settings); err != nil {
		return s.fail("UpdateSettings", err)
	}
	if s.changed != nil {
		s.changed(snap)
	}
	return nil
}

// syncEngineGrant 对应 Swift 的 MemoryGenerationEngineFactory.syncGrant / CloudEngineGrant.sync：
// 只有记忆生成开启、当前来源是云端模型、并且用户确认过的引擎就是它时才授权，其余云端引擎的授权撤销。
// 与设置的保存不在同一个事务里：中途失败时下一次保存会再同步一次，授权只会比设置更保守（撤销在授权之前）。
func (s *server) syncEngineGrant(ctx context.Context, h store.HostSettings) error {
	desired := ""
	engine := memoryEngine(h)
	if h.MemoryGenerationEnabled && engine.GetCloud() && engine.GetConfirmed() {
		desired = engine.GetPrincipalName()
	}
	grants, err := s.store.Grants(ctx)
	if err != nil {
		return err
	}
	for _, g := range grants {
		name, ok := strings.CutPrefix(g.Principal, "engine:")
		if ok && name != desired {
			if err := s.store.RevokeCloudEngine(ctx, name); err != nil {
				return err
			}
		}
	}
	if desired != "" {
		return s.store.AuthorizeCloudEngine(ctx, desired, h.CloudEngineImages, s.now())
	}
	return nil
}

// applySettingsField 把请求里一个字段的值写进设置。字段名是 HostSettings 的 proto 字段名。
func applySettingsField(h *store.HostSettings, in *amaiv1.HostSettings, path string) error {
	switch path {
	case "memory_model":
		config, err := modelFromProto(in.GetMemoryModel())
		if err != nil {
			return err
		}
		raw, err := marshalModel(config)
		if err != nil {
			return err
		}
		h.MemoryModel = raw
	case "memory_language":
		if !memoryLanguages[in.GetMemoryLanguage()] {
			return invalid("memory_language must be zh-Hans, en or ja")
		}
		h.MemoryLanguage = in.GetMemoryLanguage()
	case "primary_time_zone":
		if zone := in.GetPrimaryTimeZone(); zone != "" {
			if _, err := time.LoadLocation(zone); err != nil || zone == "Local" {
				return invalid("primary_time_zone is not a known IANA time zone")
			}
		}
		h.PrimaryTimeZone = in.GetPrimaryTimeZone()
	case "text_retention_days":
		h.TextRetentionDays = intFrom32(in.TextRetentionDays)
	case "stores_images":
		h.StoresImages = in.GetStoresImages()
	case "image_retention_days":
		h.ImageRetentionDays = intFrom32(in.ImageRetentionDays)
	case "memory_generation_enabled":
		h.MemoryGenerationEnabled = in.GetMemoryGenerationEnabled()
	case "confirmed_cloud_engine":
		if in.ConfirmedCloudEngine == nil || *in.ConfirmedCloudEngine == "" {
			h.ConfirmedCloudEngine = nil
		} else {
			v := *in.ConfirmedCloudEngine
			h.ConfirmedCloudEngine = &v
		}
	case "initial_backfill_hours":
		h.InitialBackfillHours = int(in.GetInitialBackfillHours())
	case "cloud_engine_images":
		h.CloudEngineImages = in.GetCloudEngineImages()
	case "assistant":
		assistant, err := assistantFromProto(in.GetAssistant())
		if err != nil {
			return err
		}
		h.Assistant = assistant
	case "assistant.model":
		agent, err := assistantModelFromProto(in.GetAssistant().GetModel())
		if err != nil {
			return err
		}
		h.Assistant.Agent = agent
	case "assistant.cloud_acknowledged":
		h.Assistant.CloudAcknowledged = in.GetAssistant().GetCloudAcknowledged()
	case "assistant.screen_user_input":
		h.Assistant.ScreenUserInput = in.GetAssistant().GetScreenUserInput()
	case "embedding":
		e, err := embeddingFromProto(in.GetEmbedding())
		if err != nil {
			return err
		}
		h.Embedding = e
	case "embedding.base_url":
		e, err := embeddingFromProto(&amaiv1.EmbeddingSettings{BaseUrl: in.GetEmbedding().GetBaseUrl()})
		if err != nil {
			return err
		}
		h.Embedding.BaseURL = e.BaseURL
	case "embedding.model":
		h.Embedding.Model = strings.TrimSpace(in.GetEmbedding().GetModel())
	case "embedding.confirmed_remote":
		e, _ := embeddingFromProto(&amaiv1.EmbeddingSettings{ConfirmedRemote: in.GetEmbedding().GetConfirmedRemote()})
		h.Embedding.ConfirmedRemote = e.ConfirmedRemote
	case "backup":
		// 整段替换：开关总是写下（成为"用户选过"）；份数与间隔为 0 时回到启动配置的缺省。
		keep, hours, err := backupFromProto(in.GetBackup())
		if err != nil {
			return err
		}
		enabled := in.GetBackup().GetEnabled()
		h.Backup = store.BackupSettings{Enabled: &enabled, Keep: keep, IntervalHours: hours}
	case "backup.enabled":
		enabled := in.GetBackup().GetEnabled()
		h.Backup.Enabled = &enabled
	case "backup.keep":
		keep, _, err := backupFromProto(&amaiv1.BackupSettings{Keep: in.GetBackup().GetKeep()})
		if err != nil {
			return err
		}
		h.Backup.Keep = keep
	case "backup.interval_hours":
		_, hours, err := backupFromProto(&amaiv1.BackupSettings{IntervalHours: in.GetBackup().GetIntervalHours()})
		if err != nil {
			return err
		}
		h.Backup.IntervalHours = hours
	default:
		return invalid("update_mask names an unknown field: " + path)
	}
	return nil
}

// embeddingFromProto 是向量服务的设置：去掉首尾空白；地址必须是 http(s) 的绝对地址（为空表示没有配置）。
func embeddingFromProto(in *amaiv1.EmbeddingSettings) (store.EmbeddingSettings, error) {
	out := store.EmbeddingSettings{
		BaseURL: strings.TrimRight(strings.TrimSpace(in.GetBaseUrl()), "/"), Model: strings.TrimSpace(in.GetModel()),
		ConfirmedRemote: strings.TrimRight(strings.TrimSpace(in.GetConfirmedRemote()), "/"),
	}
	if out.BaseURL != "" {
		parsed, err := url.Parse(out.BaseURL)
		if err != nil || (parsed.Scheme != "http" && parsed.Scheme != "https") || parsed.Host == "" {
			return store.EmbeddingSettings{}, invalid("embedding.base_url must be an http or https URL")
		}
	}
	return out, nil
}

// backupFromProto 检查份数与间隔的范围；0 表示回到缺省（没有设置过）。
func backupFromProto(in *amaiv1.BackupSettings) (keep, hours int, err error) {
	keep, hours = int(in.GetKeep()), int(in.GetIntervalHours())
	if keep < 0 || keep > store.MaxBackupKeep {
		return 0, 0, invalid("backup.keep must be within 1–1000 (0 for the default)")
	}
	if hours < 0 || hours > store.MaxBackupIntervalHours {
		return 0, 0, invalid("backup.interval_hours must be within 1–8760 (0 for the default)")
	}
	return keep, hours, nil
}

// assistantFromProto 是整段替换助手设置时的取值：请求里没有这一段等于缺省值（没有模型、没有确认、检测用户输入）。
func assistantFromProto(in *amaiv1.AssistantSettings) (store.AssistantSettings, error) {
	if in == nil {
		return store.DefaultAssistantSettings(), nil
	}
	agent, err := assistantModelFromProto(in.GetModel())
	if err != nil {
		return store.AssistantSettings{}, err
	}
	return store.AssistantSettings{Agent: agent, CloudAcknowledged: in.GetCloudAcknowledged(), ScreenUserInput: in.GetScreenUserInput()}, nil
}

// assistantModelFromProto 把契约里的助手模型换成设置表里的写法（AssistantModelChoice 的 JSON）。nil 表示还没有选。
func assistantModelFromProto(m *amaiv1.MemoryModelSettings) (json.RawMessage, error) {
	if m == nil {
		return nil, nil
	}
	config, err := modelFromProto(m)
	if err != nil {
		var ce *connect.Error
		if errors.As(err, &ce) {
			return nil, invalid(strings.Replace(ce.Message(), "memory_model", "assistant.model", 1))
		}
		return nil, err
	}
	if !config.IsConfigured() {
		return nil, nil
	}
	return json.Marshal(modelconfig.AssistantChoice{Source: config})
}

// marshalModel 是设置表里记忆模型配置的写法（JSON）。
func marshalModel(config modelconfig.Configuration) ([]byte, error) { return json.Marshal(config) }

func intFrom32(v *int32) *int {
	if v == nil {
		return nil
	}
	x := int(*v)
	return &x
}

// modelConfiguration 解析设置里的模型配置；为空或解析不了时用缺省值（与 Swift 的容错解码相同）。
func modelConfiguration(h store.HostSettings) modelconfig.Configuration {
	config := modelconfig.Default()
	if len(h.MemoryModel) > 0 {
		if err := json.Unmarshal(h.MemoryModel, &config); err != nil {
			config = modelconfig.Default()
		}
	}
	return config
}

var sourceToProto = map[modelconfig.Mode]amaiv1.ModelSource{
	modelconfig.ModeUnconfigured: amaiv1.ModelSource_MODEL_SOURCE_UNSPECIFIED,
	modelconfig.ModeAPIKey:       amaiv1.ModelSource_MODEL_SOURCE_API_KEY,
	modelconfig.ModeChatGPTPlan:  amaiv1.ModelSource_MODEL_SOURCE_CHATGPT_PLAN,
	modelconfig.ModeClaudeCode:   amaiv1.ModelSource_MODEL_SOURCE_CLAUDE_CODE,
}

// modelToProto 是契约里的模型设置（记忆模型与助手模型同一种结构）。
func modelToProto(config modelconfig.Configuration) *amaiv1.MemoryModelSettings {
	provider := amaiv1.ModelProvider_MODEL_PROVIDER_ANTHROPIC
	if config.Provider == modelconfig.ProviderOpenAI {
		provider = amaiv1.ModelProvider_MODEL_PROVIDER_OPENAI
	}
	return &amaiv1.MemoryModelSettings{
		Source: sourceToProto[config.Mode], Provider: provider,
		AnthropicModel: config.AnthropicModel, AnthropicEffort: config.AnthropicEffort,
		OpenaiModel: config.OpenAIModel, OpenaiReasoningEffort: config.OpenAIReasoningEffort, OpenaiBaseUrl: config.OpenAIBaseURL,
		ChatgptModel: config.ChatGPTModel, ChatgptReasoningEffort: config.ChatGPTReasoningEffort,
		ClaudeCodeModel: config.ClaudeCodeModel, ClaudeCodePath: config.ClaudeCodePath,
	}
}

// assistantToProto 是契约里的助手设置。没有选模型（或存的选择解不出来）时 model 不设置。
func assistantToProto(a store.AssistantSettings) *amaiv1.AssistantSettings {
	out := &amaiv1.AssistantSettings{CloudAcknowledged: a.CloudAcknowledged, ScreenUserInput: a.ScreenUserInput}
	if choice, ok := modelconfig.ParseAssistantChoice(a.Agent); ok {
		out.Model = modelToProto(choice.Source)
	}
	return out
}

func (s *server) settingsToProto(h store.HostSettings) *amaiv1.HostSettings {
	out := settingsToProto(h)
	policy := h.Backup.Resolve(s.backup.Policy)
	out.Backup = &amaiv1.BackupSettings{
		Enabled: policy.Enabled, Keep: int32(policy.Keep), IntervalHours: int32(policy.Interval / time.Hour),
		Directory: s.backup.Directory,
	}
	return out
}

// settingsToProto 是契约里的设置，不含定时备份（它要用到启动配置，见 server.settingsToProto）。
func settingsToProto(h store.HostSettings) *amaiv1.HostSettings {
	config := modelConfiguration(h)
	return &amaiv1.HostSettings{
		MemoryModel:    modelToProto(config),
		MemoryLanguage: h.MemoryLanguage, PrimaryTimeZone: h.PrimaryTimeZone,
		TextRetentionDays: int32Ptr(h.TextRetentionDays), StoresImages: h.StoresImages,
		ImageRetentionDays: int32Ptr(h.ImageRetentionDays), MemoryGenerationEnabled: h.MemoryGenerationEnabled,
		ConfirmedCloudEngine: h.ConfirmedCloudEngine, InitialBackfillHours: int32(h.InitialBackfillHours),
		CloudEngineImages: h.CloudEngineImages,
		Assistant:         assistantToProto(h.Assistant),
		Embedding: &amaiv1.EmbeddingSettings{
			BaseUrl: h.Embedding.BaseURL, Model: h.Embedding.Model, ConfirmedRemote: h.Embedding.ConfirmedRemote,
		},
	}
}

func modelFromProto(m *amaiv1.MemoryModelSettings) (modelconfig.Configuration, error) {
	config := modelconfig.Default()
	if m == nil {
		return config, nil
	}
	switch m.GetSource() {
	case amaiv1.ModelSource_MODEL_SOURCE_UNSPECIFIED:
		config.Mode = modelconfig.ModeUnconfigured
	case amaiv1.ModelSource_MODEL_SOURCE_API_KEY:
		config.Mode = modelconfig.ModeAPIKey
	case amaiv1.ModelSource_MODEL_SOURCE_CHATGPT_PLAN:
		config.Mode = modelconfig.ModeChatGPTPlan
	case amaiv1.ModelSource_MODEL_SOURCE_CLAUDE_CODE:
		config.Mode = modelconfig.ModeClaudeCode
	default:
		return config, invalid("memory_model.source is unknown")
	}
	switch m.GetProvider() {
	case amaiv1.ModelProvider_MODEL_PROVIDER_UNSPECIFIED, amaiv1.ModelProvider_MODEL_PROVIDER_ANTHROPIC:
		config.Provider = modelconfig.ProviderAnthropic
	case amaiv1.ModelProvider_MODEL_PROVIDER_OPENAI:
		config.Provider = modelconfig.ProviderOpenAI
	default:
		return config, invalid("memory_model.provider is unknown")
	}
	config.AnthropicModel, config.AnthropicEffort = m.GetAnthropicModel(), m.GetAnthropicEffort()
	config.OpenAIModel, config.OpenAIReasoningEffort, config.OpenAIBaseURL = m.GetOpenaiModel(), m.GetOpenaiReasoningEffort(), m.GetOpenaiBaseUrl()
	config.ChatGPTModel, config.ChatGPTReasoningEffort = m.GetChatgptModel(), m.GetChatgptReasoningEffort()
	config.ClaudeCodeModel, config.ClaudeCodePath = m.GetClaudeCodeModel(), m.GetClaudeCodePath()
	return config, nil
}

// enginePrincipalName 是云端来源的访问主体名，与各客户端的 Identifier() 相同（anthropic:<模型>、openai:<模型>、
// chatgpt-plan:<模型>、claude-code:<模型>）。按配置推出，不构造客户端、不读密钥。未配置时为空。
func enginePrincipalName(config modelconfig.Configuration) string {
	trim := func(s string) string {
		return strings.TrimFunc(s, func(r rune) bool { return r == '\t' || unicode.Is(unicode.Zs, r) })
	}
	switch config.Mode {
	case modelconfig.ModeAPIKey:
		if config.Provider == modelconfig.ProviderOpenAI {
			return "openai:" + trim(config.OpenAIModel)
		}
		return "anthropic:" + trim(config.AnthropicModel)
	case modelconfig.ModeChatGPTPlan:
		return "chatgpt-plan:" + config.ChatGPTModel
	case modelconfig.ModeClaudeCode:
		return modelconfig.ClaudeCode{Model: trim(config.ClaudeCodeModel)}.PrincipalName()
	default:
		return ""
	}
}

// memoryEngine 是界面用的"当前的记忆生成引擎"。对应 AppModel.memoryEngineKind。
func memoryEngine(h store.HostSettings) *amaiv1.MemoryEngine {
	config := modelConfiguration(h)
	if !config.IsCloud() {
		return &amaiv1.MemoryEngine{}
	}
	name := enginePrincipalName(config)
	return &amaiv1.MemoryEngine{
		Cloud: true, PrincipalName: name,
		Confirmed: h.ConfirmedCloudEngine != nil && *h.ConfirmedCloudEngine == name,
	}
}

// MARK: 密钥

var secretNames = map[amaiv1.SecretName]string{
	amaiv1.SecretName_SECRET_NAME_ANTHROPIC_API_KEY: secrets.NameAnthropic,
	amaiv1.SecretName_SECRET_NAME_OPENAI_API_KEY:    secrets.NameOpenAI,
	amaiv1.SecretName_SECRET_NAME_EMBEDDING_API_KEY: secrets.NameEmbedding,
}

func (s settingsService) secretStore() (secrets.Store, error) {
	if s.secrets == nil {
		return nil, connect.NewError(connect.CodeUnavailable, errors.New("no secret store on this host"))
	}
	return s.secrets, nil
}

func secretStatus(store secrets.Store, name amaiv1.SecretName) *amaiv1.SecretStatus {
	status := &amaiv1.SecretStatus{Name: name}
	if key, ok := secrets.APIKey(store, secretNames[name]); ok {
		status.IsSet, status.Masked = true, secrets.Masked(key)
	}
	return status
}

func (s settingsService) ListSecrets(
	ctx context.Context, _ *connect.Request[amaiv1.ListSecretsRequest],
) (*connect.Response[amaiv1.ListSecretsResponse], error) {
	if err := s.owner(ctx); err != nil {
		return nil, err
	}
	store, err := s.secretStore()
	if err != nil {
		return nil, err
	}
	return connectResponse(&amaiv1.ListSecretsResponse{Secrets: []*amaiv1.SecretStatus{
		secretStatus(store, amaiv1.SecretName_SECRET_NAME_ANTHROPIC_API_KEY),
		secretStatus(store, amaiv1.SecretName_SECRET_NAME_OPENAI_API_KEY),
		secretStatus(store, amaiv1.SecretName_SECRET_NAME_EMBEDDING_API_KEY),
	}}), nil
}

func (s settingsService) SetSecret(
	ctx context.Context, req *connect.Request[amaiv1.SetSecretRequest],
) (*connect.Response[amaiv1.SetSecretResponse], error) {
	if err := s.owner(ctx); err != nil {
		return nil, err
	}
	store, err := s.secretStore()
	if err != nil {
		return nil, err
	}
	name, ok := secretNames[req.Msg.GetName()]
	if !ok {
		return nil, invalid("name is not a known secret")
	}
	if strings.TrimFunc(req.Msg.GetValue(), unicode.IsSpace) == "" {
		return nil, invalid("value is empty")
	}
	if err := secrets.SetAPIKey(store, name, req.Msg.GetValue()); err != nil {
		// 凭据存储的错误文字里不会有密钥，但仍只记类别。
		s.log.Error("query: secret write failed", "error_type", errorType(err))
		return nil, connect.NewError(connect.CodeInternal, errors.New("the secret could not be saved"))
	}
	s.log.Info("query: secret saved", "name", name)
	return connectResponse(&amaiv1.SetSecretResponse{Secret: secretStatus(store, req.Msg.GetName())}), nil
}

func (s settingsService) DeleteSecret(
	ctx context.Context, req *connect.Request[amaiv1.DeleteSecretRequest],
) (*connect.Response[amaiv1.DeleteSecretResponse], error) {
	if err := s.owner(ctx); err != nil {
		return nil, err
	}
	store, err := s.secretStore()
	if err != nil {
		return nil, err
	}
	name, ok := secretNames[req.Msg.GetName()]
	if !ok {
		return nil, invalid("name is not a known secret")
	}
	if err := secrets.DeleteAPIKey(store, name); err != nil {
		s.log.Error("query: secret delete failed", "error_type", errorType(err))
		return nil, connect.NewError(connect.CodeInternal, errors.New("the secret could not be deleted"))
	}
	return connectResponse(&amaiv1.DeleteSecretResponse{}), nil
}
