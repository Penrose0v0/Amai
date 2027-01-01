package mcpserver

import (
	"context"
	"errors"
	"reflect"
	"slices"
	"strings"
	"time"
	"unicode"

	"golang.org/x/text/cases"
	"golang.org/x/text/runes"
	"golang.org/x/text/transform"
	"golang.org/x/text/unicode/norm"

	"github.com/modelcontextprotocol/go-sdk/mcp"

	"github.com/Penrose0v0/Amai/src/hub/internal/assistant"
	"github.com/Penrose0v0/Amai/src/hub/internal/control"
	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/privacy"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// 服务不可用时的说明文字（AmaiMCPServer.swift:59-77），外部 Agent 会把它转述给用户。权限限制的提示见 access.go。
const (
	messageNoObservationStore = "Amai's observation store is not available yet. It is created by the Amai app; make sure a recent version of Amai has been running."
	messageDisabled           = "Amai memory access over MCP is turned off. The user can enable it by setting \"mcp\": {\"enabled\": true} in Amai's config.json."
	messageUnreadableConfig   = "Amai's config.json is missing or invalid, so memory access over MCP is turned off."
)

// unavailable 是工具层面的拒绝：说明文字直接交给客户端。
type unavailable struct{ message string }

func (u *unavailable) Error() string { return u.message }

// 一天的活动最多返回这么多条；一个分区最多返回这么多条记忆（AmaiMCPServer+Database.swift:259-262）。
const (
	maxTimelineEntries = 500
	maxCategoryEntries = 1000
	// 低于它的活动标为低置信（TimelineBlock.lowConfidenceThreshold）。
	lowConfidenceThreshold = 0.5
)

var observationTools = []string{"search_observations", "get_observation"}
var databaseMemoryTools = []string{"search_memory", "get_timeline", "get_memory", "get_evidence"}

func failure(message string) *mcp.CallToolResult {
	return &mcp.CallToolResult{Content: []mcp.Content{&mcp.TextContent{Text: message}}, IsError: true}
}

// call 执行一次工具调用。对应 AmaiMCPServer.call（AmaiMCPServer.swift:183-225）。
// 全部读取都以 principal（external:mcp:<客户端名>）经存储层进行，过滤由存储层完成；这里不做任何权限判断。
func (s *Server) call(ctx context.Context, principal domain.Principal, name string, raw []byte, decision control.Decision) *mcp.CallToolResult {
	args := parseArguments(raw)
	var result *mcp.CallToolResult
	err := s.checkOpen(ctx)
	if err == nil {
		switch {
		case slices.Contains(observationTools, name):
			result, err = s.callObservationTool(ctx, principal, name, args)
		case slices.Contains(databaseMemoryTools, name):
			result, err = s.callDatabaseMemoryTool(ctx, principal, name, args)
		case isDeviceTool(name):
			result, err = s.callDeviceTool(ctx, principal, name, args, decision)
		default:
			result = failure("Unknown tool " + name)
		}
	}
	if err == nil {
		return result
	}
	var refused *unavailable
	switch {
	case errors.As(err, &refused):
		return failure(refused.message)
	case errors.Is(err, domain.ErrAccessDenied):
		return failure(messageUnavailable(principal))
	case errors.Is(err, domain.ErrUnusable):
		return failure(messageNoObservationStore)
	default:
		// 日志只有工具名与错误的类型，不含查询与内容。
		s.logger.Error("mcp tool failed", "tool", toolLogName(name), "error", errorTypeName(err))
		// Swift 在这里附上 error.localizedDescription；Go 的错误文本可能带出 SQL 或参数，不交给客户端。
		return failure("Amai could not read its memory: internal error")
	}
}

// checkOpen 是总开关：每次调用都重新询问（设置变更立即生效）。关闭、读不出来、没有主数据库时一律拒绝（fail closed）。
// 对应 AmaiMCPServer.openDatabase（AmaiMCPServer.swift:368-375）。
func (s *Server) checkOpen(ctx context.Context) error {
	if s.settings == nil {
		return &unavailable{messageUnreadableConfig}
	}
	enabled, err := s.settings.MCPEnabled(ctx)
	if err != nil {
		return &unavailable{messageUnreadableConfig}
	}
	if !enabled {
		return &unavailable{messageDisabled}
	}
	if s.store == nil {
		return &unavailable{messageNoObservationStore}
	}
	return nil
}

// MARK: 感知数据（AmaiMCPServer.swift:272-324）

func (s *Server) callObservationTool(ctx context.Context, principal domain.Principal, name string, args arguments) (*mcp.CallToolResult, error) {
	if name == "search_observations" {
		query := store.NewObservationQuery()
		query.Keywords, _ = args.string("query")
		query.AppName, _ = args.string("app")
		query.WindowTitle, _ = args.string("window_title")
		query.Limit = args.limit("limit", 20)
		for _, key := range []string{"from", "to"} {
			text, ok := args.string(key)
			if !ok {
				continue
			}
			at, ok := parseTime(text)
			if !ok {
				return failure(key + " must be an ISO 8601 time such as 2026-11-27T09:30:00+09:00"), nil
			}
			if key == "from" {
				query.From = &at
			} else {
				query.To = &at
			}
		}
		// 先找出这次检索可能交付的感知数据（用户本人的视角，只在 Hub 里用，不交给客户端），把其中未分类的、要先判定类别的分好；
		// 再按这个客户端的权限检索。分类失败的内容保持未分类，权限检查不会交付它们。
		granted, err := s.store.HasAccess(ctx, principal, domain.ScopeObservation)
		if err != nil {
			return nil, err
		}
		if granted && s.classifier != nil {
			candidates := query
			candidates.Limit = min(100, query.Limit*2)
			hits, err := s.store.SearchObservations(ctx, domain.Owner(), candidates)
			if err != nil {
				return nil, err
			}
			ids := make([]string, 0, len(hits))
			for _, hit := range hits {
				ids = append(ids, hit.ID)
			}
			if query.Keywords != "" {
				// 有关键词：只分命中的块与相邻的块（连同它们所在上下文的应用与标题），摘录以命中的行为中心。
				matched, err := s.store.PendingBlocksMatching(ctx, principal, query.Keywords, ids, 2, 400)
				if err != nil {
					return nil, err
				}
				if len(matched) > 0 {
					s.classifier.ClassifyBlocks(ctx, matched, "downstream:"+name, principal)
				}
			} else if len(ids) > 0 {
				// 没有关键词：摘录取开头的内容，每个窗口这次最多分 40 块。
				s.classifier.ClassifyObservations(ctx, ids, "downstream:"+name, principal, 40)
			}
		}
		hits, err := s.store.SearchObservations(ctx, principal, query)
		if err != nil {
			return nil, err
		}
		results := make([]object, 0, len(hits))
		for _, hit := range hits {
			result := object{
				"id": hit.ID, "first_seen": hit.FirstSeen, "last_seen": hit.LastSeen, "count": hit.Count,
				"excerpt": hit.Excerpt,
			}
			putString(result, "app", hit.AppName)
			putString(result, "bundle_id", hit.BundleID)
			putString(result, "window_title", hit.WindowTitle)
			results = append(results, result)
		}
		return s.success(ctx, principal, object{"results": results})
	}

	id, _ := args.string("id")
	if id == "" {
		return failure("id is required"), nil
	}
	granted, err := s.store.HasAccess(ctx, principal, domain.ScopeObservation)
	if err != nil {
		return nil, err
	}
	if granted && s.classifier != nil {
		s.classifier.ClassifyObservations(ctx, []string{id}, "downstream:"+name, principal, 0)
	}
	detail, err := s.store.Observation(ctx, principal, id)
	if err != nil {
		return nil, err
	}
	// 只认完整的标识：存储层也接受唯一的前缀，而前缀是否唯一取决于这个客户端看不到的数据。
	if detail == nil || !strings.EqualFold(detail.ID, id) {
		return failure(messageUnavailable(principal)), nil
	}
	result := object{
		"id": detail.ID, "time": detail.WallTime, "trigger": detail.TriggerKind,
		"blocks": s.blockResults(principal, detail.Blocks), "ax_blocks": s.blockResults(principal, detail.AXBlocks),
	}
	putString(result, "app", detail.AppName)
	putString(result, "bundle_id", detail.BundleID)
	putString(result, "window_title", detail.WindowTitle)
	return s.success(ctx, principal, result)
}

func (s *Server) blockResults(principal domain.Principal, blocks []store.ObservationBlock) []object {
	out := make([]object, 0, len(blocks))
	for _, block := range blocks {
		item := object{"id": s.blockIdentifier(principal, block.ID), "text": block.Text}
		putLevel(item, "privacy_level", block.PrivacyLevel)
		out = append(out, item)
	}
	return out
}

// MARK: 记忆与活动（AmaiMCPServer+Database.swift:121-323）

func (s *Server) callDatabaseMemoryTool(ctx context.Context, principal domain.Principal, name string, args arguments) (*mcp.CallToolResult, error) {
	// 先把这次可能交付的派生数据里未分类的分好（用户本人视角，只在 Hub 里用），再按客户端的权限读取。
	// get_evidence 要沿来源关联找候选，另由 classifyEvidence 处理。
	if name != "get_evidence" {
		s.classifyCandidates(ctx, principal, name, args)
	}
	switch name {
	case "search_memory":
		query, _ := args.string("query")
		if trimWhitespace(query) == "" {
			return failure("query is required"), nil
		}
		results, err := s.searchDatabase(ctx, principal, query, args.limit("limit", 10))
		if err != nil {
			return nil, err
		}
		return s.success(ctx, principal, object{"results": results})
	case "get_timeline":
		date, ok := args.string("date")
		if !ok {
			return failure("date is required"), nil
		}
		day, ok := resolveDay(date, s.now(), s.location)
		if !ok {
			return failure("Invalid date \"" + date + "\". Use YYYY-MM-DD, today or yesterday."), nil
		}
		timeline, err := s.timeline(ctx, principal, day)
		if err != nil {
			return nil, err
		}
		return s.success(ctx, principal, timeline)
	case "get_memory":
		category, _ := args.string("category")
		if !slices.Contains(store.MemoryCategories(), category) {
			return failure("category must be one of: " + strings.Join(store.MemoryCategories(), ", ")), nil
		}
		topic, hasTopic := args.string("topic")
		memory, err := s.categoryMemory(ctx, principal, category, topic, hasTopic)
		if err != nil {
			return nil, err
		}
		return s.success(ctx, principal, memory)
	default: // get_evidence
		id, _ := args.string("id")
		if id == "" {
			return failure("id is required"), nil
		}
		var source store.DerivedRef
		switch kind, _ := args.string("kind"); kind {
		case "memory":
			source = store.MemoryRef(id)
		case "activity":
			source = store.ActivityRef(id)
		default:
			return failure("kind must be memory or activity"), nil
		}
		s.classifyEvidence(ctx, principal, source)
		list, err := s.store.Evidence(ctx, principal, source)
		if err != nil {
			return nil, err
		}
		if list == nil {
			return failure(messageUnavailable(principal)), nil
		}
		return s.success(ctx, principal, object{"kind": source.Kind(), "id": source.ID(), "evidence": s.evidenceResults(principal, list.Links)})
	}
}

// classifyCandidates 找出这次调用可能交付的派生数据中未分类的、要先判定类别才知道能不能交付的，交给按需分类：检索命中的记忆与活动、
// 某一天的活动与笔记、某个分区的记忆与笔记。客户端对相应范围没有任何授权时不分类（反正会被拒绝）。
// 读取候选出错时只记日志、不分类，调用照常继续（与 Swift 相同）。
func (s *Server) classifyCandidates(ctx context.Context, principal domain.Principal, name string, args arguments) {
	if s.classifier == nil {
		return
	}
	targets, err := s.candidates(ctx, principal, name, args)
	if err != nil {
		s.logger.Info("on-demand classification candidates failed", "tool", name, "error", errorTypeName(err))
		return
	}
	if len(targets) > 0 {
		s.classifier.ClassifyDerived(ctx, targets, "downstream:"+name, principal)
	}
}

func (s *Server) candidates(ctx context.Context, principal domain.Principal, name string, args arguments) ([]privacy.DerivedTarget, error) {
	owner := domain.Owner()
	need, err := s.store.TopicNeed(ctx, principal, domain.ScopeActivity)
	if err != nil {
		return nil, err
	}
	pending := func(level *domain.PrivacyLevel, topics *domain.Topics) bool {
		return level == nil || (topics == nil && need.Includes(level))
	}
	var targets []privacy.DerivedTarget
	addMemories := func(records []store.MemoryRecord) {
		for _, record := range records {
			if record.PrivacyLevel == nil {
				targets = append(targets, privacy.DerivedTarget{Kind: privacy.DerivedMemory, ID: record.ID})
			}
		}
	}
	addActivities := func(records []store.ActivityRecord) {
		for _, record := range records {
			if pending(record.PrivacyLevel, record.Topics) {
				targets = append(targets, privacy.DerivedTarget{Kind: privacy.DerivedActivity, ID: record.ID})
			}
		}
	}
	addNotes := func(records []store.NoteRecord) {
		for _, record := range records {
			// 分区笔记按分区授权，没有类别；只有每天的笔记会判定（存储层按范围筛选）。
			if pending(record.PrivacyLevel, record.Topics) {
				targets = append(targets, privacy.DerivedTarget{Kind: privacy.DerivedNote, ID: record.ID})
			}
		}
	}
	switch name {
	case "search_memory":
		query, _ := args.string("query")
		if trimWhitespace(query) == "" {
			return nil, nil
		}
		limit := args.limit("limit", 10)
		anyMemory, err := s.anyMemoryGrant(ctx, principal)
		if err != nil {
			return nil, err
		}
		if anyMemory {
			q := store.NewMemoryQuery()
			q.Keywords, q.Match, q.Limit = query, store.MatchAny, limit*2
			records, err := s.store.SearchMemories(ctx, owner, q)
			if err != nil {
				return nil, err
			}
			addMemories(records)
		}
		granted, err := s.store.HasAccess(ctx, principal, domain.ScopeActivity)
		if err != nil {
			return nil, err
		}
		if granted {
			q := store.NewActivityQuery()
			q.Keywords, q.Match, q.Limit = query, store.MatchAny, limit*2
			records, err := s.store.SearchActivities(ctx, owner, q)
			if err != nil {
				return nil, err
			}
			addActivities(records)
		}
	case "get_timeline":
		date, ok := args.string("date")
		if !ok {
			return nil, nil
		}
		day, ok := resolveDay(date, s.now(), s.location)
		if !ok {
			return nil, nil
		}
		granted, err := s.store.HasAccess(ctx, principal, domain.ScopeActivity)
		if err != nil || !granted {
			return nil, err
		}
		q := store.NewActivityQuery()
		q.Day, q.Limit = &day, maxTimelineEntries
		activities, err := s.store.SearchActivities(ctx, owner, q)
		if err != nil {
			return nil, err
		}
		addActivities(activities)
		notes, err := s.store.Notes(ctx, owner, store.DayNotes(day))
		if err != nil {
			return nil, err
		}
		addNotes(notes)
	case "get_memory":
		category, _ := args.string("category")
		if !slices.Contains(store.MemoryCategories(), category) {
			return nil, nil
		}
		granted, err := s.store.HasAccess(ctx, principal, domain.ScopeMemory(category))
		if err != nil || !granted {
			return nil, err
		}
		q := store.NewMemoryQuery()
		q.Categories, q.Limit = []string{category}, maxCategoryEntries
		memories, err := s.store.SearchMemories(ctx, owner, q)
		if err != nil {
			return nil, err
		}
		addMemories(memories)
		notes, err := s.store.Notes(ctx, owner, store.CategoryNotes(category))
		if err != nil {
			return nil, err
		}
		addNotes(notes)
	}
	return targets, nil
}

func (s *Server) anyMemoryGrant(ctx context.Context, principal domain.Principal) (bool, error) {
	for _, category := range store.MemoryCategories() {
		granted, err := s.store.HasAccess(ctx, principal, domain.ScopeMemory(category))
		if err != nil || granted {
			return granted, err
		}
	}
	return false, nil
}

// searchDatabase 是 search_memory 的检索：有检索来源时用混合检索（searchRecall），否则用主数据库上的关键词检索
// （searchKeywords）。两者的结果字段相同。
func (s *Server) searchDatabase(ctx context.Context, principal domain.Principal, query string, limit int) ([]object, error) {
	if s.recall != nil {
		source, err := s.recall(ctx, principal)
		if err == nil {
			return s.searchRecall(ctx, principal, source, query, limit)
		}
		s.logger.Warn("recall unavailable; search_memory uses keywords", "error", errorTypeName(err))
	}
	return s.searchKeywords(ctx, principal, query, limit)
}

// searchRecall：混合检索，按得分排序（记忆与活动一起排）。没有任何授权时拒绝。
// 检索的命中已经按调用方的主体从主数据库读过（索引只是缓存）；活动再读一次，取标题与摘要（与关键词检索的字段相同）。
func (s *Server) searchRecall(ctx context.Context, principal domain.Principal, source RecallSource, query string, limit int) ([]object, error) {
	if len(source.Categories()) == 0 {
		return nil, &unavailable{messageUnavailable(principal)}
	}
	hits, err := source.SearchForRecall(ctx, query, limit, s.now(), nil)
	if err != nil {
		return nil, err
	}
	results := []object{}
	var memories []object
	for _, hit := range hits {
		switch hit.Kind {
		case assistant.HitMemory:
			result := object{
				"kind": "memory", "id": hit.ID, "category": string(hit.Category), "section": hit.Section,
				"content": hit.Content, "sources": nonNil(hit.Sources),
			}
			if hit.Date != "" {
				result["date"] = hit.Date
			}
			putLevel(result, "privacy_level", hit.PrivacyLevel)
			results = append(results, result)
			memories = append(memories, result)
		case assistant.HitActivity:
			activity, err := s.store.Activity(ctx, principal, hit.ID)
			if err != nil || activity == nil {
				continue
			}
			result := object{
				"kind": "activity", "id": activity.ID, "category": "daily", "section": activity.Title,
				"content": activity.Summary, "date": activity.Day, "sources": []string{activity.Day},
			}
			putLevel(result, "privacy_level", activity.PrivacyLevel)
			results = append(results, result)
		}
	}
	if err := s.addEvidenceDays(ctx, principal, memories, true); err != nil {
		return nil, err
	}
	return results, nil
}

// searchKeywords：记忆与活动各查一次，交替合并。两类结果的相关度没有可比的分数，交替保证哪一类都不会被另一类挤掉。
// 没有授权的那一类直接略过；两类都没有授权才是拒绝。没有向量检索（与 Swift 相同）。
func (s *Server) searchKeywords(ctx context.Context, principal domain.Principal, query string, limit int) ([]object, error) {
	granted := false
	var memories, activities []object
	memoryQuery := store.NewMemoryQuery()
	memoryQuery.Keywords, memoryQuery.Match, memoryQuery.Limit = query, store.MatchAny, limit
	records, err := s.store.SearchMemories(ctx, principal, memoryQuery)
	switch {
	case err == nil:
		granted = true
		for _, memory := range records {
			result := object{
				"kind": "memory", "id": memory.ID, "category": memory.Category, "section": deref(memory.Section),
				"content": memory.Text, "sources": nonNil(memory.SourceDays),
			}
			if len(memory.SourceDays) > 0 {
				result["date"] = slices.Max(memory.SourceDays)
			}
			putLevel(result, "privacy_level", memory.PrivacyLevel)
			memories = append(memories, result)
		}
		if err := s.addEvidenceDays(ctx, principal, memories, true); err != nil {
			return nil, err
		}
	case !errors.Is(err, domain.ErrAccessDenied):
		return nil, err
	}
	activityQuery := store.NewActivityQuery()
	activityQuery.Keywords, activityQuery.Match, activityQuery.Limit = query, store.MatchAny, limit
	activityRecords, err := s.store.SearchActivities(ctx, principal, activityQuery)
	switch {
	case err == nil:
		granted = true
		for _, activity := range activityRecords {
			result := object{
				"kind": "activity", "id": activity.ID, "category": "daily", "section": activity.Title,
				"content": activity.Summary, "date": activity.Day, "sources": []string{activity.Day},
			}
			putLevel(result, "privacy_level", activity.PrivacyLevel)
			activities = append(activities, result)
		}
	case !errors.Is(err, domain.ErrAccessDenied):
		return nil, err
	}
	if !granted {
		return nil, &unavailable{messageUnavailable(principal)}
	}
	merged := []object{}
	for i := 0; i < max(len(memories), len(activities)) && len(merged) < limit; i++ {
		if i < len(memories) {
			merged = append(merged, memories[i])
		}
		if i < len(activities) && len(merged) < limit {
			merged = append(merged, activities[i])
		}
	}
	return merged, nil
}

func (s *Server) timeline(ctx context.Context, principal domain.Principal, day string) (object, error) {
	query := store.NewActivityQuery()
	query.Day, query.Limit = &day, maxTimelineEntries
	activities, err := s.store.SearchActivities(ctx, principal, query)
	if err != nil {
		return nil, err
	}
	notes, err := s.store.Notes(ctx, principal, store.DayNotes(day))
	if err != nil {
		return nil, err
	}
	// 检索结果从新到旧；时间线从早到晚。
	entries := make([]object, 0, len(activities))
	for i := len(activities) - 1; i >= 0; i-- {
		activity := activities[i]
		entry := object{
			"id": activity.ID, "start": activity.Start.In(s.location).Format("15:04"), "end": activity.End.In(s.location).Format("15:04"),
			"title": activity.Title, "summary": activity.Summary,
			"lowConfidence": activity.Confidence != nil && *activity.Confidence < lowConfidenceThreshold,
		}
		if activity.Confidence != nil {
			entry["confidence"] = *activity.Confidence
		}
		entries = append(entries, entry)
	}
	// 日终摘要与用户手写的笔记存在同一个范围里（daily:<日期>），靠来源区分。
	var digest, userNotes []string
	for _, note := range notes {
		if note.IsDayDigest() {
			digest = append(digest, note.Body)
		} else {
			userNotes = append(userNotes, note.Body)
		}
	}
	result := object{
		"date": day, "exists": len(activities) > 0 || len(notes) > 0, "entries": entries,
		"userNotes": strings.Join(userNotes, "\n\n"),
	}
	if summary := strings.Join(digest, "\n\n"); summary != "" {
		result["summary"] = summary
	}
	// 有活动同时进行时，把各条的时长相加会重复计算：直接给出合计。
	if spent := store.TimeOfActivities(activities); spent.Parallel >= time.Minute {
		result["activeMinutes"] = int(spent.Total.Round(time.Minute) / time.Minute)
		result["parallelMinutes"] = int(spent.Parallel.Round(time.Minute) / time.Minute)
		result["durationNote"] = "Some activities ran at the same time. activeMinutes counts overlapping time once; do not add up the entries."
	}
	return result, nil
}

func (s *Server) categoryMemory(ctx context.Context, principal domain.Principal, category, topic string, hasTopic bool) (object, error) {
	query := store.NewMemoryQuery()
	query.Categories, query.Limit = []string{category}, maxCategoryEntries
	memories, err := s.store.SearchMemories(ctx, principal, query)
	if err != nil {
		return nil, err
	}
	notes, err := s.store.Notes(ctx, principal, store.CategoryNotes(category))
	if err != nil {
		return nil, err
	}
	// 检索结果已按小节与小节内的顺序排好；这里只按出现的先后分组。
	type section struct {
		name    string
		entries []object
	}
	var sections []*section
	var entries []object
	for _, memory := range memories {
		name := deref(memory.Section)
		entry := object{"id": memory.ID, "text": memory.Text, "sources": nonNil(memory.SourceDays), "attributes": nonNilMap(memory.Attributes)}
		index := slices.IndexFunc(sections, func(s *section) bool { return s.name == name })
		if index < 0 {
			sections = append(sections, &section{name: name})
			index = len(sections) - 1
		}
		sections[index].entries = append(sections[index].entries, entry)
		entries = append(entries, entry)
	}
	if err := s.addEvidenceDays(ctx, principal, entries, false); err != nil {
		return nil, err
	}
	topics := []string{}
	for _, section := range sections {
		if section.name != "" {
			topics = append(topics, section.name)
		}
	}
	wanted := trimWhitespace(topic)
	if hasTopic && wanted != "" {
		sections = slices.DeleteFunc(sections, func(s *section) bool { return !sameTopic(s.name, wanted) })
	}
	sectionResults := make([]object, 0, len(sections))
	for _, section := range sections {
		sectionResults = append(sectionResults, object{"name": section.name, "entries": section.entries})
	}
	bodies := make([]string, 0, len(notes))
	for _, note := range notes {
		bodies = append(bodies, note.Body)
	}
	result := object{
		"category": category, "sections": sectionResults, "userNotes": strings.Join(bodies, "\n\n"), "topics": topics,
	}
	if hasTopic && wanted != "" {
		result["topic"] = wanted
	}
	// 最近的修改时间；既没有记忆也没有笔记时不出现。
	var updated []time.Time
	for _, memory := range memories {
		updated = append(updated, memory.UpdatedAt)
	}
	for _, note := range notes {
		updated = append(updated, note.UpdatedAt)
	}
	if len(updated) > 0 {
		result["updatedAt"] = slices.MaxFunc(updated, func(a, b time.Time) int { return a.Compare(b) })
	}
	return result, nil
}

// sameTopic 对应 `compare(_:options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame`。
func sameTopic(a, b string) bool {
	return foldTopic(a) == foldTopic(b)
}

var topicFolder = cases.Fold()

func foldTopic(s string) string {
	stripped, _, err := transform.String(transform.Chain(norm.NFD, runes.Remove(runes.In(unicode.Mn)), norm.NFC), s)
	if err != nil {
		stripped = s
	}
	return topicFolder.String(stripped)
}

func putString(o object, key string, value *string) {
	if value != nil {
		o[key] = *value
	}
}

func putLevel(o object, key string, level *domain.PrivacyLevel) {
	if level != nil {
		o[key] = int(*level)
	}
}

func deref(s *string) string {
	if s == nil {
		return ""
	}
	return *s
}

func nonNil(s []string) []string {
	if s == nil {
		return []string{}
	}
	return s
}

func nonNilMap(m map[string]string) map[string]string {
	if m == nil {
		return map[string]string{}
	}
	return m
}

// toolLogName 只记录已知的工具名：工具名来自客户端，未知的名称可能是任意文本。
func toolLogName(name string) string {
	for _, d := range toolDefinitions {
		if d.name == name {
			return name
		}
	}
	if isDeviceTool(name) {
		return name
	}
	return "unknown"
}

func errorTypeName(err error) string {
	var storeErr *domain.Error
	if errors.As(err, &storeErr) {
		return "store"
	}
	if errors.Is(err, context.Canceled) || errors.Is(err, context.DeadlineExceeded) {
		return "cancelled"
	}
	return reflect.TypeOf(err).String()
}
