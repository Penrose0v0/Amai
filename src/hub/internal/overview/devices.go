package overview

import (
	"math"
	"slices"
	"sort"
	"strconv"
	"strings"
)

// 几台设备的概览：每台设备各算各的，再合成一份。
//
// 停留时长、窗口切换、空闲都是"相邻两次采集之间"的量，只在一台设备内有意义。几台设备同时使用时时间互相重叠，
// 合计一律按时间的并集算：同一时刻不论有几台设备在用，只算一次。

// DeviceTimeline 是一台设备的时间线。
type DeviceTimeline struct {
	ID string
	// Number 是给模型看的编号（"设备 2"）。只写编号，不写设备的名称：名称常带用户的姓名，概览会发给用户选定的模型。
	Number   int
	Timeline *Timeline
}

// DeviceOverview 是一台设备自己的概览。
type DeviceOverview struct {
	ID       string
	Number   int
	Overview Overview
}

// BuildDevices 由各设备的时间线算出概览。只有一台时就是 Build 的结果（逐字节相同）。
//
// 预算先扣掉合计与各设备的标题行，余下的按需要分：用不满自己那一份的设备把剩下的让给别的设备。
func BuildDevices(
	devices []DeviceTimeline, from, to float64, budget Budget, isFiltered bool, p Parameters,
	label func(string) string, texts TextSource,
) (Overview, error) {
	if len(devices) == 0 {
		return Build(&Timeline{}, from, to, budget, isFiltered, p, label, texts)
	}
	if len(devices) == 1 {
		return Build(devices[0].Timeline, from, to, budget, isFiltered, p, label, texts)
	}
	combined := Overview{
		From: swiftDate(from), To: swiftDate(to), Budget: budget, IsFiltered: isFiltered, ObservationLabels: map[string]string{},
	}
	combined.Statistics, combined.ParallelSeconds = combinedStatistics(devices, combined.From, combined.To, p)
	st := newStyle(combined.From, combined.To, nil)
	available := budget.unitLimit() - budget.unitsOf(titleLine(&combined, st)+combinedText(&combined, len(devices)))
	for i := range devices {
		available -= budget.unitsOf(deviceLine(devices[i].Number))
	}
	build := func(index, units int) (Overview, int, error) {
		// 直接写字面量：分给一台设备的预算可以低于整份概览的下限，放不下时 Build 只给统计、不给段。
		share := Budget{Limit: max(units, 0), Unit: budget.Unit}
		if budget.Unit == UnitEstimatedTokens {
			share.Limit /= 4
		}
		result, err := Build(devices[index].Timeline, from, to, share, isFiltered, p, label, texts)
		if err != nil {
			return Overview{}, 0, err
		}
		return result, budget.unitsOf(result.Render(nil)), nil
	}
	parts := make([]Overview, len(devices))
	used := make([]int, len(devices))
	for i := range devices {
		var err error
		if parts[i], used[i], err = build(i, available); err != nil {
			return Overview{}, err
		}
	}
	order := make([]int, len(devices))
	for i := range order {
		order[i] = i
	}
	sort.SliceStable(order, func(i, j int) bool { return used[order[i]] < used[order[j]] })
	remaining := available
	for position, index := range order {
		share := remaining / (len(order) - position)
		if used[index] > share {
			var err error
			if parts[index], used[index], err = build(index, share); err != nil {
				return Overview{}, err
			}
		}
		remaining -= used[index]
	}
	for i := range parts {
		part := &parts[i]
		combined.Devices = append(combined.Devices, DeviceOverview{ID: devices[i].ID, Number: devices[i].Number, Overview: *part})
		combined.Segments = append(combined.Segments, part.Segments...)
		for id, short := range part.ObservationLabels {
			combined.ObservationLabels[id] = short
		}
		combined.Statistics.CaptureCount += part.Statistics.CaptureCount
		combined.Statistics.ContentSegmentCount += part.Statistics.ContentSegmentCount
		combined.Statistics.NewBlockCount += part.Statistics.NewBlockCount
		combined.Statistics.ExcerptCount += part.Statistics.ExcerptCount
	}
	return combined, nil
}

// span 是一段时间 [start, end)，Unix 秒。
type span struct{ start, end float64 }

// union 返回互不重叠、按时间排序的区间。
func union(spans []span) []span {
	sorted := slices.Clone(spans)
	sort.Slice(sorted, func(i, j int) bool { return sorted[i].start < sorted[j].start })
	var out []span
	for _, s := range sorted {
		if s.end <= s.start {
			continue
		}
		if n := len(out); n > 0 && s.start <= out[n-1].end {
			out[n-1].end = math.Max(out[n-1].end, s.end)
			continue
		}
		out = append(out, s)
	}
	return out
}

func total(spans []span) float64 {
	sum := 0.0
	for _, s := range spans {
		sum += s.end - s.start
	}
	return sum
}

// combinedStatistics 是几台设备合计的时长与应用。时刻的归类按 活动 > 空闲 > 隐私跳过 > 没有数据：
// 任何一台有输入就是活动，都没有输入、但有采集才是空闲。parallel 是两台以上同时活动的时长。
func combinedStatistics(devices []DeviceTimeline, from, to float64, p Parameters) (result Statistics, parallel float64) {
	var active, observed, covered, shared []span
	type appEntry struct {
		share AppShare
		spans []span
		first float64
	}
	apps := map[appKey]*appEntry{}
	for _, device := range devices {
		t := device.Timeline
		var own []span
		for i := range t.Steps {
			step := &t.Steps[i]
			// 与 newWork 的停留时长相同：到这台设备的下一次采集为止；隔得太久算没有采集。
			at := span{step.Time, step.Time}
			if i+1 < len(t.Steps) && !(t.Steps[i+1].Time-step.Time > p.MaxCaptureGap) {
				at.end = t.Steps[i+1].Time
			}
			covered = append(covered, at)
			if step.SkipReason >= 0 {
				continue
			}
			observed = append(observed, at)
			var key appKey
			var share AppShare
			if step.Context >= 0 {
				context := t.Contexts[step.Context]
				share.AppName, share.BundleID = context.AppName, context.BundleID
				if context.AppName != nil {
					key.hasApp, key.app = true, *context.AppName
				}
				if context.BundleID != nil {
					key.hasBundle, key.bundle = true, *context.BundleID
				}
			}
			entry := apps[key]
			if entry == nil {
				entry = &appEntry{share: share, first: step.Time}
				apps[key] = entry
			}
			entry.first = math.Min(entry.first, step.Time)
			entry.share.CaptureCount++
			if !step.IsIdle {
				own = append(own, at)
				entry.spans = append(entry.spans, at)
			}
		}
		own = union(own)
		for _, a := range own {
			for _, b := range union(active) {
				shared = append(shared, span{math.Max(a.start, b.start), math.Min(a.end, b.end)})
			}
		}
		active = append(active, own...)
	}
	result.ActiveSeconds = total(union(active))
	observedSeconds := total(union(observed))
	coveredSeconds := total(union(covered))
	result.IdleSeconds = observedSeconds - result.ActiveSeconds
	result.SkippedSeconds = coveredSeconds - observedSeconds
	result.GapSeconds = math.Max(0, swiftInterval(to, from)-coveredSeconds)
	parallel = total(union(shared))

	ranked := make([]*appEntry, 0, len(apps))
	for _, entry := range apps {
		entry.share.Seconds = total(union(entry.spans))
		ranked = append(ranked, entry)
	}
	sort.Slice(ranked, func(i, j int) bool {
		a, b := ranked[i], ranked[j]
		switch {
		case a.share.Seconds != b.share.Seconds:
			return a.share.Seconds > b.share.Seconds
		case a.first != b.first:
			return a.first < b.first
		default:
			// 两台设备在同一时刻各有一个应用：按名称定先后，结果不依赖 map 的遍历顺序。
			return appLabel(a.share.AppName, a.share.BundleID) < appLabel(b.share.AppName, b.share.BundleID)
		}
	})
	result.AppCount = len(ranked)
	for _, entry := range ranked[:min(len(ranked), p.MaxAppsShown)] {
		result.Apps = append(result.Apps, entry.share)
	}
	return result, parallel
}

// combinedText 是几台设备的概览在标题行之后的说明与合计。
func combinedText(o *Overview, count int) string {
	s := &o.Statistics
	text := "有 " + strconv.Itoa(count) + " 台设备的数据，下面按设备分开写：切换次数与各项时长只在各自的设备内计算。几台设备的时间互相重叠，不要相加。\n" +
		"合计（同一时刻只算一次）：活动 " + durationText(s.ActiveSeconds) + "（几台同时活动 " + durationText(o.ParallelSeconds) + "）｜空闲 " + durationText(s.IdleSeconds)
	if !o.IsFiltered || s.SkippedSeconds > 0 {
		text += "｜隐私跳过 " + durationText(s.SkippedSeconds)
	}
	return text + "｜" + gapLabel(o.IsFiltered) + " " + durationText(s.GapSeconds) + "\n"
}

func deviceLine(number int) string { return "== 设备 " + strconv.Itoa(number) + " ==\n" }

// renderDevices 写出几台设备的概览：标题与合计，然后每台设备各自的统计与段。
func (o *Overview) renderDevices(b *strings.Builder, st style) {
	b.WriteString(titleLine(o, st))
	b.WriteString(combinedText(o, len(o.Devices)))
	for i := range o.Devices {
		b.WriteString(deviceLine(o.Devices[i].Number))
		o.Devices[i].Overview.renderBody(b, st)
	}
}
