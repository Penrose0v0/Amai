package app

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"os"
	"path/filepath"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/adopt"
	"github.com/Penrose0v0/Amai/src/hub/internal/backup"
	"github.com/Penrose0v0/Amai/src/hub/internal/files"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// 停着的 Hub 上的备份与恢复（amai-hub backup / restore）。两者都先锁住数据目录：Hub 在运行时拒绝
// （运行中的 Hub 由管理端点生成备份；恢复必须先停掉 Hub）。

// RestoreConfig 配置一次恢复。
type RestoreConfig struct {
	DataDir string
	// From 是备份的目录。
	From   string
	Logger *slog.Logger
	Now    func() time.Time
	// FailPoint 只供测试：见 backup.RestoreOptions。
	FailPoint func(step string) error
}

// Restore 把一份备份恢复到停着的 Hub 的数据目录（docs/host-client-architecture.md §11.4）。
// Hub 在运行时返回 ErrAlreadyRunning，什么都不动。中途失败之后再次调用（同一份备份）会继续完成。
func Restore(ctx context.Context, cfg RestoreConfig) (backup.RestoreReport, error) {
	if cfg.DataDir == "" || cfg.From == "" {
		return backup.RestoreReport{}, errors.New("app: restore needs a data directory and a backup")
	}
	if err := files.EnsurePrivateDirectory(cfg.DataDir); err != nil {
		return backup.RestoreReport{}, err
	}
	unlock, err := lockDataDir(filepath.Join(cfg.DataDir, lockFileName))
	if err != nil {
		return backup.RestoreReport{}, err
	}
	defer unlock()
	if adopt.Pending(cfg.DataDir) {
		return backup.RestoreReport{}, ErrAdoptionPending
	}
	// 上一次运行留下的运行信息与本地令牌不再有效。
	_ = files.Remove(filepath.Join(cfg.DataDir, RuntimeFileName))
	return backup.Restore(ctx, cfg.From, cfg.DataDir, backup.RestoreOptions{
		Now: cfg.Now, Logger: cfg.Logger, FailPoint: cfg.FailPoint,
		StoreOptions: store.Options{Logger: cfg.Logger, Now: cfg.Now},
	})
}

// BackupOffline 在 Hub 停着时生成一份备份：锁住数据目录，打开存储与对话记录，备份，关闭。
// keep 大于 0 时只保留最近几份；为 0 时取设置表里的份数，没有设置过时取 fallbackKeep（启动配置），再没有时取 7。
// 与手动备份一样不看定时备份的开关。
func BackupOffline(ctx context.Context, dataDir, dir string, keep, fallbackKeep int, logger *slog.Logger) (backup.Result, error) {
	if logger == nil {
		logger = slog.Default()
	}
	if dir == "" {
		return backup.Result{}, errors.New("app: no backup directory is configured")
	}
	if backup.RestorePending(dataDir) {
		return backup.Result{}, backup.ErrRestorePending
	}
	if adopt.Pending(dataDir) {
		return backup.Result{}, ErrAdoptionPending
	}
	// Swift 应用的数据库：离线备份会打开它（打开即接管），先走接管流程。
	if lineage, err := store.InspectLineage(ctx, dataDir); err == nil && lineage == store.LineageSwift {
		return backup.Result{}, ErrSwiftDatabase
	}
	if _, err := os.Stat(filepath.Join(dataDir, store.DatabaseFileName)); err != nil {
		return backup.Result{}, fmt.Errorf("app: there is no database in %s", dataDir)
	}
	unlock, err := lockDataDir(filepath.Join(dataDir, lockFileName))
	if err != nil {
		return backup.Result{}, err
	}
	defer unlock()
	st, err := store.Open(ctx, dataDir, store.Options{Logger: logger})
	if err != nil {
		return backup.Result{}, err
	}
	defer st.Close()
	var chat *store.ChatSessions
	if _, err := os.Stat(filepath.Join(dataDir, indexDirectory, chatFileName)); err == nil {
		chat, err = store.OpenChatSessions(ctx, filepath.Join(dataDir, indexDirectory, chatFileName))
		if err != nil {
			return backup.Result{}, err
		}
		defer chat.Close()
	}
	if keep <= 0 {
		snap, err := st.Settings(ctx)
		if err != nil {
			return backup.Result{}, err
		}
		keep = snap.Settings.Backup.Resolve(store.BackupPolicy{Keep: fallbackKeep}).Keep
	}
	return backup.Create(ctx, st, chat, backup.Options{Dir: dir, Keep: keep, HostVersion: Version, Logger: logger})
}
