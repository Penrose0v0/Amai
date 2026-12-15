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

// selectModel 按当前设置选出模型来源。返回的模型**还没有包外发闸门**：交给原生循环之前必须用 llm.NewGatedModel 包装
// （助手与按需分类在各自的包里包装；记忆生成合入后同样）。
func (h *Host) selectModel(ctx context.Context, priority inference.Priority) (modelconfig.Selection, store.SettingsSnapshot, error) {
	snap, err := h.Store.Settings(ctx)
	if err != nil {
		return modelconfig.Selection{}, snap, err
	}
	selection, err := modelconfig.Select(memoryModelConfiguration(snap.Settings), modelconfig.Dependencies{
		Secrets: h.secrets, Inference: h.inference, LocalModelTag: snap.Settings.LocalModelTag, LocalPriority: priority,
	})
	return selection, snap, err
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
		// ChatGPT 订阅的会话还没有接进 Host（登录流程属于 Client 的界面）：这里没有会话，ChatGPT 订阅不可用。
		ChatGPTModel:       nil,
		TemporaryDirectory: filepath.Join(h.cfg.DataDir, "tmp"),
	})
}

// MARK: 助手

// assistantHolder 持有当前的助手。模型配置、记忆语言、主时区、API Key 或助手的授权变化后重建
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

// unavailableError 是助手不可用的原因（固定的短语）。
type unavailableError struct{ reason string }

func (e *unavailableError) Error() string { return "assistant unavailable: " + e.reason }
func (e *unavailableError) Unwrap() error { return assistantrpc.ErrUnavailable }

func unavailableReason(err error) string {
	var u *unavailableError
	if errors.As(err, &u) {
		return u.reason
	}
	return "error"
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
	var model llm.Model
	if h.cfg.AssistantModel != nil {
		m, err := h.cfg.AssistantModel(snap.Settings)
		if err != nil {
			return nil, nil, &unavailableError{reason: "test model unavailable"}
		}
		model = m
	} else {
		selection, err := modelconfig.Select(memoryModelConfiguration(snap.Settings), modelconfig.Dependencies{
			Secrets: h.secrets, Inference: h.inference, LocalModelTag: snap.Settings.LocalModelTag, LocalPriority: inference.PriorityInteractive,
		})
		if err != nil {
			var u *modelconfig.Unavailable
			if errors.As(err, &u) {
				return nil, nil, &unavailableError{reason: u.Reason}
			}
			return nil, nil, &unavailableError{reason: "model selection failed"}
		}
		if selection.Model == nil {
			// Claude 订阅经 Claude Code 自己跑工具循环，不是 llm.Model：助手不能用它。
			return nil, nil, &unavailableError{reason: "the memory model cannot be used by the assistant"}
		}
		// 云端模型只有在用户确认过发送范围之后才会被调用。
		if selection.SendsDataOffDevice() {
			confirmed := snap.Settings.ConfirmedCloudEngine
			if confirmed == nil || *confirmed != selection.PrincipalName() {
				return nil, nil, &unavailableError{reason: "cloud engine not confirmed"}
			}
		}
		model = selection.Model
	}
	location := namedLocation(snap.Settings.PrimaryTimeZone)
	builder := assistant.NewContextBuilder(assistant.LanguageName(snap.Settings.MemoryLanguage), location)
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
