package adopt

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"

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

// apply 把 config.json 里属于 Host 的项写到 Host 的设置上。没有写的项保留 Host 的缺省值（与 Swift 的缺省值相同）。
// exportDir 是 Host 本机定时导出 Markdown 的目录：接管后由 Host 继续往原来的记忆目录导出（§8.4"不变的东西"）。
func (c swiftConfig) apply(settings *store.HostSettings, exportDir string) error {
	if len(c.ConsolidationModel) > 0 && string(c.ConsolidationModel) != "null" {
		settings.MemoryModel = append(json.RawMessage(nil), c.ConsolidationModel...)
	}
	if c.Extraction != nil && c.Extraction.ModelTag != nil {
		settings.LocalModelTag = *c.Extraction.ModelTag
	}
	if c.Memory != nil && c.Memory.Language != nil && *c.Memory.Language != "" {
		settings.MemoryLanguage = *c.Memory.Language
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
