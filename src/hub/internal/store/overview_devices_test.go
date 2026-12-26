package store

import (
	"fmt"
	"math"
	"strings"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/overview"
)

// 几台设备的概览：各设备各算各的，合计按时间的并集。

// deviceCapture 写一次采集。idle 是距上次输入的秒数。
func deviceCapture(t *testing.T, s *Store, device string, when, idle float64, app, title, text string, level *domain.PrivacyLevel) {
	t.Helper()
	batch := capture(when, withID(fmt.Sprintf("%s-%.0f", device, when)), withText(text), withLevels(level), withApp(app, "com.example."+app),
		withTitle(title), withAppLevel(level), withTitleLevel(level))
	batch.Capture.IdleSeconds = &idle
	if device != LocalDeviceID {
		batch.Stream = StreamRef{DeviceID: device, StreamID: device + "-s", Seq: int64(when) + 1}
	}
	mustWrite(t, s, batch)
}

func overviewOf(t *testing.T, s *Store, principal domain.Principal, from, to float64) overview.Overview {
	t.Helper()
	result, err := s.PerceptionOverview(ctxBg, principal, at(from), at(to), overview.Characters(6000))
	noError(t, err)
	return result
}

func near(t *testing.T, what string, got, want float64) {
	t.Helper()
	if math.Abs(got-want) > 0.5 {
		t.Errorf("%s = %v, want %v", what, got, want)
	}
}

func TestOverview_DevicesAreTimedSeparately(t *testing.T) {
	alone, both := openStore(t), openStore(t)
	noError(t, both.RegisterDevice(ctxBg, Device{ID: "air", Name: "花子的 MacBook", Platform: "macos", Roles: []string{"sensor"}}, at(0)))
	for i := 0; i < 60; i++ { // Hub 自己的设备：20 分钟，每 20 秒一次
		when := float64(i * 20)
		for _, s := range []*Store{alone, both} {
			deviceCapture(t, s, LocalDeviceID, when, 2, "Xcode", "SyncEngine.swift", fmt.Sprintf("第 %d 行代码", i/6), domain.Level(domain.Personal))
		}
		// 另一台：前 10 分钟有人用，后 10 分钟没有输入。错开 7 秒。
		idle := 2.0
		if i >= 30 {
			idle = 600
		}
		deviceCapture(t, both, "air", when+7, idle, "Safari", "酒店预订", fmt.Sprintf("第 %d 间房", i/6), domain.Level(domain.Personal))
	}

	single := overviewOf(t, alone, domain.Owner(), 0, 1200)
	equal(t, "one device has no device sections", len(single.Devices), 0)
	result := overviewOf(t, both, domain.Owner(), 0, 1200)
	equal(t, "devices", len(result.Devices), 2)
	equal(t, "numbers", [2]int{result.Devices[0].Number, result.Devices[1].Number}, [2]int{1, 2})
	pro, air := result.Devices[0].Overview, result.Devices[1].Overview
	// 与只有这台设备时相同：另一台的采集不影响它的时长、切换与分段。
	near(t, "hub active", pro.Statistics.ActiveSeconds, single.Statistics.ActiveSeconds)
	near(t, "hub active", pro.Statistics.ActiveSeconds, 1180)
	near(t, "hub idle", pro.Statistics.IdleSeconds, 0)
	near(t, "air active", air.Statistics.ActiveSeconds, 600)
	near(t, "air idle", air.Statistics.IdleSeconds, 580)
	for i := range result.Segments {
		equal(t, "switches", result.Segments[i].SwitchCount, 0)
	}
	equal(t, "segments", len(result.Segments), len(pro.Segments)+len(air.Segments))
	// 合计：同一时刻只算一次。有一台在用就不是空闲。
	near(t, "union active", result.Statistics.ActiveSeconds, 1180)
	near(t, "union idle", result.Statistics.IdleSeconds, 7)
	near(t, "parallel", result.ParallelSeconds, 600)
	equal(t, "captures", result.Statistics.CaptureCount, 120)

	text := result.Render(time.UTC)
	for _, want := range []string{"有 2 台设备的数据", "== 设备 1 ==", "== 设备 2 ==", "不要相加"} {
		if !strings.Contains(text, want) {
			t.Errorf("missing %q in\n%s", want, text)
		}
	}
	// 设备的名称常带用户的姓名：不写进给模型看的文字。
	if strings.Contains(text, "花子") {
		t.Errorf("the device name is in the overview:\n%s", text)
	}
}

func TestOverview_DevicesStayWithinTheBudget(t *testing.T) {
	s := openStore(t)
	registerDevice(t, s, "air")
	for i := 0; i < 180; i++ {
		when := float64(i * 20)
		deviceCapture(t, s, LocalDeviceID, when, 2, "Xcode", fmt.Sprintf("File%d.swift", i/20), fmt.Sprintf("第 %d 行很长的代码，用来把预算占满：%s", i, strings.Repeat("内容", 20)), nil)
		if i%60 == 0 { // 另一台只有一点内容：用不完的预算让给内容多的那台
			deviceCapture(t, s, "air", when+7, 2, "Notes", "买菜", fmt.Sprintf("豆腐 %d", i), nil)
		}
	}
	for _, budget := range []overview.Budget{overview.Characters(0), overview.Characters(2000), overview.Characters(6000), overview.Tokens(0), overview.Tokens(1500)} {
		result, err := s.PerceptionOverview(ctxBg, domain.Owner(), at(0), at(3600), budget)
		noError(t, err)
		text := result.Render(time.UTC)
		if cost := budget.Cost(text); cost > budget.Limit {
			t.Errorf("%v: %d\n%s", budget, cost, text)
		} else if budget.Limit >= 6000 && cost < budget.Limit*8/10 {
			t.Errorf("%v: only %d used", budget, cost)
		}
	}
}

// 看不到内容的设备当作不存在：结果与只有一台设备时相同。
func TestOverview_AnInvisibleDeviceIsAbsent(t *testing.T) {
	alone, both := openStore(t), openStore(t)
	registerDevice(t, both, "air")
	reader := domain.External("mcp:reader")
	for _, s := range []*Store{alone, both} {
		noError(t, s.SetGrant(ctxBg, reader, domain.ScopeObservation, domain.Personal, GrantOptions{}, at(0)))
	}
	for i := 0; i < 30; i++ {
		when := float64(i * 20)
		for _, s := range []*Store{alone, both} {
			deviceCapture(t, s, LocalDeviceID, when, 2, "Xcode", "A.swift", fmt.Sprintf("第 %d 行代码", i/6), domain.Level(domain.Shareable))
		}
		deviceCapture(t, both, "air", when+7, 2, "Safari", "病历", fmt.Sprintf("第 %d 项", i/6), domain.Level(domain.Restricted))
	}
	got, want := overviewOf(t, both, reader, 0, 600), overviewOf(t, alone, reader, 0, 600)
	equal(t, "rendered", got.Render(time.UTC), want.Render(time.UTC))
}
