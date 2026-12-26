package memorygen

import (
	"context"
	"math"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/overview"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// RuleOrigins 是规则写的占位（空闲、隐私暂停）的来源。对应 FallbackTimeline.ruleOrigins（FallbackTimeline.swift:57）。
//
// 只写空闲与隐私暂停的段时用它：记忆生成 Agent 每次正常完成后调用，Agent 只描述用户在做的事，
// 离开、空闲与被隐私设置跳过的时段由规则写下，时间线上不留空白（不调用模型、不含任何内容）。
var RuleOrigins = map[string]bool{IdlePlaceholderOrigin: true, PrivacyPlaceholderOrigin: true}

const (
	// fallbackContinuationTolerance：两条空闲或跳过的占位之间隔多久以内算接着的（运行窗口的边界、暂停期间占位采集的间隔）。
	// 对应 FallbackTimeline.continuationTolerance（FallbackTimeline.swift:60）。
	fallbackContinuationTolerance = 5 * time.Minute
	// fallbackMinimumRuleDuration：切掉与正式活动重叠的部分之后，剩下多短就不写了。
	// 对应 FallbackTimeline.minimumRuleDuration（FallbackTimeline.swift:62）。
	fallbackMinimumRuleDuration = 60 * time.Second
	// fallbackOverviewCharacters 是取概览时的预算（FallbackTimeline.swift:70）。
	fallbackOverviewCharacters = 200_000
	// fallbackPrincipalName 是读取概览用的本机主体名（FallbackTimeline.swift:52）。
	fallbackPrincipalName = "fallback-timeline"
)

// FallbackReport 对应 FallbackTimeline.Report（FallbackTimeline.swift:31-41）。
type FallbackReport struct {
	Created   int
	Unchanged int
	// Removed：输入变了（例如晚到的数据让分段变化）之后不再对应任何一段、被删掉的旧占位。
	Removed int
	// Covered：与已有的正式活动（Agent 或用户写的）大段重叠、所以没写的段。
	Covered    int
	Tombstoned int
}

// FallbackTimeline 是无模型的兜底时间线（方案 §8 P6）：没有可用的记忆生成引擎时，按感知概览（不调用任何模型）
// 把一段时间写成占位的活动记录，让时间线不至于空白。对应 FallbackTimeline（FallbackTimeline.swift:20-212）。
//
//   - 活动段 → 一条活动：标题是这一段最主要的窗口（应用 — 标题），摘要列出主要窗口与时长。来源 fallback:overview。
//   - 空闲段 → "离开或空闲"（rule:idle）；被跳过的段（rule:privacy）按原因写"已暂停记录""输入密码时未记录"等，不含任何内容。
//   - 没有数据的空档不写。
//   - 空闲与跳过的段让给正式活动：与正式活动重叠的部分切掉，只写剩下的（不到一分钟的不写）。
//   - 紧接在上一段同类占位之后的，与它合并成一条：增量运行每 20 分钟一段，暂停几个小时不应在时间线上留下一串碎块。
//
// 占位活动只是"有总比没有好"：
//   - 记忆生成 Agent 写活动时不把它们算作重叠，也不能把它们当作证据引用；
//   - 一次完成的 Agent 运行之后，运行范围内的占位活动被清掉（Task.Run）；
//   - 用户改过的占位活动属于用户，不再被当作占位。
//
// 读取用 Amai 自己的本机主体：L4 的窗口标题与内容不进标题与摘要。等级从关键证据（这一段的感知数据）继承。
type FallbackTimeline struct {
	Store    *store.Store
	Language Language
	// "一天"与活动的归日按它算；nil 按 time.Local（Swift 的默认是 TimeZone.current）。
	Location *time.Location
	// 时钟（写入的 created_at / updated_at）；nil 按 time.Now。
	Now func() time.Time
}

func (f FallbackTimeline) now() time.Time {
	if f.Now != nil {
		return f.Now()
	}
	return time.Now()
}

func (f FallbackTimeline) location() *time.Location {
	if f.Location != nil {
		return f.Location
	}
	return time.Local
}

// fallbackPiece 是要写成一条占位的时间范围。
type fallbackPiece struct {
	start, end time.Time
}

// Fill 为 [from, to] 写占位活动。可以重复调用：已有的相同占位保留，不再对应任何一段的旧占位删除。
// origins 非 nil 时只处理这些来源的占位（nil：全部）。对应 FallbackTimeline.fill（FallbackTimeline.swift:66-123）。
func (f FallbackTimeline) Fill(ctx context.Context, requestedFrom, to time.Time, origins map[string]bool) (FallbackReport, error) {
	var report FallbackReport
	handles := func(origin string) bool { return origins == nil || origins[origin] }
	// 紧接在 from 之前、同一天的空闲或跳过占位：把范围往前扩到它的开头。重新分段时两段并成一条，旧的那条作为不再对应的占位删掉。
	from, err := f.continuationStart(ctx, requestedFrom, origins)
	if err != nil {
		return report, err
	}
	// 读取用 Amai 自己的本机主体（FallbackTimeline.swift:52、70）：L4 的窗口标题与内容不进标题与摘要。
	summary, err := f.Store.PerceptionOverview(
		ctx, domain.OnDevice(fallbackPrincipalName), from, to, overview.Characters(fallbackOverviewCharacters))
	if err != nil {
		return report, err
	}
	query := store.NewActivityQuery()
	query.From, query.To = &from, &to
	query.Limit = 2000
	existing, err := f.Store.SearchActivities(ctx, domain.Owner(), query)
	if err != nil {
		return report, err
	}
	var formal []fallbackPiece
	var placeholders []store.ActivityRecord
	for i := range existing {
		activity := &existing[i]
		if !IsPlaceholderActivity(activity) {
			formal = append(formal, fallbackPiece{activity.Start, activity.End})
		} else if handles(activity.Origin) {
			placeholders = append(placeholders, *activity)
		}
	}

	location := f.location()
	segments := fallbackSegments(&summary)
	for i := range segments {
		segment := &segments[i]
		origin, ok := fallbackOrigin(segment.Kind)
		if !ok || !handles(origin) {
			continue
		}
		start, end := fallbackTime(segment.Start), fallbackTime(segment.End)
		var pieces []fallbackPiece
		if RuleOrigins[origin] {
			// 空闲与跳过让给正式活动：只写没被覆盖的部分。
			for _, piece := range uncoveredPieces(start, end, formal) {
				if piece.end.Sub(piece.start) >= fallbackMinimumRuleDuration {
					pieces = append(pieces, piece)
				}
			}
		} else {
			covered := false
			for _, activity := range formal {
				if overlapFraction(start, end, activity.start, activity.end) >= 0.5 {
					covered = true
					break
				}
			}
			if !covered {
				pieces = []fallbackPiece{{start, end}}
			}
		}
		if len(pieces) == 0 {
			report.Covered++
			continue
		}
		title, text := f.describe(segment)
		for _, piece := range pieces {
			// 标题也要相同：说法改了（例如暂停不再叫"隐私设置暂停了记录"）的旧占位按不再对应处理，换成新的。
			matched := -1
			for index := range placeholders {
				candidate := &placeholders[index]
				if candidate.Origin == origin && candidate.Start.Equal(piece.start) && candidate.End.Equal(piece.end) && candidate.Title == title {
					matched = index
					break
				}
			}
			if matched >= 0 {
				placeholders = append(placeholders[:matched], placeholders[matched+1:]...)
				report.Unchanged++
				continue
			}
			category := "idle"
			var links []store.LinkWrite
			if segment.Kind == overview.KindActivity {
				category = "other"
				for _, id := range segment.ObservationIDs {
					links = append(links, store.KeyLink(store.ObservationTarget(id)))
				}
			}
			var apps []string
			for _, share := range segment.Contexts {
				if share.BundleID != nil {
					apps = append(apps, *share.BundleID)
				}
			}
			outcome, err := f.Store.UpsertActivity(ctx, store.ActivityWrite{
				Day: activityDay(piece.start, location), Start: piece.start, End: piece.end,
				Title: title, Summary: text, Category: category, Apps: apps, Status: store.ActivityClosed,
				Privacy: store.InheritedPrivacy(store.PrivacyFloor{}),
			}, links, domain.AuthorSystem(origin), f.now())
			if err != nil {
				return report, err
			}
			if outcome.Kind == store.ActivityTombstoned {
				report.Tombstoned++
			} else {
				report.Created++
			}
		}
	}
	// 剩下的旧占位不再对应任何一段（分段随晚到的数据变了）：只删完全落在这次范围内的。
	for i := range placeholders {
		stale := &placeholders[i]
		if stale.Start.Before(from) || stale.End.After(to) {
			continue
		}
		deleted, err := f.Store.DeleteActivity(ctx, stale.ID, domain.AuthorSystem(stale.Origin))
		if err != nil {
			return report, err
		}
		if deleted {
			report.Removed++
		}
	}
	return report, nil
}

// fallbackSegments 是要写成占位的段。只有一台设备时就是概览的各段。
//
// 有几台设备时，活动段照各设备自己的写（可以互相重叠）；空闲与跳过说的是用户，不是某一台设备：任何一台设备上有活动，
// 就不是"离开或空闲"，也不必提示另一台没有记录。所以它们先去掉别的设备上的活动段，剩下的按时间的并集只写一次
// （同一时刻既有跳过又有空闲时写跳过：那段时间没有记录，不能说成空闲）。
func fallbackSegments(summary *overview.Overview) []overview.Segment {
	if len(summary.Devices) == 0 {
		return summary.Segments
	}
	var segments []overview.Segment
	var taken []fallbackPiece
	for i := range summary.Segments {
		if segment := &summary.Segments[i]; segment.Kind == overview.KindActivity {
			segments = append(segments, *segment)
			taken = append(taken, fallbackPiece{fallbackTime(segment.Start), fallbackTime(segment.End)})
		}
	}
	for _, kind := range []overview.Kind{overview.KindSkipped, overview.KindIdle} {
		var pieces []overview.Segment
		for i := range summary.Segments {
			segment := &summary.Segments[i]
			if segment.Kind != kind {
				continue
			}
			for _, piece := range uncoveredPieces(fallbackTime(segment.Start), fallbackTime(segment.End), taken) {
				rest := overview.Segment{Kind: kind, Start: fallbackUnix(piece.start), End: fallbackUnix(piece.end), SkipReasons: segment.SkipReasons}
				pieces = append(pieces, rest)
				taken = append(taken, piece)
			}
		}
		// 各设备的段首尾不齐，去掉重叠之后会切碎：相接、并且说法相同的并回一段。
		sort.SliceStable(pieces, func(i, j int) bool { return pieces[i].Start < pieces[j].Start })
		for _, piece := range pieces {
			if n := len(segments); n > 0 && segments[n-1].Kind == kind && math.Abs(segments[n-1].End-piece.Start) < 0.001 &&
				firstReason(&segments[n-1]) == firstReason(&piece) {
				segments[n-1].End = piece.End
				continue
			}
			segments = append(segments, piece)
		}
	}
	return segments
}

// firstReason 是一段里时间最长的跳过原因；没有时为空。
func firstReason(segment *overview.Segment) string {
	if len(segment.SkipReasons) == 0 {
		return ""
	}
	return segment.SkipReasons[0]
}

// continuationStart 是紧接在 from 之前结束的空闲或跳过占位（同一天、在容差内）的开头；没有就是 from。
// 对应 FallbackTimeline.continuationStart（FallbackTimeline.swift:126-142）。
func (f FallbackTimeline) continuationStart(ctx context.Context, from time.Time, origins map[string]bool) (time.Time, error) {
	handled := make(map[string]bool)
	for origin := range RuleOrigins {
		if origins == nil || origins[origin] {
			handled[origin] = true
		}
	}
	if len(handled) == 0 {
		return from, nil
	}
	dayStart := startOfDay(from, f.location())
	query := store.NewActivityQuery()
	lower := from.Add(-fallbackContinuationTolerance)
	if dayStart.After(lower) {
		lower = dayStart
	}
	upper := from
	query.From, query.To = &lower, &upper
	query.Limit = 50
	previous, err := f.Store.SearchActivities(ctx, domain.Owner(), query)
	if err != nil {
		return from, err
	}
	start := from
	for i := range previous {
		activity := &previous[i]
		if !IsPlaceholderActivity(activity) || !handled[activity.Origin] {
			continue
		}
		if activity.Start.Before(dayStart) || !activity.Start.Before(from) {
			continue
		}
		if activity.End.After(from) || from.Sub(activity.End) > fallbackContinuationTolerance {
			continue
		}
		if activity.Start.Before(start) {
			start = activity.Start
		}
	}
	return start, nil
}

// uncoveredPieces 是 [start, end] 去掉 covers 覆盖的部分之后剩下的区间，按时间先后。
// 对应 FallbackTimeline.uncovered（FallbackTimeline.swift:145-157）。
func uncoveredPieces(start, end time.Time, covers []fallbackPiece) []fallbackPiece {
	pieces := []fallbackPiece{{start, end}}
	for _, cover := range covers {
		if !cover.end.After(start) || !cover.start.Before(end) {
			continue
		}
		var next []fallbackPiece
		for _, piece := range pieces {
			if !cover.end.After(piece.start) || !cover.start.Before(piece.end) {
				next = append(next, piece)
				continue
			}
			if cover.start.After(piece.start) {
				next = append(next, fallbackPiece{piece.start, cover.start})
			}
			if cover.end.Before(piece.end) {
				next = append(next, fallbackPiece{cover.end, piece.end})
			}
		}
		pieces = next
	}
	return pieces
}

// fallbackOrigin 对应 FallbackTimeline.origin(of:)（FallbackTimeline.swift:159-166）。没有数据的空档不写。
func fallbackOrigin(kind overview.Kind) (string, bool) {
	switch kind {
	case overview.KindActivity:
		return OverviewPlaceholderOrigin, true
	case overview.KindIdle:
		return IdlePlaceholderOrigin, true
	case overview.KindSkipped:
		return PrivacyPlaceholderOrigin, true
	default:
		return "", false
	}
}

// describe 给出一段的标题与摘要。对应 FallbackTimeline.describe（FallbackTimeline.swift:174-206）。
// 文字逐字节照搬 Swift；截取按字形簇（Swift 的 prefix）。
func (f FallbackTimeline) describe(segment *overview.Segment) (title, summary string) {
	language := f.Language
	switch segment.Kind {
	case overview.KindIdle:
		return language.Pick("离开或空闲", "Away or idle", "離席・アイドル"), ""
	case overview.KindSkipped:
		// 原因取这一段里时间最长的那个（SkipReason 的原始值）。用户自己暂停的不能说成"隐私设置"。
		switch firstReason(segment) {
		case "userPaused":
			return language.Pick("已暂停记录", "Recording paused", "記録を一時停止"), ""
		case "secureInput":
			return language.Pick("输入密码时未记录", "Not recorded during password entry", "パスワード入力中は記録なし"), ""
		case "excludedApp":
			return language.Pick("使用排除的应用，未记录", "Excluded app, not recorded", "除外アプリのため記録なし"), ""
		default:
			return language.Pick("隐私设置跳过了记录", "Skipped by privacy settings", "プライバシー設定により記録をスキップ"), ""
		}
	}
	unknown := language.Pick("未知应用", "Unknown app", "不明なアプリ")
	name := func(share *overview.ContextShare) string {
		app := unknown
		if share.AppName != nil {
			app = *share.AppName
		}
		if share.WindowTitle == nil || *share.WindowTitle == "" {
			return app
		}
		return app + " — " + *share.WindowTitle
	}
	title = unknown
	if len(segment.Contexts) > 0 {
		title = name(&segment.Contexts[0])
	}
	shown := segment.Contexts
	if len(shown) > 4 {
		shown = shown[:4]
	}
	windows := make([]string, 0, len(shown))
	for i := range shown {
		windows = append(windows, name(&shown[i])+"（"+fallbackMinutes(shown[i].Seconds, language)+"）")
	}
	joined := strings.Join(windows, language.Pick("、", ", ", "、"))
	summary = language.Pick(
		"根据屏幕记录自动整理，未经模型理解。主要窗口："+joined+"。",
		"Assembled from screen records without a model. Main windows: "+joined+".",
		"画面の記録から自動で整理（モデル未使用）。主なウィンドウ："+joined+"。",
	)
	return characterPrefix(title, 80), characterPrefix(summary, 600)
}

// fallbackMinutes 对应 FallbackTimeline.minutes（FallbackTimeline.swift:208-211）：四舍五入到分钟，至少 1。
func fallbackMinutes(seconds float64, language Language) string {
	value := int(math.Round(seconds / 60))
	if value < 1 {
		value = 1
	}
	text := strconv.Itoa(value)
	return language.Pick(text+" 分钟", text+" min", text+" 分")
}

// fallbackTime 把概览里的时间（Unix 秒）变成 time.Time，取整方式与存储层读出时间时相同（纳秒四舍五入、UTC），
// 所以与存储层读出的活动时间可以直接比较：同一个值写入再读出不变。
func fallbackTime(unix float64) time.Time {
	seconds, fraction := math.Modf(unix)
	return time.Unix(int64(seconds), int64(math.Round(fraction*1e9))).UTC()
}

// fallbackUnix 是 fallbackTime 的反向。
func fallbackUnix(t time.Time) float64 { return float64(t.Unix()) + float64(t.Nanosecond())/1e9 }
