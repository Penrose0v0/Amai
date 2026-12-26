package assistant

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"slices"
	"sort"
	"strings"
	"sync"
	"time"

	"golang.org/x/text/width"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/privacy"
	"github.com/Penrose0v0/Amai/src/hub/internal/retrieval"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
	"github.com/Penrose0v0/Amai/src/hub/internal/textrules"
)

// Classification 是助手读到未分类内容之前的按需分类（ADR-0015：下游命中未分类数据时先分类、写回，再做权限检查）。
// 对应 AssistantClassification。分类失败、超时或没有可用的分类器时什么也不做，未分类的内容照旧读不到。
type Classification interface {
	// IsAvailable：现在有没有可用的分类器（本机模式没有）。没有时不为分类准备候选。
	IsAvailable(ctx context.Context) bool
	// Derived 分类这些派生数据（记忆、活动、笔记）里还没有等级的，以及要先判定类别才知道能不能读的。
	Derived(ctx context.Context, targets []privacy.DerivedTarget)
	// Blocks 分类这些内容块（检索命中的屏幕文字），连同它们所在窗口的应用与标题。
	Blocks(ctx context.Context, ids []int64)
}

// classificationTrigger 写进分类事件的触发来源。与 Swift 的 AppModel.assistantClassification 相同。
const classificationTrigger = "assistant:recall"

// CloudEngineAuthorization 是 ServiceClassification 核对云端引擎授权用到的存储接口。*store.Store 满足它。
type CloudEngineAuthorization interface {
	IsCloudEngineAuthorized(ctx context.Context, name string) (bool, error)
}

// ServiceClassification 把 Hub 里唯一的按需分类服务（privacy.Service）接到助手上。
// 对应 AppModel.assistantClassification 的装配。
type ServiceClassification struct {
	Service *privacy.Service
	// Resolve 与交给 privacy.NewService 的是同一个：现在用哪个分类器。
	Resolve privacy.Resolver
	Store   CloudEngineAuthorization
	// Trigger 与 Principal 写进分类事件：空时是助手的（"assistant:recall"、assistant）。Principal 还决定要不要判定类别。
	Trigger   string
	Principal domain.Principal
}

func (c ServiceClassification) event() (trigger string, principal domain.Principal) {
	trigger, reader := c.Trigger, c.Principal
	if trigger == "" {
		trigger = classificationTrigger
	}
	if !reader.IsValid() {
		reader = domain.Assistant()
	}
	return trigger, reader
}

// IsAvailable 实现 Classification：有分类器，并且（云端分类器时）用户已授权它作为引擎处理数据。
func (c ServiceClassification) IsAvailable(ctx context.Context) bool {
	if c.Service == nil || c.Resolve == nil {
		return false
	}
	available := c.Resolve(ctx)
	if available.Classifier == nil {
		return false
	}
	if available.PrincipalName == "" {
		return true
	}
	authorized, err := c.Store.IsCloudEngineAuthorized(ctx, available.PrincipalName)
	return err == nil && authorized
}

// Derived 实现 Classification。
func (c ServiceClassification) Derived(ctx context.Context, targets []privacy.DerivedTarget) {
	trigger, principal := c.event()
	c.Service.ClassifyDerived(ctx, targets, trigger, principal)
}

// Blocks 实现 Classification。
func (c ServiceClassification) Blocks(ctx context.Context, ids []int64) {
	trigger, principal := c.event()
	c.Service.ClassifyBlocks(ctx, ids, trigger, principal)
}

// MainStore 是助手用到的主数据库接口。*store.Store 满足它。
type MainStore interface {
	SearchMemories(ctx context.Context, principal domain.Principal, query store.MemoryQuery) ([]store.MemoryRecord, error)
	SearchActivities(ctx context.Context, principal domain.Principal, query store.ActivityQuery) ([]store.ActivityRecord, error)
	Memory(ctx context.Context, principal domain.Principal, id string) (*store.MemoryRecord, error)
	Activity(ctx context.Context, principal domain.Principal, id string) (*store.ActivityRecord, error)
	Evidence(ctx context.Context, principal domain.Principal, source store.DerivedRef) (*store.EvidenceList, error)
	Notes(ctx context.Context, principal domain.Principal, scope store.NoteScope) ([]store.NoteRecord, error)
	SearchObservations(ctx context.Context, principal domain.Principal, query store.ObservationQuery) ([]store.ObservationHit, error)
	PendingBlocksMatching(ctx context.Context, reader domain.Principal, keywords string, observationIDs []string, neighbors, limit int) ([]int64, error)
	HasAccess(ctx context.Context, principal domain.Principal, scope domain.AccessScope) (bool, error)
	TopicNeed(ctx context.Context, principal domain.Principal, scope domain.AccessScope) (store.TopicNeed, error)
}

var _ MainStore = (*store.Store)(nil)

// DatabaseSource 是主数据库作为助手的记忆来源。对应 Sources/AmaiAssistant/DatabaseMemorySource.swift。
//
//   - **长期记忆与活动**：混合检索（关键词 + 语义向量）在检索索引上进行，索引的输入是主数据库的记录。
//     索引只是可重建的缓存：命中之后一律按标识回主数据库、以助手的访问主体重新读取，删掉的、没有权限的直接丢弃；
//     文字、隐私等级与依据（来源关联）都以数据库为准。
//   - **时间线**：直接按天读活动与当天的笔记（日终摘要、用户手写）。
//   - **感知数据**：按问题里的检索词找屏幕上出现过的文字，只保留命中多个检索词的。
//   - **权限**：助手是下游主体 assistant，与外部 Agent 用同一套授权——每个范围一个等级上限，由存储层执行：
//     未分类、L3、L4 与超过上限的内容读不到；没有授权的范围被拒绝，这里就什么都不给。不论助手用本机还是云端模型都一样。
//   - **按需分类**：有授权的范围里还没有等级的内容，先放进检索候选（在同一个进程里以 owner 读出，语义与 Swift 相同）；
//     命中之后交给 Classification 分类、写回，再以助手的主体读取。分不好的不交付。
//     **候选只用来决定"分类哪些"，内容只经助手的主体交付**——检索结果不带正文（retrieval.ChunkHit），这条约束由类型保证。
type DatabaseSource struct {
	database       MainStore
	principal      domain.Principal
	categories     retrieval.CategorySet
	screenHistory  bool
	index          *retrieval.Index
	embedder       retrieval.Embedder
	classification Classification
	location       *time.Location
	now            func() time.Time
	log            *slog.Logger

	// syncMu 让同步串行（Swift 里由 actor 保证）；syncedAt 是上一次同步的时间。
	syncMu   sync.Mutex
	syncedAt time.Time
	synced   bool
}

const (
	// syncInterval：两次同步之间至少隔这么久。一次对话里连续几次检索不必每次都重读全部记录。
	syncInterval = 20 * time.Second
	// evidencePerMemory：每条记忆最多附几条依据。
	evidencePerMemory = 2
	// lowConfidenceThreshold 对应 TimelineBlock.lowConfidenceThreshold。
	lowConfidenceThreshold = 0.5
)

// DatabaseSourceOptions 是 DatabaseSource 的可选部分。
type DatabaseSourceOptions struct {
	// Principal 的零值表示助手主体（domain.Assistant）。
	Principal domain.Principal
	// Embedder 为 nil 时检索只用关键词。
	Embedder retrieval.Embedder
	// Classification 为 nil 时未分类的内容助手读不到。
	Classification Classification
	// Location 为 nil 时用 UTC。
	Location *time.Location
	// Now 是 Prepare 用的时钟（检索用调用方给的时间）；为 nil 时用 time.Now。
	Now    func() time.Time
	Logger *slog.Logger
}

// NewDatabaseSource 创建主数据库来源。
//
//   - categories：有授权的记忆主题，以及（活动记录有授权时）daily。只用来跳过没有授权的检索；权限由存储层执行。
//   - screenHistory：屏幕历史是否有授权。同样只用来决定要不要检索。
func NewDatabaseSource(
	database MainStore, index *retrieval.Index, categories retrieval.CategorySet, screenHistory bool, options DatabaseSourceOptions,
) *DatabaseSource {
	s := &DatabaseSource{
		database: database, principal: options.Principal, categories: categories, screenHistory: screenHistory,
		index: index, embedder: options.Embedder, classification: options.Classification, location: options.Location,
		now: options.Now, log: options.Logger,
	}
	if s.now == nil {
		s.now = time.Now
	}
	if !s.principal.IsValid() {
		s.principal = domain.Assistant()
	}
	if s.categories == nil {
		s.categories = retrieval.CategorySet{}
	}
	if s.location == nil {
		s.location = time.UTC
	}
	if s.log == nil {
		s.log = slog.Default()
	}
	return s
}

// RecallCategories 把访问授权换成检索时可以跳过的部分：有授权的记忆主题，加上（活动记录有授权时）每日记录。
// 权限本身由存储层执行。对应 AssistantConfiguration.recallCategories。
func RecallCategories(access domain.AssistantAccess) retrieval.CategorySet {
	set := retrieval.CategorySet{}
	for _, name := range access.GrantedMemoryCategories() {
		if category, ok := retrieval.ParseCategory(name); ok {
			set[category] = true
		}
	}
	if access.GrantsActivity() {
		set[retrieval.Daily] = true
	}
	return set
}

// Categories 实现 RecallSource。
func (s *DatabaseSource) Categories() retrieval.CategorySet { return s.categories }

// ReadsScreenHistory 实现 RecallSource。
func (s *DatabaseSource) ReadsScreenHistory() bool { return s.screenHistory }

// MARK: 索引

func (s *DatabaseSource) classifies(ctx context.Context) bool {
	return s.classification != nil && s.classification.IsAvailable(ctx)
}

// Sync 把这个主体能读的长期记忆与活动同步进检索索引（只改变了的部分）。force 为 false 时受 syncInterval 节流。
func (s *DatabaseSource) Sync(ctx context.Context, force bool, now time.Time) (retrieval.SyncResult, error) {
	s.syncMu.Lock()
	defer s.syncMu.Unlock()
	if !force && s.synced && now.Sub(s.syncedAt) < syncInterval {
		return retrieval.SyncResult{}, nil
	}
	for {
		if err := ctx.Err(); err != nil {
			return retrieval.SyncResult{}, err
		}
		// 读记录之前记下索引的删除清理次数：读的过程中用户删除了数据的话，这批记录不能写进索引（见下）。
		generation := s.index.RemovalGeneration()
		records, err := s.readRecords(ctx)
		if err != nil {
			return retrieval.SyncResult{}, err
		}
		result, applied, err := s.index.SyncRecords(ctx, records, generation)
		if err != nil {
			return retrieval.SyncResult{}, err
		}
		if !applied {
			// 读记录期间发生过删除清理（retrieval.Cleaner）：这批记录可能含有已删除的内容，丢掉重读。
			continue
		}
		s.syncedAt, s.synced = now, true
		if result.Indexed > 0 || result.Removed > 0 {
			s.log.Info("recall index synced", "indexed", result.Indexed, "removed", result.Removed, "unchanged", result.Unchanged)
		}
		return result, nil
	}
}

func (s *DatabaseSource) readRecords(ctx context.Context) ([]retrieval.Record, error) {
	var records []retrieval.Record
	// 主数据库的六个分区（含 social）。
	var memoryCategories []string
	for _, category := range retrieval.AllCategories {
		if category != retrieval.Daily && s.categories[category] {
			memoryCategories = append(memoryCategories, string(category))
		}
	}
	if len(memoryCategories) > 0 {
		query := store.NewMemoryQuery()
		query.Categories = memoryCategories
		query.Limit = 500
		add := func(memory store.MemoryRecord) {
			category, ok := retrieval.ParseCategory(memory.Category)
			if !ok {
				return
			}
			file, ok := category.File()
			if !ok {
				return
			}
			heading := ""
			if memory.Section != nil {
				heading = *memory.Section
			}
			records = append(records, retrieval.Record{Ref: retrieval.MemoryRef(memory.ID), File: file, Heading: heading, Content: "- " + memory.Text})
		}
		memories, err := s.allMemories(ctx, query, s.principal)
		if err != nil && !errors.Is(err, domain.ErrAccessDenied) {
			return nil, err
		}
		for _, memory := range memories {
			add(memory)
		}
		// 有授权的主题里还没有等级的记忆：作为候选进索引，命中时先分类再交付（SearchForRecall）。
		if s.classifies(ctx) {
			// 这些主题里助手在授权表里确实有授权的（存储层的授权为准，不只看设置）。
			var granted []string
			for _, name := range memoryCategories {
				if ok, err := s.database.HasAccess(ctx, s.principal, domain.ScopeMemory(name)); err == nil && ok {
					granted = append(granted, name)
				}
			}
			if len(granted) > 0 {
				query.Categories = granted
				query.Offset = 0
				candidates, err := s.allMemories(ctx, query, domain.Owner())
				if err != nil {
					return nil, err
				}
				for _, memory := range candidates {
					if memory.PrivacyLevel == nil {
						add(memory)
					}
				}
			}
		}
	}
	if s.categories[retrieval.Daily] {
		query := store.NewActivityQuery()
		query.Limit = 100_000
		add := func(activity store.ActivityRecord) { records = append(records, s.activityRecord(activity)) }
		activities, err := s.database.SearchActivities(ctx, s.principal, query)
		if err != nil && !errors.Is(err, domain.ErrAccessDenied) {
			return nil, err
		}
		for _, activity := range activities {
			add(activity)
		}
		if s.classifies(ctx) {
			if ok, err := s.database.HasAccess(ctx, s.principal, domain.ScopeActivity); err == nil && ok {
				candidates, err := s.database.SearchActivities(ctx, domain.Owner(), query)
				if err != nil {
					return nil, err
				}
				need, err := s.database.TopicNeed(ctx, s.principal, domain.ScopeActivity)
				if err != nil {
					return nil, err
				}
				for _, activity := range candidates {
					if needsClassification(activity.PrivacyLevel, activity.Topics, need) {
						add(activity)
					}
				}
			}
		}
	}
	return records, nil
}

// activityRecord 是一条活动在索引里的记录；activity 是按访问主体读出的，只含读得到的文字。
func (s *DatabaseSource) activityRecord(activity store.ActivityRecord) retrieval.Record {
	record := retrieval.Record{
		Ref: retrieval.ActivityRef(activity.ID), File: retrieval.DailyFile(activity.Day), Heading: activity.Day,
		Content: "- " + timelineLine(activity, s.location, true),
	}
	if day, ok := parseISODay(activity.Day, s.location); ok {
		record.Day = &day
	}
	return record
}

// needsClassification：没有等级，或者要先判定类别才知道这个主体能不能读。
func needsClassification(level *domain.PrivacyLevel, topics *domain.Topics, need store.TopicNeed) bool {
	return level == nil || (topics == nil && need.Includes(level))
}

// allMemories 分页读完一个查询。
func (s *DatabaseSource) allMemories(ctx context.Context, query store.MemoryQuery, reader domain.Principal) ([]store.MemoryRecord, error) {
	var result []store.MemoryRecord
	for {
		page, err := s.database.SearchMemories(ctx, reader, query)
		if err != nil {
			return nil, err
		}
		result = append(result, page...)
		if len(page) < query.Limit {
			return result, nil
		}
		query.Offset += len(page)
	}
}

// HasEmbedder：有向量服务（语义检索可用）。
func (s *DatabaseSource) HasEmbedder() bool { return s.embedder != nil }

// EmbedPending 给还没有向量的记录补算向量（后台进行，由调用方决定时机）。limit 不大于零时用 Swift 的默认值 2000。
func (s *DatabaseSource) EmbedPending(ctx context.Context, limit int, now time.Time) (int, error) {
	if s.embedder == nil {
		return 0, nil
	}
	if _, err := s.Sync(ctx, false, now); err != nil {
		return 0, err
	}
	return s.index.EmbedPending(ctx, s.embedder, 0, limit)
}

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

// MARK: 检索

// SearchForRecall 实现 RecallSource。
func (s *DatabaseSource) SearchForRecall(ctx context.Context, query string, limit int, now time.Time, days *DayRange) ([]RecallHit, error) {
	if len(s.categories) == 0 {
		return nil, nil
	}
	if _, err := s.Sync(ctx, false, now); err != nil {
		return nil, err
	}
	options := retrieval.DefaultSearchOptions(now)
	options.MaxResults = min(max(limit, 1), retrieval.MaxSearchLimit)
	options.Categories = s.categories
	if days != nil {
		if !s.categories[retrieval.Daily] {
			return nil, nil
		}
		options.DayFrom, options.DayTo = &days.From, &days.To
	}
	for attempt := 0; ; attempt++ {
		out, stale, err := s.searchIndex(ctx, query, options)
		if err != nil || len(stale) == 0 {
			return out, err
		}
		// 索引里还是整条文字（刚判定出类别、或授权刚收窄）：命中可能来自这个主体读不到的句子。按读得到的文字重新同步再检索，
		// 仍然对不上的不交付。
		if attempt > 0 {
			return slices.DeleteFunc(out, func(hit RecallHit) bool { return stale[hit.ID] }), nil
		}
		if _, err := s.Sync(ctx, true, now); err != nil {
			return nil, err
		}
	}
}

// searchIndex 检索一次，按需分类，再按访问主体读出命中。stale 是只有一部分可读、而索引里不是那一部分文字的活动。
func (s *DatabaseSource) searchIndex(ctx context.Context, query string, options retrieval.SearchOptions) (out []RecallHit, stale map[string]bool, err error) {
	hits, err := s.index.Search(ctx, query, s.embedder, options)
	if err != nil {
		return nil, nil, err
	}
	// 索引的命中只有标识与得分。每一条都回主数据库、按助手的主体读取；读不到的可能只是还没有分类。
	resolved := map[string]RecallHit{}
	stale = map[string]bool{}
	read := func(hit retrieval.ChunkHit) bool {
		found, partial, ok := s.resolve(ctx, hit.Ref, hit.Score)
		if !ok {
			return false
		}
		resolved[hit.Ref] = found
		if partial != nil {
			if current, err := s.index.Holds(ctx, *partial); err != nil || !current {
				stale[found.ID] = true
			}
		}
		return true
	}
	var pending []privacy.DerivedTarget
	for _, hit := range hits {
		if hit.Ref == "" || read(hit) {
			continue
		}
		if target, ok := classificationTarget(hit.Ref); ok {
			pending = append(pending, target)
		}
	}
	// 分类、写回之后再按助手的主体读一次。分不好、超过上限的照旧读不到。
	if len(pending) > 0 && s.classifies(ctx) {
		s.classification.Derived(ctx, pending)
		for _, hit := range hits {
			if _, done := resolved[hit.Ref]; done || hit.Ref == "" {
				continue
			}
			read(hit)
		}
	}
	for _, hit := range hits {
		if found, ok := resolved[hit.Ref]; ok {
			out = append(out, found)
		}
	}
	return out, stale, nil
}

func classificationTarget(ref string) (privacy.DerivedTarget, bool) {
	id, isMemory, isActivity := retrieval.ParseRef(ref)
	switch {
	case isMemory:
		return privacy.DerivedTarget{Kind: privacy.DerivedMemory, ID: id}, true
	case isActivity:
		return privacy.DerivedTarget{Kind: privacy.DerivedActivity, ID: id}, true
	}
	return privacy.DerivedTarget{}, false
}

// resolve 回主数据库按访问主体读取：已经不存在、不再有效、没有权限的不返回。
// 只有一部分可读的活动另外给出它应有的索引记录（partial）。
func (s *DatabaseSource) resolve(ctx context.Context, ref string, score float64) (hit RecallHit, partial *retrieval.Record, ok bool) {
	id, isMemory, isActivity := retrieval.ParseRef(ref)
	switch {
	case isMemory:
		memory, err := s.database.Memory(ctx, s.principal, id)
		if err != nil || memory == nil || memory.Status != store.MemoryActive {
			return RecallHit{}, nil, false
		}
		category, ok := retrieval.ParseCategory(memory.Category)
		if !ok || !s.categories[category] {
			return RecallHit{}, nil, false
		}
		file, ok := category.File()
		if !ok {
			return RecallHit{}, nil, false
		}
		hit := RecallHit{
			Kind: HitMemory, ID: memory.ID, Category: category, File: file, Content: memory.Text,
			Sources: memory.SourceDays, Score: score, PrivacyLevel: memory.PrivacyLevel,
			Evidence: s.evidence(ctx, memory.ID),
		}
		if memory.Section != nil {
			hit.Section = *memory.Section
		}
		for _, day := range memory.SourceDays {
			if day > hit.Date {
				hit.Date = day
			}
		}
		return hit, nil, true
	case isActivity:
		if !s.categories[retrieval.Daily] {
			return RecallHit{}, nil, false
		}
		activity, err := s.database.Activity(ctx, s.principal, id)
		if err != nil || activity == nil {
			return RecallHit{}, nil, false
		}
		if activity.Partial {
			record := s.activityRecord(*activity)
			partial = &record
		}
		return RecallHit{
			Kind: HitActivity, ID: activity.ID, Category: retrieval.Daily, File: retrieval.DailyFile(activity.Day),
			Content: timelineLine(*activity, s.location, true), Date: activity.Day, Sources: []string{activity.Day},
			Score: score, PrivacyLevel: activity.PrivacyLevel,
		}, partial, true
	}
	return RecallHit{}, nil, false
}

// evidence 是一条记忆的依据里的活动（日期、时间与标题），最多 evidencePerMemory 条，新的在前。读不到的不列。
func (s *DatabaseSource) evidence(ctx context.Context, memoryID string) []string {
	if !s.categories[retrieval.Daily] {
		return nil
	}
	list, err := s.database.Evidence(ctx, s.principal, store.MemoryRef(memoryID))
	if err != nil || list == nil {
		return nil
	}
	var activities []store.ActivityRecord
	for _, link := range list.Links {
		if link.State != store.LinkValid || link.Target.Kind() != "activity" {
			continue
		}
		activity, err := s.database.Activity(ctx, s.principal, link.Target.StorageID())
		if err != nil || activity == nil {
			continue
		}
		activities = append(activities, *activity)
	}
	sort.SliceStable(activities, func(i, j int) bool { return activities[i].Start.After(activities[j].Start) })
	if len(activities) > evidencePerMemory {
		activities = activities[:evidencePerMemory]
	}
	var out []string
	for _, activity := range activities {
		out = append(out, activity.Day+" "+timelineLine(activity, s.location, false))
	}
	return out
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

// MARK: 格式

func clock(t time.Time, loc *time.Location) string { return t.In(loc).Format("15:04") }

// timelineLine：`09:00–10:00 标题 — 摘要`。对应 DatabaseMemorySource.timelineLine。
func timelineLine(activity store.ActivityRecord, loc *time.Location, withSummary bool) string {
	line := clock(activity.Start, loc) + "–" + clock(activity.End, loc) + " " + activity.Title
	if withSummary && activity.Summary != "" {
		line += " — " + activity.Summary
	}
	return line
}

// parseISODay 对应 DatabaseMemorySource.day：`yyyy-MM-dd` 在给定时区的 00:00。
func parseISODay(name string, loc *time.Location) (time.Time, bool) {
	day, err := time.ParseInLocation("2006-01-02", name, loc)
	return day, err == nil
}
