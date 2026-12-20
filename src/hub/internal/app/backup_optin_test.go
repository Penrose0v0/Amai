package app

import (
	"encoding/json"
	"errors"
	"net/http"
	"path/filepath"
	"testing"
	"time"

	"connectrpc.com/connect"
	"google.golang.org/protobuf/types/known/fieldmaskpb"

	amaiv1 "github.com/Penrose0v0/Amai/src/hub/gen/amai/v1"
	"github.com/Penrose0v0/Amai/src/hub/gen/amai/v1/amaiv1connect"
	"github.com/Penrose0v0/Amai/src/hub/internal/backup"
	"github.com/Penrose0v0/Amai/src/hub/internal/jobs"
)

// 定时备份默认关闭（2026-12-17 用户决定，docs/host-client-architecture.md §11.4）：开关在设置表里（backup.enabled），
// 备份目录只表示位置；改设置后立即生效；手动备份不受开关影响。

func isSkip(err error, reason string) bool {
	var skip *jobs.SkipError
	return errors.As(err, &skip) && skip.Reason == reason
}

func backupCount(t *testing.T, dir string) int {
	t.Helper()
	list, err := backup.List(dir)
	if err != nil {
		t.Fatal(err)
	}
	return len(list)
}

func setScheduledBackup(t *testing.T, th *testHost, settings amaiv1connect.SettingsServiceClient, enabled bool) *amaiv1.BackupSettings {
	t.Helper()
	current, err := settings.GetSettings(ctxBg, connect.NewRequest(&amaiv1.GetSettingsRequest{}))
	if err != nil {
		t.Fatal(err)
	}
	reply, err := settings.UpdateSettings(ctxBg, connect.NewRequest(&amaiv1.UpdateSettingsRequest{
		Settings:        &amaiv1.HostSettings{Backup: &amaiv1.BackupSettings{Enabled: enabled}},
		UpdateMask:      &fieldmaskpb.FieldMask{Paths: []string{"backup.enabled"}},
		ExpectedVersion: current.Msg.GetVersion(),
	}))
	if err != nil {
		t.Fatal(err)
	}
	return reply.Msg.GetSettings().GetBackup()
}

func TestScheduledBackup_OffByDefaultAndFollowsTheSetting(t *testing.T) {
	backupDir := filepath.Join(t.TempDir(), "backups")
	th := startBackupHost(t, "", func(c *Config) {
		// 间隔极短：开启时每次检查都生成一份，好看出"关闭之后停止"。
		c.Backup = BackupConfig{Dir: backupDir, Interval: time.Nanosecond}
	})
	settings := amaiv1connect.NewSettingsServiceClient(th.local.HTTP, th.local.BaseURL, connect.WithInterceptors(headerInterceptor{th.localToken}))

	// 缺省：关闭。契约里给出生效的取值与备份目录；份数取缺省 7。
	got, err := settings.GetSettings(ctxBg, connect.NewRequest(&amaiv1.GetSettingsRequest{}))
	if err != nil {
		t.Fatal(err)
	}
	if b := got.Msg.GetSettings().GetBackup(); b.GetEnabled() || b.GetKeep() != 7 || b.GetDirectory() != backupDir {
		t.Fatalf("default backup settings: %+v", b)
	}
	if err := th.host.Jobs.RunNow(ctxBg, jobBackup); !isSkip(err, "disabled") {
		t.Fatalf("scheduled backup by default: %v", err)
	}
	if n := backupCount(t, backupDir); n != 0 {
		t.Fatalf("%d backups while scheduled backups are off", n)
	}
	if status, err := th.host.Status(ctxBg); err != nil || status.Backup.Enabled {
		t.Fatalf("status: %+v %v", status.Backup, err)
	}

	// 开启：立即生效。
	if b := setScheduledBackup(t, th, settings, true); !b.GetEnabled() {
		t.Fatalf("after enabling: %+v", b)
	}
	if err := th.host.Jobs.RunNow(ctxBg, jobBackup); err != nil {
		t.Fatal(err)
	}
	if n := backupCount(t, backupDir); n != 1 {
		t.Fatalf("%d backups after enabling", n)
	}

	// 关闭：之后的检查跳过，不再生成。
	if b := setScheduledBackup(t, th, settings, false); b.GetEnabled() {
		t.Fatalf("after disabling: %+v", b)
	}
	if err := th.host.Jobs.RunNow(ctxBg, jobBackup); !isSkip(err, "disabled") {
		t.Fatalf("scheduled backup after disabling: %v", err)
	}
	if n := backupCount(t, backupDir); n != 1 {
		t.Fatalf("%d backups after disabling", n)
	}

	// 手动备份不受开关影响（管理端点）。
	status, data, err := th.local.Do(http.MethodPost, "/v1/admin/backups", th.localToken, "", nil)
	if err != nil || status != http.StatusAccepted {
		t.Fatalf("manual backup: %d %s %v", status, data, err)
	}
	var task BackupTask
	if err := json.Unmarshal(data, &task); err != nil {
		t.Fatal(err)
	}
	deadline := time.Now().Add(30 * time.Second)
	for task.State == BackupTaskRunning && time.Now().Before(deadline) {
		time.Sleep(20 * time.Millisecond)
		_, data, err = th.local.Do(http.MethodGet, "/v1/admin/backups/tasks/"+task.ID, th.localToken, "", nil)
		if err != nil || json.Unmarshal(data, &task) != nil {
			t.Fatalf("task: %s %v", data, err)
		}
	}
	if task.State != BackupTaskSucceeded {
		t.Fatalf("manual backup while scheduled backups are off: %+v", task)
	}
	if n := backupCount(t, backupDir); n != 2 {
		t.Fatalf("%d backups after the manual one", n)
	}

	// 份数与间隔：范围之外拒绝；0 回到缺省。
	current, _ := settings.GetSettings(ctxBg, connect.NewRequest(&amaiv1.GetSettingsRequest{}))
	_, err = settings.UpdateSettings(ctxBg, connect.NewRequest(&amaiv1.UpdateSettingsRequest{
		Settings:        &amaiv1.HostSettings{Backup: &amaiv1.BackupSettings{Keep: 1001}},
		UpdateMask:      &fieldmaskpb.FieldMask{Paths: []string{"backup.keep"}},
		ExpectedVersion: current.Msg.GetVersion(),
	}))
	if connect.CodeOf(err) != connect.CodeInvalidArgument {
		t.Fatalf("keep 1001: %v", err)
	}
	reply, err := settings.UpdateSettings(ctxBg, connect.NewRequest(&amaiv1.UpdateSettingsRequest{
		Settings:        &amaiv1.HostSettings{Backup: &amaiv1.BackupSettings{Enabled: true, Keep: 3, IntervalHours: 12, Directory: "/ignored"}},
		UpdateMask:      &fieldmaskpb.FieldMask{Paths: []string{"backup"}},
		ExpectedVersion: current.Msg.GetVersion(),
	}))
	if err != nil {
		t.Fatal(err)
	}
	if b := reply.Msg.GetSettings().GetBackup(); !b.GetEnabled() || b.GetKeep() != 3 || b.GetIntervalHours() != 12 || b.GetDirectory() != backupDir {
		t.Fatalf("whole section: %+v", b)
	}
	if p := th.host.currentBackupPolicy(); !p.Enabled || p.Keep != 3 || p.Interval != 12*time.Hour {
		t.Fatalf("policy: %+v", p)
	}
}

// 管理端点（`amai-host settings --backup on|off`）改的是同一项。
func TestScheduledBackup_AdminSwitch(t *testing.T) {
	backupDir := filepath.Join(t.TempDir(), "backups")
	th := startBackupHost(t, "", func(c *Config) { c.Backup = BackupConfig{Dir: backupDir} })
	patch := func(enabled bool) HostSettingsView {
		t.Helper()
		body, _ := json.Marshal(HostSettingsPatch{BackupEnabled: &enabled})
		code, data, err := th.local.Do(http.MethodPatch, "/v1/admin/host-settings", th.localToken, "application/json", body)
		if err != nil || code != http.StatusOK {
			t.Fatalf("patch: %d %s %v", code, data, err)
		}
		var view HostSettingsView
		if err := json.Unmarshal(data, &view); err != nil {
			t.Fatal(err)
		}
		return view
	}
	if v := patch(true); !v.BackupEnabled || v.BackupDirectory != backupDir || !th.host.currentBackupPolicy().Enabled {
		t.Fatalf("on: %+v", v)
	}
	if v := patch(false); v.BackupEnabled || th.host.currentBackupPolicy().Enabled {
		t.Fatalf("off: %+v", v)
	}
}

// 独立形态显式给出了备份目录（DefaultEnabled）：没有选过时开启；用户关闭以后以设置表为准。
func TestScheduledBackup_ExplicitDirectoryDefaultsToOn(t *testing.T) {
	backupDir := filepath.Join(t.TempDir(), "backups")
	th := startBackupHost(t, "", func(c *Config) { c.Backup = BackupConfig{Dir: backupDir, DefaultEnabled: true} })
	if err := th.host.Jobs.RunNow(ctxBg, jobBackup); err != nil {
		t.Fatal(err)
	}
	if n := backupCount(t, backupDir); n != 1 {
		t.Fatalf("%d backups with an explicit directory", n)
	}
	settings := amaiv1connect.NewSettingsServiceClient(th.local.HTTP, th.local.BaseURL, connect.WithInterceptors(headerInterceptor{th.localToken}))
	if b := setScheduledBackup(t, th, settings, false); b.GetEnabled() {
		t.Fatalf("after disabling: %+v", b)
	}
	if err := th.host.Jobs.RunNow(ctxBg, jobBackup); !isSkip(err, "disabled") {
		t.Fatalf("after disabling: %v", err)
	}
}

// 调度器在运行时，开启定时备份立即触发一次检查（不等启动后 15 分钟的第一次检查），没有备份时现在就生成一份。
func TestScheduledBackup_EnablingTriggersACheck(t *testing.T) {
	backupDir := filepath.Join(t.TempDir(), "backups")
	th := startHost(t, func(c *Config) {
		c.Backup = BackupConfig{Dir: backupDir}
		c.Jobs.InitialDelay = time.Hour
		c.Jobs.BackupDelay = time.Hour
	})
	settings := amaiv1connect.NewSettingsServiceClient(th.local.HTTP, th.local.BaseURL, connect.WithInterceptors(headerInterceptor{th.localToken}))
	setScheduledBackup(t, th, settings, true)
	deadline := time.Now().Add(30 * time.Second)
	for backupCount(t, backupDir) == 0 {
		if time.Now().After(deadline) {
			t.Fatalf("no backup after enabling: %+v", th.host.Jobs.Status())
		}
		time.Sleep(20 * time.Millisecond)
	}
}
