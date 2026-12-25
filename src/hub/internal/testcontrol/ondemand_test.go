//go:build amai_testcontrol

package testcontrol

import (
	"context"
	"path/filepath"
	"testing"
	"time"

	"connectrpc.com/connect"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/ingest/ingesttest"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
	tcv1 "github.com/Penrose0v0/Amai/src/hub/internal/testcontrol/gen/amai/v1"
)

// 只开放工作类别的外部客户端读一条新的感知数据：定级、判定类别各一次模型调用，留下两条事件，覆盖从 0 到全部；再读一次什么都不做。
func TestOnDemandClassificationReport(t *testing.T) {
	t.Setenv(EnvMCPClassifier, "scripted")
	f := start(t)
	ctx := context.Background()
	f.submit(t, 1, ingesttest.Batch(1, 10, ingesttest.SurfaceSpec{App: "Notes", Title: "Plan", Lines: []string{"first line", "second line"}}))
	if _, err := f.control("").WaitIngestIdle(ctx, connect.NewRequest(&tcv1.WaitIngestIdleRequest{})); err != nil {
		t.Fatal(err)
	}
	reader := domain.External("mcp:bench")
	for _, scope := range []domain.AccessScope{domain.ScopeObservation, domain.ScopeMemory("work")} {
		if err := f.hub.Store.SetGrant(ctx, reader, scope, 1, store.GrantOptions{}, time.Now()); err != nil {
			t.Fatal(err)
		}
	}
	report := func(after int64) *tcv1.GetOnDemandClassificationResponse {
		t.Helper()
		resp, err := f.control("").GetOnDemandClassification(ctx, connect.NewRequest(&tcv1.GetOnDemandClassificationRequest{AfterEventId: after, MaxLevel: 1}))
		if err != nil {
			t.Fatal(err)
		}
		return resp.Msg
	}
	layer := func(r *tcv1.GetOnDemandClassificationResponse, name string) *tcv1.ClassificationCoverage {
		for _, c := range r.GetCoverage() {
			if c.GetLayer() == name {
				return c
			}
		}
		t.Fatalf("no coverage for %s", name)
		return nil
	}

	before := report(0)
	if before.GetModelCalls() != 0 || len(before.GetEvents()) != 0 {
		t.Fatalf("before any read: %d calls, %d events", before.GetModelCalls(), len(before.GetEvents()))
	}
	if c := layer(before, "block"); c.GetTotal() != 2 || c.GetLeveled() != 0 || c.GetSettled() != 0 {
		t.Fatalf("block coverage before: %+v", c)
	}

	read := func() {
		f.hub.Privacy.ClassifyObservations(ctx, []string{ingesttest.SurfaceID(1, 0)}, "downstream:get_observation", reader, 0)
	}
	read()
	first := report(0)
	if first.GetModelCalls() != 2 || len(first.GetEvents()) != 2 {
		t.Fatalf("first read: %d calls, %d events, want 2 and 2", first.GetModelCalls(), len(first.GetEvents()))
	}
	for _, e := range first.GetEvents() {
		if e.GetTrigger() != "downstream:get_observation" || e.GetOutcome() != "ok" || e.GetClassified() == 0 {
			t.Fatalf("event: %+v", e)
		}
	}
	for _, name := range []string{"block", "title"} {
		if c := layer(first, name); c.GetTotal() == 0 || c.GetLeveled() != c.GetTotal() || c.GetWithTopics() != c.GetTotal() || c.GetSettled() != c.GetTotal() {
			t.Fatalf("%s coverage after the first read: %+v", name, c)
		}
	}

	read()
	last := first.GetEvents()[1].GetId()
	if again := report(last); again.GetModelCalls() != 2 || len(again.GetEvents()) != 0 {
		t.Fatalf("second read: %d calls in total, %d new events, want 2 and 0", again.GetModelCalls(), len(again.GetEvents()))
	}
}

func TestSnapshotDatabase(t *testing.T) {
	f := start(t)
	ctx := context.Background()
	f.submit(t, 1, ingesttest.Batch(1, 10, ingesttest.SurfaceSpec{App: "Notes", Title: "Plan", Lines: []string{"first line"}}))
	snapshot := func(client, path string) error {
		_, err := f.control(client).SnapshotDatabase(ctx, connect.NewRequest(&tcv1.SnapshotDatabaseRequest{Path: path}))
		return err
	}
	if err := snapshot("", "relative.sqlite"); connect.CodeOf(err) != connect.CodeInvalidArgument {
		t.Fatalf("relative path: %v", err)
	}
	dir := t.TempDir()
	path := filepath.Join(dir, store.DatabaseFileName)
	if err := snapshot("", path); err != nil {
		t.Fatal(err)
	}
	if err := snapshot("", path); connect.CodeOf(err) != connect.CodeInvalidArgument {
		t.Fatalf("existing target: %v", err)
	}
	copied, err := store.Open(ctx, dir, store.Options{})
	if err != nil {
		t.Fatal(err)
	}
	defer copied.Close()
	stats, err := copied.Statistics(ctx)
	if err != nil || stats.Observations != 1 {
		t.Fatalf("snapshot has %d observations, %v; want 1", stats.Observations, err)
	}
}
