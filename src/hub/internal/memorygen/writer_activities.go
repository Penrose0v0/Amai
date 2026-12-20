package memorygen

import (
	"context"
	"math"
	"strings"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
	"github.com/Penrose0v0/Amai/src/hub/internal/toolloop"
)

// 活动记录的写入：新建或更新。对应 MemoryWriter+Activities.swift。

// activityCategories 对应 ActivityCategory.allCases（Sources/AmaiCore/ActivitySegment.swift:4-12）。
var activityCategories = []string{"work", "research", "communication", "reading", "entertainment", "idle", "other"}

// minimumActivitySeconds：不到一分钟的活动在时间线上只是一道噪声（MemoryWriter+Activities.swift:87）。
const minimumActivitySeconds = 60.0

// UpsertActivity 新建或更新一条活动。对应 upsertActivity（MemoryWriter+Activities.swift:10-79）。
func (w *Writer) UpsertActivity(ctx context.Context, draft ActivityDraft, principal domain.Principal) (WriteOutcome, error) {
	operation := "update"
	if draft.ID == nil {
		operation = "create"
	}
	target := toolloop.WriteTarget{Kind: "activity", Operation: operation}
	return w.perform(ctx, target, func(ctx context.Context) (commitFunc, error) {
		if draft.Start == nil || draft.End == nil {
			return nil, reject("invalid_time", "start 或 end 不是可识别的时间。"+timeFormatHint)
		}
		start, end := *draft.Start, *draft.End
		level, err := w.declaredLevel(draft.PrivacyLevel)
		if err != nil {
			return nil, err
		}
		title, err := w.checkedText(draft.Title, "title", w.policy.MaxActivityTitleLength, false)
		if err != nil {
			return nil, err
		}
		summary, err := w.checkedText(draft.Summary, "summary", w.policy.MaxActivitySummaryLength, true)
		if err != nil {
			return nil, err
		}
		if draft.Category != nil && !containsString(activityCategories, *draft.Category) {
			return nil, reject("unknown_activity_category", "category 必须是以下之一："+strings.Join(activityCategories, "、")+"。")
		}

		var existing *store.ActivityRecord
		if draft.ID != nil {
			id := *draft.ID
			if hasCharacterPrefix(id, "a:") {
				id = dropCharacters(id, 2, 0)
			}
			record, err := w.database.Activity(ctx, principal, id)
			if err != nil {
				return nil, err
			}
			if record == nil {
				return nil, reject("not_found", "没有这条活动，或者你无权读取它。要新建活动时不要给 id；要更新时使用 search_activities 结果里的标识。")
			}
			existing = record
		}
		if err := w.checkActivityRange(start, end, existing); err != nil {
			return nil, err
		}

		cited, err := w.resolveEvidence(ctx, draft.Evidence, principal, false)
		if err != nil {
			return nil, err
		}
		if existing == nil && cited.isEmpty() {
			return nil, reject("missing_evidence", "新建活动必须给出至少一条证据：在 evidence 里列出支持它的内容块（b:…）或感知数据（o:…）。")
		}
		if err := w.checkNotCopied(summary, "summary", cited.sourceTexts); err != nil {
			return nil, err
		}
		excluding := ""
		if existing != nil {
			excluding = existing.ID
		}
		if err := w.checkActivityOverlap(ctx, start, end, excluding, principal); err != nil {
			return nil, err
		}

		var apps []string
		if existing != nil {
			apps = append(apps, existing.Apps...)
		}
		for _, bundle := range cited.bundleIDs {
			if !containsString(apps, bundle) {
				apps = append(apps, bundle)
			}
		}
		write := store.ActivityWrite{
			Day: activityDay(start, w.location), Start: start, End: end, Title: title, Summary: summary,
			Category: "other", Apps: apps, Status: store.ActivityClosed, Privacy: floorPrivacy(level),
		}
		if existing != nil {
			id := existing.ID
			write.ID = &id
			write.Category = existing.Category
			write.Confidence = existing.Confidence
			write.Status = existing.Status
		}
		if draft.Category != nil {
			write.Category = *draft.Category
		}
		if draft.Status != "" {
			write.Status = draft.Status
		}
		links := cited.links
		hint := w.classificationHint(cited.unclassifiedBlocks)
		author := w.author()
		return func(ctx context.Context) (committed, error) {
			outcome, err := w.database.UpsertActivity(ctx, write, links, author, w.now())
			if err != nil {
				return committed{}, translating(err)
			}
			id := outcome.ID
			if id == "" {
				return committed{}, reject(
					"tombstoned",
					"这段时间的数据已被用户删除，不能再为它写活动记录。不要重试，也不要换一个时间范围写入同样的内容。",
				)
			}
			// 带着访问主体读回实际生效的等级：读不到（或读取出错）即"之后你读不到它"。
			stored, err := w.database.Activity(ctx, principal, id)
			visible := err == nil && stored != nil
			var storedLevel *domain.PrivacyLevel
			if visible {
				storedLevel = stored.PrivacyLevel
			}
			note := levelNote(level, visible, storedLevel)
			switch outcome.Kind {
			case store.ActivityCreated:
				return committed{
					target:  toolloop.WriteTarget{Kind: "activity", ID: id, Operation: "create"},
					message: "已新建活动 [a:" + id + "]。" + note + hint,
				}, nil
			case store.ActivityUpdated:
				return committed{
					target:  toolloop.WriteTarget{Kind: "activity", ID: id, Operation: "update"},
					message: "已更新活动 [a:" + id + "]。" + note + hint,
				}, nil
			case store.ActivityUnchanged:
				return committed{
					target:  toolloop.WriteTarget{Kind: "activity", ID: id, Operation: "update"},
					message: "活动 [a:" + id + "] 与已有的内容相同，没有改动。" + note + hint,
				}, nil
			case store.ActivityUserEditKept:
				return committed{
					target:  toolloop.WriteTarget{Kind: "activity", ID: id, Operation: "update"},
					message: "活动 [a:" + id + "] 被用户修改过：标题、摘要与分类保持用户的版本，只接受了时间范围的延长与新的证据。不要再尝试改写它。" + note + hint,
				}, nil
			default:
				return committed{}, reject("tombstoned", "这段时间的数据已被用户删除。")
			}
		}, nil
	})
}

// checkActivityRange：时间范围的起止有效，并且落在这次运行可以写的范围内。
// 对应 checkActivityRange（MemoryWriter+Activities.swift:89-111）。
//
// 可写的范围是 [运行开始 − ActivityLookback，运行结束]，并且活动必须与运行的时间范围有交集：
//   - 不能写到运行结束之后——那段时间的数据还没有稳定，或者还没有发生；
//   - 可以早于运行开始一段：之前开始、现在还在继续的活动要能延续；
//   - 不能再早：增量运行不应改写很久以前的活动。更新已有的活动时，它原来的范围也要在这个范围内。
func (w *Writer) checkActivityRange(start, end time.Time, existing *store.ActivityRecord) error {
	startAt, endAt := unixSeconds(start), unixSeconds(end)
	if !(endAt > startAt) {
		return reject("invalid_time_range", "end 必须晚于 start。")
	}
	if !(endAt-startAt >= minimumActivitySeconds) {
		return reject("too_short", "活动至少要一分钟。这么短的事并入相邻的活动，或者不记。")
	}
	earliestTime := w.run.Start.Add(-w.policy.ActivityLookback)
	earliest := unixSeconds(w.run.Start) - w.policy.ActivityLookback.Seconds()
	runStart, runEnd := unixSeconds(w.run.Start), unixSeconds(w.run.End)
	window := FormatToolTime(earliestTime, w.location) + " 到 " + FormatToolTime(w.run.End, w.location)
	if !(startAt >= earliest && endAt <= runEnd && endAt > runStart) {
		return reject(
			"outside_run_range",
			"活动的时间范围超出了这次运行可以写入的范围（"+window+"，并且要与本次运行的时间段有交集）。只记录这段时间里的活动；还在继续的活动先记到本次运行结束为止。",
		)
	}
	if existing != nil && (unixSeconds(existing.Start) < earliest || unixSeconds(existing.End) > runEnd) {
		return reject(
			"outside_run_range",
			"活动 [a:"+existing.ID+"] 原来的时间范围不在这次运行可以修改的范围内（"+window+"）。不要修改它；这段时间里的事另记一条。",
		)
	}
	return nil
}

// checkActivityOverlap：不得与已有活动大段重叠——那种情况应当更新已有的那条。
// 对应 checkActivityOverlap（MemoryWriter+Activities.swift:114-135）。excluding 为空表示不排除任何一条。
func (w *Writer) checkActivityOverlap(ctx context.Context, start, end time.Time, excluding string, principal domain.Principal) error {
	query := store.NewActivityQuery()
	query.From, query.To = &start, &end
	query.Limit = 50
	neighbours, err := w.database.SearchActivities(ctx, principal, query)
	if err != nil {
		return err
	}
	startAt, endAt := unixSeconds(start), unixSeconds(end)
	var clashes []*store.ActivityRecord
	for i := range neighbours {
		other := &neighbours[i]
		// 兜底时间线的占位活动不算：正式的活动会取代它们（运行完成后由 Task 清掉）。
		if (excluding != "" && other.ID == excluding) || IsPlaceholderActivity(other) {
			continue
		}
		otherStart, otherEnd := unixSeconds(other.Start), unixSeconds(other.End)
		overlap := math.Min(endAt, otherEnd) - math.Max(startAt, otherStart)
		shorter := math.Max(1, math.Min(endAt-startAt, otherEnd-otherStart))
		if overlap > 0 && overlap/shorter >= w.policy.ActivityOverlapFraction {
			clashes = append(clashes, other)
		}
	}
	if len(clashes) == 0 {
		return nil
	}
	if len(clashes) > 3 {
		clashes = clashes[:3]
	}
	listed := make([]string, len(clashes))
	for i, clash := range clashes {
		listed[i] = "[a:" + clash.ID + "]（" + FormatToolTime(clash.Start, w.location) + " – " + FormatToolTime(clash.End, w.location) + "）"
	}
	return reject(
		"overlaps_existing",
		"这段时间已经有活动记录："+strings.Join(listed, "、")+"。同一件事就更新那一条（在 id 里给出它的标识）；确实是另一件事，就把时间范围改成不与它大段重叠。",
	)
}

// activityDay 是活动所属的日期：开始时刻在本地时区的那一天。由代码决定，不由模型给出。
// 对应 day(of:in:)（MemoryWriter+Activities.swift:138-145）。
func activityDay(date time.Time, location *time.Location) string {
	return date.In(location).Format("2006-01-02")
}
