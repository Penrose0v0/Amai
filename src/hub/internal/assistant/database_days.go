//go:build amai_testcontrol

package assistant

import (
	"context"
	"fmt"
	"sort"
	"strings"

	"golang.org/x/text/width"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/privacy"
	"github.com/Penrose0v0/Amai/src/hub/internal/retrieval"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
	"github.com/Penrose0v0/Amai/src/hub/internal/textrules"
)

// DatabaseSource 里只有对话循环用到的部分：某一天的时间线、屏幕上出现过的文字、提问之前的准备。

// ReadsScreenHistory 实现 RecallSource。
func (s *DatabaseSource) ReadsScreenHistory() bool { return s.screenHistory }

// Prepare 实现 RecallSource：同步索引、预热向量模型。
func (s *DatabaseSource) Prepare(ctx context.Context) {
	if len(s.categories) == 0 {
		return
	}
	if _, err := s.Sync(ctx, false, s.now()); err != nil {
		s.log.Error("recall index sync failed", "error_type", fmt.Sprintf("%T", err))
	}
	if s.embedder != nil && s.embedder.IsAvailable() {
		_, _ = s.embedder.Embed(ctx, []string{"warm up"}, retrieval.EmbedQuery)
	}
}

// Timeline 实现 RecallSource。
func (s *DatabaseSource) Timeline(ctx context.Context, date string) (DayTimeline, error) {
	if !s.categories[retrieval.Daily] {
		return DayTimeline{}, ErrCategoryNotAllowed
	}
	query := store.NewActivityQuery()
	query.Day = &date
	query.Limit = 500
	// 当天还没有等级、或要先判定类别的活动与笔记先分类（只在助手有活动记录的授权时）。
	if s.classifies(ctx) {
		if ok, err := s.database.HasAccess(ctx, s.principal, domain.ScopeActivity); err == nil && ok {
			// 读不出来时按不需要处理：没有判定的内容照旧读不到。
			need, _ := s.database.TopicNeed(ctx, s.principal, domain.ScopeActivity)
			var pending []privacy.DerivedTarget
			if activities, err := s.database.SearchActivities(ctx, domain.Owner(), query); err == nil {
				for _, activity := range activities {
					if needsClassification(activity.PrivacyLevel, activity.Topics, need) {
						pending = append(pending, privacy.DerivedTarget{Kind: privacy.DerivedActivity, ID: activity.ID})
					}
				}
			}
			if notes, err := s.database.Notes(ctx, domain.Owner(), store.DayNotes(date)); err == nil {
				for _, note := range notes {
					if needsClassification(note.PrivacyLevel, note.Topics, need) {
						pending = append(pending, privacy.DerivedTarget{Kind: privacy.DerivedNote, ID: note.ID})
					}
				}
			}
			if len(pending) > 0 {
				s.classification.Derived(ctx, pending)
			}
		}
	}
	activities, err := s.database.SearchActivities(ctx, s.principal, query)
	if err != nil {
		return DayTimeline{}, err
	}
	sort.SliceStable(activities, func(i, j int) bool { return activities[i].Start.Before(activities[j].Start) })
	notes, err := s.database.Notes(ctx, s.principal, store.DayNotes(date))
	if err != nil {
		notes = nil
	}
	var digest, userNotes []string
	for _, note := range notes {
		if note.IsDayDigest() {
			digest = append(digest, note.Body)
		} else {
			userNotes = append(userNotes, note.Body)
		}
	}
	timeline := DayTimeline{
		Date: date, Exists: len(activities) > 0 || len(notes) > 0,
		Summary: strings.Join(digest, "\n\n"), UserNotes: strings.Join(userNotes, "\n\n"),
		Time: store.TimeOfActivities(activities),
	}
	for _, activity := range activities {
		timeline.Entries = append(timeline.Entries, TimelineEntry{
			Start: clock(activity.Start, s.location), End: clock(activity.End, s.location), Title: activity.Title,
			Summary: activity.Summary, Confidence: activity.Confidence,
			LowConfidence: activity.Confidence != nil && *activity.Confidence < lowConfidenceThreshold,
		})
	}
	return timeline, nil
}

// Observations 实现 RecallSource。
func (s *DatabaseSource) Observations(ctx context.Context, query string, days *DayRange, limit int) []RecalledObservation {
	// 问题是一句话：取其中的检索词，任意一个命中即进候选；只保留摘录里命中至少两个词（只有一个词时命中它）的，
	// 免得一个常见词带回一批无关的屏幕文字。
	var terms []string
	for _, term := range textrules.QueryTerms(query) {
		if characterCount(term) >= 2 {
			terms = append(terms, term)
			if len(terms) == 8 {
				break
			}
		}
	}
	if len(terms) == 0 || limit <= 0 {
		return nil
	}
	observationQuery := store.NewObservationQuery()
	observationQuery.Keywords = strings.Join(terms, " ")
	observationQuery.Match = store.MatchAny
	observationQuery.Limit = limit * 6
	if days != nil {
		observationQuery.From, observationQuery.To = &days.From, &days.To
	}
	// 先找出可能交付的感知数据（只用来决定分类哪些块），把命中检索词的块与相邻的块分好，再按助手的主体检索
	//（与对外 MCP 的做法相同：下游要看得见命中的块，这条结果才能交付）。
	if s.classifies(ctx) {
		if ok, err := s.database.HasAccess(ctx, s.principal, domain.ScopeObservation); err == nil && ok {
			candidates := observationQuery
			candidates.Limit = min(100, observationQuery.Limit*2)
			if found, err := s.database.SearchObservations(ctx, domain.Owner(), candidates); err == nil && len(found) > 0 {
				ids := make([]string, len(found))
				for i, hit := range found {
					ids[i] = hit.ID
				}
				if matched, err := s.database.PendingBlocksMatching(ctx, s.principal, observationQuery.Keywords, ids, 2, 400); err == nil && len(matched) > 0 {
					s.classification.Blocks(ctx, matched)
				}
			}
		}
	}
	hits, err := s.database.SearchObservations(ctx, s.principal, observationQuery)
	if err != nil {
		return nil
	}
	needed := min(2, len(terms))
	type keptObservation struct {
		observation RecalledObservation
		matched     int
	}
	var kept []keptObservation
	for _, hit := range hits {
		if hit.Excerpt == "" {
			continue
		}
		excerpt := foldForMatching(hit.Excerpt)
		matched := 0
		for _, term := range terms {
			if strings.Contains(excerpt, foldForMatching(term)) {
				matched++
			}
		}
		if matched < needed {
			continue
		}
		observation := RecalledObservation{ID: hit.ID, FirstSeen: hit.FirstSeen, LastSeen: hit.LastSeen, Excerpt: hit.Excerpt}
		if hit.AppName != nil {
			observation.App = *hit.AppName
		}
		if hit.WindowTitle != nil {
			observation.WindowTitle = *hit.WindowTitle
		}
		kept = append(kept, keptObservation{observation, matched})
	}
	sort.SliceStable(kept, func(i, j int) bool {
		if kept[i].matched != kept[j].matched {
			return kept[i].matched > kept[j].matched
		}
		return kept[i].observation.LastSeen.After(kept[j].observation.LastSeen)
	})
	if len(kept) > limit {
		kept = kept[:limit]
	}
	out := make([]RecalledObservation, len(kept))
	for i, item := range kept {
		out[i] = item.observation
	}
	return out
}

// foldForMatching 对应 `range(of:options: [.caseInsensitive, .widthInsensitive])` 的比较：不分大小写、不分全角半角。
func foldForMatching(text string) string { return swiftLower(width.Fold.String(text)) }
