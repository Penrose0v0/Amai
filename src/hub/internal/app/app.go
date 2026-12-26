// Package app 装配 Hub：数据目录的检查与加锁、存储、Hub 身份、认证、摄入、按需分类、检索与助手、导出、对外 MCP、
// 查询服务与助手 RPC、后台任务、记忆生成的接线点，以及它们的启动顺序与优雅关闭
// （docs/host-client-architecture.md §7.2、§7.5、§11）。cmd/amai-hub 与端到端测试都从这里启动一个完整的 Hub。
//
// 启动顺序（任何一步失败都按相反的顺序关掉已经启动的部分）：
//
//	数据目录的检查与加锁 → 打开存储（失败时原文件原样保留）→ 墓碑日志的重放检查（Open 已经补完缺的删除）→
//	Hub 身份与认证 → 摄入 → 按需分类（Hub 里唯一的 privacy.Service）→ 检索索引、对话记录与助手 →
//	导出（按需构造）→ 设备操控 → 对外 MCP（同机 Unix socket 或回环地址）→ 查询服务与助手 RPC 注册到传输层并开始监听 →
//	后台任务（启动时必须先完成的：中断运行的收尾）→ 记忆生成
//
// 关闭顺序与之相反，有总时限（Shutdown 的 ctx；没有期限时 20 秒）。
package app

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"time"

	"connectrpc.com/connect"

	amaiv1 "github.com/Penrose0v0/Amai/src/hub/gen/amai/v1"
	"github.com/Penrose0v0/Amai/src/hub/gen/amai/v1/amaiv1connect"
	"github.com/Penrose0v0/Amai/src/hub/internal/adopt"
	"github.com/Penrose0v0/Amai/src/hub/internal/assistantrpc"
	"github.com/Penrose0v0/Amai/src/hub/internal/auth"
	"github.com/Penrose0v0/Amai/src/hub/internal/backup"
	"github.com/Penrose0v0/Amai/src/hub/internal/control"
	"github.com/Penrose0v0/Amai/src/hub/internal/dirlock"
	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/ingest"
	"github.com/Penrose0v0/Amai/src/hub/internal/jobs"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm/chatgptplan"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm/modelconfig"
	"github.com/Penrose0v0/Amai/src/hub/internal/mcpserver"
	"github.com/Penrose0v0/Amai/src/hub/internal/memorygen"
	"github.com/Penrose0v0/Amai/src/hub/internal/privacy"
	"github.com/Penrose0v0/Amai/src/hub/internal/query"
	"github.com/Penrose0v0/Amai/src/hub/internal/retrieval"
	"github.com/Penrose0v0/Amai/src/hub/internal/secrets"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
	"github.com/Penrose0v0/Amai/src/hub/internal/textrules"
	"github.com/Penrose0v0/Amai/src/hub/internal/transport"
)

// Version 是 Hub 的版本号。发布构建用 -ldflags "-X …/internal/app.Version=…" 写入。
var Version = "0.0.0-dev"

const (
	// RuntimeFileName：运行中的 Hub 在数据目录里写下的运行信息（权限 0600）：进程号、socket 路径、TLS 地址、证书指纹、
	// MCP 的地址。本机命令行（pair、doctor、mcp）据此找到 Hub。不含任何秘密。
	RuntimeFileName = "host.json"
	lockFileName    = dirlock.FileName
	// DefaultSocketName 是数据目录里 Unix socket 的默认文件名。
	DefaultSocketName = "host.sock"
	// DefaultMCPSocketName 是没有本机 socket 时，数据目录里对外 MCP 的 Unix socket 的默认文件名。
	DefaultMCPSocketName = "mcp.sock"
	// indexDirectory：数据目录里助手的对话记录与检索索引所在的目录（与 Swift 的 index/ 相同）。
	indexDirectory = "index"
	chatFileName   = "assistant.sqlite"
	// defaultShutdownTimeout：Shutdown 的 ctx 没有期限时的总时限。
	defaultShutdownTimeout = 20 * time.Second
)

// Capabilities 是这个 Hub 在握手里声明的能力。
var Capabilities = []string{
	"ingest.batches", "ingest.recognition_completion", "ingest.gaps", "ingest.content_refs",
	"blobs", "image/heic", "image/jpeg", "image/png",
	"query", "assistant", "mcp", "runtime_hints", "device_control",
}

// ErrSwiftDatabase：数据目录里是 Swift 应用的数据库，而启动时没有要求接管。
var ErrSwiftDatabase = errors.New("app: the data directory holds a database that belongs to the Swift app")

// ErrAdoptionPending：数据目录里有一次没有完成的接管（amai-hub adoption recover 恢复，或带接管标志重新启动）。
var ErrAdoptionPending = errors.New("app: an adoption of the Swift database did not finish; run `amai-hub adoption recover` or start again with the adopt flag")

// ErrAlreadyRunning：另一个 Hub 正在使用这个数据目录。
var ErrAlreadyRunning = errors.New("app: another hub is already using this data directory")

// AdoptionConfig 是接管的位置参数；为空的取 adopt.Options 的缺省值。
type AdoptionConfig struct {
	SwiftRoot, MemoryDir, BackupRoot string
}

// BackupConfig 是备份的启动配置：备份目录（位置），以及设置表里没有设置过时定时备份取的缺省。
// 是否运行定时备份、份数与间隔以设置表（store.BackupSettings，契约的 HubSettings.backup）为准，改了立即生效；
// 手动备份（管理端点、`amai-hub backup`）不受开关影响。
type BackupConfig struct {
	// Dir：备份目录；为空时定时与手动备份都不可用（手动备份要求给出目录）。只表示位置，不表示开启。不应在数据目录里面。
	Dir string
	// DefaultEnabled：设置表里没有选过时是否运行定时备份。缺省 false（2026-12-17 用户决定）；
	// 独立形态显式给出了备份目录时，命令行把它设为 true（docs §11.4）。
	DefaultEnabled bool
	// Keep：设置表里没有设置过时保留最近几份；为 0 时取 7。
	Keep int
	// Interval：设置表里没有设置过时两份备份之间的间隔；为 0 时取 24 小时。
	Interval time.Duration
	// AfterErase：用户删除一个时间段之后立即生成新的备份并删除更早的全部备份（docs §11.4 的 B7）。
	// 默认关闭（2026-12-16 用户决定）：备份按自然轮换保留，已删除的内容在备份里最多留存 Keep × Interval；恢复时重放删除记录。
	AfterErase bool
}

// JobsConfig 是后台任务的配置。
type JobsConfig struct {
	// Disabled：不启动周期任务（启动时必须先完成的收尾照常做）。只供测试与诊断。
	Disabled bool
	// InitialDelay：周期任务（保留期限、清扫、备份、补算向量）第一轮之前的等待；为 0 时取 1 分钟。
	// 启动时的检查（完整性、L4 重检、检索索引清理）与定时导出不等。
	InitialDelay time.Duration
	// WatchInterval：检查"有没有新的删除"的间隔（检索索引的清理、删除后的备份）；为 0 时取 30 秒。
	WatchInterval time.Duration
	// BackupDelay：定时备份第一次检查之前的等待；为 0 时取 15 分钟。启动时不立即备份：那时正有启动导出、设备补传与界面的
	// 首次读取，一份备份要读整个数据库与全部图像。
	BackupDelay time.Duration
}

// Config 是启动一个 Hub 所需的全部配置（已经由调用方从文件、环境变量与命令行合并好）。
type Config struct {
	// DataDir：数据目录（主数据库、图像、墓碑日志、Hub 身份、本地令牌）。必需。
	DataDir string
	// SocketPath：Unix socket 的路径；为空时不开。TCPAddr：TLS 的监听地址；为空时不开。两者至少开一个。
	SocketPath string
	TCPAddr    string
	// AdvertisedAddresses：配对信息里给设备的地址候选；为空时用实际的监听地址。
	AdvertisedAddresses []string
	// AdoptSwiftDatabase：数据目录里是 Swift 应用的数据库时，允许原地接管：走完整的接管流程（internal/adopt：
	// 备份、演练、接管、核对、提交点），失败时恢复到接管前。
	AdoptSwiftDatabase bool
	// Adoption：接管时 Swift 应用的根目录、记忆目录与备份位置（见 adopt.Options）。
	Adoption AdoptionConfig
	// Logger 为 nil 时用 slog.Default()。
	Logger *slog.Logger
	// Now 是可注入的时钟（测试用）；为 nil 时用 time.Now。
	Now func() time.Time
	// MaxRequestBytes、MaxBlobBytes、PerDeviceConcurrency：传输层的上限；为 0 时取传输层的默认值。
	MaxRequestBytes      int
	MaxBlobBytes         int64
	PerDeviceConcurrency int
	// WrapIngestStore 只供测试：在摄入服务与存储之间插入一层（故障注入、测试构建的摄入计数）。
	WrapIngestStore func(ingest.Store) ingest.Store

	// Secrets：凭据存储（API Key）。为 nil 时用一个空的内存实现（没有任何密钥）。
	Secrets secrets.Store
	// MCPListen：对外 MCP 的监听："unix:<路径>" 或回环地址 "127.0.0.1:<端口>"；"off" 不开；为空时与本机 socket
	// 放在一起（host.sock → host-mcp.sock；没有本机 socket 时是 <数据目录>/mcp.sock），路径太长时不开。
	// 总开关在设置表里（mcp.enabled），每次调用询问；令牌由存储层校验。
	MCPListen string
	// Backup：定时备份。
	Backup BackupConfig
	// Jobs：后台任务。
	Jobs JobsConfig
	// MemoryGeneration：记忆生成的工厂；为 nil 时用 DefaultMemoryGeneration（memorygen 的调度器，见 memorygen_adapter.go），
	// NoMemoryGeneration 是空实现。是否生成记忆由设置表里的开关决定，不在这里。
	MemoryGeneration MemoryGenerationFactory
	// MemoryGenerationOff：本次进程不运行记忆生成（`amai-hub serve --memory-generation=off`）。设置表不变；
	// 状态里 running 为 false、引擎可用性不设置，"识别人物"返回 GENERATION_DISABLED。给接管演练与截图比对用。
	MemoryGenerationOff bool
	// ExitWhenIdle 大于零时这是按需启动的 Hub（`serve --exit-when-idle`，由 `amai-hub mcp --start-hub` 在 App 没有运行时起来）：
	// 本机 socket 与对外 MCP 上没有任何连接、持续这么久之后 IdleExpired 关闭，serve 随之优雅退出。运行信息里记为 on_demand，
	// App 的监管者据此在启动自己的 Hub 之前让它退出。
	ExitWhenIdle time.Duration
	// AssistantModel 只供测试：助手设置通过了"选了模型、云端已确认"的检查之后，取代按设置构造的模型
	// （不经 modelconfig，不发起任何网络调用）。
	AssistantModel func(settings store.HubSettings) (llm.Model, error)

	// backupAfterSnapshot 只供本包的测试：备份在快照生成之后、复制图像之前调用它。
	backupAfterSnapshot func()

	// TestBuild 只供测试构建（internal/testcontrol，构建标签 amai_testcontrol）；正式构建里为 nil。
	TestBuild *TestBuildHooks
}

// Hub 是一个启动了的 Hub。
type Hub struct {
	cfg       Config
	log       *slog.Logger
	now       func() time.Time
	startedAt time.Time

	Store     *store.Store
	Auth      *auth.Service
	Identity  *auth.HubIdentity
	Ingest    *ingest.Service
	Transport *transport.Server
	Privacy   *privacy.Service
	MCP       *mcpserver.Server
	Control   *control.Controller
	Jobs      *jobs.Scheduler

	secrets secrets.Store
	// chatgpt 是 Hub 里唯一的 ChatGPT 会话（令牌在凭据存储里）：记忆生成、助手、按需分类与登录界面共用。
	chatgpt     *chatgptplan.Session
	chat        *store.ChatSessions
	recalls     *recallIndexes
	recallIndex *retrieval.Index
	mcpRecall   *mcpRecall
	assistant   *assistantHolder
	memgen      MemoryGeneration
	memgenReal  bool

	mcpListener net.Listener
	mcpAddress  string
	// idle：按需启动时的空闲计时（ExitWhenIdle 为零时为 nil）。
	idle      *idleTracker
	mcpCancel context.CancelFunc
	mcpDone   chan error

	// integrityFailed：最近一次完整性检查发现了问题。之后的定时备份跳过（不让一份坏的快照把好的备份轮换掉）。
	integrityFailed atomic.Bool
	// backupMu 串行化定时备份、删除后的备份与手动备份。
	backupMu chanMutex
	// backupTasks：手动备份的异步任务（管理端点）。
	backupTasks *backupTasks
	// backupPolicy 是生效的定时备份策略（设置表 + 启动配置的缺省）。启动时与每次设置保存之后更新。
	backupPolicy atomic.Pointer[backupPolicyState]
	// watchCursor 是删除观察的变更游标；-1 表示还没有开始。
	watchCursor atomic.Int64

	unlock func()
}

// chanMutex 是可以带 context 等待的互斥锁。
type chanMutex chan struct{}

func (m chanMutex) lock(ctx context.Context) error {
	select {
	case m <- struct{}{}:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}

func (m chanMutex) unlock() { <-m }

// Start 按顺序启动（见包注释）。任何一步失败都关掉已经启动的部分并返回错误；数据库打不开时原文件原样保留。
func Start(ctx context.Context, cfg Config) (*Hub, error) {
	if cfg.DataDir == "" {
		return nil, errors.New("app: the data directory is not configured")
	}
	if cfg.SocketPath == "" && cfg.TCPAddr == "" {
		return nil, errors.New("app: neither a unix socket nor a TCP address is configured; nothing to listen on")
	}
	h := &Hub{cfg: cfg, log: cfg.Logger, now: cfg.Now, backupMu: make(chanMutex, 1), backupTasks: newBackupTasks()}
	h.watchCursor.Store(-1)
	if cfg.ExitWhenIdle > 0 {
		clock := cfg.Now
		if clock == nil {
			clock = time.Now
		}
		h.idle = newIdleTracker(cfg.ExitWhenIdle, clock)
	}
	if h.log == nil {
		h.log = slog.Default()
	}
	if h.now == nil {
		h.now = time.Now
	}
	h.startedAt = h.now()
	// socket 路径太长是配置问题：在碰数据目录之前就说清楚。
	if cfg.SocketPath != "" {
		if err := transport.CheckSocketPath(cfg.SocketPath); err != nil {
			return nil, err
		}
	}
	mcpNetwork, mcpAddress, err := mcpListenAddress(cfg)
	if err != nil {
		return nil, err
	}

	// 一次没有完成的接管：数据库可能停在半路。带接管标志时由 adopt.Run 先恢复再重新接管，否则拒绝启动。
	if adopt.Pending(cfg.DataDir) && !cfg.AdoptSwiftDatabase {
		return nil, ErrAdoptionPending
	}
	// 接管 Swift 应用的数据库必须是明确的选择：先看来历，再决定要不要打开（打开即迁移）。
	lineage, err := store.InspectLineage(ctx, cfg.DataDir)
	if err != nil {
		return nil, fmt.Errorf("app: inspect the data directory: %w", err)
	}
	if (lineage == store.LineageSwift || adopt.Pending(cfg.DataDir)) && !cfg.AdoptSwiftDatabase {
		return nil, fmt.Errorf("%w (%s); it was left untouched. Stop the Swift app and pass the adopt flag to take it over, or choose another data directory",
			ErrSwiftDatabase, filepath.Join(cfg.DataDir, store.DatabaseFileName))
	}
	if cfg.AdoptSwiftDatabase && (lineage == store.LineageSwift || adopt.Pending(cfg.DataDir)) {
		// 完整的接管流程（§8.4）：预检、备份、演练、原地接管、核对、提交点；失败时恢复到接管前。
		report, err := adopt.Run(ctx, adopt.Options{
			DataDir: cfg.DataDir, SwiftRoot: cfg.Adoption.SwiftRoot, MemoryDir: cfg.Adoption.MemoryDir, BackupRoot: cfg.Adoption.BackupRoot,
			HostVersion: Version, Logger: h.log, Now: cfg.Now,
		})
		if err != nil {
			return nil, fmt.Errorf("app: adopt the Swift database: %w", err)
		}
		h.log.Info("adoption finished", "outcome", string(report.Outcome), "backup", report.BackupDir, "seconds", report.Seconds)
	}

	if err := os.MkdirAll(cfg.DataDir, 0o700); err != nil {
		return nil, fmt.Errorf("app: data directory: %w", err)
	}
	unlock, err := lockDataDir(filepath.Join(cfg.DataDir, lockFileName))
	if err != nil {
		return nil, err
	}
	h.unlock = unlock
	fail := func(err error) (*Hub, error) {
		shutdown, cancel := context.WithTimeout(context.WithoutCancel(ctx), defaultShutdownTimeout)
		defer cancel()
		_ = h.stop(shutdown)
		return nil, err
	}
	// 一次没有完成的恢复：数据目录处在换了一半的状态，不能服务。
	if backup.RestorePending(cfg.DataDir) {
		return fail(backup.ErrRestorePending)
	}
	// 上一次运行被打断的定时备份留下的半成品（含真实数据，可能有几 GB）：启动时就删，不等下一次备份。
	// 持有数据目录的锁：这个数据目录不会有另一份备份正在生成（离线备份同样先拿这把锁）。
	if cfg.Backup.Dir != "" {
		if removed := backup.RemoveStalePartials(cfg.Backup.Dir); removed > 0 {
			h.log.Info("removed interrupted backups", "count", removed)
		}
	}

	// 升级数据库期间的进度，直到启动结束（之后可以握手了）。上一次被杀的升级留下的先清掉。
	startup := newStartupReporter(cfg.DataDir)
	startup.finish()
	defer startup.finish()

	// 1. 存储。Open 里重放墓碑日志：日志里有、数据库里没有的墓碑在开始服务之前补完删除（崩溃、从旧快照恢复）。
	h.Store, err = store.Open(ctx, cfg.DataDir, store.Options{Logger: h.log, Now: cfg.Now, MigrationProgress: startup.progress})
	if err != nil {
		return fail(openError(cfg.DataDir, err))
	}
	if snap, err := h.Store.Settings(ctx); err != nil {
		return fail(fmt.Errorf("app: read the settings: %w", err))
	} else {
		h.refreshBackupPolicy(snap)
	}
	// "数据库是记忆的真相"的标记（AmaiDatabase+MemoryTruth.swift）。Hub 持有的库一定是真相；全新安装由 Hub 建库时
	// 没有这个标记，而 Hub 会往记忆目录导出 Markdown——Swift 的安装状态判定看到"没有标记、目录里有 .md"会当成 v0.2 的旧数据去迁移。
	// 必须在任何导出之前写好。已有标记时不改（接管来的库保留切换的时刻）。
	if switched, err := h.Store.MemoryTruthSwitchedAt(ctx); err != nil {
		return fail(fmt.Errorf("app: read the memory truth marker: %w", err))
	} else if switched == nil {
		if err := h.Store.MarkMemoryTruthDatabase(ctx, h.now()); err != nil {
			return fail(fmt.Errorf("app: write the memory truth marker: %w", err))
		}
		h.log.Info("marked the database as the memory truth")
	}
	// 2. 墓碑日志的重放检查：Open 已经让日志与墓碑表一致；这里只记下结果（编号，不含时间段）。
	if latest, err := h.Store.LatestTombstoneSeq(ctx); err != nil {
		return fail(err)
	} else {
		h.log.Info("tombstones reconciled", "latest_seq", latest)
	}

	// 3. 身份、认证、摄入。
	h.Identity, err = auth.LoadOrCreateIdentity(cfg.DataDir, h.now())
	if err != nil {
		return fail(err)
	}
	h.Auth, err = auth.New(ctx, h.Store, auth.Options{DataDir: cfg.DataDir, Now: cfg.Now})
	if err != nil {
		return fail(err)
	}
	var ingestStore ingest.Store = h.Store
	if cfg.WrapIngestStore != nil {
		ingestStore = cfg.WrapIngestStore(ingestStore)
	}
	h.Ingest = ingest.New(ingestStore, ingest.Options{Logger: h.log, Now: cfg.Now})

	// 4. 凭据、按需分类。
	h.assistant = &assistantHolder{h: h}
	base := cfg.Secrets
	if base == nil {
		base = secrets.NewMemory()
	}
	h.secrets = notifyingSecrets{Store: base, changed: h.assistant.invalidate}
	// 会话直接用底层的凭据存储：令牌刷新时的写入不必让助手重建（客户端每次调用时向会话取令牌）。
	h.chatgpt = chatgptplan.NewSession(chatgptplan.DefaultConfiguration(), base)
	privacyOptions := privacy.DefaultServiceOptions()
	privacyOptions.Logger, privacyOptions.Now = h.log, cfg.Now
	h.Privacy = privacy.NewService(h.Store, privacy.StoreDerived(h.Store), h.classifierAvailability, privacyOptions)

	// 5. 检索索引与对话记录。检索索引是可重建的缓存：打不开时删掉重建；对话记录不可重建：打不开时不删，助手照常可用但不保存记录。
	indexDir := filepath.Join(cfg.DataDir, indexDirectory)
	if h.chat, err = store.OpenChatSessions(ctx, filepath.Join(indexDir, chatFileName)); err != nil {
		h.log.Error("chat history unavailable; the file was left as it is", "error_type", errorType(err))
		h.chat = nil
	}
	// 每个访问主体一个检索索引：助手的，加上对外 MCP 各个客户端的（recall.go）。
	h.recalls = openRecallIndexes(ctx, indexDir, h.log)
	h.recallIndex = h.recalls.assistantIndex()
	h.mcpRecall = &mcpRecall{h: h}

	// 6. 记忆生成（只构造，最后才启动）。缺省是 memorygen 的调度器；开关在设置表里（memoryGenerationEnabled）。
	factory := cfg.MemoryGeneration
	if factory == nil {
		factory = DefaultMemoryGeneration
	}
	if cfg.MemoryGenerationOff {
		factory = NoMemoryGeneration
		h.log.Info("memory generation is off for this process (--memory-generation=off); the settings are unchanged")
	}
	mg, err := factory(MemoryGenerationDeps{
		Store: h.Store, Privacy: h.Privacy, ClassifierAvailability: h.classifierAvailability, Secrets: h.secrets,
		ChatGPT: h.chatgpt, StartedAt: h.startedAt, Logger: h.log, Now: h.now,
	})
	if err != nil {
		return fail(fmt.Errorf("app: memory generation: %w", err))
	}
	_, isNone := mg.(noMemoryGeneration)
	h.memgen, h.memgenReal = mg, !isNone

	// 7. 设备操控与对外 MCP。
	h.Control, err = control.New(control.Options{Store: h.Store, Logger: h.log, Now: cfg.Now})
	if err != nil {
		return fail(err)
	}
	mcpNow := cfg.Now
	if tb := cfg.TestBuild; tb != nil && tb.MCPNow != nil {
		mcpNow = tb.MCPNow
	}
	identifierKey, err := h.Identity.DeriveKey("mcp-block-identifier")
	if err != nil {
		return fail(err)
	}
	h.MCP, err = mcpserver.New(mcpserver.Options{
		IdentifierKey: identifierKey,
		Store:         h.Store, Settings: mcpSettings{h.Store}, Classifier: h.Privacy, Now: mcpNow, Version: Version, Logger: h.log,
		Location: h.settingsLocation(ctx), Recall: h.mcpRecall.source, Devices: h.Control,
	})
	if err != nil {
		return fail(err)
	}
	if mcpNetwork != "" {
		if err := h.startMCP(mcpNetwork, mcpAddress); err != nil {
			return fail(err)
		}
	}

	// 8. 传输层：内置的会话、摄入、图像上传与管理端点，加上查询服务、助手 RPC 与这里的管理端点。
	h.Jobs = jobs.New(jobs.Options{Logger: h.log, Now: cfg.Now})
	h.Transport, err = transport.New(transport.Config{
		SocketPath:          cfg.SocketPath,
		TCPAddr:             cfg.TCPAddr,
		Identity:            h.Identity,
		AdvertisedAddresses: cfg.AdvertisedAddresses,
		Auth:                h.Auth,
		Blobs:               h.Store,
		Ingest:              h.Ingest,
		Hello: transport.HelloInfo{
			HostVersion:         Version,
			Capabilities:        Capabilities,
			MinRedactionVersion: h.Ingest.MinRedactionVersion(),
			L4RulesVersion:      textrules.L4RulesVersion,
		},
		Status:       func(ctx context.Context) (any, error) { return h.Status(ctx) },
		Register:     h.register,
		RuntimeHints: h.runtimeHints,
		Logger:       h.log,
		Now:          cfg.Now,
		ConnState:    h.connState(),

		MaxRequestBytes:      cfg.MaxRequestBytes,
		MaxBlobBytes:         cfg.MaxBlobBytes,
		PerDeviceConcurrency: cfg.PerDeviceConcurrency,
	})
	if err != nil {
		return fail(err)
	}
	if err := h.Transport.Listen(); err != nil {
		h.Transport = nil
		return fail(err)
	}
	if err := h.Transport.Start(); err != nil {
		return fail(err)
	}

	// 9. 后台任务。中断运行的收尾必须在记忆生成启动之前完成。
	if err := h.registerJobs(); err != nil {
		return fail(err)
	}
	if err := h.Jobs.RunNow(ctx, jobCloseInterruptedRuns); err != nil {
		return fail(fmt.Errorf("app: close interrupted runs: %w", err))
	}
	if !cfg.Jobs.Disabled {
		h.Jobs.Start()
	}

	// 10. 记忆生成。
	if err := h.memgen.Start(context.WithoutCancel(ctx)); err != nil {
		return fail(fmt.Errorf("app: start memory generation: %w", err))
	}

	if err := h.writeRuntimeFile(); err != nil {
		return fail(err)
	}
	h.log.Info("hub started", "version", Version, "socket", h.Transport.SocketPath(), "tcp", h.Transport.TCPAddr(),
		"mcp", h.mcpAddress, "fingerprint", h.Identity.Fingerprint, "memory_generation", h.memgenReal)
	return h, nil
}

// MARK: 注册到传输层

// queryServices 是查询服务挂在 mux 上的路径（Connect 的服务前缀）。
var queryServices = []string{
	amaiv1connect.ObservationServiceName, amaiv1connect.ActivityServiceName, amaiv1connect.MemoryServiceName,
	amaiv1connect.NoteServiceName, amaiv1connect.EvidenceServiceName, amaiv1connect.PeopleServiceName,
	amaiv1connect.PrivacyServiceName, amaiv1connect.SettingsServiceName, amaiv1connect.StatusServiceName,
	amaiv1connect.ExportServiceName, amaiv1connect.ModelAccountServiceName,
}

// callerPrincipal 是查询服务的 Principals：transport 认证得出的调用方的访问主体。只有 sensor 角色的设备没有读取主体。
func callerPrincipal(ctx context.Context) (domain.Principal, bool) {
	caller, ok := auth.CallerFrom(ctx)
	if !ok || !caller.HasPrincipal {
		return domain.Principal{}, false
	}
	return caller.Principal, true
}

func (h *Hub) register(mux *http.ServeMux, s *transport.Server, options connect.HandlerOption) error {
	// 对外 MCP 也挂在 TLS 监听上：配对过的设备上的 Agent 从那里访问，凭据仍然是各自的 MCP 令牌（ADR-0027）。
	mux.Handle(mcpserver.EndpointPath, h.MCP.NetworkHandler())

	// 查询服务：挂在子 mux 上，Connect 的路径直接转过去（拦截器在 options 里），图像端点先过同样的认证。
	sub := http.NewServeMux()
	deps := query.Deps{
		Store: h.Store, Principals: query.PrincipalFunc(callerPrincipal), Secrets: h.secrets,
		GenerationRunning: h.memgen.Running, SettingsChanged: h.settingsChanged, Now: h.cfg.Now, Logger: h.log,
		ChatGPT:          h.chatgpt,
		DetectClaudeCode: query.DefaultClaudeCodeDetector(filepath.Join(h.cfg.DataDir, claudeWorkDirectory)),
		ModelDependencies: func() modelconfig.Dependencies {
			return modelconfig.Dependencies{Secrets: h.secrets, ChatGPT: h.chatgpt}
		},
		AssistantStatus: h.assistant.status,
		Backup:          query.BackupDefaults{Directory: h.cfg.Backup.Dir, Policy: h.backupFallback()},
	}
	if h.memgenReal {
		deps.IdentifyPeople = h.memgen.IdentifyPeople
		if reporter, ok := h.memgen.(memoryGenerationReporter); ok {
			deps.GenerationReport = reporter.Report
		}
	}
	if h.cfg.MemoryGenerationOff {
		deps.IdentifyPeople = func(context.Context) (amaiv1.IdentifyPeopleResult, error) {
			return amaiv1.IdentifyPeopleResult_IDENTIFY_PEOPLE_RESULT_GENERATION_DISABLED, nil
		}
	}
	interceptors := []connect.Interceptor{jobStatusHeader{h}}
	if tb := h.cfg.TestBuild; tb != nil {
		if tb.Principal != nil {
			deps.Principals = query.PrincipalFunc(func(ctx context.Context) (domain.Principal, bool) {
				if p, ok := tb.Principal(ctx); ok {
					return p, true
				}
				return callerPrincipal(ctx)
			})
		}
		interceptors = append(interceptors, tb.QueryInterceptors...)
	}
	if err := query.Register(sub, deps, options, connect.WithInterceptors(interceptors...)); err != nil {
		return err
	}
	for _, name := range queryServices {
		mux.Handle("/"+name+"/", sub)
	}
	mux.Handle("GET "+query.ImagePathPrefix+"{id}/image", s.Authenticated("GET /v1/observations/image", sub))

	// 助手 RPC。
	handler, err := assistantrpc.New(assistantrpc.Options{
		Assistant: h.assistant.get, Chat: h.chat, Logger: h.log,
		Caller: func(ctx context.Context) (assistantrpc.Caller, bool) {
			caller, ok := auth.CallerFrom(ctx)
			if !ok {
				return assistantrpc.Caller{}, false
			}
			return assistantrpc.Caller{DeviceID: caller.Device.ID, Owner: caller.Device.HasRole(auth.RoleOwner)}, true
		},
		OnTurn: h.memgen.AssistantTurn,
	})
	if err != nil {
		return err
	}
	handler.Register(mux, options)
	h.Control.Register(mux, options)

	h.registerAdmin(mux, s)
	if tb := h.cfg.TestBuild; tb != nil && tb.Register != nil {
		if err := tb.Register(h, mux, options); err != nil {
			return fmt.Errorf("app: test build services: %w", err)
		}
	}
	return nil
}

// TestBuildHooks 是测试构建（internal/testcontrol）对正式装配的全部改动。正式构建不设置它。
type TestBuildHooks struct {
	// Principal 在查询服务里先于正式的判定取读取主体（测试构建的 Amai-Test-Principal）；ok=false 时用正式的判定。
	Principal func(ctx context.Context) (domain.Principal, bool)
	// QueryInterceptors 加在正式的查询服务上，位于正式的拦截器之后。
	QueryInterceptors []connect.Interceptor
	// Register 在正式的服务之后再挂测试构建自己的服务。options 是传输层统一的处理器选项。
	Register func(h *Hub, mux *http.ServeMux, options connect.HandlerOption) error
	// MCPNow 是对外 MCP 的"现在"（`today` / `yesterday` 的解析与检索的时间衰减）。评测在合成场景的时间上让外部 Agent 提问，
	// 与助手问答的固定时钟相同（docs/benchmark.md §7.8）。nil 时用 Config.Now。
	MCPNow func() time.Time
	// WrapClassifierModel 包住正式的按需分类用的模型（数调用次数）。
	WrapClassifierModel func(llm.Model) llm.Model
	// Classifier 代替正式的按需分类的分类器（不调用模型的替身）；nil 时按设置里的记忆模型。
	Classifier func() privacy.Availability
}

// runtimeHints 处理同机 Node 上报的运行时提示（传输层已确认它来自本机 socket 上的同一用户）。
// 返回提示的有效期：与调度器判断提示是否过期所用的相同。
func (h *Hub) runtimeHints(_ context.Context, report *amaiv1.ReportRuntimeHintsRequest) (time.Duration, error) {
	if !h.memgenReal {
		return 0, ErrMemoryGenerationUnavailable
	}
	h.memgen.SetRuntimeHints(runtimeHintsFrom(report, h.now()))
	return memorygen.DefaultHintTTL, nil
}

// jobStatusHeader 在 StatusService.GetStatus 的响应头里带上失败的后台任务与错误类别（Amai-Job-Errors: 名称=类别,…）。
// GetStatusResponse 里还没有这一项（契约变更另提）：在那之前 Node 经响应头读到。只有任务名与类别。
type jobStatusHeader struct{ h *Hub }

// JobErrorsHeader 是带失败任务的响应头名。
const JobErrorsHeader = "Amai-Job-Errors"

func (j jobStatusHeader) WrapUnary(next connect.UnaryFunc) connect.UnaryFunc {
	return func(ctx context.Context, req connect.AnyRequest) (connect.AnyResponse, error) {
		response, err := next(ctx, req)
		if err == nil && response != nil && req.Spec().Procedure == amaiv1connect.StatusServiceGetStatusProcedure {
			var failed []string
			for _, st := range j.h.Jobs.Status() {
				if st.LastResult == "failed" {
					failed = append(failed, st.Name+"="+st.LastErrorCategory)
				}
			}
			if len(failed) > 0 {
				response.Header().Set(JobErrorsHeader, strings.Join(failed, ","))
			}
		}
		return response, err
	}
}

func (j jobStatusHeader) WrapStreamingClient(next connect.StreamingClientFunc) connect.StreamingClientFunc {
	return next
}

func (j jobStatusHeader) WrapStreamingHandler(next connect.StreamingHandlerFunc) connect.StreamingHandlerFunc {
	return next
}

// settingsChanged 在设置保存之后调用（查询服务的 UpdateSettings / SetRetention 等，以及管理端点）：
// 保留期限、导出目录、定时备份立即生效（触发对应的任务），助手按新的模型与语言重建，记忆生成得到通知。MCP 的总开关每次调用都读设置表，不需要通知。
func (h *Hub) settingsChanged(snapshot store.SettingsSnapshot) {
	h.assistant.invalidate()
	backupChanged := h.refreshBackupPolicy(snapshot)
	if h.Jobs != nil {
		for _, name := range []string{jobTextRetention, jobImageRetention, jobMarkdownExport} {
			h.Jobs.Trigger(name)
		}
		// 定时备份的开关、份数或间隔变了：立即检查一次（刚开启、而最近一份比间隔更旧时现在就备份；关闭时什么都不做）。
		if backupChanged && h.cfg.Backup.Dir != "" {
			h.Jobs.Trigger(jobBackup)
		}
	}
	h.memgen.SettingsChanged(snapshot)
}

// settingsLocation 是 MCP 的时区（今天、昨天的解析）：设置里的主时区。启动时读一次。
func (h *Hub) settingsLocation(ctx context.Context) *time.Location {
	snap, err := h.Store.Settings(ctx)
	if err != nil {
		return time.Local
	}
	return location(snap.Settings.PrimaryTimeZone)
}

// mcpSettings 让 MCP 的总开关读设置表（每次工具调用都读，改设置后立即生效；读不出来时拒绝）。
type mcpSettings struct{ store *store.Store }

func (m mcpSettings) MCPEnabled(ctx context.Context) (bool, error) {
	snap, err := m.store.Settings(ctx)
	if err != nil {
		return false, err
	}
	return snap.Settings.MCPEnabled(), nil
}

// MARK: 对外 MCP

func mcpListenAddress(cfg Config) (network, address string, err error) {
	switch value := cfg.MCPListen; {
	case value == "off":
		return "", "", nil
	case value == "":
		// 缺省：与本机 socket 放在一起（<socket 去掉扩展名>-mcp.sock）；没有本机 socket 时在数据目录里。
		path := filepath.Join(cfg.DataDir, DefaultMCPSocketName)
		if cfg.SocketPath != "" {
			path = strings.TrimSuffix(cfg.SocketPath, filepath.Ext(cfg.SocketPath)) + "-mcp.sock"
		}
		if transport.CheckSocketPath(path) != nil {
			// 缺省的路径太长：不开对外 MCP（不因为一个可选的功能拒绝启动），启动日志里说明。
			return "", "", nil
		}
		return "unix", path, nil
	case strings.HasPrefix(value, "unix:"):
		path := strings.TrimPrefix(value, "unix:")
		if !filepath.IsAbs(path) {
			return "", "", errors.New("app: the MCP socket path must be absolute")
		}
		if err := transport.CheckSocketPath(path); err != nil {
			return "", "", err
		}
		return "unix", path, nil
	default:
		host, _, err := net.SplitHostPort(value)
		if err != nil {
			return "", "", fmt.Errorf("app: MCP address %q: %w", value, err)
		}
		// 对外 MCP 只在本机：外部 Agent 与 Hub 在同一台机器上。
		if ip := net.ParseIP(host); host != "localhost" && (ip == nil || !ip.IsLoopback()) {
			return "", "", fmt.Errorf("app: the MCP address must be a loopback address, not %q", value)
		}
		return "tcp", value, nil
	}
}

func (h *Hub) startMCP(network, address string) error {
	if network == "unix" {
		_ = os.Remove(address)
	}
	listener, err := net.Listen(network, address)
	if err != nil {
		return fmt.Errorf("app: MCP listen: %w", err)
	}
	if network == "unix" {
		// 只有当前用户可以连接；令牌另外校验。
		if err := os.Chmod(address, 0o600); err != nil {
			_ = listener.Close()
			return fmt.Errorf("app: MCP socket permissions: %w", err)
		}
		h.mcpAddress = "unix:" + address
	} else {
		h.mcpAddress = "http://" + listener.Addr().String() + mcpserver.EndpointPath
	}
	h.mcpListener = listener
	h.MCP.ConnState = h.connState()
	ctx, cancel := context.WithCancel(context.Background())
	h.mcpCancel = cancel
	h.mcpDone = make(chan error, 1)
	go func() { h.mcpDone <- h.MCP.Serve(ctx, listener) }()
	return nil
}

// MCPAddress 是对外 MCP 的地址（`amai-hub mcp --url` 的取值）；没有开时为空。
func (h *Hub) MCPAddress() string { return h.mcpAddress }

// MARK: 运行信息

// RuntimeInfo 是 host.json 的内容。
type RuntimeInfo struct {
	PID         int       `json:"pid"`
	Version     string    `json:"version"`
	Socket      string    `json:"socket"`
	TCP         string    `json:"tcp"`
	Fingerprint string    `json:"fingerprint"`
	MCP         string    `json:"mcp,omitempty"`
	StartedAt   time.Time `json:"started_at"`
	// OnDemand：按需启动的 Hub（空闲后自行退出）。App 的监管者见到它时让它退出，再启动自己的 Hub。
	OnDemand bool `json:"on_demand,omitempty"`
}

func (h *Hub) writeRuntimeFile() error {
	info := RuntimeInfo{
		PID: os.Getpid(), Version: Version, Socket: h.Transport.SocketPath(), TCP: h.Transport.TCPAddr(),
		Fingerprint: h.Identity.Fingerprint, MCP: h.mcpAddress, StartedAt: h.startedAt.UTC(), OnDemand: h.idle != nil,
	}
	data, err := json.MarshalIndent(info, "", "  ")
	if err != nil {
		return err
	}
	path := filepath.Join(h.cfg.DataDir, RuntimeFileName)
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, append(data, '\n'), 0o600); err != nil {
		return fmt.Errorf("app: write the runtime file: %w", err)
	}
	if err := os.Rename(tmp, path); err != nil {
		_ = os.Remove(tmp)
		return fmt.Errorf("app: write the runtime file: %w", err)
	}
	return nil
}

// ReadRuntimeInfo 读出数据目录里运行中的 Hub 的运行信息。
func ReadRuntimeInfo(dataDir string) (RuntimeInfo, error) {
	var info RuntimeInfo
	data, err := os.ReadFile(filepath.Join(dataDir, RuntimeFileName))
	if err != nil {
		return info, err
	}
	if err := json.Unmarshal(data, &info); err != nil {
		return info, fmt.Errorf("app: the runtime file is unreadable: %w", err)
	}
	return info, nil
}

// Wait 等到传输层停止服务（正常关闭返回 nil）。
func (h *Hub) Wait() error { return h.Transport.Wait() }

// Shutdown 优雅关闭，按启动的相反顺序：记忆生成 → 后台任务 → 传输层（停止接收、等在途的请求）→ 对外 MCP →
// 助手 → 按需分类 → 检索索引与对话记录 → 存储 → 放开数据目录。整个过程以 ctx 的期限为总时限（没有期限时 20 秒）；
// 到期时剩下的步骤仍然执行，只是不再等待。
func (h *Hub) Shutdown(ctx context.Context) error {
	if _, ok := ctx.Deadline(); !ok {
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(ctx, defaultShutdownTimeout)
		defer cancel()
	}
	if h.idle != nil {
		h.idle.close()
	}
	err := h.stop(ctx)
	h.log.Info("hub stopped")
	return err
}

func (h *Hub) stop(ctx context.Context) error {
	var errs []error
	if h.memgen != nil {
		if err := h.memgen.Stop(ctx); err != nil {
			errs = append(errs, fmt.Errorf("app: stop memory generation: %w", err))
		}
	}
	if h.Jobs != nil {
		if err := h.Jobs.Stop(ctx); err != nil {
			errs = append(errs, err)
		}
	}
	// 进行中的手动备份：取消（生成到一半的目录由 backup.Create 删掉），在关掉存储之前等它结束。
	if h.backupTasks != nil {
		h.backupTasks.stop(ctx)
	}
	// 常开的流不会自己结束：先结束它们，传输层才能等到在途的请求都完成。
	if h.Control != nil {
		h.Control.Close()
	}
	if h.Transport != nil {
		if err := h.Transport.Shutdown(ctx); err != nil {
			errs = append(errs, fmt.Errorf("app: shutdown: %w", err))
		}
	}
	if h.mcpCancel != nil {
		h.mcpCancel()
		select {
		case err := <-h.mcpDone:
			if err != nil {
				errs = append(errs, fmt.Errorf("app: MCP: %w", err))
			}
		case <-ctx.Done():
			_ = h.mcpListener.Close()
		}
		if strings.HasPrefix(h.mcpAddress, "unix:") {
			_ = os.Remove(strings.TrimPrefix(h.mcpAddress, "unix:"))
		}
		h.mcpCancel = nil
	}
	if h.assistant != nil {
		h.assistant.close()
	}
	if classification := h.Privacy; classification != nil {
		done := make(chan struct{})
		go func() {
			classification.Close()
			close(done)
		}()
		select {
		case <-done:
		case <-ctx.Done():
			errs = append(errs, errors.New("app: privacy classification did not stop in time"))
		}
		h.Privacy = nil
	}
	if h.recalls != nil {
		h.recalls.close()
		h.recalls, h.recallIndex = nil, nil
	}
	if h.chat != nil {
		_ = h.chat.Close()
		h.chat = nil
	}
	if h.cfg.DataDir != "" && h.Transport != nil {
		_ = os.Remove(filepath.Join(h.cfg.DataDir, RuntimeFileName))
		// 本地令牌只在这次运行里有效：不留一个已经作废的令牌在盘上。
		_ = os.Remove(filepath.Join(h.cfg.DataDir, auth.LocalTokenFileName))
	}
	h.release()
	return errors.Join(errs...)
}

// release 关掉存储并放开数据目录的锁。
func (h *Hub) release() {
	if h.Store != nil {
		if err := h.Store.Close(); err != nil {
			h.log.Error("closing the store failed", "error_kind", fmt.Sprintf("%T", err))
		}
		h.Store = nil
	}
	if h.unlock != nil {
		h.unlock()
		h.unlock = nil
	}
}

func errorType(err error) string {
	if err == nil {
		return ""
	}
	for u := errors.Unwrap(err); u != nil; u = errors.Unwrap(err) {
		err = u
	}
	return fmt.Sprintf("%T", err)
}

// connState 是给两个 http.Server 的连接状态钩子；不是按需启动时为 nil。
func (h *Hub) connState() func(net.Conn, http.ConnState) {
	if h.idle == nil {
		return nil
	}
	return h.idle.connState
}
