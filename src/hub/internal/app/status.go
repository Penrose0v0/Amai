package app

import (
	"context"
	"errors"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/backup"
	"github.com/Penrose0v0/Amai/src/hub/internal/jobs"
)

// Status 是不含内容的诊断状态（doctor 打印它）：只有标识、序号、数量、时间与版本。
// 设备的名称、应用名、窗口标题、任何文字都不在里面。
type Status struct {
	Version     string    `json:"version"`
	StartedAt   time.Time `json:"started_at"`
	Socket      string    `json:"socket"`
	TCP         string    `json:"tcp"`
	Fingerprint string    `json:"fingerprint"`

	// IntegrityProblems：完整性检查（quick_check）发现的问题；为空表示正常。
	IntegrityProblems []string `json:"integrity_problems"`
	Migrations        []string `json:"migrations"`

	Devices []DeviceStatus `json:"devices"`
	// Gaps：缺口声明的总数。LatestTombstoneSeq：最新的墓碑编号。PendingRegenerations：待补做的时间范围个数。
	Gaps                 int   `json:"gaps"`
	LatestTombstoneSeq   int64 `json:"latest_tombstone_seq"`
	PendingRegenerations int   `json:"pending_regenerations"`

	Store    StoreStatus      `json:"store"`
	Counters map[string]int64 `json:"counters"`

	// Jobs：后台任务的状态（最近一轮的结果、错误类别、下一轮的时间）。
	Jobs []jobs.Status `json:"jobs"`
	// Backup：定时备份的状态。
	Backup BackupStatus `json:"backup"`
	// MCP：对外 MCP 的地址与总开关。
	MCP MCPStatus `json:"mcp"`
	// Assistant：助手是否可用（不可用时是固定的原因）。
	AssistantAvailable bool   `json:"assistant_available"`
	AssistantReason    string `json:"assistant_reason,omitempty"`
	// MemoryGeneration：是否装了记忆生成、是否正在运行。
	MemoryGenerationInstalled bool `json:"memory_generation_installed"`
	MemoryGenerationRunning   bool `json:"memory_generation_running"`
	// MemoryGenerationOffForProcess：以 --memory-generation=off 启动（本次进程不生成记忆，设置表不变）。
	MemoryGenerationOffForProcess bool `json:"memory_generation_off_for_process,omitempty"`
}

// BackupStatus 是备份的状态。只有路径、数量、时间与序号。
type BackupStatus struct {
	Dir string `json:"dir"`
	// Enabled：定时备份是否开启（设置表里的开关；没有选过时取启动配置的缺省）。手动备份不受它影响。
	Enabled         bool          `json:"enabled"`
	Keep            int           `json:"keep"`
	Interval        time.Duration `json:"interval_ns"`
	AfterErase      bool          `json:"after_erase"`
	Count           int           `json:"count"`
	Latest          *time.Time    `json:"latest,omitempty"`
	LatestTombstone int64         `json:"latest_tombstone_seq"`
	// TombstonesSinceLatest：最新的备份之后又有几个墓碑（这些删除的内容还留在备份里，直到轮换）。
	TombstonesSinceLatest int64 `json:"tombstones_since_latest"`
	// IntegrityPaused：完整性检查发现问题，定时备份暂停。
	IntegrityPaused bool `json:"integrity_paused"`
}

// MCPStatus 是对外 MCP 的状态。
type MCPStatus struct {
	Address string `json:"address"`
	Enabled bool   `json:"enabled"`
	Tokens  int    `json:"active_tokens"`
}

// DeviceStatus 是一台设备的同步状态。
type DeviceStatus struct {
	ID         string     `json:"id"`
	Platform   string     `json:"platform"`
	Roles      []string   `json:"roles"`
	Revoked    bool       `json:"revoked"`
	LastSeenAt *time.Time `json:"last_seen_at,omitempty"`
	// TombstoneAcked：设备确认处理到的墓碑编号。TombstonesBehind：还没有确认的墓碑个数（已吊销的设备不计）。
	TombstoneAcked   int64          `json:"tombstone_acked"`
	TombstonesBehind int64          `json:"tombstones_behind"`
	Gaps             int            `json:"gaps"`
	Streams          []StreamStatus `json:"streams"`
}

// StreamStatus 是一个发件流的水位与积压。
type StreamStatus struct {
	ID string `json:"id"`
	// AckedSeq：连续确认水位。
	AckedSeq int64 `json:"acked_seq"`
	// Backlog：水位之上已经到达、还在等前面的空洞被填上的记录数；Holes：这些记录之间的空洞个数。
	// 设备自己的发件箱里还有多少没上传，Host 不知道。
	Backlog int64 `json:"backlog"`
	Holes   int   `json:"holes"`
}

// StoreStatus 是存储的容量统计。只有数量与字节数。
type StoreStatus struct {
	Captures             int   `json:"captures"`
	Observations         int   `json:"observations"`
	Blocks               int   `json:"blocks"`
	DeferredObservations int   `json:"deferred_observations"`
	FileBytes            int64 `json:"file_bytes"`
	Images               int   `json:"images"`
	ImageBytes           int64 `json:"image_bytes"`
}

// Status 收集诊断状态。完整性检查的耗时随数据库大小增长。
func (h *Host) Status(ctx context.Context) (*Status, error) {
	st := h.Store
	if st == nil {
		return nil, errors.New("app: the host is shut down")
	}
	out := &Status{
		Version: Version, StartedAt: h.startedAt.UTC(),
		Socket: h.Transport.SocketPath(), TCP: h.Transport.TCPAddr(), Fingerprint: h.Identity.Fingerprint,
		IntegrityProblems: []string{}, Counters: h.Ingest.Counters(),
	}
	problems, err := st.IntegrityProblems(ctx)
	if err != nil {
		return nil, err
	}
	out.IntegrityProblems = append(out.IntegrityProblems, problems...)
	if out.Migrations, err = st.AppliedMigrations(ctx); err != nil {
		return nil, err
	}
	if out.LatestTombstoneSeq, err = st.LatestTombstoneSeq(ctx); err != nil {
		return nil, err
	}
	devices, err := st.Devices(ctx)
	if err != nil {
		return nil, err
	}
	streams, err := st.StreamStates(ctx)
	if err != nil {
		return nil, err
	}
	gaps, err := st.Gaps(ctx)
	if err != nil {
		return nil, err
	}
	out.Gaps = len(gaps)
	gapsByDevice := map[string]int{}
	for _, g := range gaps {
		gapsByDevice[g.DeviceID]++
	}
	for _, d := range devices {
		device := DeviceStatus{
			ID: d.ID, Platform: d.Platform, Roles: d.Roles, Revoked: d.RevokedAt != nil, LastSeenAt: d.LastSeenAt,
			TombstoneAcked: d.TombstoneAcked, Gaps: gapsByDevice[d.ID], Streams: []StreamStatus{},
		}
		if d.RevokedAt == nil && out.LatestTombstoneSeq > d.TombstoneAcked {
			device.TombstonesBehind = out.LatestTombstoneSeq - d.TombstoneAcked
		}
		for _, s := range streams {
			if s.DeviceID != d.ID {
				continue
			}
			stream := StreamStatus{ID: s.StreamID, AckedSeq: s.AckedSeq, Holes: len(s.ArrivedAbove)}
			for _, r := range s.ArrivedAbove {
				stream.Backlog += r.Last - r.First + 1
			}
			device.Streams = append(device.Streams, stream)
		}
		out.Devices = append(out.Devices, device)
	}
	pending, err := st.PendingRegenerations(ctx)
	if err != nil {
		return nil, err
	}
	out.PendingRegenerations = len(pending)
	statistics, err := st.Statistics(ctx)
	if err != nil {
		return nil, err
	}
	images, err := st.ImageStatistics(ctx)
	if err != nil {
		return nil, err
	}
	out.Jobs = h.Jobs.Status()
	out.Backup = BackupStatus{
		Dir: h.cfg.Backup.Dir, Enabled: h.currentBackupPolicy().Enabled, Keep: h.backupKeep(), Interval: h.backupEvery(),
		AfterErase:      h.cfg.Backup.AfterErase,
		IntegrityPaused: h.integrityFailed.Load(),
	}
	if h.cfg.Backup.Dir != "" {
		if list, err := backup.List(h.cfg.Backup.Dir); err == nil && len(list) > 0 {
			out.Backup.Count = len(list)
			latest := list[0].Manifest.CreatedAt
			out.Backup.Latest = &latest
			out.Backup.LatestTombstone = list[0].Manifest.TombstoneSeq
			out.Backup.TombstonesSinceLatest = max(out.LatestTombstoneSeq-list[0].Manifest.TombstoneSeq, 0)
		}
	}
	snap, err := st.Settings(ctx)
	if err != nil {
		return nil, err
	}
	out.MCP = MCPStatus{Address: h.mcpAddress, Enabled: snap.Settings.MCPEnabled()}
	if tokens, err := st.MCPTokens(ctx); err == nil {
		for _, t := range tokens {
			if t.RevokedAt == nil {
				out.MCP.Tokens++
			}
		}
	}
	out.AssistantAvailable, out.AssistantReason = h.assistant.available(ctx)
	out.MemoryGenerationInstalled, out.MemoryGenerationRunning = h.memgenReal, h.memgen.Running()
	out.MemoryGenerationOffForProcess = h.cfg.MemoryGenerationOff
	out.Store = StoreStatus{
		Captures: statistics.Captures, Observations: statistics.Observations, Blocks: statistics.Blocks,
		DeferredObservations: statistics.DeferredObservations, FileBytes: statistics.FileBytes,
		Images: images.Images, ImageBytes: images.ImageBytes,
	}
	return out, nil
}
