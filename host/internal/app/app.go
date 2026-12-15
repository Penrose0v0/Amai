// Package app 装配 Host：数据目录的检查与加锁、存储、Host 身份、认证、摄入服务与传输层，以及它们的启动顺序与优雅关闭
// （docs/host-client-architecture.md §7.2、§7.5）。cmd/amai-host 与端到端测试都从这里启动一个完整的 Host。
package app

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"os"
	"path/filepath"
	"time"

	"connectrpc.com/connect"

	"github.com/Penrose0v0/Amai/host/internal/auth"
	"github.com/Penrose0v0/Amai/host/internal/domain"
	"github.com/Penrose0v0/Amai/host/internal/ingest"
	"github.com/Penrose0v0/Amai/host/internal/store"
	"github.com/Penrose0v0/Amai/host/internal/textrules"
	"github.com/Penrose0v0/Amai/host/internal/transport"
)

// Version 是 Host 的版本号。发布构建用 -ldflags "-X …/internal/app.Version=…" 写入。
var Version = "0.0.0-dev"

const (
	// RuntimeFileName：运行中的 Host 在数据目录里写下的运行信息（权限 0600）：进程号、socket 路径、TLS 地址、证书指纹。
	// 本机命令行（pair、doctor）据此找到 Host。不含任何秘密。
	RuntimeFileName = "host.json"
	lockFileName    = "host.lock"
	// DefaultSocketName 是数据目录里 Unix socket 的默认文件名。
	DefaultSocketName = "host.sock"
)

// Capabilities 是这个 Host 在握手里声明的能力。
var Capabilities = []string{
	"ingest.batches", "ingest.recognition_completion", "ingest.gaps", "ingest.content_refs",
	"blobs", "image/heic", "image/jpeg", "image/png",
}

// ErrSwiftDatabase：数据目录里是 Swift 应用的数据库，而启动时没有要求接管。
var ErrSwiftDatabase = errors.New("app: the data directory holds a database that belongs to the Swift app")

// ErrAlreadyRunning：另一个 Host 正在使用这个数据目录。
var ErrAlreadyRunning = errors.New("app: another host is already using this data directory")

// Config 是启动一个 Host 所需的全部配置（已经由调用方从文件、环境变量与命令行合并好）。
type Config struct {
	// DataDir：数据目录（主数据库、图像、墓碑日志、Host 身份、本地令牌）。必需。
	DataDir string
	// SocketPath：Unix socket 的路径；为空时不开。TCPAddr：TLS 的监听地址；为空时不开。两者至少开一个。
	SocketPath string
	TCPAddr    string
	// AdvertisedAddresses：配对信息里给设备的地址候选；为空时用实际的监听地址。
	AdvertisedAddresses []string
	// AdoptSwiftDatabase：数据目录里是 Swift 应用的数据库时，允许原地接管（执行追加的迁移）。
	// 接管流程本身（停掉 Swift 应用、备份、验证）不在这里：这只是放行的开关，默认拒绝。
	AdoptSwiftDatabase bool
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
	// RegisterServices 只供测试构建（host/internal/testcontrol）：在传输层上再挂一些服务。h 是正在启动的 Host
	//（存储、认证、摄入都已就绪）；options 是传输层统一的处理器选项。为 nil 时不挂。
	RegisterServices func(h *Host, mux *http.ServeMux, options connect.HandlerOption) error
}

// Host 是一个启动了的 Host。
type Host struct {
	cfg       Config
	log       *slog.Logger
	now       func() time.Time
	startedAt time.Time

	Store     *store.Store
	Auth      *auth.Service
	Identity  *auth.HostIdentity
	Ingest    *ingest.Service
	Transport *transport.Server

	unlock func()
}

// Start 按顺序启动：检查并锁住数据目录 → 打开存储 → Host 身份 → 认证 → 摄入 → 监听。
// 任何一步失败都关掉已经启动的部分并返回错误；数据库打不开时原文件原样保留（存储层的不变式 48）。
func Start(ctx context.Context, cfg Config) (*Host, error) {
	if cfg.DataDir == "" {
		return nil, errors.New("app: the data directory is not configured")
	}
	if cfg.SocketPath == "" && cfg.TCPAddr == "" {
		return nil, errors.New("app: neither a unix socket nor a TCP address is configured; nothing to listen on")
	}
	h := &Host{cfg: cfg, log: cfg.Logger, now: cfg.Now}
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

	// 接管 Swift 应用的数据库必须是明确的选择：先看来历，再决定要不要打开（打开即迁移）。
	lineage, err := store.InspectLineage(ctx, cfg.DataDir)
	if err != nil {
		return nil, fmt.Errorf("app: inspect the data directory: %w", err)
	}
	if lineage == store.LineageSwift && !cfg.AdoptSwiftDatabase {
		return nil, fmt.Errorf("%w (%s); it was left untouched. Stop the Swift app and pass the adopt flag to take it over, or choose another data directory",
			ErrSwiftDatabase, filepath.Join(cfg.DataDir, store.DatabaseFileName))
	}

	if err := os.MkdirAll(cfg.DataDir, 0o700); err != nil {
		return nil, fmt.Errorf("app: data directory: %w", err)
	}
	unlock, err := lockDataDir(filepath.Join(cfg.DataDir, lockFileName))
	if err != nil {
		return nil, err
	}
	h.unlock = unlock
	fail := func(err error) (*Host, error) {
		h.release()
		return nil, err
	}

	h.Store, err = store.Open(ctx, cfg.DataDir, store.Options{Logger: h.log, Now: cfg.Now})
	if err != nil {
		if errors.Is(err, domain.ErrUnusable) {
			return fail(fmt.Errorf("app: the database in %s cannot be used (%w); the file was left as it is", cfg.DataDir, err))
		}
		return fail(fmt.Errorf("app: open the store: %w", err))
	}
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
	var register func(mux *http.ServeMux, options connect.HandlerOption) error
	if cfg.RegisterServices != nil {
		register = func(mux *http.ServeMux, options connect.HandlerOption) error {
			return cfg.RegisterServices(h, mux, options)
		}
	}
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
		Status:           func(ctx context.Context) (any, error) { return h.Status(ctx) },
		RegisterServices: register,
		Logger:           h.log,
		Now:              cfg.Now,

		MaxRequestBytes:      cfg.MaxRequestBytes,
		MaxBlobBytes:         cfg.MaxBlobBytes,
		PerDeviceConcurrency: cfg.PerDeviceConcurrency,
	})
	if err != nil {
		return fail(err)
	}
	if err := h.Transport.Listen(); err != nil {
		return fail(err)
	}
	if err := h.Transport.Start(); err != nil {
		_ = h.Transport.Shutdown(ctx)
		return fail(err)
	}
	if err := h.writeRuntimeFile(); err != nil {
		_ = h.Transport.Shutdown(ctx)
		return fail(err)
	}
	h.log.Info("host started", "version", Version, "socket", h.Transport.SocketPath(), "tcp", h.Transport.TCPAddr(),
		"fingerprint", h.Identity.Fingerprint)
	return h, nil
}

// RuntimeInfo 是 host.json 的内容。
type RuntimeInfo struct {
	PID         int       `json:"pid"`
	Version     string    `json:"version"`
	Socket      string    `json:"socket"`
	TCP         string    `json:"tcp"`
	Fingerprint string    `json:"fingerprint"`
	StartedAt   time.Time `json:"started_at"`
}

func (h *Host) writeRuntimeFile() error {
	info := RuntimeInfo{
		PID: os.Getpid(), Version: Version, Socket: h.Transport.SocketPath(), TCP: h.Transport.TCPAddr(),
		Fingerprint: h.Identity.Fingerprint, StartedAt: h.startedAt.UTC(),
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

// ReadRuntimeInfo 读出数据目录里运行中的 Host 的运行信息。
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
func (h *Host) Wait() error { return h.Transport.Wait() }

// Shutdown 优雅关闭：停止接收、等在途的请求（到 ctx 的期限为止）、关闭存储、放开数据目录。
func (h *Host) Shutdown(ctx context.Context) error {
	var errs []error
	if h.Transport != nil {
		if err := h.Transport.Shutdown(ctx); err != nil {
			errs = append(errs, fmt.Errorf("app: shutdown: %w", err))
		}
	}
	_ = os.Remove(filepath.Join(h.cfg.DataDir, RuntimeFileName))
	// 本地令牌只在这次运行里有效：不留一个已经作废的令牌在盘上。
	_ = os.Remove(filepath.Join(h.cfg.DataDir, auth.LocalTokenFileName))
	h.release()
	h.log.Info("host stopped")
	return errors.Join(errs...)
}

// release 关掉存储并放开数据目录的锁。
func (h *Host) release() {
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
