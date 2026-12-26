package app

import (
	"errors"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

func TestStartupReporter_WritesTheProgressAndRemovesIt(t *testing.T) {
	dir := t.TempDir()
	r := newStartupReporter(dir)
	if _, err := ReadStartupStatus(dir); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("a hub that is not upgrading wrote a status: %v", err)
	}
	r.progress(store.MigrationProgress{Name: "x", Percent: 10})
	first, err := ReadStartupStatus(dir)
	if err != nil || first.PID != os.Getpid() || first.State != StateUpgradingDatabase || first.Percent != 10 {
		t.Fatalf("status = %+v, %v", first, err)
	}
	// 百分比没变：一秒之内不重写，满一秒时更新时刻（读的一方靠它判断是不是停住了）。
	r.progress(store.MigrationProgress{Name: "x", Percent: 10})
	if again, _ := ReadStartupStatus(dir); again != first {
		t.Errorf("rewritten within a second: %+v", again)
	}
	r.status.UpdatedAt = r.status.UpdatedAt.Add(-2 * time.Second)
	time.Sleep(20 * time.Millisecond) // Windows 的时钟最多约 16 毫秒才走一格。
	r.progress(store.MigrationProgress{Name: "x", Percent: 10})
	if again, _ := ReadStartupStatus(dir); again.UpdatedAt.Equal(first.UpdatedAt) || !again.StartedAt.Equal(first.StartedAt) {
		t.Errorf("the heartbeat did not move: %+v", again)
	}
	r.finish()
	if left, _ := filepath.Glob(filepath.Join(dir, "*")); len(left) != 0 {
		t.Errorf("left behind: %v", left)
	}
}

func TestOpenError_TellsAnUpgradeFailureFromAnUnusableDatabase(t *testing.T) {
	for reason, want := range map[string]error{"migration:same-information-levels": ErrDatabaseUpgrade, "disk-space": ErrDiskSpace, "schema": nil} {
		err := openError("/data", domain.Unusable(reason, nil))
		if !errors.Is(err, domain.ErrUnusable) || errors.Is(err, ErrDatabaseUpgrade) != (want == ErrDatabaseUpgrade) || errors.Is(err, ErrDiskSpace) != (want == ErrDiskSpace) {
			t.Errorf("%s: %v", reason, err)
		}
	}
}
