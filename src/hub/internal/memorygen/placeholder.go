package memorygen

import (
	"math"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// 占位活动的来源（FallbackTimeline.swift:21-24）：没有模型时按概览写的、规则写的空闲段、规则写的隐私暂停段。
const (
	OverviewPlaceholderOrigin = "fallback:overview"
	IdlePlaceholderOrigin     = "rule:idle"
	PrivacyPlaceholderOrigin  = "rule:privacy"
)

var placeholderOrigins = map[string]bool{
	OverviewPlaceholderOrigin: true, IdlePlaceholderOrigin: true, PrivacyPlaceholderOrigin: true,
}

// IsPlaceholderActivity 报告一条活动是不是占位活动：由兜底时间线写下、用户没有改过的。
// 对应 FallbackTimeline.isPlaceholder（FallbackTimeline.swift:27-29）。
// Writer 写活动时不把它们算作重叠，也不允许把它们当作证据引用。
func IsPlaceholderActivity(activity *store.ActivityRecord) bool {
	return placeholderOrigins[activity.Origin] && activity.UserEditedAt == nil
}

// overlapFraction 是 [start, end) 被 [otherStart, otherEnd) 覆盖的比例（分母至少按 1 秒算）。
// 对应 FallbackTimeline.overlapFraction（FallbackTimeline.swift:168-172）。
func overlapFraction(start, end, otherStart, otherEnd time.Time) float64 {
	overlapEnd, overlapStart := end, start
	if otherEnd.Before(overlapEnd) {
		overlapEnd = otherEnd
	}
	if otherStart.After(overlapStart) {
		overlapStart = otherStart
	}
	overlap := overlapEnd.Sub(overlapStart).Seconds()
	length := math.Max(1, end.Sub(start).Seconds())
	return math.Max(0, overlap) / length
}
