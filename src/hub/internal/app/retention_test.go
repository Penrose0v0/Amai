package app

import (
	"math"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	it "github.com/Penrose0v0/Amai/src/hub/internal/ingest/ingesttest"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

func TestRetentionCutoff(t *testing.T) {
	now := time.Date(2026, 12, 27, 3, 0, 0, 0, time.UTC)
	if got, want := retentionCutoff(now, 30), now.Add(-30*24*time.Hour); !got.Equal(want) {
		t.Errorf("30 days: %v, want %v", got, want)
	}
	// 106752 天起换算成纳秒会溢出。
	for _, days := range []int{100 * 365, 106_751, 106_752, 200_000, math.MaxInt32, math.MaxInt} {
		if got := retentionCutoff(now, days); got.After(now.AddDate(-99, 0, 0)) {
			t.Errorf("%d days: %v", days, got)
		}
	}
}

// 天数填得很大等于一直保留，不能变成全部删除。
func TestRetention_AnEnormousNumberOfDaysKeepsEverything(t *testing.T) {
	th := startHub(t, nil)
	image := it.PNG(1)
	if status, err := th.local.Upload(th.localToken, image); err != nil {
		t.Fatalf("upload: %d %v", status, err)
	}
	submit(t, th.local, th.localToken, "local", it.Record(1, it.Batch(1, 10, it.SurfaceSpec{Lines: []string{"kept"}, Image: image})))

	purge := func(days int) (observation, picture bool) {
		t.Helper()
		current, err := th.hub.Store.Settings(ctxBg)
		if err != nil {
			t.Fatal(err)
		}
		_, err = th.hub.Store.UpdateSettings(ctxBg, current.Version, func(settings *store.HubSettings) error {
			settings.TextRetentionDays, settings.ImageRetentionDays = &days, &days
			return nil
		}, time.Now())
		if err != nil {
			t.Fatal(err)
		}
		if err := th.hub.purgeImages(ctxBg); err != nil {
			t.Fatal(err)
		}
		if err := th.hub.purgeText(ctxBg); err != nil {
			t.Fatal(err)
		}
		detail, err := th.hub.Store.Observation(ctxBg, domain.Owner(), it.SurfaceID(1, 0))
		if err != nil {
			t.Fatal(err)
		}
		stored, err := th.hub.Store.ObservationImage(ctxBg, domain.Owner(), it.SurfaceID(1, 0), store.ImageReadOptions{})
		if err != nil {
			t.Fatal(err)
		}
		return detail != nil, stored != nil && stored.Status == store.ImageAvailable
	}
	if observation, picture := purge(200_000); !observation || !picture {
		t.Fatalf("200000 days: observation %v, picture %v", observation, picture)
	}
	// 这条数据的时刻早已过了一天。
	if observation, _ := purge(1); observation {
		t.Fatal("an observation older than the retention period was kept")
	}
}
