package store

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"path/filepath"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// Hub 的设置（docs/host-client-architecture.md §5.7）：记忆模型、记忆语言、主时区、保留期限、记忆生成开关、
// 云端引擎的确认与图像开关。今天它们在 App 的 config.json 里（AppModel 的 applyXxx 整文件读写、没有跨进程协调）；
// Hub 化之后存在主数据库的 host_settings 表里：一份 JSON 文档加单调递增的版本号，修改按版本做乐观并发控制，
// 与其他写入一样推进变更序号（ChangeSettings）。
//
// **不含任何密钥**：API Key 与 ChatGPT 令牌只在凭据存储（internal/secrets）里。
//
// JSON 的键与 Swift 的 config.json 相同（consolidationModel、textRetentionDays …），便于接管时原样导入。

// HubSettings 是 Hub 的设置。用 DefaultHubSettings 取得缺省值；解码时缺的字段保留缺省值。
type HubSettings struct {
	// MemoryModel：记忆模型的来源与参数（modelconfig.Configuration 的 JSON）。为空表示缺省（未配置）。
	// 存储层不解析它：解析与校验在上层（modelconfig 不属于存储层的依赖）。
	// 旧版本还有 `localModelTag`（已移除的内置本机模型的标签）：解码时忽略，下次写入时不再写出。
	MemoryModel json.RawMessage `json:"consolidationModel,omitempty"`
	// MemoryLanguage：zh-Hans | en | ja。
	MemoryLanguage string `json:"memoryLanguage"`
	// PrimaryTimeZone：IANA 时区名；为空表示 Hub 进程的本地时区。
	PrimaryTimeZone string `json:"primaryTimeZone"`
	// TextRetentionDays：感知文字的保留天数；nil 表示永久保留（缺省）。
	TextRetentionDays *int `json:"textRetentionDays"`
	// StoresImages：是否保存画面。缺省 true。
	StoresImages bool `json:"storesImages"`
	// ImageRetentionDays：画面的保留天数；nil 表示永久保留。缺省 30。
	ImageRetentionDays *int `json:"imageRetentionDays"`
	// MemoryGenerationEnabled：是否生成记忆。缺省 true。
	MemoryGenerationEnabled bool `json:"memoryGenerationEnabled"`
	// ConfirmedCloudEngine：用户确认过发送范围的云端引擎（访问主体名）。
	ConfirmedCloudEngine *string `json:"confirmedCloudEngine"`
	// InitialBackfillHours：第一次运行时往回处理多少小时（0–168）。缺省 24。
	InitialBackfillHours int `json:"initialBackfillHours"`
	// CloudEngineImages：是否允许把图像发给云端引擎。缺省 false。
	CloudEngineImages bool `json:"cloudEngineImages"`
	// MCP：对外只读 MCP 的设置（Swift config.json 的 `mcp`）。为 nil 表示缺省：关闭。
	// 契约（proto 的 HubSettings）里还没有这一项：现在经 Hub 的管理端点修改。
	MCP *MCPSettings `json:"mcp,omitempty"`
	// MemoryExportDirectory：Hub 本机定时导出 Markdown 的目录（绝对路径）；为空表示不在 Hub 本机导出
	// （Node 经 ExportService 取走后自己落盘）。契约里还没有这一项：现在经 Hub 的管理端点修改。
	MemoryExportDirectory string `json:"memoryExportDirectory,omitempty"`
	// Assistant：助手的模型、云端确认与用户输入的检测开关（Swift config.json 的 assistant 段里的同名三项）。
	Assistant AssistantSettings `json:"assistant"`
	// Backup：定时备份的开关、份数与间隔（2026-12-17 追加）。Swift 的 config.json 里没有这一段（v0.3.x 没有定时备份）。
	Backup BackupSettings `json:"backup"`
	// Embedding：语义检索用的外部向量服务（2026-12-20 追加，docs/project-structure-plan.md §5）。缺省没有配置：检索只用关键词。
	Embedding EmbeddingSettings `json:"embedding"`
	// AssistantAccessSet：助手的授权已经设定过（SyncAssistantGrants、InitAssistantGrants 写入）。授权本身在授权表里；
	// 这一项区分"用户撤销了全部授权"与"还没有人设定过"，后一种情况才接受 Hub 本机 App 给出的初始值（2026-12-26 追加）。
	AssistantAccessSet bool `json:"assistantAccessSet,omitempty"`
}

// EmbeddingSettings 是外部向量服务（OpenAI 兼容的 `/embeddings`）的设置。API Key 不在这里（凭据存储里的 `embedding`），可以没有。
type EmbeddingSettings struct {
	// BaseURL：服务地址，例如 `http://localhost:11434/v1`（Ollama）、`https://api.openai.com/v1`。为空表示没有配置。
	BaseURL string `json:"baseURL,omitempty"`
	// Model：模型名。为空表示没有配置。
	Model string `json:"model,omitempty"`
	// ConfirmedRemote：用户确认过"把检索的文字发给这个远程服务"的服务地址。服务在本机时不需要确认；
	// 换了地址要重新确认（与云端引擎的确认一样按接收方记录）。
	ConfirmedRemote string `json:"confirmedRemote,omitempty"`
}

// IsConfigured：地址与模型都有。
func (e EmbeddingSettings) IsConfigured() bool { return e.BaseURL != "" && e.Model != "" }

// Remote：已配置，并且服务不在本机（检索的文字会离开本机）。
func (e EmbeddingSettings) Remote() bool { return e.IsConfigured() && !domain.IsOnDeviceURL(e.BaseURL) }

// Usable：已配置，并且服务在本机、或用户确认过这个远程地址。
func (e EmbeddingSettings) Usable() bool {
	return e.IsConfigured() && (!e.Remote() || e.ConfirmedRemote == e.BaseURL)
}

// BackupSettings 是定时备份的设置（docs/host-client-architecture.md §11.4）。备份目录不在这里：它是 Hub 的启动配置
// （一体形态下由 App 的监管器决定位置），设置表只决定"要不要定时备份、留几份、隔多久"。手动备份不受这里的开关影响。
//
// 每一项都可以"没有设置过"：没有设置过时取 Hub 启动配置给出的缺省（BackupPolicy），设置过以后以设置表为准。
type BackupSettings struct {
	// Enabled：是否运行定时备份。nil 表示用户没有选过，取启动配置的缺省：一体形态与没有显式给出备份目录的独立形态是关闭，
	// 独立形态显式给出了备份目录时是开启（docs §11.4）。接管 v0.3.x 时写成 false（v0.3.x 没有定时备份）。
	Enabled *bool `json:"enabled,omitempty"`
	// Keep：保留最近几份（1–1000）；0 表示没有设置过（取启动配置的 backup_keep，缺省 7）。
	Keep int `json:"keep,omitempty"`
	// IntervalHours：两份之间的小时数（1–8760）；0 表示没有设置过（取启动配置的 backup_interval_hours，缺省 24）。
	IntervalHours int `json:"intervalHours,omitempty"`
}

// BackupPolicy 是生效的定时备份策略：设置表里设置过的项，加上启动配置给出的其余缺省。
type BackupPolicy struct {
	Enabled  bool
	Keep     int
	Interval time.Duration
}

// DefaultBackupPolicy 是启动配置什么都没有给出时的策略：关闭、7 份、24 小时（2026-12-17 用户决定：定时备份默认关闭）。
func DefaultBackupPolicy() BackupPolicy {
	return BackupPolicy{Enabled: false, Keep: 7, Interval: 24 * time.Hour}
}

// 份数与间隔的上限，与启动配置的校验相同。
const (
	MaxBackupKeep          = 1000
	MaxBackupIntervalHours = 24 * 365
)

// Resolve 是按这份设置生效的策略；fallback 是启动配置给出的缺省。
// fallback 里没有给出的份数与间隔取 DefaultBackupPolicy。
func (b BackupSettings) Resolve(fallback BackupPolicy) BackupPolicy {
	out := fallback
	if out.Keep <= 0 {
		out.Keep = DefaultBackupPolicy().Keep
	}
	if out.Interval <= 0 {
		out.Interval = DefaultBackupPolicy().Interval
	}
	if b.Enabled != nil {
		out.Enabled = *b.Enabled
	}
	if b.Keep > 0 {
		out.Keep = b.Keep
	}
	if b.IntervalHours > 0 {
		out.Interval = time.Duration(b.IntervalHours) * time.Hour
	}
	return out
}

// AssistantSettings 是助手的设置。键与 Swift 的 AssistantConfiguration 相同（agent、cloudAcknowledged、screenUserInput），
// 访问授权（memoryAccess）在授权表里、快捷键在设备上，都不在这里。
type AssistantSettings struct {
	// Agent：助手模型的选择（AssistantModelChoice 的 JSON：{"source": <模型配置>, "localModelTag": "..."}）。
	// 为空表示还没有选，助手不可用（没有默认值）。存储层不解析它（与 MemoryModel 相同）。
	Agent json.RawMessage `json:"agent,omitempty"`
	// CloudAcknowledged：用户确认过云端助手的发送范围。与记忆引擎的确认（ConfirmedCloudEngine）分开。
	CloudAcknowledged bool `json:"cloudAcknowledged"`
	// ScreenUserInput：用户亲手输入的内容是否也经过 L4 检测。缺省 true（2026-11-27 确认）。
	ScreenUserInput bool `json:"screenUserInput"`
}

// DefaultAssistantSettings 与 Swift 的 AssistantConfiguration.default 的这三项相同。
func DefaultAssistantSettings() AssistantSettings { return AssistantSettings{ScreenUserInput: true} }

// MCPSettings 是对外 MCP 的设置。
type MCPSettings struct {
	// Enabled 是总开关。关闭时全部工具拒绝。
	Enabled bool `json:"enabled"`
}

// MCPEnabled 报告对外 MCP 是否打开。
func (h HubSettings) MCPEnabled() bool { return h.MCP != nil && h.MCP.Enabled }

// DefaultImageRetentionDays 与 Swift 的 ObservationConfiguration.defaultImageRetentionDays 相同。
const DefaultImageRetentionDays = 30

// DefaultHubSettings 是从未修改过时的设置。与 Swift 的各配置段的 default 相同。
func DefaultHubSettings() HubSettings {
	days := DefaultImageRetentionDays
	return HubSettings{
		MemoryLanguage:          "zh-Hans",
		StoresImages:            true,
		ImageRetentionDays:      &days,
		MemoryGenerationEnabled: true,
		InitialBackfillHours:    24,
		Assistant:               DefaultAssistantSettings(),
	}
}

// Validate 检查取值的范围。说明里只有字段名。时区与语言、模型参数的合法性由上层检查。
func (h HubSettings) Validate() error {
	if h.TextRetentionDays != nil && *h.TextRetentionDays <= 0 {
		return errors.New("textRetentionDays must be positive")
	}
	if h.ImageRetentionDays != nil && *h.ImageRetentionDays <= 0 {
		return errors.New("imageRetentionDays must be positive")
	}
	if h.InitialBackfillHours < 0 || h.InitialBackfillHours > 168 {
		return errors.New("initialBackfillHours must be within 0–168")
	}
	if len(h.MemoryModel) > 0 && !json.Valid(h.MemoryModel) {
		return errors.New("consolidationModel is not valid JSON")
	}
	if len(h.Assistant.Agent) > 0 && !json.Valid(h.Assistant.Agent) {
		return errors.New("assistant.agent is not valid JSON")
	}
	if h.Backup.Keep < 0 || h.Backup.Keep > MaxBackupKeep {
		return errors.New("backup.keep must be within 1–1000")
	}
	if h.Backup.IntervalHours < 0 || h.Backup.IntervalHours > MaxBackupIntervalHours {
		return errors.New("backup.intervalHours must be within 1–8760")
	}
	if h.MemoryExportDirectory != "" && !filepath.IsAbs(h.MemoryExportDirectory) {
		return errors.New("memoryExportDirectory must be an absolute path")
	}
	return nil
}

// SettingsSnapshot 是某一时刻的设置与它的版本号。
type SettingsSnapshot struct {
	Settings HubSettings
	// Version：从 0 开始，每次修改加 1。
	Version int64
	// UpdatedAt：最后一次修改的时刻；从未修改过时为 nil。
	UpdatedAt *time.Time
}

// ErrSettingsVersionConflict：修改时给出的版本号不是当前版本（别人先改了）。调用方重新读取后再改。
var ErrSettingsVersionConflict = errors.New("store: settings version conflict")

// Settings 读取当前设置。只有设置，不含内容数据与密钥，不带访问主体（调用方负责只给 owner）。
func (s *Store) Settings(ctx context.Context) (SettingsSnapshot, error) {
	var snap SettingsSnapshot
	err := s.read(ctx, func(tx *sql.Tx) error {
		var err error
		snap, err = readSettings(tx)
		return err
	})
	if err != nil {
		return SettingsSnapshot{}, fmt.Errorf("store: settings: %w", err)
	}
	return snap, nil
}

// UpdateSettings 在一个事务里读出当前设置、交给 change 修改、校验并写回，版本号加 1。
// expectedVersion 不是当前版本时返回 ErrSettingsVersionConflict，什么都不写。change 返回错误时也不写。
func (s *Store) UpdateSettings(
	ctx context.Context, expectedVersion int64, change func(*HubSettings) error, now time.Time,
) (SettingsSnapshot, error) {
	var snap SettingsSnapshot
	err := s.write(ctx, func(tx *sql.Tx) error {
		current, err := readSettings(tx)
		if err != nil {
			return err
		}
		if current.Version != expectedVersion {
			return ErrSettingsVersionConflict
		}
		updated := current.Settings
		if err := change(&updated); err != nil {
			return err
		}
		if err := updated.Validate(); err != nil {
			return errors.Join(ErrInvalidSettings, err)
		}
		document, err := json.Marshal(updated)
		if err != nil {
			return err
		}
		if _, err := tx.Exec("UPDATE host_settings SET version = version + 1, document = ?, updated_at = ? WHERE id = 1",
			string(document), toUnix(now)); err != nil {
			return err
		}
		at := fromUnix(toUnix(now))
		snap = SettingsSnapshot{Settings: updated, Version: current.Version + 1, UpdatedAt: &at}
		return nil
	})
	if err != nil {
		return SettingsSnapshot{}, err
	}
	return snap, nil
}

// ErrInvalidSettings：设置的取值不合法（Validate 失败）。errors.Is 可判断；说明里只有字段名。
var ErrInvalidSettings = errors.New("store: invalid settings")

func readSettings(tx *sql.Tx) (SettingsSnapshot, error) {
	var (
		version  int64
		document string
		updated  sql.NullFloat64
	)
	if err := tx.QueryRow("SELECT version, document, updated_at FROM host_settings WHERE id = 1").Scan(&version, &document, &updated); err != nil {
		return SettingsSnapshot{}, err
	}
	settings := DefaultHubSettings()
	// 文档里缺的键保留缺省值；认不出的键忽略。文档坏了时退回缺省值而不是让 Hub 起不来。
	if err := json.Unmarshal([]byte(document), &settings); err != nil {
		settings = DefaultHubSettings()
	}
	snap := SettingsSnapshot{Settings: settings, Version: version}
	if updated.Valid {
		t := fromUnix(updated.Float64)
		snap.UpdatedAt = &t
	}
	return snap, nil
}
