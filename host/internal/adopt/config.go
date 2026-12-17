package adopt

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"github.com/Penrose0v0/Amai/host/internal/llm/modelconfig"
	"github.com/Penrose0v0/Amai/host/internal/store"
)

// Swift 应用 config.json 里属于 Host 的项（§8.4 第 4 步）。键名与 Swift 的 AppConfiguration 相同
// （Sources/Amai/ConfigStore.swift、Sources/AmaiBridge/ObservationConfiguration.swift、Sources/AmaiMemory/MemoryDirectory.swift）。
// 属于设备的项（采集、排除规则、原始缓冲、快捷键、助手的对话模型）留在 config.json 里不动。
type swiftConfig struct {
	ConsolidationModel json.RawMessage `json:"consolidationModel"`
	Extraction         *struct {
		ModelTag *string `json:"modelTag"`
	} `json:"extraction"`
	Memory *struct {
		Root     *string `json:"root"`
		Language *string `json:"language"`
	} `json:"memory"`
	MCP *struct {
		Enabled *bool `json:"enabled"`
	} `json:"mcp"`
	Observations     map[string]json.RawMessage `json:"observations"`
	Assistant        map[string]json.RawMessage `json:"assistant"`
	MemoryGeneration *struct {
		Enabled              *bool   `json:"enabled"`
		ConfirmedCloudEngine *string `json:"confirmedCloudEngine"`
		InitialBackfillHours *int    `json:"initialBackfillHours"`
	} `json:"memoryGeneration"`
}

// defaultMemoryRoot 与 Swift 的 MemoryConfiguration.default 相同。
const defaultMemoryRoot = "~/.amai/memory"

// readSwiftConfig 读 config.json。文件不存在时 ok 为 false（全部取缺省值）。
func readSwiftConfig(path string) (swiftConfig, bool, error) {
	var c swiftConfig
	data, err := os.ReadFile(path)
	if os.IsNotExist(err) {
		return c, false, nil
	}
	if err != nil {
		return c, false, err
	}
	if err := json.Unmarshal(data, &c); err != nil {
		return c, false, fmt.Errorf("adopt: config.json is not valid: %w", err)
	}
	return c, true, nil
}

// memoryRoot 是 config.json 里的记忆目录（展开 ~）；没有写时是缺省的 ~/.amai/memory。
func (c swiftConfig) memoryRoot(home string) string {
	root := defaultMemoryRoot
	if c.Memory != nil && c.Memory.Root != nil && strings.TrimSpace(*c.Memory.Root) != "" {
		root = strings.TrimSpace(*c.Memory.Root)
	}
	if root == "~" {
		return home
	}
	if strings.HasPrefix(root, "~/") {
		return filepath.Join(home, root[2:])
	}
	return root
}

// apply 把 config.json 里属于 Host 的项写到 Host 的设置上，逐项按 Swift 的解码语义（缺字段、坏字段时的缺省值）：
//
//	consolidationModel          → 记忆模型（解码失败时 Swift 整份配置退回缺省；这里只让这一项取缺省：本机模型）
//	extraction.modelTag         → 本机模型标签（缺时 LocalInferenceBackend.defaultModelTag）
//	memory.language             → 记忆语言（只认 zh-Hans / en / ja；Swift 首次启动时已按系统语言写下）
//	memoryGeneration.*          → 开关（缺省开启）、确认过的云端引擎、初次回填小时数（缺省 24）
//	observations.*              → 文本保留期（缺省永久）、是否存图（缺省是）、图像保留期（键缺失 30 天，null 永久）、云端引擎看图（缺省否）
//	assistant.agent / cloudAcknowledged / screenUserInput → 助手的模型（坏掉时"没有选"）、云端确认（缺省否）、输入检测（缺省是）
//	mcp.enabled                 → 对外 MCP 的总开关
//	（没有对应项）              → 定时备份：关闭（v0.3.x 没有定时备份）
//
// 主时区：Swift 没有这一项，一直跟随系统时区；Host 的缺省（空）同样是 Host 进程的本地时区，一体形态下是同一台 Mac，所以不写。
// exportDir 是 Host 本机定时导出 Markdown 的目录：接管后由 Host 继续往原来的记忆目录导出（§8.4"不变的东西"）。
func (c swiftConfig) apply(settings *store.HostSettings, exportDir string) error {
	settings.MemoryModel = nil
	if len(c.ConsolidationModel) > 0 && string(c.ConsolidationModel) != "null" {
		var parsed modelconfig.Configuration
		if json.Unmarshal(c.ConsolidationModel, &parsed) == nil {
			settings.MemoryModel = append(json.RawMessage(nil), c.ConsolidationModel...)
		}
	}
	settings.LocalModelTag = modelconfig.DefaultLocalModelTag
	if c.Extraction != nil && c.Extraction.ModelTag != nil && strings.TrimSpace(*c.Extraction.ModelTag) != "" {
		settings.LocalModelTag = *c.Extraction.ModelTag
	}
	if c.Memory != nil && c.Memory.Language != nil {
		switch *c.Memory.Language {
		case "zh-Hans", "en", "ja":
			settings.MemoryLanguage = *c.Memory.Language
		}
	}
	if a := c.Assistant; a != nil {
		settings.Assistant = store.DefaultAssistantSettings()
		if raw, ok := a["agent"]; ok && string(raw) != "null" {
			// Swift：try? decodeIfPresent(AssistantModelChoice)——source 解码失败时整个选择当作"没有选"。
			var fields map[string]json.RawMessage
			if json.Unmarshal(raw, &fields) == nil {
				valid := true
				if source, ok := fields["source"]; ok && string(source) != "null" {
					var parsed modelconfig.Configuration
					valid = json.Unmarshal(source, &parsed) == nil
				}
				if valid {
					settings.Assistant.Agent = append(json.RawMessage(nil), raw...)
				}
			}
		}
		if raw, ok := a["cloudAcknowledged"]; ok {
			var v bool
			if json.Unmarshal(raw, &v) == nil {
				settings.Assistant.CloudAcknowledged = v
			}
		}
		if raw, ok := a["screenUserInput"]; ok {
			var v bool
			if json.Unmarshal(raw, &v) == nil {
				settings.Assistant.ScreenUserInput = v
			}
		}
	}
	if c.MCP != nil && c.MCP.Enabled != nil {
		settings.MCP = &store.MCPSettings{Enabled: *c.MCP.Enabled}
	}
	if g := c.MemoryGeneration; g != nil {
		if g.Enabled != nil {
			settings.MemoryGenerationEnabled = *g.Enabled
		}
		settings.ConfirmedCloudEngine = g.ConfirmedCloudEngine
		if g.InitialBackfillHours != nil {
			settings.InitialBackfillHours = *g.InitialBackfillHours
		}
	}
	o := c.Observations
	if raw, ok := o["textRetentionDays"]; ok {
		days, err := optionalInt(raw)
		if err != nil {
			return fmt.Errorf("adopt: observations.textRetentionDays: %w", err)
		}
		settings.TextRetentionDays = days
	}
	if raw, ok := o["storesImages"]; ok {
		if err := json.Unmarshal(raw, &settings.StoresImages); err != nil {
			return fmt.Errorf("adopt: observations.storesImages: %w", err)
		}
	}
	// 与 Swift 相同：键不存在时取缺省的 30 天；显式写成 null 表示永久保留。
	if raw, ok := o["imageRetentionDays"]; ok {
		days, err := optionalInt(raw)
		if err != nil {
			return fmt.Errorf("adopt: observations.imageRetentionDays: %w", err)
		}
		settings.ImageRetentionDays = days
	}
	if raw, ok := o["cloudEngineImages"]; ok {
		if err := json.Unmarshal(raw, &settings.CloudEngineImages); err != nil {
			return fmt.Errorf("adopt: observations.cloudEngineImages: %w", err)
		}
	}
	settings.MemoryExportDirectory = exportDir
	// v0.3.x 没有定时备份：接管后保持关闭（写成"用户选过"，不随启动配置的缺省变化），用户可以在设置里开启。
	scheduledBackup := false
	settings.Backup = store.BackupSettings{Enabled: &scheduledBackup}
	return nil
}

func optionalInt(raw json.RawMessage) (*int, error) {
	if string(raw) == "null" {
		return nil, nil
	}
	var n int
	if err := json.Unmarshal(raw, &n); err != nil {
		return nil, err
	}
	return &n, nil
}
