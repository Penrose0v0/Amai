package store

import (
	"sort"
	"strings"
	"time"
)

// ActivityTime 是若干条活动一共占了多少时间。活动可以同时进行（ADR-0028）：同一时刻不论有几条，只算一次。
type ActivityTime struct {
	// Total 是各条时间范围的并集。
	Total time.Duration
	// Parallel 是其中有两条以上同时进行的时间。
	Parallel time.Duration
}

// TimeOfActivities 计算 ActivityTime。离开、空闲与跳过的占位不是活动，不算。
func TimeOfActivities(activities []ActivityRecord) ActivityTime {
	type edge struct {
		at    time.Time
		delta int
	}
	var edges []edge
	for i := range activities {
		a := &activities[i]
		if a.Category == "idle" || strings.HasPrefix(a.Origin, "rule:") || !a.End.After(a.Start) {
			continue
		}
		edges = append(edges, edge{a.Start, 1}, edge{a.End, -1})
	}
	// 同一时刻先结束、后开始：首尾相接的两条不算同时进行。
	sort.Slice(edges, func(i, j int) bool {
		if !edges[i].at.Equal(edges[j].at) {
			return edges[i].at.Before(edges[j].at)
		}
		return edges[i].delta < edges[j].delta
	})
	var result ActivityTime
	running := 0
	for i, e := range edges {
		if i > 0 && running > 0 {
			passed := e.at.Sub(edges[i-1].at)
			result.Total += passed
			if running > 1 {
				result.Parallel += passed
			}
		}
		running += e.delta
	}
	return result
}
