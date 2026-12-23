package query

import (
	"time"

	"google.golang.org/protobuf/types/known/timestamppb"

	amaiv1 "github.com/Penrose0v0/Amai/src/hub/gen/amai/v1"
	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// 转换层：存储层的类型 ↔ protobuf 消息，逐字段。只带契约里有的字段；内部的自增主键（内容块除外）不出现。

// MARK: 基本类型

// levelToProto：nil（尚未分类）→ UNSPECIFIED；L0–L4 → 对应的枚举。
func levelToProto(level *domain.PrivacyLevel) amaiv1.PrivacyLevel {
	if level == nil || !level.Valid() {
		return amaiv1.PrivacyLevel_PRIVACY_LEVEL_UNSPECIFIED
	}
	return amaiv1.PrivacyLevel(int32(*level) + 1)
}

// levelFromProto 是写入用的等级：UNSPECIFIED 与不认识的取值不是等级。
func levelFromProto(level amaiv1.PrivacyLevel) (domain.PrivacyLevel, bool) {
	if level < amaiv1.PrivacyLevel_PRIVACY_LEVEL_L0 || level > amaiv1.PrivacyLevel_PRIVACY_LEVEL_L4 {
		return 0, false
	}
	return domain.PrivacyLevel(int32(level) - 1), true
}

// requireLevel 是写入请求里必填的等级。
func requireLevel(level amaiv1.PrivacyLevel, field string) (domain.PrivacyLevel, error) {
	l, ok := levelFromProto(level)
	if !ok {
		return 0, invalid(field + " must be a privacy level (L0–L4)")
	}
	return l, nil
}

func basisToProto(basis *domain.PrivacyBasis) string {
	if basis == nil {
		return ""
	}
	return string(*basis)
}

func ts(t time.Time) *timestamppb.Timestamp {
	if t.IsZero() {
		return nil
	}
	return timestamppb.New(t)
}

func tsPtr(t *time.Time) *timestamppb.Timestamp {
	if t == nil {
		return nil
	}
	return timestamppb.New(*t)
}

// timeFromProto：不设置时为 nil；设置了但不合法时报参数错误。
func timeFromProto(t *timestamppb.Timestamp, field string) (*time.Time, error) {
	if t == nil {
		return nil, nil
	}
	if err := t.CheckValid(); err != nil {
		return nil, invalid(field + " is not a valid timestamp")
	}
	v := t.AsTime()
	return &v, nil
}

// requireTime 是必填的时间。
func requireTime(t *timestamppb.Timestamp, field string) (time.Time, error) {
	v, err := timeFromProto(t, field)
	if err != nil {
		return time.Time{}, err
	}
	if v == nil {
		return time.Time{}, invalid(field + " is required")
	}
	return *v, nil
}

func matchFromProto(m amaiv1.MatchMode) store.MatchMode {
	if m == amaiv1.MatchMode_MATCH_MODE_ANY {
		return store.MatchAny
	}
	return store.MatchAll
}

func int32Ptr(v *int) *int32 {
	if v == nil {
		return nil
	}
	x := int32(*v)
	return &x
}

func copyMap(m map[string]string) map[string]string {
	if len(m) == 0 {
		return nil
	}
	out := make(map[string]string, len(m))
	for k, v := range m {
		out[k] = v
	}
	return out
}

func disclosureToProto(d store.Disclosure) *amaiv1.Disclosure {
	return &amaiv1.Disclosure{MaxLevel: levelToProto(d.MaxLevel), IncludesUnclassified: d.IncludesUnclassified}
}

// MARK: 感知数据

func hitToProto(h store.ObservationHit) *amaiv1.ObservationHit {
	return &amaiv1.ObservationHit{
		Id: h.ID, FirstSeen: ts(h.FirstSeen), LastSeen: ts(h.LastSeen), Count: int32(h.Count), Scope: h.Scope,
		AppName: h.AppName, BundleId: h.BundleID, WindowTitle: h.WindowTitle, Excerpt: h.Excerpt,
		VisibleBytes: int32(h.VisibleBytes), Partial: h.IsPartial, Disclosure: disclosureToProto(h.Disclosure),
	}
}

func blockToProto(b store.ObservationBlock) *amaiv1.ObservationBlock {
	out := &amaiv1.ObservationBlock{
		Id: b.ID, Kind: b.Kind, Text: b.Text, Confidence: b.Confidence,
		PrivacyLevel: levelToProto(b.PrivacyLevel), PrivacyBasis: basisToProto(b.PrivacyBasis),
		Role: b.Role, Editable: b.IsEditable(),
	}
	if b.Box != nil {
		out.Box = &amaiv1.NormalizedBox{X: b.Box.X, Y: b.Box.Y, Width: b.Box.Width, Height: b.Box.Height}
	}
	return out
}

func blocksToProto(bs []store.ObservationBlock) []*amaiv1.ObservationBlock {
	out := make([]*amaiv1.ObservationBlock, 0, len(bs))
	for _, b := range bs {
		out = append(out, blockToProto(b))
	}
	return out
}

func detailToProto(d store.ObservationDetail) *amaiv1.ObservationDetail {
	out := &amaiv1.ObservationDetail{
		Id: d.ID, CaptureId: d.CaptureID, DeviceId: d.DeviceID, WallTime: ts(d.WallTime), TriggerKind: d.TriggerKind,
		IdleSeconds: d.IdleSeconds, KeyIdleSeconds: d.KeyIdleSeconds, Scope: d.Scope,
		AppName: d.AppName, BundleId: d.BundleID, WindowTitle: d.WindowTitle,
		AppPrivacyLevel: levelToProto(d.AppPrivacyLevel), TitlePrivacyLevel: levelToProto(d.TitlePrivacyLevel),
		Focused: d.IsFocused, OcrState: d.OCRState, Blocks: blocksToProto(d.Blocks),
		AxState: d.AXState, AxBlocks: blocksToProto(d.AXBlocks), AxTruncated: d.AXTruncated,
		ZOrder: int32Ptr(d.ZOrder), Layer: int32Ptr(d.Layer), VisibleFraction: d.VisibleFraction,
		Partial: d.IsPartial, RedactionCount: int32(d.RedactionCount), Truncated: d.Truncated,
		RedactionVersion: int32(d.RedactionVersion), Disclosure: disclosureToProto(d.Disclosure),
	}
	if d.AXFocus != nil {
		out.AxFocus = &amaiv1.ObservationFocus{
			Role: d.AXFocus.Role, BlockId: d.AXFocus.BlockID, Empty: d.AXFocus.IsEmpty, Editable: d.AXFocus.IsEditable(),
		}
	}
	if d.Frame != nil {
		out.Frame = &amaiv1.DeviceRect{X: d.Frame.X, Y: d.Frame.Y, Width: d.Frame.Width, Height: d.Frame.Height}
	}
	return out
}

func frameToProto(f store.ObservationFrame) *amaiv1.ObservationFrame {
	return &amaiv1.ObservationFrame{Id: f.ID, Time: ts(f.Time), AppName: f.AppName, WindowTitle: f.WindowTitle, Focused: f.IsFocused}
}

func eraseCountsToProto(r store.EraseReport) *amaiv1.EraseCounts {
	return &amaiv1.EraseCounts{Captures: int32(r.Captures), Observations: int32(r.Observations), Blocks: int32(r.Blocks)}
}

func previewItemsToProto(items []store.ErasePreviewItem) []*amaiv1.ErasePreviewItem {
	out := make([]*amaiv1.ErasePreviewItem, 0, len(items))
	for _, it := range items {
		out = append(out, &amaiv1.ErasePreviewItem{Id: it.ID, Text: it.Text})
	}
	return out
}

// MARK: 活动

func activityToProto(a store.ActivityRecord) *amaiv1.ActivityRecord {
	var topics *amaiv1.ContentTopics
	if a.Topics != nil {
		topics = &amaiv1.ContentTopics{Categories: a.Topics.Names(), ByUser: a.TopicsByUser}
	}
	return &amaiv1.ActivityRecord{
		Topics: topics,
		Id:     a.ID, Day: a.Day, StartTime: ts(a.Start), EndTime: ts(a.End), Title: a.Title, Summary: a.Summary,
		Category: a.Category, Apps: append([]string(nil), a.Apps...), Confidence: a.Confidence, Origin: a.Origin,
		Status: string(a.Status), UserEditedAt: tsPtr(a.UserEditedAt),
		PrivacyLevel: levelToProto(a.PrivacyLevel), PrivacyBasis: basisToProto(a.PrivacyBasis),
		CreateTime: ts(a.CreatedAt), UpdateTime: ts(a.UpdatedAt),
	}
}

func activitiesToProto(as []store.ActivityRecord) []*amaiv1.ActivityRecord {
	out := make([]*amaiv1.ActivityRecord, 0, len(as))
	for _, a := range as {
		out = append(out, activityToProto(a))
	}
	return out
}

func activityResultToProto(k store.ActivityOutcomeKind) amaiv1.ActivityWriteResult {
	switch k {
	case store.ActivityCreated:
		return amaiv1.ActivityWriteResult_ACTIVITY_WRITE_RESULT_CREATED
	case store.ActivityUpdated:
		return amaiv1.ActivityWriteResult_ACTIVITY_WRITE_RESULT_UPDATED
	case store.ActivityUnchanged:
		return amaiv1.ActivityWriteResult_ACTIVITY_WRITE_RESULT_UNCHANGED
	case store.ActivityUserEditKept:
		return amaiv1.ActivityWriteResult_ACTIVITY_WRITE_RESULT_USER_EDIT_KEPT
	case store.ActivityTombstoned:
		return amaiv1.ActivityWriteResult_ACTIVITY_WRITE_RESULT_TOMBSTONED
	default:
		return amaiv1.ActivityWriteResult_ACTIVITY_WRITE_RESULT_UNSPECIFIED
	}
}

// activityFromProto 把用户本人的活动转成存储层的写入。等级是用户设定（basis user）；新建时必填。
func activityFromProto(in *amaiv1.ActivityInput) (store.ActivityWrite, error) {
	if in == nil {
		return store.ActivityWrite{}, invalid("activity is required")
	}
	start, err := requireTime(in.GetStartTime(), "start_time")
	if err != nil {
		return store.ActivityWrite{}, err
	}
	end, err := requireTime(in.GetEndTime(), "end_time")
	if err != nil {
		return store.ActivityWrite{}, err
	}
	status := store.ActivityStatus(in.GetStatus())
	switch status {
	case "":
		status = store.ActivityClosed
	case store.ActivityOpen, store.ActivityClosed:
	default:
		return store.ActivityWrite{}, invalid("status must be open or closed")
	}
	w := store.ActivityWrite{
		Day: in.GetDay(), Start: start, End: end, Title: in.GetTitle(), Summary: in.GetSummary(), Category: in.GetCategory(),
		Apps: append([]string(nil), in.GetApps()...), Confidence: in.Confidence, Status: status,
	}
	if id := in.GetId(); id != "" {
		w.ID = &id
	}
	level, ok := levelFromProto(in.GetPrivacyLevel())
	if !ok {
		if w.ID == nil {
			return store.ActivityWrite{}, invalid("privacy_level is required for a new activity")
		}
		// 更新已有记录时用户自己的写入不改变等级（存储层不使用这里给出的等级），给一个占位。
		level = domain.Personal
	}
	w.Privacy = store.FixedPrivacy(domain.PrivacyVerdict{Level: &level, Basis: domain.BasisUser})
	return w, nil
}

// MARK: 记忆

func memoryStatusToProto(st store.MemoryStatus) amaiv1.MemoryStatus {
	switch st {
	case store.MemoryActive:
		return amaiv1.MemoryStatus_MEMORY_STATUS_ACTIVE
	case store.MemoryRetired:
		return amaiv1.MemoryStatus_MEMORY_STATUS_RETIRED
	case store.MemoryMerged:
		return amaiv1.MemoryStatus_MEMORY_STATUS_MERGED
	default:
		return amaiv1.MemoryStatus_MEMORY_STATUS_UNSPECIFIED
	}
}

func memoryStatusFromProto(st amaiv1.MemoryStatus) (store.MemoryStatus, bool) {
	switch st {
	case amaiv1.MemoryStatus_MEMORY_STATUS_ACTIVE:
		return store.MemoryActive, true
	case amaiv1.MemoryStatus_MEMORY_STATUS_RETIRED:
		return store.MemoryRetired, true
	case amaiv1.MemoryStatus_MEMORY_STATUS_MERGED:
		return store.MemoryMerged, true
	default:
		return "", false
	}
}

func memoryToProto(m store.MemoryRecord) *amaiv1.MemoryRecord {
	return &amaiv1.MemoryRecord{
		Id: m.ID, Category: m.Category, Section: m.Section, Text: m.Text, Attributes: copyMap(m.Attributes),
		SourceDays: append([]string(nil), m.SourceDays...), Position: int32(m.Position), Status: memoryStatusToProto(m.Status),
		MergedInto: m.MergedInto, Origin: m.Origin, ConfirmTime: tsPtr(m.ConfirmedAt), UserEditedAt: tsPtr(m.UserEditedAt),
		PrivacyLevel: levelToProto(m.PrivacyLevel), PrivacyBasis: basisToProto(m.PrivacyBasis),
		CreateTime: ts(m.CreatedAt), UpdateTime: ts(m.UpdatedAt), UserProtected: m.IsUserProtected(),
	}
}

func memoriesToProto(ms []store.MemoryRecord) []*amaiv1.MemoryRecord {
	out := make([]*amaiv1.MemoryRecord, 0, len(ms))
	for _, m := range ms {
		out = append(out, memoryToProto(m))
	}
	return out
}

func revisionToProto(r store.MemoryRevision) *amaiv1.MemoryRevision {
	return &amaiv1.MemoryRevision{
		MemoryId: r.MemoryID, Text: r.Text, Attributes: copyMap(r.Attributes), Section: r.Section,
		Status: memoryStatusToProto(r.Status), ChangedBy: r.ChangedBy, ChangeTime: ts(r.ChangedAt),
	}
}

// MARK: 笔记

func noteScopeToProto(scope store.NoteScope) *amaiv1.NoteScope {
	if scope.IsDay() {
		return &amaiv1.NoteScope{Scope: &amaiv1.NoteScope_Day{Day: scope.Name()}}
	}
	return &amaiv1.NoteScope{Scope: &amaiv1.NoteScope_Category{Category: scope.Name()}}
}

func noteScopeFromProto(scope *amaiv1.NoteScope) (store.NoteScope, error) {
	switch v := scope.GetScope().(type) {
	case *amaiv1.NoteScope_Category:
		if v.Category == "" {
			break
		}
		return store.CategoryNotes(v.Category), nil
	case *amaiv1.NoteScope_Day:
		if v.Day == "" {
			break
		}
		return store.DayNotes(v.Day), nil
	}
	return store.NoteScope{}, invalid("scope must name a category or a day")
}

func noteToProto(n store.NoteRecord) *amaiv1.NoteRecord {
	return &amaiv1.NoteRecord{
		Id: n.ID, Scope: noteScopeToProto(n.Scope), Body: n.Body, Position: int32(n.Position), Origin: n.Origin,
		PrivacyLevel: levelToProto(n.PrivacyLevel), PrivacyBasis: basisToProto(n.PrivacyBasis),
		CreateTime: ts(n.CreatedAt), UpdateTime: ts(n.UpdatedAt), DayDigest: n.IsDayDigest(),
	}
}

// MARK: 证据

func targetToProto(t store.EvidenceTarget) *amaiv1.EvidenceTarget {
	switch t.Kind() {
	case "activity":
		return &amaiv1.EvidenceTarget{Target: &amaiv1.EvidenceTarget_ActivityId{ActivityId: t.StorageID()}}
	case "observation":
		return &amaiv1.EvidenceTarget{Target: &amaiv1.EvidenceTarget_ObservationId{ObservationId: t.StorageID()}}
	default:
		id, _ := t.BlockID()
		return &amaiv1.EvidenceTarget{Target: &amaiv1.EvidenceTarget_BlockId{BlockId: id}}
	}
}

func targetFromProto(t *amaiv1.EvidenceTarget) (store.EvidenceTarget, error) {
	switch v := t.GetTarget().(type) {
	case *amaiv1.EvidenceTarget_ActivityId:
		if v.ActivityId != "" {
			return store.ActivityTarget(v.ActivityId), nil
		}
	case *amaiv1.EvidenceTarget_ObservationId:
		if v.ObservationId != "" {
			return store.ObservationTarget(v.ObservationId), nil
		}
	case *amaiv1.EvidenceTarget_BlockId:
		return store.BlockTarget(v.BlockId), nil
	}
	return store.EvidenceTarget{}, invalid("target must name an activity, an observation or a block")
}

func roleToProto(r store.LinkRole) amaiv1.EvidenceRole {
	switch r {
	case store.LinkKey:
		return amaiv1.EvidenceRole_EVIDENCE_ROLE_KEY
	case store.LinkCoverage:
		return amaiv1.EvidenceRole_EVIDENCE_ROLE_COVERAGE
	default:
		return amaiv1.EvidenceRole_EVIDENCE_ROLE_UNSPECIFIED
	}
}

func stateToProto(st store.LinkState) amaiv1.EvidenceState {
	switch st {
	case store.LinkValid:
		return amaiv1.EvidenceState_EVIDENCE_STATE_VALID
	case store.LinkSourceDeleted:
		return amaiv1.EvidenceState_EVIDENCE_STATE_SOURCE_DELETED
	case store.LinkSourceExpired:
		return amaiv1.EvidenceState_EVIDENCE_STATE_SOURCE_EXPIRED
	default:
		return amaiv1.EvidenceState_EVIDENCE_STATE_UNSPECIFIED
	}
}

func linkToProto(l store.EvidenceLink) *amaiv1.EvidenceLink {
	return &amaiv1.EvidenceLink{
		Target: targetToProto(l.Target), Role: roleToProto(l.Role), State: stateToProto(l.State),
		CreatedBy: l.CreatedBy, CreateTime: ts(l.CreatedAt),
	}
}

func linksToProto(ls []store.EvidenceLink) []*amaiv1.EvidenceLink {
	out := make([]*amaiv1.EvidenceLink, 0, len(ls))
	for _, l := range ls {
		out = append(out, linkToProto(l))
	}
	return out
}

func blockEvidenceToProto(b store.BlockEvidence) *amaiv1.BlockEvidence {
	return &amaiv1.BlockEvidence{
		BlockId: b.BlockID, Text: b.Text, PrivacyLevel: levelToProto(b.PrivacyLevel), ObservationId: b.ObservationID,
		WallTime: tsPtr(b.WallTime), AppName: b.AppName, WindowTitle: b.WindowTitle,
	}
}

// MARK: 人物

func personStatusToProto(st store.PersonStatus) amaiv1.PersonStatus {
	switch st {
	case store.PersonActive:
		return amaiv1.PersonStatus_PERSON_STATUS_ACTIVE
	case store.PersonMerged:
		return amaiv1.PersonStatus_PERSON_STATUS_MERGED
	default:
		return amaiv1.PersonStatus_PERSON_STATUS_UNSPECIFIED
	}
}

func personToProto(p store.PersonRecord) *amaiv1.PersonRecord {
	return &amaiv1.PersonRecord{
		Id: p.ID, DisplayName: p.DisplayName, Aliases: append([]string(nil), p.Aliases...), Attributes: copyMap(p.Attributes),
		Status: personStatusToProto(p.Status), MergedInto: p.MergedInto, MergedIds: append([]string(nil), p.MergedIDs...),
		Origin: p.Origin, UserEditedAt: tsPtr(p.UserEditedAt),
		PrivacyLevel: levelToProto(p.PrivacyLevel), PrivacyBasis: basisToProto(p.PrivacyBasis),
		CreateTime: ts(p.CreatedAt), UpdateTime: ts(p.UpdatedAt), UserProtected: p.IsUserProtected(),
	}
}

func peopleToProto(ps []store.PersonRecord) []*amaiv1.PersonRecord {
	out := make([]*amaiv1.PersonRecord, 0, len(ps))
	for _, p := range ps {
		out = append(out, personToProto(p))
	}
	return out
}

func mergeStatusToProto(st store.PersonMergeStatus) amaiv1.PersonMergeStatus {
	switch st {
	case store.PersonMergeProposed:
		return amaiv1.PersonMergeStatus_PERSON_MERGE_STATUS_PROPOSED
	case store.PersonMergeMerged:
		return amaiv1.PersonMergeStatus_PERSON_MERGE_STATUS_MERGED
	case store.PersonMergeRejected:
		return amaiv1.PersonMergeStatus_PERSON_MERGE_STATUS_REJECTED
	case store.PersonMergeUndone:
		return amaiv1.PersonMergeStatus_PERSON_MERGE_STATUS_UNDONE
	default:
		return amaiv1.PersonMergeStatus_PERSON_MERGE_STATUS_UNSPECIFIED
	}
}

func mergeStatusFromProto(st amaiv1.PersonMergeStatus) (store.PersonMergeStatus, bool) {
	switch st {
	case amaiv1.PersonMergeStatus_PERSON_MERGE_STATUS_PROPOSED:
		return store.PersonMergeProposed, true
	case amaiv1.PersonMergeStatus_PERSON_MERGE_STATUS_MERGED:
		return store.PersonMergeMerged, true
	case amaiv1.PersonMergeStatus_PERSON_MERGE_STATUS_REJECTED:
		return store.PersonMergeRejected, true
	case amaiv1.PersonMergeStatus_PERSON_MERGE_STATUS_UNDONE:
		return store.PersonMergeUndone, true
	default:
		return "", false
	}
}

func mergeToProto(m store.PersonMergeRecord) *amaiv1.PersonMergeRecord {
	return &amaiv1.PersonMergeRecord{
		Id: m.ID, KeptId: m.KeptID, MergedId: m.MergedID, Status: mergeStatusToProto(m.Status), ProposedBy: m.ProposedBy,
		Reason: m.Reason, CreateTime: ts(m.CreatedAt), ResolveTime: tsPtr(m.ResolvedAt),
	}
}

func personRevisionToProto(r store.PersonRevision) *amaiv1.PersonRevision {
	return &amaiv1.PersonRevision{
		PersonId: r.PersonID, DisplayName: r.DisplayName, Aliases: append([]string(nil), r.Aliases...),
		Attributes: copyMap(r.Attributes), ChangedBy: r.ChangedBy, ChangeTime: ts(r.ChangedAt),
	}
}

// MARK: 授权与统计

func grantToProto(g store.AccessGrant) *amaiv1.AccessGrant {
	level := g.MaxLevel
	return &amaiv1.AccessGrant{
		Principal: g.Principal, Scope: g.Scope, MaxLevel: levelToProto(&level),
		SensitiveConfirmed: g.SensitiveConfirmed, AllowsImages: g.AllowsImages,
	}
}

func statisticsToProto(st store.Statistics, images store.ImageStatistics, derived store.DerivedStatistics) *amaiv1.GetStatisticsResponse {
	byLevel := make([]int32, len(st.BlocksByLevel))
	for i, n := range st.BlocksByLevel {
		byLevel[i] = int32(n)
	}
	return &amaiv1.GetStatisticsResponse{
		Captures: int32(st.Captures), SkippedCaptures: int32(st.SkippedCaptures), Observations: int32(st.Observations),
		ObservationsWithText: int32(st.ObservationsWithText), ObservationsWithAx: int32(st.ObservationsWithAX),
		Contexts: int32(st.Contexts), Contents: int32(st.Contents), AxContents: int32(st.AXContents),
		Blocks: int32(st.Blocks), BlockBytes: st.BlockBytes, UnclassifiedBlocks: int32(st.UnclassifiedBlocks),
		BlocksByLevel: byLevel, Images: int32(images.Images), ImageBytes: images.ImageBytes,
		ObservationsWithImage: int32(images.ObservationsWithImage), WithheldImages: int32(images.WithheldImages),
		ExpiredImages: int32(images.ExpiredImages), DeferredObservations: int32(st.DeferredObservations),
		DeferredRecognitions: int32(st.DeferredRecognitions), IndexBytes: st.IndexBytes, FileBytes: st.FileBytes,
		Earliest: tsPtr(st.Earliest), Latest: tsPtr(st.Latest),
		Activities: int32(derived.Activities), Memories: int32(derived.Memories), Notes: int32(derived.Notes),
		People: int32(derived.People), UnclassifiedActivities: int32(derived.UnclassifiedActivities),
		UnclassifiedMemories: int32(derived.UnclassifiedMemories),
	}
}
