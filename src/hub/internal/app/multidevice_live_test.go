package app

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"

	"google.golang.org/protobuf/types/known/timestamppb"

	amaiv1 "github.com/Penrose0v0/Amai/src/hub/gen/amai/v1"
	"github.com/Penrose0v0/Amai/src/hub/internal/auth"
	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	it "github.com/Penrose0v0/Amai/src/hub/internal/ingest/ingesttest"
	"github.com/Penrose0v0/Amai/src/hub/internal/overview"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
	"github.com/Penrose0v0/Amai/src/hub/internal/textrules"
)

// 两台设备的记忆生成实验（eval/experiments/E25-multi-device-memory）。带真实模型，只在给出场景时运行：
//
//	AMAI_MULTIDEVICE_SCENARIO=<场景.json> AMAI_MULTIDEVICE_OUT=<目录> [AMAI_MULTIDEVICE_MODEL=sonnet] \
//	  go test ./internal/app -run TestLiveMultiDeviceMemory -timeout 60m
//
// 被测的是正式装配的 Hub：摄入、入库水位、调度器（增量、日终、晚到数据的补做）、提示词、写入校验、读后分类都不替换；
// 只有两处是模拟的：时钟（Config.Now）按场景的时间推进，屏幕内容按场景直接封装成批次。
// "pro" 是 Hub 所在的设备（本机 socket、本地令牌），"air" 经 TLS 配对登录。延迟上传就是批次晚些时候才提交。

type multiDeviceScenario struct {
	ID string `json:"id"`
	// Start、End：模拟时钟的起止（到 End 为止一直推进，要盖过日终）。
	Start time.Time `json:"start"`
	End   time.Time `json:"end"`
	// IntervalSeconds：采集间隔。
	IntervalSeconds int `json:"interval_seconds"`
	Segments        []struct {
		Device string    `json:"device"`
		From   time.Time `json:"from"`
		To     time.Time `json:"to"`
		// ArrivesAt：这一段的批次到这时才提交（设备离线）；为空表示随采随传。
		ArrivesAt *time.Time `json:"arrives_at"`
		App       string     `json:"app"`
		Bundle    string     `json:"bundle"`
		Title     string     `json:"title"`
		// Lines 在这一段里逐步出现；Static 为真时一开始就全部在屏幕上。
		Lines  []string `json:"lines"`
		Static bool     `json:"static"`
		// Unattended：没有人操作（空闲秒数一直增长）。
		Unattended bool `json:"unattended"`
		// Background：同一时间看得见、但没有焦点的窗口，文字同样逐步出现。
		Background []struct {
			App    string   `json:"app"`
			Bundle string   `json:"bundle"`
			Title  string   `json:"title"`
			Lines  []string `json:"lines"`
		} `json:"background"`
	} `json:"segments"`
	// Checkpoints：到这些时刻各记一次当时的活动与记忆。
	Checkpoints []time.Time `json:"checkpoints"`
}

type multiDeviceBatch struct {
	device  string
	at      time.Time
	arrives time.Time
	batch   *amaiv1.SealedBatch
}

func (s *multiDeviceScenario) batches() []multiDeviceBatch {
	var out []multiDeviceBatch
	interval := time.Duration(s.IntervalSeconds) * time.Second
	n := 0
	for k, segment := range s.Segments {
		length := segment.To.Sub(segment.From)
		// 两台设备的采集不会恰好在同一时刻：错开几秒。
		offset := time.Duration(0)
		if segment.Device != "pro" {
			offset = 7 * time.Second
		}
		for at := segment.From.Add(offset); at.Before(segment.To); at = at.Add(interval) {
			n++
			// 前四分之三的时间里逐行出现。
			progress := float64(at.Sub(segment.From)) / (0.75 * float64(length))
			visible := func(lines []string) []string { return lines[:min(len(lines), 1+int(progress*float64(len(lines))))] }
			lines := segment.Lines
			if !segment.Static {
				lines = visible(lines)
			}
			idle := 2.0
			if segment.Unattended {
				idle = 600 + at.Sub(segment.From).Seconds()
			}
			id := func(kind int) string { return it.UUID(kind, n) }
			batch := &amaiv1.SealedBatch{
				BatchId: id(0xba7c4),
				Time: &amaiv1.DeviceTime{
					WallTime: timestamppb.New(at), TimeZone: "Asia/Tokyo", UtcOffsetSeconds: 9 * 3600,
					MonotonicNanos: uint64(at.Sub(s.Start)) + 1, BootId: "boot-" + segment.Device,
				},
				Trigger: &amaiv1.Trigger{Kind: "timer"}, IdleSeconds: &idle, KeyIdleSeconds: &idle,
				RedactionVersion: textrules.RedactionVersion, L4RulesVersion: textrules.L4RulesVersion,
				Modality: amaiv1.SealedBatch_MODALITY_SCREEN,
				Surfaces: []*amaiv1.Surface{it.Surface(id(0x50000), it.SurfaceSpec{
					App: segment.App, AppID: segment.Bundle, Title: segment.Title, Lines: lines, WindowID: uint32(10 + k),
				})},
			}
			for j, side := range segment.Background {
				surface := it.Surface(id(0x60000+j), it.SurfaceSpec{
					App: side.App, AppID: side.Bundle, Title: side.Title, Lines: visible(side.Lines), WindowID: uint32(100 + 10*k + j),
				})
				surface.IsFocused = false
				batch.Surfaces = append(batch.Surfaces, surface)
			}
			arrives := at
			if segment.ArrivesAt != nil {
				arrives = *segment.ArrivesAt
			}
			out = append(out, multiDeviceBatch{segment.Device, at, arrives, batch})
		}
	}
	return out
}

func TestLiveMultiDeviceMemory(t *testing.T) {
	path, out := os.Getenv("AMAI_MULTIDEVICE_SCENARIO"), os.Getenv("AMAI_MULTIDEVICE_OUT")
	if path == "" || out == "" {
		t.Skip("set AMAI_MULTIDEVICE_SCENARIO and AMAI_MULTIDEVICE_OUT to run against the real model")
	}
	model := os.Getenv("AMAI_MULTIDEVICE_MODEL")
	if model == "" {
		model = "sonnet"
	}
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var scenario multiDeviceScenario
	if err := json.Unmarshal(data, &scenario); err != nil {
		t.Fatal(err)
	}

	// 模拟的时钟：每一步跳到场景的时间，一步之内按真实时间走。不能停着不动：补做只算覆盖了运行开始**之前**收到的数据
	//（received_at < startedAt），两者相等时它会一直重跑同一段。
	type reading struct{ simulated, real time.Time }
	var clock atomic.Pointer[reading]
	clock.Store(&reading{scenario.Start, time.Now()})
	now := func() time.Time {
		r := clock.Load()
		return r.simulated.Add(time.Since(r.real)).UTC()
	}
	th := startHub(t, func(cfg *Config) { cfg.Now = now })
	generation := th.hub.memgen.(*schedulerGeneration)

	// 与用户在设置里选 Claude Code、确认发送范围相同。
	modelSettings, _ := json.Marshal(map[string]string{"mode": "claudeCode", "claudeCodeModel": model})
	updateSettings(t, th.hub.Store, func(s *store.HubSettings) {
		s.MemoryModel, s.PrimaryTimeZone, s.MemoryLanguage = modelSettings, "Asia/Tokyo", "zh-Hans"
	})
	settings, err := generation.readSettings(ctxBg)
	if err != nil {
		t.Fatal(err)
	}
	name, _, ok := generation.engineFactory().Principal(ctxBg, memoryModelConfiguration(settings))
	if !ok {
		t.Fatal("the Claude Code engine is not available")
	}
	updateSettings(t, th.hub.Store, func(s *store.HubSettings) { s.ConfirmedCloudEngine = &name })
	generation.requestSync()

	air, _ := th.pairDevice(auth.RoleSensor, auth.RoleOwner)
	sequence := map[string]int64{}
	deliver := func(device string, batches []multiDeviceBatch) {
		endpoint, token := th.local, th.localToken
		if device == "air" {
			// 时钟是跳着走的，令牌常常已经过期：每次重新登录。
			endpoint = th.remote
			if token, err = air.Login(ctxBg, endpoint); err != nil {
				t.Fatalf("login: %v", err)
			}
		}
		for len(batches) > 0 {
			n := min(20, len(batches))
			var records []*amaiv1.StreamRecord
			for _, b := range batches[:n] {
				sequence[device]++
				records = append(records, it.Record(sequence[device], b.batch))
			}
			for i, result := range submit(t, endpoint, token, "stream-"+device, records...).Results {
				if result.Disposition != dStored {
					t.Fatalf("%s batch %d: %v", device, i, result.Disposition)
				}
			}
			batches = batches[n:]
		}
	}

	checkpoint := func(label string) {
		db := th.hub.Store
		activityQuery := store.NewActivityQuery()
		activityQuery.Limit = 200
		activities, err := db.SearchActivities(ctxBg, domain.Owner(), activityQuery)
		if err != nil {
			t.Fatal(err)
		}
		memoryQuery := store.NewMemoryQuery()
		memoryQuery.Limit = 200
		memories, err := db.SearchMemories(ctxBg, domain.Owner(), memoryQuery)
		if err != nil {
			t.Fatal(err)
		}
		text, _ := json.MarshalIndent(map[string]any{"label": label, "activities": activities, "memories": memories}, "", " ")
		if err := os.WriteFile(filepath.Join(out, "checkpoint-"+label+".json"), text, 0o600); err != nil {
			t.Fatal(err)
		}
	}

	if err := os.MkdirAll(out, 0o700); err != nil {
		t.Fatal(err)
	}
	const maxRuns = 40 // 正常是 4–12 次；超过说明调度没有收敛，停下来看，不空转
	agentRuns := 0
	runs, _ := os.Create(filepath.Join(out, "ticks.jsonl"))
	defer runs.Close()
	pending := scenario.batches()
	checkpoints := scenario.Checkpoints
	for at := scenario.Start; !at.After(scenario.End); at = at.Add(5 * time.Minute) {
		// 定时运行的协程也在看时钟：进行中的运行结束之前不推进。
		for generation.Running() {
			time.Sleep(200 * time.Millisecond)
		}
		if at.After(now()) { // 上一步的运行用掉的时间可能已经超过一步，不往回走
			clock.Store(&reading{at, time.Now()})
		}
		due := map[string][]multiDeviceBatch{}
		var later []multiDeviceBatch
		for _, b := range pending {
			if b.arrives.After(at) {
				later = append(later, b)
			} else {
				due[b.device] = append(due[b.device], b)
			}
		}
		pending = later
		deliver("pro", due["pro"])
		deliver("air", due["air"])
		failures := 0
		for {
			tick, err := generation.RunNow(ctxBg)
			if err != nil {
				t.Fatal(err)
			}
			if tick.Kind != "idle" {
				line, _ := json.Marshal(map[string]any{"at": at, "tick": tick})
				fmt.Fprintln(runs, string(line))
			}
			if tick.Kind == "agentRun" {
				if agentRuns++; agentRuns > maxRuns {
					t.Fatalf("more than %d runs at %v", maxRuns, at)
				}
			}
			if tick.Kind == "deferred" {
				time.Sleep(500 * time.Millisecond)
				continue
			}
			if tick.Kind == "agentRun" && !tick.Advanced || tick.Kind == "failed" {
				if failures++; failures > 2 {
					t.Fatalf("generation keeps failing at %v: %+v", at, tick)
				}
				continue
			}
			if tick.Kind != "agentRun" && tick.Kind != "nothingToDescribe" && tick.Kind != "fallback" {
				break
			}
		}
		for len(checkpoints) > 0 && !checkpoints[0].After(at) {
			checkpoint(checkpoints[0].Format("0102-1504"))
			checkpoints = checkpoints[1:]
		}
	}
	checkpoint("final")

	// 模型看到的概览：按场景的全部时间，每 20 分钟一段（增量运行的缺省节奏）。只作诊断。
	file, _ := os.Create(filepath.Join(out, "overviews.txt"))
	defer file.Close()
	tokyo, _ := time.LoadLocation("Asia/Tokyo")
	first, last := scenario.Segments[0].From, scenario.Segments[0].To
	for _, segment := range scenario.Segments {
		if segment.From.Before(first) {
			first = segment.From
		}
		if segment.To.After(last) {
			last = segment.To
		}
	}
	for from := first; from.Before(last); from = from.Add(20 * time.Minute) {
		result, err := th.hub.Store.PerceptionOverview(ctxBg, domain.Owner(), from, from.Add(20*time.Minute), overview.Characters(6000))
		if err != nil {
			t.Fatal(err)
		}
		fmt.Fprintf(file, "===== %s\n%s\n", from.In(tokyo).Format("15:04"), result.Render(tokyo))
	}

	ctx, cancel := context.WithTimeout(ctxBg, 30*time.Second)
	defer cancel()
	if err := th.hub.Shutdown(ctx); err != nil {
		t.Fatal(err)
	}
	th.hub = nil
	// 数据库全部是合成内容，留给 analyze.py 计分。
	for _, name := range []string{"amai.sqlite", "amai.sqlite-wal"} {
		if content, err := os.ReadFile(filepath.Join(th.dir, name)); err == nil {
			if err := os.WriteFile(filepath.Join(out, name), content, 0o600); err != nil {
				t.Fatal(err)
			}
		}
	}
	if err := os.WriteFile(filepath.Join(out, "hub.log"), []byte(th.logs.String()), 0o600); err != nil {
		t.Fatal(err)
	}
}
