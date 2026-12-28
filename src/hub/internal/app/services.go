package app

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm/modelconfig"
	"github.com/Penrose0v0/Amai/src/hub/internal/privacy"
	"github.com/Penrose0v0/Amai/src/hub/internal/secrets"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// MARK: 模型的选择

// memoryModelConfiguration 解析设置里的记忆模型配置；为空或解不出来时是缺省（未配置）。
func memoryModelConfiguration(settings store.HubSettings) modelconfig.Configuration {
	config := modelconfig.Default()
	if len(settings.MemoryModel) > 0 {
		if err := json.Unmarshal(settings.MemoryModel, &config); err != nil {
			config = modelconfig.Default()
		}
	}
	return config
}

// classifierAvailability 是按需分类的 Resolver：每次请求前按当前的记忆模型给出分类器（ADR-0015：分类用记忆模型）。
func (h *Hub) classifierAvailability(ctx context.Context) privacy.Availability {
	var wrapModel func(llm.Model) llm.Model
	if tb := h.cfg.TestBuild; tb != nil {
		if tb.Classifier != nil {
			return tb.Classifier()
		}
		wrapModel = tb.WrapClassifierModel
	}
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
		WrapModel:          wrapModel,
	})
}

// MARK: 时区

// namedLocation 给出一个具名的时区（不能是 time.Local）：设置里的主时区；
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

// notifyingSecrets 在凭据被写入或删除时通知 Hub（换了向量服务的 API Key 之后检索来源要重建）。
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
