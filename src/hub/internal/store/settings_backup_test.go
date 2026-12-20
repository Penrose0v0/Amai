package store

import (
	"testing"
	"time"
)

// 定时备份的设置：没有设置过的项取启动配置的缺省，再没有时取 DefaultBackupPolicy（关闭、7 份、24 小时）。
func TestBackupSettings_Resolve(t *testing.T) {
	if got := (BackupSettings{}).Resolve(BackupPolicy{}); got != DefaultBackupPolicy() || got.Enabled || got.Keep != 7 || got.Interval != 24*time.Hour {
		t.Fatalf("defaults: %+v", got)
	}
	fallback := BackupPolicy{Enabled: true, Keep: 3, Interval: time.Hour}
	if got := (BackupSettings{}).Resolve(fallback); got != fallback {
		t.Fatalf("fallback: %+v", got)
	}
	off := false
	got := BackupSettings{Enabled: &off, Keep: 9, IntervalHours: 48}.Resolve(fallback)
	if got != (BackupPolicy{Enabled: false, Keep: 9, Interval: 48 * time.Hour}) {
		t.Fatalf("set: %+v", got)
	}
	settings := DefaultHostSettings()
	if settings.Backup.Enabled != nil {
		t.Fatal("scheduled backups must not be chosen by default")
	}
	for _, bad := range []BackupSettings{{Keep: -1}, {Keep: MaxBackupKeep + 1}, {IntervalHours: -1}, {IntervalHours: MaxBackupIntervalHours + 1}} {
		settings.Backup = bad
		if settings.Validate() == nil {
			t.Fatalf("accepted %+v", bad)
		}
	}
}
