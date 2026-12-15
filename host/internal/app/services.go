package app

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	amaiv1 "github.com/Penrose0v0/Amai/host/gen/amai/v1"
	"github.com/Penrose0v0/Amai/host/internal/agentmcp"
	"github.com/Penrose0v0/Amai/host/internal/assistant"
	"github.com/Penrose0v0/Amai/host/internal/assistantrpc"
	"github.com/Penrose0v0/Amai/host/internal/domain"
	"github.com/Penrose0v0/Amai/host/internal/llm"
	"github.com/Penrose0v0/Amai/host/internal/llm/inference"
	"github.com/Penrose0v0/Amai/host/internal/llm/modelconfig"
	"github.com/Penrose0v0/Amai/host/internal/privacy"
	"github.com/Penrose0v0/Amai/host/internal/retrieval"
	"github.com/Penrose0v0/Amai/host/internal/secrets"
	"github.com/Penrose0v0/Amai/host/internal/store"
)

// MARK: 模型的选择

// memoryModelConfiguration 解析设置里的记忆模型配置；为空或解不出来时是缺省（本机模型）——与 Swift 的容错解码相同。
func memoryModelConfiguration(settings store.HostSettings) modelconfig.Configuration {
	config := modelconfig.Default()
	if len(settings.MemoryModel) > 0 {
		if err := json.Unmarshal(settings.MemoryModel, &config); err != nil {
			config = modelconfig.Default()
		}
	}
	return config
}

// classifierAvailability 是按需分类的 Resolver：每次请求前按当前的记忆模型给出分类器（ADR-0015：分类用记忆模型）。
func (h *Host) classifierAvailability(ctx context.Context) privacy.Availability {
	snap, err := h.Store.Settings(ctx)
	if err != nil {
		return privacy.Unavailable("settings unavailable")
	}
	config := memoryModelConfiguration(snap.Settings)
	return privacy.MakeClassifier(privacy.EngineConfiguration{
		Mode: privacy.EngineMode(config.Mode), ClaudeCodeModel: config.ClaudeCodeModel, ClaudeCodePath: config.ClaudeCodePath,
		ChatGPTModel: config.ChatGPTModel,
	}, privacy.FactoryContext{
		APIKeyModel: func() llm.Model {
			if config.Mode != modelconfig.ModeAPIKey {
				return nil
			}
			selection, err := modelconfig.Select(config, modelconfig.Dependencies{Secrets: h.secrets})
			if err != nil {
				return nil
			}
			return selection.Model
		},
		ChatGPTModel: func() llm.Model {
			if config.Mode != modelconfig.ModeChatGPTPlan {
				return nil
			}
			selection, err := modelconfig.Select(config, modelconfig.Dependencies{ChatGPT: h.chatgpt})
			if err != nil {
				return nil
			}
			return selection.Model
		},
		TemporaryDirectory: filepath.Join(h.cfg.DataDir, "tmp"),
	})
}

// MARK: 助手

// assistantHolder 持有当前的助手。助手设置、记忆语言、主时区、API Key 或助手的授权变化后重建
// （与 Swift 的 AssistantController.rebuild 相同：有没有记忆决定固定的 system 提示词）。
type assistantHolder struct {
	h *Host
	// epoch 在设置或凭据变化时加一。
	epoch atomic.Int64

	mu      sync.Mutex
	key     string
	service *assistant.Service
	source  *assistant.DatabaseSource
	err     error
	retired []*assistant.Service
}

// invalidate 让下一次请求重建助手。
func (a *assistantHolder) invalidate() { a.epoch.Add(1) }

// get 返回当前的助手；不可用时返回包着 assistantrpc.ErrUnavailable 的错误（说明里只有固定的原因）。
func (a *assistantHolder) get(ctx context.Context) (*assistant.Service, error) {
	h := a.h
	snap, err := h.Store.Settings(ctx)
	if err != nil {
		return nil, err
	}
	access, err := assistant.ReadAccess(ctx, h.Store)
	if err != nil {
		return nil, err
	}
	key := strconv.FormatInt(a.epoch.Load(), 10) + "|" + strconv.FormatInt(snap.Version, 10) + "|" + accessKey(access)
	a.mu.Lock()
	defer a.mu.Unlock()
	if key == a.key && (a.service != nil || a.err != nil) {
		return a.service, a.err
	}
	// 旧的助手可能还有进行中的一轮：不立即关闭，关闭 Host 时一起关。
	if a.service != nil {
		a.retired = append(a.retired, a.service)
	}
	a.key, a.service, a.source, a.err = key, nil, nil, nil
	service, source, err := a.build(ctx, snap)
	if err != nil {
		a.err = err
		h.log.Info("assistant unavailable", "reason", unavailableReason(err))
		// 本机模型还没下载：下载完成之后不必等设置变化（Swift 的 AssistantController.refresh）。
		var u *unavailableError
		if errors.As(err, &u) && u.readiness == amaiv1.AssistantReadiness_ASSISTANT_READINESS_LOCAL_MODEL_MISSING {
			a.key = ""
		}
		return nil, err
	}
	a.service, a.source = service, source
	return service, nil
}

// currentSource 是当前助手的记忆来源（补算向量的任务用）；没有时为 nil。
func (a *assistantHolder) currentSource(ctx context.Context) *assistant.DatabaseSource {
	if _, err := a.get(ctx); err != nil {
		return nil
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	return a.source
}

func (a *assistantHolder) available(ctx context.Context) (bool, string) {
	_, err := a.get(ctx)
	if err != nil {
		return false, unavailableReason(err)
	}
	return true, ""
}

func (a *assistantHolder) close() {
	a.mu.Lock()
	services := append(a.retired, a.service)
	a.retired, a.service = nil, nil
	a.mu.Unlock()
	for _, s := range services {
		if s != nil {
			s.Close()
		}
	}
}

// unavailableError 是助手不可用的原因：给界面的状态（AssistantStatus）与日志里的固定短语。不含任何内容。
type unavailableError struct {
	readiness amaiv1.AssistantReadiness
	// readiness 为 UNAVAILABLE 时的类别（与 ModelCallFailure.kind 同一套）与补充说明（找不到的路径等）。
	kind, detail string
	reason       string
}

func (e *unavailableError) Error() string { return "assistant unavailable: " + e.reason }
func (e *unavailableError) Unwrap() error { return assistantrpc.ErrUnavailable }

func unavailable(readiness amaiv1.AssistantReadiness, reason string) *unavailableError {
	return &unavailableError{readiness: readiness, reason: reason}
}

func failedModel(kind, detail, reason string) *unavailableError {
	return &unavailableError{readiness: amaiv1.AssistantReadiness_ASSISTANT_READINESS_UNAVAILABLE, kind: kind, detail: detail, reason: reason}
}

func unavailableReason(err error) string {
	var u *unavailableError
	if errors.As(err, &u) {
		return u.reason
	}
	return "error"
}

// assistantStatus 是 err（get 或 selectAssistantModel 的结果）对应的界面状态。
func assistantStatus(err error) *amaiv1.AssistantStatus {
	if err == nil {
		return &amaiv1.AssistantStatus{Readiness: amaiv1.AssistantReadiness_ASSISTANT_READINESS_READY}
	}
	var u *unavailableError
	if errors.As(err, &u) {
		return &amaiv1.AssistantStatus{Readiness: u.readiness, FailureKind: u.kind, FailureDetail: u.detail}
	}
	return &amaiv1.AssistantStatus{Readiness: amaiv1.AssistantReadiness_ASSISTANT_READINESS_UNAVAILABLE, FailureKind: string(llm.KindOther)}
}

func accessKey(access domain.AssistantAccess) string {
	var parts []string
	for _, scope := range domain.AssistantScopes() {
		if level, ok := access.Ceiling(scope); ok {
			parts = append(parts, fmt.Sprintf("%v=%d", scope, level))
		}
	}
	slices.Sort(parts)
	return strings.Join(parts, ",")
}

func (a *assistantHolder) build(ctx context.Context, snap store.SettingsSnapshot) (*assistant.Service, *assistant.DatabaseSource, error) {
	h := a.h
	model, err := selectAssistantModel(ctx, snap.Settings, a.modelDeps(snap.Settings))
	if err != nil {
		return nil, nil, err
	}
	location := namedLocation(snap.Settings.PrimaryTimeZone)
	builder := assistant.NewContextBuilder(assistant.LanguageName(snap.Settings.MemoryLanguage), location)
	// 用户亲手输入的问题是否也经过 L4 检测：按助手设置（Swift 的 ContextBuilder(screensUserInput:)）。屏幕上下文与记忆始终检测。
	builder.ScreensUserInput = snap.Settings.Assistant.ScreenUserInput
	var source *assistant.DatabaseSource
	if h.recallIndex != nil {
		var embedder retrieval.Embedder
		if h.inference != nil {
			embedder = retrieval.NewInferenceEmbedder(h.inference, "", nil)
		}
		var err error
		source, err = assistant.NewDatabaseSourceFromGrants(ctx, h.Store, h.recallIndex, assistant.DatabaseSourceOptions{
			Embedder: embedder, Location: location, Logger: h.log, Now: h.now,
			Classification: assistant.ServiceClassification{Service: h.Privacy, Resolve: h.classifierAvailability, Store: h.Store},
		})
		if err != nil {
			return nil, nil, err
		}
	}
	config := assistant.DefaultConfig()
	config.Now = h.now
	var recall assistant.RecallSource
	if source != nil {
		recall = source
	}
	service := assistant.NewService(model, recall, builder, assistant.Options{Config: &config, Chat: h.chat, Logger: h.log})
	return service, source, nil
}

// assistantModelDeps 是选助手模型用到的依赖。
type assistantModelDeps struct {
	// Secrets、ChatGPT、Inference：与记忆模型共用的凭据、ChatGPT 会话与推理服务。
	models modelconfig.Dependencies
	// localInstalled 报告推理服务上有没有这个模型；nil 时不检查。出错时按"不知道"处理（调用时再报错）。
	localInstalled func(ctx context.Context, tag string) (bool, error)
	// locateClaude 在 Host 所在机器上找 Claude Code（设置里的路径优先）。
	locateClaude func(configured string) (string, bool)
	// claudeWorkdir 是 Claude Code 子进程的工作目录。
	claudeWorkdir string
	// testModel 只供测试：通过了选择与确认的检查之后，用它取代按设置构造的模型。
	testModel func(store.HostSettings) (llm.Model, error)
}

func (a *assistantHolder) modelDeps(settings store.HostSettings) assistantModelDeps {
	h := a.h
	deps := assistantModelDeps{
		models: modelconfig.Dependencies{
			Secrets: h.secrets, ChatGPT: h.chatgpt, Inference: h.inference, LocalPriority: inference.PriorityInteractive,
		},
		locateClaude:  func(configured string) (string, bool) { return agentmcp.Locate(configured, "") },
		claudeWorkdir: filepath.Join(h.cfg.DataDir, claudeWorkDirectory),
		testModel:     h.cfg.AssistantModel,
	}
	if client := h.inference; client != nil {
		deps.localInstalled = func(ctx context.Context, tag string) (bool, error) {
			ctx, cancel := context.WithTimeout(ctx, localModelCheckTimeout)
			defer cancel()
			models, err := client.Models(ctx)
			if err != nil {
				return false, err
			}
			for _, model := range models.Models {
				if model.Tag == tag {
					return model.Installed, nil
				}
			}
			return false, nil
		}
	}
	return deps
}

// status 是按当前设置助手能不能用（GetSettings / UpdateSettings 的 assistant_status）。只做选择与检查，不构造会话。
func (a *assistantHolder) status(ctx context.Context, settings store.HostSettings) *amaiv1.AssistantStatus {
	_, err := selectAssistantModel(ctx, settings, a.modelDeps(settings))
	return assistantStatus(err)
}

// selectAssistantModel 按助手设置选出助手模型。对应 Swift 的 AssistantController.rebuild 与 AssistantModelFactory.make：
//
//	没有选模型                 → NO_MODEL（助手不可用，不加载任何模型；没有默认值）
//	云端来源、没有确认发送范围 → CLOUD_NOT_ACKNOWLEDGED（助手自己的确认，与记忆引擎的确认无关）
//	本机模型                   → 推理服务上的模型，交互优先级；推理服务上没有它时 LOCAL_MODEL_MISSING
//	Claude 订阅                → 本机 Claude Code 的流式对话（无工具，检索由助手先做）；找不到程序时 tool_not_found
//	API Key / ChatGPT 订阅     → 与记忆模型同一个工厂、同一份凭据
//
// 记忆模型与它的确认不参与：改记忆模型不影响助手。
func selectAssistantModel(ctx context.Context, settings store.HostSettings, deps assistantModelDeps) (llm.Model, error) {
	choice, ok := modelconfig.ParseAssistantChoice(settings.Assistant.Agent)
	if !ok {
		return nil, unavailable(amaiv1.AssistantReadiness_ASSISTANT_READINESS_NO_MODEL, "no assistant model")
	}
	if choice.Source.Mode.IsCloud() && !settings.Assistant.CloudAcknowledged {
		return nil, unavailable(amaiv1.AssistantReadiness_ASSISTANT_READINESS_CLOUD_NOT_ACKNOWLEDGED, "cloud model not acknowledged")
	}
	if deps.testModel != nil {
		model, err := deps.testModel(settings)
		if err != nil {
			return nil, failedModel(string(llm.KindOther), "", "test model unavailable")
		}
		return model, nil
	}
	switch choice.Source.Mode {
	case modelconfig.ModeLocal:
		if deps.models.Inference == nil || choice.LocalModelTag == "" {
			return nil, unavailable(amaiv1.AssistantReadiness_ASSISTANT_READINESS_LOCAL_MODEL_MISSING, "local model missing")
		}
		if deps.localInstalled != nil {
			if installed, err := deps.localInstalled(ctx, choice.LocalModelTag); err == nil && !installed {
				return nil, unavailable(amaiv1.AssistantReadiness_ASSISTANT_READINESS_LOCAL_MODEL_MISSING, "local model missing")
			}
		}
		return inference.NewModel(deps.models.Inference, choice.LocalModelTag, inference.PriorityInteractive), nil
	case modelconfig.ModeClaudeCode:
		configured := strings.TrimSpace(choice.Source.ClaudeCodePath)
		path, found := "", false
		if deps.locateClaude != nil {
			path, found = deps.locateClaude(choice.Source.ClaudeCodePath)
		}
		if !found {
			return nil, failedModel("tool_not_found", configured, "claude not found")
		}
		model := strings.Trim(choice.Source.ClaudeCodeModel, " \t")
		return agentmcp.NewClaudeCodeClient(path, model, deps.claudeWorkdir), nil
	default:
		models := deps.models
		models.LocalModelTag = choice.LocalModelTag
		models.LocalPriority = inference.PriorityInteractive
		selection, err := modelconfig.Select(choice.Source, models)
		if err != nil {
			var u *modelconfig.Unavailable
			if errors.As(err, &u) {
				switch u.Reason {
				case "no api key":
					return nil, failedModel(string(llm.KindMissingAPIKey), "", u.Reason)
				case "no chatgpt model":
					return nil, failedModel(string(llm.KindMissingModel), "", u.Reason)
				case "no chatgpt session":
					return nil, failedModel(string(llm.KindSignInRequired), "", u.Reason)
				}
				return nil, failedModel(string(llm.KindOther), "", u.Reason)
			}
			return nil, failedModel(string(llm.KindOther), "", "model selection failed")
		}
		if selection.Model == nil {
			return nil, failedModel(string(llm.KindOther), "", "model selection failed")
		}
		return selection.Model, nil
	}
}

// namedLocation 给出一个具名的时区（助手的提示词里写时区名，不能是 time.Local）：设置里的主时区；
// 没有设置或认不出时用进程的本地时区的 IANA 名；仍然得不到时用 UTC。
func namedLocation(name string) *time.Location {
	if name != "" {
		if location, err := time.LoadLocation(name); err == nil {
			return location
		}
	}
	if name := localZoneName(); name != "" {
		if location, err := time.LoadLocation(name); err == nil {
			return location
		}
	}
	return time.UTC
}

// localZoneName 是进程本地时区的 IANA 名：TZ 环境变量，或 /etc/localtime 指向的 zoneinfo 文件。
func localZoneName() string {
	if tz := os.Getenv("TZ"); tz != "" && !strings.HasPrefix(tz, ":") && !filepath.IsAbs(tz) {
		return tz
	}
	if name := time.Local.String(); name != "Local" && name != "" {
		return name
	}
	target, err := os.Readlink("/etc/localtime")
	if err != nil {
		return ""
	}
	if _, rest, ok := strings.Cut(target, "zoneinfo/"); ok {
		return rest
	}
	return ""
}

// location 是导出与 MCP 用的时区：设置里的主时区，否则进程的本地时区。
func location(name string) *time.Location {
	if name != "" {
		if loc, err := time.LoadLocation(name); err == nil {
			return loc
		}
	}
	return time.Local
}

// MARK: 凭据

// notifyingSecrets 在凭据被写入或删除时通知 Host（换了 API Key 之后助手要重建）。
type notifyingSecrets struct {
	secrets.Store
	changed func()
}

func (n notifyingSecrets) Set(name string, data []byte) error {
	err := n.Store.Set(name, data)
	n.changed()
	return err
}

func (n notifyingSecrets) Delete(name string) error {
	err := n.Store.Delete(name)
	n.changed()
	return err
}
