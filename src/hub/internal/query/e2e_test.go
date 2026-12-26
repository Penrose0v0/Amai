package query

import (
	"bytes"
	"context"
	"errors"
	"image/jpeg"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"connectrpc.com/connect"
	"google.golang.org/protobuf/types/known/fieldmaskpb"
	"google.golang.org/protobuf/types/known/timestamppb"

	amaiv1 "github.com/Penrose0v0/Amai/src/hub/gen/amai/v1"
	"github.com/Penrose0v0/Amai/src/hub/internal/blob"
	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

const (
	pL0 = amaiv1.PrivacyLevel_PRIVACY_LEVEL_L0
	pL1 = amaiv1.PrivacyLevel_PRIVACY_LEVEL_L1
	pL2 = amaiv1.PrivacyLevel_PRIVACY_LEVEL_L2
	pL3 = amaiv1.PrivacyLevel_PRIVACY_LEVEL_L3
	pL4 = amaiv1.PrivacyLevel_PRIVACY_LEVEL_L4
)

// 感知数据页的典型流程：检索与分页、详情、调整等级、先预览再删除时间段、画面列表。
func TestE2E_ObservationBrowsing(t *testing.T) {
	h := newHarness(t)
	ctx := context.Background()
	h.write(surface(at(0), "o-alpha", "Notes", []string{"项目计划 第一版", "预算表"}, []*domain.PrivacyLevel{l0, l1}, l0))
	h.write(surface(at(600), "o-beta", "Mail", []string{"项目计划 回复"}, []*domain.PrivacyLevel{l0}, l0))
	h.write(surface(at(7200), "o-gamma", "Notes", []string{"晚饭菜单"}, nil, l0))
	h.attachImage("o-alpha")
	c := h.owner()

	// 检索：关键词，按末次出现从新到旧，分页。
	first := must(c.observations.SearchObservations(ctx, req(&amaiv1.SearchObservationsRequest{Keywords: "项目计划", PageSize: 1})))
	if len(first.GetHits()) != 1 || first.GetHits()[0].GetId() != "o-beta" || first.GetNextPageToken() == "" {
		t.Fatalf("first page = %v", first)
	}
	second := must(c.observations.SearchObservations(ctx, req(&amaiv1.SearchObservationsRequest{
		Keywords: "项目计划", PageSize: 1, PageToken: first.GetNextPageToken(),
	})))
	if len(second.GetHits()) != 1 || second.GetHits()[0].GetId() != "o-alpha" || second.GetNextPageToken() != "" {
		t.Fatalf("second page = %v", second)
	}
	_, err := c.observations.SearchObservations(ctx, req(&amaiv1.SearchObservationsRequest{PageToken: "garbage"}))
	expectCode(t, err, connect.CodeInvalidArgument)

	// 详情。
	detail := must(c.observations.GetObservation(ctx, req(&amaiv1.GetObservationRequest{Id: "o-alpha"}))).GetObservation()
	if detail.GetAppName() != "Notes" || len(detail.GetBlocks()) != 2 || detail.GetBlocks()[1].GetText() != "预算表" ||
		detail.GetBlocks()[1].GetPrivacyLevel() != pL1 || detail.GetBlocks()[0].GetBox() == nil || detail.GetDeviceId() != store.LocalDeviceID {
		t.Fatalf("detail = %v", detail)
	}
	_, err = c.observations.GetObservation(ctx, req(&amaiv1.GetObservationRequest{Id: "o-missing"}))
	expectCode(t, err, connect.CodeNotFound)

	// 调整等级：内容块、上下文字段、整条。
	updated := must(c.observations.SetBlockPrivacy(ctx, req(&amaiv1.SetBlockPrivacyRequest{
		BlockIds: []int64{detail.GetBlocks()[1].GetId()}, Level: pL3,
	})))
	if updated.GetUpdated() != 1 {
		t.Fatalf("updated = %d", updated.GetUpdated())
	}
	_, err = c.observations.SetBlockPrivacy(ctx, req(&amaiv1.SetBlockPrivacyRequest{BlockIds: []int64{1}}))
	expectCode(t, err, connect.CodeInvalidArgument)
	must(c.observations.SetContextPrivacy(ctx, req(&amaiv1.SetContextPrivacyRequest{
		ObservationId: "o-beta", Field: amaiv1.ContextField_CONTEXT_FIELD_APP, Level: pL2,
	})))
	must(c.observations.SetObservationPrivacy(ctx, req(&amaiv1.SetObservationPrivacyRequest{ObservationId: "o-gamma", Level: pL1})))
	again := must(c.observations.GetObservation(ctx, req(&amaiv1.GetObservationRequest{Id: "o-alpha"}))).GetObservation()
	if again.GetBlocks()[1].GetPrivacyLevel() != pL3 || again.GetBlocks()[1].GetPrivacyBasis() != "user" {
		t.Fatalf("block level = %v", again.GetBlocks()[1])
	}
	beta := must(c.observations.GetObservation(ctx, req(&amaiv1.GetObservationRequest{Id: "o-beta"}))).GetObservation()
	if beta.GetAppPrivacyLevel() != pL2 {
		t.Fatalf("app level = %v", beta.GetAppPrivacyLevel())
	}
	gamma := must(c.observations.GetObservation(ctx, req(&amaiv1.GetObservationRequest{Id: "o-gamma"}))).GetObservation()
	if gamma.GetBlocks()[0].GetPrivacyLevel() != pL1 {
		t.Fatalf("observation level = %v", gamma.GetBlocks()[0])
	}

	// 画面与最新时刻。
	frames := must(c.observations.ListFrames(ctx, req(&amaiv1.ListFramesRequest{FromTime: timestamppb.New(at(-60)), ToTime: timestamppb.New(at(9000))})))
	if len(frames.GetFrames()) != 1 || frames.GetFrames()[0].GetId() != "o-alpha" {
		t.Fatalf("frames = %v", frames)
	}
	latest := must(c.observations.GetLatestObservationTime(ctx, req(&amaiv1.GetLatestObservationTimeRequest{
		FromTime: timestamppb.New(at(-60)), ToTime: timestamppb.New(at(1000)),
	})))
	if !latest.GetLatestTime().AsTime().Equal(at(600)) {
		t.Fatalf("latest = %v", latest.GetLatestTime().AsTime())
	}

	// 一条活动只以 o-alpha 为证据：删除前的预览要列出它。
	outcome, err := h.store.UpsertActivity(ctx, store.ActivityWrite{
		Day: "2026-10-19", Start: at(0), End: at(300), Title: "写项目计划", Category: "work", Status: store.ActivityClosed,
		Privacy: store.InheritedPrivacy(store.PrivacyFloor{}),
	}, []store.LinkWrite{store.KeyLink(store.ObservationTarget("o-alpha"))}, domain.AuthorSystem("rule:test"), at(400))
	if err != nil {
		t.Fatal(err)
	}

	// 先预览，再删除。
	from, to := timestamppb.New(at(-10)), timestamppb.New(at(700))
	preview := must(c.observations.PreviewErase(ctx, req(&amaiv1.PreviewEraseRequest{FromTime: from, ToTime: to})))
	if preview.GetCounts().GetObservations() != 2 || len(preview.GetDeletedActivities()) != 1 ||
		preview.GetDeletedActivities()[0].GetId() != outcome.ID {
		t.Fatalf("preview = %v", preview)
	}
	_, err = c.observations.PreviewErase(ctx, req(&amaiv1.PreviewEraseRequest{FromTime: to, ToTime: from}))
	expectCode(t, err, connect.CodeInvalidArgument)
	erased := must(c.observations.EraseRange(ctx, req(&amaiv1.EraseRangeRequest{FromTime: from, ToTime: to})))
	if erased.GetCounts().GetObservations() != 2 || erased.GetDeletedActivities() != 1 || erased.GetTombstoneSeq() == 0 {
		t.Fatalf("erased = %v", erased)
	}
	left := must(c.observations.SearchObservations(ctx, req(&amaiv1.SearchObservationsRequest{})))
	if len(left.GetHits()) != 1 || left.GetHits()[0].GetId() != "o-gamma" {
		t.Fatalf("left = %v", left)
	}
	_, err = c.activities.GetActivity(ctx, req(&amaiv1.GetActivityRequest{Id: outcome.ID}))
	expectCode(t, err, connect.CodeNotFound)

	// 日志里没有内容。
	for _, content := range []string{"项目计划", "预算表", "晚饭菜单", "写项目计划"} {
		if strings.Contains(h.logs.String(), content) {
			t.Fatalf("logs contain content %q", content)
		}
	}
}

// 记忆页、活动页、笔记与证据：新建、编辑、确认、撤下、删除、历史版本、合并记录。
func TestE2E_MemoriesActivitiesNotesAndEvidence(t *testing.T) {
	h := newHarness(t)
	ctx := context.Background()
	c := h.owner()

	created := must(c.memories.CreateMemory(ctx, req(&amaiv1.CreateMemoryRequest{
		Category: "general", Text: "喜欢绿茶", Attributes: map[string]string{"source": "user"}, PrivacyLevel: pL1,
	})))
	dup := must(c.memories.CreateMemory(ctx, req(&amaiv1.CreateMemoryRequest{Category: "general", Text: "喜欢绿茶", PrivacyLevel: pL1})))
	if !dup.GetAlreadyExisted() || dup.GetId() != created.GetId() {
		t.Fatalf("duplicate = %v", dup)
	}
	_, err := c.memories.CreateMemory(ctx, req(&amaiv1.CreateMemoryRequest{Category: "general", Text: "x"}))
	expectCode(t, err, connect.CodeInvalidArgument)
	_, err = c.memories.CreateMemory(ctx, req(&amaiv1.CreateMemoryRequest{Category: "nonsense", Text: "x", PrivacyLevel: pL1}))
	expectCode(t, err, connect.CodeInvalidArgument)

	text := "喜欢绿茶，不加糖"
	changed := must(c.memories.UpdateMemory(ctx, req(&amaiv1.UpdateMemoryRequest{
		Id: created.GetId(), Text: &text, Attributes: &amaiv1.AttributeMap{},
	})))
	if !changed.GetChanged() {
		t.Fatal("update did not change the memory")
	}
	_, err = c.memories.UpdateMemory(ctx, req(&amaiv1.UpdateMemoryRequest{Id: "m-missing", Text: &text}))
	expectCode(t, err, connect.CodeNotFound)
	must(c.memories.ConfirmMemory(ctx, req(&amaiv1.ConfirmMemoryRequest{Id: created.GetId()})))
	must(c.memories.SetMemoryPrivacy(ctx, req(&amaiv1.SetMemoryPrivacyRequest{Id: created.GetId(), Level: pL2})))
	memory := must(c.memories.GetMemory(ctx, req(&amaiv1.GetMemoryRequest{Id: created.GetId()}))).GetMemory()
	if memory.GetText() != text || memory.GetConfirmTime() == nil || !memory.GetUserProtected() ||
		memory.GetPrivacyLevel() != pL2 || len(memory.GetAttributes()) != 0 {
		t.Fatalf("memory = %v", memory)
	}
	revisions := must(c.memories.ListMemoryRevisions(ctx, req(&amaiv1.ListMemoryRevisionsRequest{Id: created.GetId()})))
	if len(revisions.GetRevisions()) == 0 || revisions.GetRevisions()[0].GetText() != "喜欢绿茶" {
		t.Fatalf("revisions = %v", revisions)
	}

	// 合并记录：另一条并入它之后出现在 ListMergedMemories 里。
	other := must(c.memories.CreateMemory(ctx, req(&amaiv1.CreateMemoryRequest{Category: "general", Text: "常喝茶", PrivacyLevel: pL1})))
	if err := h.store.MergeMemories(ctx, created.GetId(), []string{other.GetId()}, domain.AuthorUser(), time.Now()); err != nil {
		t.Fatal(err)
	}
	merged := must(c.memories.ListMergedMemories(ctx, req(&amaiv1.ListMergedMemoriesRequest{Id: created.GetId()})))
	if len(merged.GetMemories()) != 1 || merged.GetMemories()[0].GetId() != other.GetId() ||
		merged.GetMemories()[0].GetStatus() != amaiv1.MemoryStatus_MEMORY_STATUS_MERGED {
		t.Fatalf("merged = %v", merged)
	}

	// 撤下之后只在"已撤下"的检索里。
	retired := must(c.memories.RetireMemory(ctx, req(&amaiv1.RetireMemoryRequest{Id: created.GetId()})))
	if !retired.GetRetired() {
		t.Fatal("not retired")
	}
	active := must(c.memories.SearchMemories(ctx, req(&amaiv1.SearchMemoriesRequest{Categories: []string{"general"}})))
	if len(active.GetMemories()) != 0 {
		t.Fatalf("active = %v", active)
	}
	inactive := must(c.memories.SearchMemories(ctx, req(&amaiv1.SearchMemoriesRequest{
		Categories: []string{"general"}, Statuses: []amaiv1.MemoryStatus{amaiv1.MemoryStatus_MEMORY_STATUS_RETIRED},
	})))
	if len(inactive.GetMemories()) != 1 {
		t.Fatalf("retired = %v", inactive)
	}
	deleted := must(c.memories.DeleteMemory(ctx, req(&amaiv1.DeleteMemoryRequest{Id: created.GetId()})))
	if !deleted.GetDeleted() {
		t.Fatal("not deleted")
	}
	_, err = c.memories.GetMemory(ctx, req(&amaiv1.GetMemoryRequest{Id: created.GetId()}))
	expectCode(t, err, connect.CodeNotFound)

	// 活动：新建、按天列出、检索、改等级、删除。
	saved := must(c.activities.SaveActivity(ctx, req(&amaiv1.SaveActivityRequest{Activity: &amaiv1.ActivityInput{
		Day: "2026-10-19", StartTime: timestamppb.New(at(0)), EndTime: timestamppb.New(at(1800)),
		Title: "读论文", Summary: "读注意力机制", Category: "work", PrivacyLevel: pL1,
	}})))
	if saved.GetResult() != amaiv1.ActivityWriteResult_ACTIVITY_WRITE_RESULT_CREATED || saved.GetId() == "" {
		t.Fatalf("saved = %v", saved)
	}
	day := must(c.activities.ListDayActivities(ctx, req(&amaiv1.ListDayActivitiesRequest{Day: "2026-10-19"})))
	if len(day.GetActivities()) != 1 || day.GetActivities()[0].GetTitle() != "读论文" || day.GetActivities()[0].GetOrigin() != "user" {
		t.Fatalf("day = %v", day)
	}
	found := must(c.activities.SearchActivities(ctx, req(&amaiv1.SearchActivitiesRequest{Keywords: "论文"})))
	if len(found.GetActivities()) != 1 {
		t.Fatalf("search = %v", found)
	}
	must(c.activities.SetActivityPrivacy(ctx, req(&amaiv1.SetActivityPrivacyRequest{Id: saved.GetId(), Level: pL2})))
	topicsOf := func() *amaiv1.ContentTopics {
		return must(c.activities.GetActivity(ctx, req(&amaiv1.GetActivityRequest{Id: saved.GetId()}))).GetActivity().GetTopics()
	}
	if got := topicsOf(); got != nil {
		t.Fatalf("topics before anything judged them: %v", got)
	}
	must(c.activities.SetActivityTopics(ctx, req(&amaiv1.SetActivityTopicsRequest{Id: saved.GetId(), Categories: []string{"health", "work"}})))
	if got := topicsOf(); !got.GetByUser() || strings.Join(got.GetCategories(), ",") != "work,health" {
		t.Fatalf("topics set by the user: %v", got)
	}
	must(c.activities.SetActivityTopics(ctx, req(&amaiv1.SetActivityTopicsRequest{Id: saved.GetId(), Automatic: true})))
	if got := topicsOf(); got != nil {
		t.Fatalf("after the setting was withdrawn: %v", got)
	}
	_, topicErr := c.activities.SetActivityTopics(ctx, req(&amaiv1.SetActivityTopicsRequest{Id: saved.GetId(), Categories: []string{"money"}}))
	expectCode(t, topicErr, connect.CodeInvalidArgument)
	_, topicErr = h.as("external:viewer").activities.SetActivityTopics(ctx, req(&amaiv1.SetActivityTopicsRequest{Id: saved.GetId()}))
	expectCode(t, topicErr, connect.CodePermissionDenied)
	edited := must(c.activities.SaveActivity(ctx, req(&amaiv1.SaveActivityRequest{Activity: &amaiv1.ActivityInput{
		Id: saved.GetId(), Day: "2026-10-19", StartTime: timestamppb.New(at(0)), EndTime: timestamppb.New(at(2400)),
		Title: "读论文（续）", Category: "work",
	}})))
	if edited.GetResult() != amaiv1.ActivityWriteResult_ACTIVITY_WRITE_RESULT_UPDATED {
		t.Fatalf("edited = %v", edited)
	}
	activity := must(c.activities.GetActivity(ctx, req(&amaiv1.GetActivityRequest{Id: saved.GetId()}))).GetActivity()
	if activity.GetTitle() != "读论文（续）" || activity.GetPrivacyLevel() != pL2 || activity.GetUserEditedAt() == nil {
		t.Fatalf("activity = %v", activity)
	}

	// 证据：一条由规则写下、以一条感知数据为证据的活动。
	h.write(surface(at(100), "o-paper", "Preview", []string{"Attention is all you need", "Abstract"}, []*domain.PrivacyLevel{l0, l0}, l0))
	detail, err := h.store.Observation(ctx, domain.Owner(), "o-paper")
	if err != nil || detail == nil {
		t.Fatal(err)
	}
	ruled, err := h.store.UpsertActivity(ctx, store.ActivityWrite{
		Day: "2026-10-19", Start: at(100), End: at(200), Title: "看论文", Category: "work", Status: store.ActivityClosed,
		Privacy: store.InheritedPrivacy(store.PrivacyFloor{}),
	}, []store.LinkWrite{
		store.KeyLink(store.ObservationTarget("o-paper")), store.CoverageLink(store.BlockTarget(detail.Blocks[1].ID)),
	}, domain.AuthorSystem("rule:test"), at(300))
	if err != nil {
		t.Fatal(err)
	}
	links := must(c.evidence.ListEvidence(ctx, req(&amaiv1.ListEvidenceRequest{
		Source: &amaiv1.DerivedRef{Ref: &amaiv1.DerivedRef_ActivityId{ActivityId: ruled.ID}},
	})))
	if len(links.GetLinks()) != 2 {
		t.Fatalf("links = %v", links)
	}
	var targets []*amaiv1.EvidenceTarget
	for _, l := range links.GetLinks() {
		targets = append(targets, l.GetTarget())
	}
	targets = append(targets, &amaiv1.EvidenceTarget{Target: &amaiv1.EvidenceTarget_ActivityId{ActivityId: saved.GetId()}},
		&amaiv1.EvidenceTarget{Target: &amaiv1.EvidenceTarget_ObservationId{ObservationId: "o-gone"}})
	described := must(c.evidence.DescribeEvidence(ctx, req(&amaiv1.DescribeEvidenceRequest{Targets: targets})))
	if len(described.GetItems()) != 4 {
		t.Fatalf("described = %v", described)
	}
	for _, item := range described.GetItems() {
		switch d := item.GetDescription().GetDescription().(type) {
		case *amaiv1.EvidenceDescription_Observation:
			if d.Observation.GetExcerpt() != "Attention is all you need · Abstract" || d.Observation.GetAppName() != "Preview" {
				t.Fatalf("observation evidence = %v", d.Observation)
			}
		case *amaiv1.EvidenceDescription_Block:
			if d.Block.GetText() != "Abstract" || d.Block.GetObservationId() != "o-paper" {
				t.Fatalf("block evidence = %v", d.Block)
			}
		case *amaiv1.EvidenceDescription_Activity:
			if d.Activity.GetId() != saved.GetId() {
				t.Fatalf("activity evidence = %v", d.Activity)
			}
		case nil:
			if item.GetTarget().GetObservationId() != "o-gone" {
				t.Fatalf("missing description for %v", item.GetTarget())
			}
		}
	}

	removed := must(c.activities.DeleteActivity(ctx, req(&amaiv1.DeleteActivityRequest{Id: saved.GetId()})))
	if !removed.GetDeleted() {
		t.Fatal("activity not deleted")
	}

	// 笔记。
	scope := &amaiv1.NoteScope{Scope: &amaiv1.NoteScope_Category{Category: "work"}}
	note := must(c.notes.CreateNote(ctx, req(&amaiv1.CreateNoteRequest{Scope: scope, Body: "周五交报告", PrivacyLevel: pL1})))
	must(c.notes.UpdateNote(ctx, req(&amaiv1.UpdateNoteRequest{Id: note.GetId(), Body: "周四交报告"})))
	must(c.notes.SetNotePrivacy(ctx, req(&amaiv1.SetNotePrivacyRequest{Id: note.GetId(), Level: pL2})))
	notes := must(c.notes.ListNotes(ctx, req(&amaiv1.ListNotesRequest{Scope: scope})))
	if len(notes.GetNotes()) != 1 || notes.GetNotes()[0].GetBody() != "周四交报告" || notes.GetNotes()[0].GetPrivacyLevel() != pL2 ||
		notes.GetNotes()[0].GetScope().GetCategory() != "work" {
		t.Fatalf("notes = %v", notes)
	}
	gone := must(c.notes.DeleteNote(ctx, req(&amaiv1.DeleteNoteRequest{Id: note.GetId()})))
	if !gone.GetDeleted() {
		t.Fatal("note not deleted")
	}
}

// 人物：新建并关联记忆、检索、修改与历史、合并与撤销、否决建议、关联与取消、识别人物的触发。
func TestE2E_People(t *testing.T) {
	identified := false
	h := newHarness(t, func(d *Deps) {
		d.IdentifyPeople = func(context.Context) (amaiv1.IdentifyPeopleResult, error) {
			identified = true
			return amaiv1.IdentifyPeopleResult_IDENTIFY_PEOPLE_RESULT_COMPLETED, nil
		}
	})
	ctx := context.Background()
	c := h.owner()

	memory := must(c.memories.CreateMemory(ctx, req(&amaiv1.CreateMemoryRequest{Category: "social", Text: "张伟是大学同学", PrivacyLevel: pL1})))
	zhang := must(c.people.CreatePerson(ctx, req(&amaiv1.CreatePersonRequest{
		DisplayName: "张伟", Aliases: []string{"老张"}, PrivacyLevel: pL1, MemoryIds: []string{memory.GetId()},
	}))).GetPerson()
	wei := must(c.people.CreatePerson(ctx, req(&amaiv1.CreatePersonRequest{DisplayName: "Wei Zhang", PrivacyLevel: pL1}))).GetPerson()
	_, err := c.people.CreatePerson(ctx, req(&amaiv1.CreatePersonRequest{DisplayName: "  ", PrivacyLevel: pL1}))
	expectCode(t, err, connect.CodeInvalidArgument)

	overview := must(c.people.ListPeopleOverview(ctx, req(&amaiv1.ListPeopleOverviewRequest{})))
	if len(overview.GetPeople()) != 2 {
		t.Fatalf("overview = %v", overview)
	}
	memories := must(c.people.ListPersonMemories(ctx, req(&amaiv1.ListPersonMemoriesRequest{PersonId: zhang.GetId()})))
	if len(memories.GetMemories()) != 1 || memories.GetMemories()[0].GetId() != memory.GetId() {
		t.Fatalf("memories = %v", memories)
	}
	linked := must(c.people.ListLinkedPeople(ctx, req(&amaiv1.ListLinkedPeopleRequest{MemoryIds: []string{memory.GetId()}})))
	if len(linked.GetPeople()[memory.GetId()].GetPeople()) != 1 {
		t.Fatalf("linked = %v", linked)
	}
	links := must(c.people.ListPersonLinks(ctx, req(&amaiv1.ListPersonLinksRequest{})))
	if !slices.Equal(links.GetLinks()[memory.GetId()].GetPersonIds(), []string{zhang.GetId()}) {
		t.Fatalf("links = %v", links)
	}
	search := must(c.people.SearchPeople(ctx, req(&amaiv1.SearchPeopleRequest{Keywords: "老张"})))
	if len(search.GetPeople()) != 1 || search.GetPeople()[0].GetId() != zhang.GetId() {
		t.Fatalf("search = %v", search)
	}

	name := "张伟（同学）"
	must(c.people.UpdatePerson(ctx, req(&amaiv1.UpdatePersonRequest{
		Id: zhang.GetId(), DisplayName: &name, Attributes: &amaiv1.AttributeMap{Values: map[string]string{"relationship": "同学"}},
	})))
	revisions := must(c.people.ListPersonRevisions(ctx, req(&amaiv1.ListPersonRevisionsRequest{PersonId: zhang.GetId()})))
	if len(revisions.GetRevisions()) == 0 || revisions.GetRevisions()[0].GetDisplayName() != "张伟" {
		t.Fatalf("revisions = %v", revisions)
	}

	// 合并，再撤销。
	merge := must(c.people.MergePeople(ctx, req(&amaiv1.MergePeopleRequest{KeepingId: zhang.GetId(), MergingId: wei.GetId()}))).GetMerge()
	if merge.GetStatus() != amaiv1.PersonMergeStatus_PERSON_MERGE_STATUS_MERGED {
		t.Fatalf("merge = %v", merge)
	}
	followed := must(c.people.GetPerson(ctx, req(&amaiv1.GetPersonRequest{Id: wei.GetId()}))).GetPerson()
	if followed.GetId() != zhang.GetId() {
		t.Fatalf("a merged id resolves to %q", followed.GetId())
	}
	profiles := must(c.people.ListMergedProfiles(ctx, req(&amaiv1.ListMergedProfilesRequest{PersonId: zhang.GetId()})))
	if len(profiles.GetPeople()) != 1 || profiles.GetPeople()[0].GetDisplayName() != "Wei Zhang" {
		t.Fatalf("profiles = %v", profiles)
	}
	_, err = c.people.MergePeople(ctx, req(&amaiv1.MergePeopleRequest{KeepingId: zhang.GetId(), MergingId: zhang.GetId()}))
	expectCode(t, err, connect.CodeFailedPrecondition)
	must(c.people.UndoPersonMerge(ctx, req(&amaiv1.UndoPersonMergeRequest{MergeId: merge.GetId()})))
	// 已经撤销过的合并与不存在的记录一样（存储层的语义）。
	_, err = c.people.UndoPersonMerge(ctx, req(&amaiv1.UndoPersonMergeRequest{MergeId: merge.GetId()}))
	expectCode(t, err, connect.CodeNotFound)
	_, err = c.people.UndoPersonMerge(ctx, req(&amaiv1.UndoPersonMergeRequest{MergeId: 999}))
	expectCode(t, err, connect.CodeNotFound)
	restored := must(c.people.GetPerson(ctx, req(&amaiv1.GetPersonRequest{Id: wei.GetId()}))).GetPerson()
	if restored.GetId() != wei.GetId() || restored.GetStatus() != amaiv1.PersonStatus_PERSON_STATUS_ACTIVE {
		t.Fatalf("restored = %v", restored)
	}

	// 记忆生成提出的建议，用户否决。
	li := must(c.people.CreatePerson(ctx, req(&amaiv1.CreatePersonRequest{DisplayName: "李娜", PrivacyLevel: pL1}))).GetPerson()
	na := must(c.people.CreatePerson(ctx, req(&amaiv1.CreatePersonRequest{DisplayName: "Li Na", PrivacyLevel: pL1}))).GetPerson()
	proposal, err := h.store.ProposePersonMerge(ctx, li.GetId(), na.GetId(), nil, domain.AuthorAgent("run-1"), time.Now())
	if err != nil {
		t.Fatal(err)
	}
	proposed := must(c.people.ListPersonMerges(ctx, req(&amaiv1.ListPersonMergesRequest{
		Statuses: []amaiv1.PersonMergeStatus{amaiv1.PersonMergeStatus_PERSON_MERGE_STATUS_PROPOSED},
	})))
	if len(proposed.GetMerges()) != 1 || proposed.GetMerges()[0].GetId() != proposal.ID {
		t.Fatalf("proposed = %v", proposed)
	}
	must(c.people.RejectPersonMerge(ctx, req(&amaiv1.RejectPersonMergeRequest{MergeId: proposal.ID})))
	all := must(c.people.ListPersonMerges(ctx, req(&amaiv1.ListPersonMergesRequest{})))
	if len(all.GetMerges()) != 2 {
		t.Fatalf("all merges = %v", all)
	}

	// 关联与取消、等级、删除。
	link := must(c.people.LinkPersonMemory(ctx, req(&amaiv1.LinkPersonMemoryRequest{PersonId: li.GetId(), MemoryId: memory.GetId()})))
	if link.GetAlreadyLinked() {
		t.Fatal("first link reported as existing")
	}
	unlink := must(c.people.UnlinkPersonMemory(ctx, req(&amaiv1.UnlinkPersonMemoryRequest{PersonId: li.GetId(), MemoryId: memory.GetId()})))
	if !unlink.GetUnlinked() {
		t.Fatal("not unlinked")
	}
	_, err = c.people.LinkPersonMemory(ctx, req(&amaiv1.LinkPersonMemoryRequest{PersonId: li.GetId(), MemoryId: "m-missing"}))
	expectCode(t, err, connect.CodeNotFound)
	must(c.people.SetPersonPrivacy(ctx, req(&amaiv1.SetPersonPrivacyRequest{Id: li.GetId(), Level: pL2})))
	removed := must(c.people.DeletePerson(ctx, req(&amaiv1.DeletePersonRequest{Id: na.GetId()})))
	if !removed.GetDeleted() {
		t.Fatal("person not deleted")
	}
	_, err = c.people.ListPersonSources(ctx, req(&amaiv1.ListPersonSourcesRequest{PersonId: li.GetId()}))
	if err != nil {
		t.Fatal(err)
	}

	result := must(c.people.IdentifyPeople(ctx, req(&amaiv1.IdentifyPeopleRequest{})))
	if !identified || result.GetResult() != amaiv1.IdentifyPeopleResult_IDENTIFY_PEOPLE_RESULT_COMPLETED {
		t.Fatalf("identify = %v", result)
	}
	plain := newHarness(t)
	_, err = plain.owner().people.IdentifyPeople(ctx, req(&amaiv1.IdentifyPeopleRequest{}))
	expectCode(t, err, connect.CodeUnimplemented)
}

// 授权的增删、统计、保留期限与设置（含版本冲突、引擎授权的同步、密钥只返回掩码）。
func TestE2E_PrivacyAndSettings(t *testing.T) {
	var saved []store.SettingsSnapshot
	h := newHarness(t, func(d *Deps) { d.SettingsChanged = func(s store.SettingsSnapshot) { saved = append(saved, s) } })
	ctx := context.Background()
	c := h.owner()

	must(c.privacy.SetGrant(ctx, req(&amaiv1.SetGrantRequest{Principal: "external:claude", Scope: "memory:work", MaxLevel: pL1})))
	must(c.privacy.SetGrant(ctx, req(&amaiv1.SetGrantRequest{Principal: "assistant", Scope: "activity", MaxLevel: pL2, SensitiveConfirmed: true})))
	_, err := c.privacy.SetGrant(ctx, req(&amaiv1.SetGrantRequest{Principal: "external:claude", Scope: "activity", MaxLevel: pL3}))
	expectCode(t, err, connect.CodeInvalidArgument)
	_, err = c.privacy.SetGrant(ctx, req(&amaiv1.SetGrantRequest{Principal: "external:claude", Scope: "activity", MaxLevel: pL2}))
	expectCode(t, err, connect.CodeInvalidArgument)
	_, err = c.privacy.SetGrant(ctx, req(&amaiv1.SetGrantRequest{Principal: "owner", Scope: "activity", MaxLevel: pL1}))
	expectCode(t, err, connect.CodeInvalidArgument)
	_, err = c.privacy.SetGrant(ctx, req(&amaiv1.SetGrantRequest{Principal: "external:claude", Scope: "engine", MaxLevel: pL1}))
	expectCode(t, err, connect.CodeInvalidArgument)
	grants := must(c.privacy.ListGrants(ctx, req(&amaiv1.ListGrantsRequest{})))
	if len(grants.GetGrants()) != 2 {
		t.Fatalf("grants = %v", grants)
	}
	must(c.privacy.RemoveGrant(ctx, req(&amaiv1.RemoveGrantRequest{Principal: "external:claude", Scope: "memory:work"})))
	grants = must(c.privacy.ListGrants(ctx, req(&amaiv1.ListGrantsRequest{})))
	if len(grants.GetGrants()) != 1 || grants.GetGrants()[0].GetPrincipal() != "assistant" || grants.GetGrants()[0].GetMaxLevel() != pL2 {
		t.Fatalf("grants = %v", grants)
	}

	h.write(surface(at(0), "o-1", "Notes", []string{"a", "b"}, []*domain.PrivacyLevel{l0, l4}, l0))
	stats := must(c.privacy.GetStatistics(ctx, req(&amaiv1.GetStatisticsRequest{})))
	if stats.GetObservations() != 1 || stats.GetBlocks() != 2 || len(stats.GetBlocksByLevel()) != 5 || stats.GetBlocksByLevel()[4] != 1 {
		t.Fatalf("stats = %v", stats)
	}

	// 保留期限：带版本号；旧版本被拒。
	retention := must(c.privacy.GetRetention(ctx, req(&amaiv1.GetRetentionRequest{})))
	if retention.TextRetentionDays != nil || !retention.GetStoresImages() || retention.GetImageRetentionDays() != 30 {
		t.Fatalf("retention = %v", retention)
	}
	days := int32(90)
	set := must(c.privacy.SetRetention(ctx, req(&amaiv1.SetRetentionRequest{TextRetentionDays: &days, SettingsVersion: retention.GetSettingsVersion()})))
	_, err = c.privacy.SetRetention(ctx, req(&amaiv1.SetRetentionRequest{SettingsVersion: retention.GetSettingsVersion()}))
	expectCode(t, err, connect.CodeAborted)
	bad := int32(0)
	_, err = c.privacy.SetRetention(ctx, req(&amaiv1.SetRetentionRequest{TextRetentionDays: &bad, SettingsVersion: set.GetSettingsVersion()}))
	expectCode(t, err, connect.CodeInvalidArgument)

	// 设置：记忆模型改成云端、确认发送范围、开启图像 → 授权引擎；改成未配置 → 撤销。
	current := must(c.settings.GetSettings(ctx, req(&amaiv1.GetSettingsRequest{})))
	if current.GetSettings().GetTextRetentionDays() != 90 || current.GetVersion() != set.GetSettingsVersion() ||
		current.GetMemoryEngine().GetCloud() || current.GetSettings().GetMemoryModel().GetSource() != amaiv1.ModelSource_MODEL_SOURCE_UNSPECIFIED {
		t.Fatalf("settings = %v", current)
	}
	engine := "anthropic:claude-sonnet-5-5"
	updated := must(c.settings.UpdateSettings(ctx, req(&amaiv1.UpdateSettingsRequest{
		Settings: &amaiv1.HostSettings{
			MemoryModel: &amaiv1.MemoryModelSettings{
				Source: amaiv1.ModelSource_MODEL_SOURCE_API_KEY, Provider: amaiv1.ModelProvider_MODEL_PROVIDER_ANTHROPIC,
				AnthropicModel: "claude-sonnet-5-5", AnthropicEffort: "high",
			},
			ConfirmedCloudEngine: &engine, CloudEngineImages: true, MemoryLanguage: "en", PrimaryTimeZone: "Asia/Tokyo",
		},
		UpdateMask:      &fieldmaskpb.FieldMask{Paths: []string{"memory_model", "confirmed_cloud_engine", "cloud_engine_images", "memory_language", "primary_time_zone"}},
		ExpectedVersion: current.GetVersion(),
	})))
	if !updated.GetMemoryEngine().GetCloud() || !updated.GetMemoryEngine().GetConfirmed() || updated.GetMemoryEngine().GetPrincipalName() != engine ||
		updated.GetSettings().GetMemoryLanguage() != "en" || updated.GetVersion() != current.GetVersion()+1 {
		t.Fatalf("updated = %v", updated)
	}
	engineGrant := func() *amaiv1.AccessGrant {
		for _, g := range must(c.privacy.ListGrants(ctx, req(&amaiv1.ListGrantsRequest{}))).GetGrants() {
			if strings.HasPrefix(g.GetPrincipal(), "engine:") {
				return g
			}
		}
		return nil
	}
	if g := engineGrant(); g == nil || g.GetPrincipal() != "engine:"+engine || !g.GetAllowsImages() {
		t.Fatalf("engine grant = %v", g)
	}
	_, err = c.settings.UpdateSettings(ctx, req(&amaiv1.UpdateSettingsRequest{
		Settings: &amaiv1.HostSettings{PrimaryTimeZone: "Mars/Olympus"}, UpdateMask: &fieldmaskpb.FieldMask{Paths: []string{"primary_time_zone"}},
		ExpectedVersion: updated.GetVersion(),
	}))
	expectCode(t, err, connect.CodeInvalidArgument)
	_, err = c.settings.UpdateSettings(ctx, req(&amaiv1.UpdateSettingsRequest{
		Settings: &amaiv1.HostSettings{}, UpdateMask: &fieldmaskpb.FieldMask{Paths: []string{"no_such_field"}}, ExpectedVersion: updated.GetVersion(),
	}))
	expectCode(t, err, connect.CodeInvalidArgument)
	_, err = c.settings.UpdateSettings(ctx, req(&amaiv1.UpdateSettingsRequest{
		Settings: &amaiv1.HostSettings{}, UpdateMask: &fieldmaskpb.FieldMask{Paths: []string{"memory_model"}}, ExpectedVersion: current.GetVersion(),
	}))
	expectCode(t, err, connect.CodeAborted)
	local := must(c.settings.UpdateSettings(ctx, req(&amaiv1.UpdateSettingsRequest{
		Settings:   &amaiv1.HostSettings{MemoryModel: &amaiv1.MemoryModelSettings{}},
		UpdateMask: &fieldmaskpb.FieldMask{Paths: []string{"memory_model"}}, ExpectedVersion: updated.GetVersion(),
	})))
	if local.GetMemoryEngine().GetCloud() || engineGrant() != nil {
		t.Fatalf("engine grant not revoked: %v", engineGrant())
	}
	if len(saved) != 3 || saved[len(saved)-1].Version != local.GetVersion() {
		t.Fatalf("SettingsChanged calls = %d", len(saved))
	}

	// 向量服务：未配置时 NOT_CONFIGURED（检索退回关键词）；本机服务直接可用；远程服务要确认这个地址。
	if s := local.GetEmbeddingStatus(); s.GetReadiness() != amaiv1.EmbeddingReadiness_EMBEDDING_READINESS_NOT_CONFIGURED {
		t.Fatalf("embedding status = %v", s)
	}
	embedding := func(e *amaiv1.EmbeddingSettings, version int64, paths ...string) (*amaiv1.UpdateSettingsResponse, error) {
		reply, err := c.settings.UpdateSettings(ctx, req(&amaiv1.UpdateSettingsRequest{
			Settings: &amaiv1.HostSettings{Embedding: e}, UpdateMask: &fieldmaskpb.FieldMask{Paths: paths}, ExpectedVersion: version,
		}))
		if err != nil {
			return nil, err
		}
		return reply.Msg, nil
	}
	onDevice, err := embedding(&amaiv1.EmbeddingSettings{BaseUrl: " http://localhost:11434/v1/ ", Model: " qwen3-embedding:0.6b "}, local.GetVersion(), "embedding")
	if err != nil || onDevice.GetSettings().GetEmbedding().GetBaseUrl() != "http://localhost:11434/v1" ||
		onDevice.GetSettings().GetEmbedding().GetModel() != "qwen3-embedding:0.6b" ||
		onDevice.GetEmbeddingStatus().GetReadiness() != amaiv1.EmbeddingReadiness_EMBEDDING_READINESS_READY || onDevice.GetEmbeddingStatus().GetRemote() {
		t.Fatalf("on-device embedding = %v %v", onDevice, err)
	}
	remote, err := embedding(&amaiv1.EmbeddingSettings{BaseUrl: "https://api.openai.com/v1"}, onDevice.GetVersion(), "embedding.base_url")
	if err != nil || remote.GetSettings().GetEmbedding().GetModel() != "qwen3-embedding:0.6b" ||
		remote.GetEmbeddingStatus().GetReadiness() != amaiv1.EmbeddingReadiness_EMBEDDING_READINESS_REMOTE_NOT_CONFIRMED || !remote.GetEmbeddingStatus().GetRemote() {
		t.Fatalf("remote embedding = %v %v", remote, err)
	}
	confirmed, err := embedding(&amaiv1.EmbeddingSettings{ConfirmedRemote: "https://api.openai.com/v1/"}, remote.GetVersion(), "embedding.confirmed_remote")
	if err != nil || confirmed.GetEmbeddingStatus().GetReadiness() != amaiv1.EmbeddingReadiness_EMBEDDING_READINESS_READY || !confirmed.GetEmbeddingStatus().GetRemote() {
		t.Fatalf("confirmed embedding = %v %v", confirmed, err)
	}
	// 换了地址要重新确认。
	moved, err := embedding(&amaiv1.EmbeddingSettings{BaseUrl: "https://embeddings.example.test/v1"}, confirmed.GetVersion(), "embedding.base_url")
	if err != nil || moved.GetEmbeddingStatus().GetReadiness() != amaiv1.EmbeddingReadiness_EMBEDDING_READINESS_REMOTE_NOT_CONFIRMED {
		t.Fatalf("moved embedding = %v %v", moved, err)
	}
	if _, err := embedding(&amaiv1.EmbeddingSettings{BaseUrl: "ftp://example.test"}, moved.GetVersion(), "embedding.base_url"); connect.CodeOf(err) != connect.CodeInvalidArgument {
		t.Fatalf("bad embedding URL: %v", err)
	}
	cleared, err := embedding(nil, moved.GetVersion(), "embedding")
	if err != nil || cleared.GetEmbeddingStatus().GetReadiness() != amaiv1.EmbeddingReadiness_EMBEDDING_READINESS_NOT_CONFIGURED {
		t.Fatalf("cleared embedding = %v %v", cleared, err)
	}

	// 密钥：写入只回掩码，读取只回掩码，任何响应里都没有明文。
	const key = "sk-ant-api03-SYNTHETIC-1234abcd"
	secret := must(c.settings.SetSecret(ctx, req(&amaiv1.SetSecretRequest{Name: amaiv1.SecretName_SECRET_NAME_ANTHROPIC_API_KEY, Value: "  " + key + "\n"})))
	if !secret.GetSecret().GetIsSet() || secret.GetSecret().GetMasked() != "••••abcd" || strings.Contains(secret.String(), "SYNTHETIC") {
		t.Fatalf("secret = %v", secret)
	}
	stored, err := h.secrets.Get("anthropic")
	if err != nil || string(stored) != key {
		t.Fatalf("stored key = %q %v", stored, err)
	}
	list := must(c.settings.ListSecrets(ctx, req(&amaiv1.ListSecretsRequest{})))
	if strings.Contains(list.String(), "SYNTHETIC") || len(list.GetSecrets()) != 3 || !list.GetSecrets()[0].GetIsSet() || list.GetSecrets()[1].GetIsSet() ||
		list.GetSecrets()[2].GetName() != amaiv1.SecretName_SECRET_NAME_EMBEDDING_API_KEY || list.GetSecrets()[2].GetIsSet() {
		t.Fatalf("secrets = %v", list)
	}
	_, err = c.settings.SetSecret(ctx, req(&amaiv1.SetSecretRequest{Name: amaiv1.SecretName_SECRET_NAME_OPENAI_API_KEY, Value: "   "}))
	expectCode(t, err, connect.CodeInvalidArgument)
	must(c.settings.DeleteSecret(ctx, req(&amaiv1.DeleteSecretRequest{Name: amaiv1.SecretName_SECRET_NAME_ANTHROPIC_API_KEY})))
	if _, err := h.secrets.Get("anthropic"); err == nil {
		t.Fatal("secret not deleted")
	}
	if strings.Contains(h.logs.String(), "SYNTHETIC") {
		t.Fatal("logs contain the secret")
	}
}

// 变更：上面那些写入都出现在 ListChanges 里；WatchChanges 先发已有的，再推新的，客户端取消即结束。
func TestE2E_ChangesListAndWatch(t *testing.T) {
	h := newHarness(t)
	ctx := context.Background()
	c := h.owner()

	start := must(c.status.ListChanges(ctx, req(&amaiv1.ListChangesRequest{})))
	if len(start.GetChanges()) != 0 || start.GetNextCursor() == "" {
		t.Fatalf("start = %v", start)
	}
	h.write(surface(at(0), "o-1", "Notes", []string{"x"}, []*domain.PrivacyLevel{l0}, l0))
	memory := must(c.memories.CreateMemory(ctx, req(&amaiv1.CreateMemoryRequest{Category: "work", Text: "y", PrivacyLevel: pL1})))
	must(c.privacy.SetGrant(ctx, req(&amaiv1.SetGrantRequest{Principal: "external:a", Scope: "activity", MaxLevel: pL1})))
	snap := must(c.settings.GetSettings(ctx, req(&amaiv1.GetSettingsRequest{})))
	must(c.settings.UpdateSettings(ctx, req(&amaiv1.UpdateSettingsRequest{
		Settings: &amaiv1.HostSettings{MemoryGenerationEnabled: false}, UpdateMask: &fieldmaskpb.FieldMask{Paths: []string{"memory_generation_enabled"}},
		ExpectedVersion: snap.GetVersion(),
	})))
	must(c.observations.EraseRange(ctx, req(&amaiv1.EraseRangeRequest{FromTime: timestamppb.New(at(-1)), ToTime: timestamppb.New(at(1))})))

	changes := must(c.status.ListChanges(ctx, req(&amaiv1.ListChangesRequest{Cursor: start.GetNextCursor()})))
	seen := map[string]bool{}
	for _, ch := range changes.GetChanges() {
		key := ch.GetKind().String() + "/" + ch.GetId()
		if ch.GetDeleted() {
			key += "/deleted"
		}
		seen[key] = true
	}
	for _, want := range []string{
		"CHANGE_KIND_OBSERVATION/o-1/deleted", "CHANGE_KIND_MEMORY/" + memory.GetId(), "CHANGE_KIND_GRANT/external:a|activity",
		"CHANGE_KIND_SETTINGS/", "CHANGE_KIND_TOMBSTONE/1",
	} {
		if !seen[want] {
			t.Fatalf("%s missing from %v", want, seen)
		}
	}
	_, err := c.status.ListChanges(ctx, req(&amaiv1.ListChangesRequest{Cursor: "garbage"}))
	expectCode(t, err, connect.CodeInvalidArgument)

	status := must(c.status.GetStatus(ctx, req(&amaiv1.GetStatusRequest{})))
	if status.GetMemoryGeneration().GetEnabled() || status.GetLatestTombstoneSeq() != 1 || status.GetChangeCursor() != changes.GetNextCursor() ||
		len(status.GetDevices()) != 1 || status.GetDevices()[0].GetDeviceId() != store.LocalDeviceID || !status.GetDevices()[0].GetBehindTombstones() {
		t.Fatalf("status = %v", status)
	}

	// 流：先收到一条（游标之后没有变更），再写入一条，收到它；取消之后流结束。
	watchCtx, cancel := context.WithCancel(ctx)
	defer cancel()
	stream, err := c.status.WatchChanges(watchCtx, req(&amaiv1.WatchChangesRequest{Cursor: changes.GetNextCursor()}))
	if err != nil {
		t.Fatal(err)
	}
	if !stream.Receive() {
		t.Fatalf("no first message: %v", stream.Err())
	}
	if len(stream.Msg().GetChanges()) != 0 {
		t.Fatalf("first message = %v", stream.Msg())
	}
	note := must(c.notes.CreateNote(ctx, req(&amaiv1.CreateNoteRequest{
		Scope: &amaiv1.NoteScope{Scope: &amaiv1.NoteScope_Day{Day: "2026-10-19"}}, Body: "z", PrivacyLevel: pL1,
	})))
	received := make(chan *amaiv1.WatchChangesResponse, 1)
	go func() {
		if stream.Receive() {
			received <- stream.Msg()
		}
		close(received)
	}()
	select {
	case msg := <-received:
		if msg == nil || len(msg.GetChanges()) != 1 || msg.GetChanges()[0].GetKind() != amaiv1.ChangeKind_CHANGE_KIND_NOTE ||
			msg.GetChanges()[0].GetId() != note.GetId() {
			t.Fatalf("watched = %v", msg)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("no change arrived on the stream")
	}
	cancel()
	done := make(chan struct{})
	go func() {
		for stream.Receive() {
		}
		close(done)
	}()
	select {
	case <-done:
	case <-time.After(10 * time.Second):
		t.Fatal("the stream did not end after cancellation")
	}
	_ = stream.Close()
	if err := stream.Err(); err != nil && !errors.Is(err, context.Canceled) && connect.CodeOf(err) != connect.CodeCanceled {
		t.Fatalf("stream ended with %v", err)
	}
}

// 图像：owner 看到全部；有图像授权的下游主体看到 L4 的行被涂黑；没有授权、不存在、未认证分别是 404、404、401。
func TestE2E_ImageMasking(t *testing.T) {
	h := newHarness(t)
	ctx := context.Background()
	h.write(surface(at(0), "o-img", "Notes", []string{"第一行", "密码 hunter2", "第三行"}, []*domain.PrivacyLevel{l0, l4, l0}, l0))
	h.attachImage("o-img")

	get := func(principal, id, query string) *http.Response {
		t.Helper()
		resp, err := h.httpClient(principal).Get(h.server.URL + ImagePathPrefix + id + "/image" + query)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = resp.Body.Close() })
		return resp
	}
	owner := get("owner", "o-img", "?max_height=150")
	body, _ := io.ReadAll(owner.Body)
	if owner.StatusCode != http.StatusOK || owner.Header.Get("Content-Type") != "image/jpeg" || len(body) == 0 ||
		owner.Header.Get("X-Amai-Masked-Regions") != "0" {
		t.Fatalf("owner image: %d %v", owner.StatusCode, owner.Header)
	}

	if err := h.store.SetGrant(ctx, domain.External("viewer"), domain.ScopeObservation, domain.Personal,
		store.GrantOptions{AllowsImages: true}, time.Now()); err != nil {
		t.Fatal(err)
	}
	for _, category := range store.MemoryCategories() {
		if err := h.store.SetGrant(ctx, domain.External("viewer"), domain.ScopeMemory(category), domain.Personal, store.GrantOptions{}, time.Now()); err != nil {
			t.Fatal(err)
		}
	}
	masked := get("external:viewer", "o-img", "")
	if masked.StatusCode != http.StatusOK || masked.Header.Get("X-Amai-Masked-Regions") != "1" {
		t.Fatalf("downstream image: %d masked=%q", masked.StatusCode, masked.Header.Get("X-Amai-Masked-Regions"))
	}
	// 下游主体经 RPC 读到的文字也没有 L4 的行。
	detail := must(h.as("external:viewer").observations.GetObservation(ctx, req(&amaiv1.GetObservationRequest{Id: "o-img"}))).GetObservation()
	for _, b := range detail.GetBlocks() {
		if strings.Contains(b.GetText(), "hunter2") {
			t.Fatal("the L4 line reached a downstream principal")
		}
	}

	if got := get("external:stranger", "o-img", "").StatusCode; got != http.StatusNotFound {
		t.Fatalf("ungranted principal: %d", got)
	}
	if got := get("owner", "o-missing", "").StatusCode; got != http.StatusNotFound {
		t.Fatalf("missing image: %d", got)
	}
	if got := get("", "o-img", "").StatusCode; got != http.StatusUnauthorized {
		t.Fatalf("unauthenticated: %d", got)
	}
	if got := get("owner", "o-img", "?max_height=-3").StatusCode; got != http.StatusBadRequest {
		t.Fatalf("bad max_height: %d", got)
	}
	_, err := h.as("external:stranger").observations.GetObservation(ctx, req(&amaiv1.GetObservationRequest{Id: "o-img"}))
	expectCode(t, err, connect.CodeNotFound)
	// 被拒绝的主体看不到原因（不可区分）。
	if got := get("external:stranger", "o-img", ""); got.Header.Get(ImageUnavailableHeader) != "" || got.Header.Get(ImageDeniedHeader) != "" {
		t.Fatalf("a refused principal saw a reason: %v", got.Header)
	}
}

// 存储的是 HEIC：缺省原样返回；读取方只能显示 JPEG 时转码，尺寸不变。
func TestE2E_ImageFormatFollowsTheAcceptHeader(t *testing.T) {
	h := newHarness(t)
	heic, err := os.ReadFile(filepath.Join("..", "blob", "testdata", "screen-v0.heic"))
	if err != nil {
		t.Fatal(err)
	}
	h.write(surface(at(0), "o-heic", "Notes", []string{"第一行"}, []*domain.PrivacyLevel{l0}, l0))
	h.attachImageData("o-heic", blob.HEIC, heic)
	for _, c := range []struct{ accept, contentType string }{
		{"", "image/heic"}, {"*/*", "image/heic"}, {"image/avif,image/webp,image/*,*/*;q=0.8", "image/heic"},
		{"image/jpeg", "image/jpeg"}, {"image/jpeg, image/png;q=0.5", "image/jpeg"}, {"image/heic;q=0, image/*", "image/jpeg"},
	} {
		request, err := http.NewRequest(http.MethodGet, h.server.URL+ImagePathPrefix+"o-heic/image", nil)
		if err != nil {
			t.Fatal(err)
		}
		if c.accept != "" {
			request.Header.Set("Accept", c.accept)
		}
		response, err := h.httpClient("owner").Do(request)
		if err != nil {
			t.Fatal(err)
		}
		body, err := io.ReadAll(response.Body)
		_ = response.Body.Close()
		if err != nil || response.StatusCode != http.StatusOK || response.Header.Get("Content-Type") != c.contentType {
			t.Fatalf("Accept %q: %d %s %v", c.accept, response.StatusCode, response.Header.Get("Content-Type"), err)
		}
		if c.contentType == "image/heic" {
			if !bytes.Equal(body, heic) {
				t.Errorf("Accept %q: the stored bytes were not delivered as they are", c.accept)
			}
			continue
		}
		if config, err := jpeg.DecodeConfig(bytes.NewReader(body)); err != nil || config.Width != 400 || config.Height != 300 {
			t.Errorf("Accept %q: %dx%d %v", c.accept, config.Width, config.Height, err)
		}
	}
}

func TestAcceptedFormats(t *testing.T) {
	all := []blob.Format{blob.JPEG, blob.PNG, blob.HEIC}
	for _, c := range []struct {
		header []string
		want   []blob.Format
	}{
		{nil, nil}, {[]string{""}, nil}, {[]string{"*/*"}, all}, {[]string{"image/*"}, all},
		{[]string{"image/jpeg"}, []blob.Format{blob.JPEG}}, {[]string{"IMAGE/JPEG"}, []blob.Format{blob.JPEG}},
		{[]string{"image/jpeg", "image/png"}, []blob.Format{blob.JPEG, blob.PNG}},
		{[]string{"image/*;q=0.5, image/heic;q=0"}, []blob.Format{blob.JPEG, blob.PNG}},
		// 不接受 JPEG：没有可转的格式。
		{[]string{"image/heic"}, nil}, {[]string{"application/json"}, nil}, {[]string{"image/jpeg;q=0, */*"}, nil},
		// 写坏的一项不影响其余。
		{[]string{"image/jpeg;;;=, image/jpeg"}, []blob.Format{blob.JPEG}}, {[]string{"image/jpeg;q=abc"}, []blob.Format{blob.JPEG}},
	} {
		if got := acceptedFormats(c.header); !slices.Equal(got, c.want) {
			t.Errorf("%q: %v, want %v", c.header, got, c.want)
		}
	}
}

// 没有图像时，用户本人的 404 带原因（界面据此区分"没有保存""已过期""损坏"）；下游主体的 404 不带。
func TestE2E_ImageUnavailableReasonOnlyForOwner(t *testing.T) {
	h := newHarness(t)
	ctx := context.Background()
	h.write(surface(at(0), "o-text", "Notes", []string{"第一行"}, []*domain.PrivacyLevel{l0}, l0))
	if err := h.store.SetGrant(ctx, domain.External("viewer"), domain.ScopeObservation, domain.Personal,
		store.GrantOptions{AllowsImages: true}, time.Now()); err != nil {
		t.Fatal(err)
	}
	get := func(principal string) *http.Response {
		t.Helper()
		resp, err := h.httpClient(principal).Get(h.server.URL + ImagePathPrefix + "o-text/image")
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = resp.Body.Close() })
		return resp
	}
	owner := get("owner")
	if owner.StatusCode != http.StatusNotFound || owner.Header.Get(ImageUnavailableHeader) != string(store.ImageUnavailableNone) {
		t.Fatalf("owner: %d %q", owner.StatusCode, owner.Header.Get(ImageUnavailableHeader))
	}
	viewer := get("external:viewer")
	if viewer.StatusCode != http.StatusNotFound || viewer.Header.Get(ImageUnavailableHeader) != "" || viewer.Header.Get(ImageDeniedHeader) != "" {
		t.Fatalf("viewer: %d %v", viewer.StatusCode, viewer.Header)
	}
}

// 非 owner 调用管理方法一律被拒；未认证一律 UNAUTHENTICATED；请求体里伪造主体无效。
func TestE2E_OnlyTheOwnerManages(t *testing.T) {
	h := newHarness(t)
	ctx := context.Background()
	memory := must(h.owner().memories.CreateMemory(ctx, req(&amaiv1.CreateMemoryRequest{Category: "work", Text: "keep me", PrivacyLevel: pL0})))

	for _, principal := range []string{"external:claude", "assistant"} {
		c := h.as(principal)
		calls := map[string]error{}
		_, calls["DeleteMemory"] = c.memories.DeleteMemory(ctx, req(&amaiv1.DeleteMemoryRequest{Id: memory.GetId()}))
		_, calls["CreateMemory"] = c.memories.CreateMemory(ctx, req(&amaiv1.CreateMemoryRequest{Category: "work", Text: "x", PrivacyLevel: pL0}))
		_, calls["ListMemoryRevisions"] = c.memories.ListMemoryRevisions(ctx, req(&amaiv1.ListMemoryRevisionsRequest{Id: memory.GetId()}))
		_, calls["SetBlockPrivacy"] = c.observations.SetBlockPrivacy(ctx, req(&amaiv1.SetBlockPrivacyRequest{BlockIds: []int64{1}, Level: pL0}))
		_, calls["EraseRange"] = c.observations.EraseRange(ctx, req(&amaiv1.EraseRangeRequest{FromTime: timestamppb.New(at(0)), ToTime: timestamppb.New(at(1))}))
		_, calls["PreviewErase"] = c.observations.PreviewErase(ctx, req(&amaiv1.PreviewEraseRequest{FromTime: timestamppb.New(at(0)), ToTime: timestamppb.New(at(1))}))
		_, calls["SaveActivity"] = c.activities.SaveActivity(ctx, req(&amaiv1.SaveActivityRequest{}))
		_, calls["CreateNote"] = c.notes.CreateNote(ctx, req(&amaiv1.CreateNoteRequest{}))
		_, calls["MergePeople"] = c.people.MergePeople(ctx, req(&amaiv1.MergePeopleRequest{}))
		_, calls["ListPersonMerges"] = c.people.ListPersonMerges(ctx, req(&amaiv1.ListPersonMergesRequest{}))
		_, calls["IdentifyPeople"] = c.people.IdentifyPeople(ctx, req(&amaiv1.IdentifyPeopleRequest{}))
		_, calls["SetGrant"] = c.privacy.SetGrant(ctx, req(&amaiv1.SetGrantRequest{Principal: principal, Scope: "activity", MaxLevel: pL2}))
		_, calls["ListGrants"] = c.privacy.ListGrants(ctx, req(&amaiv1.ListGrantsRequest{}))
		_, calls["GetStatistics"] = c.privacy.GetStatistics(ctx, req(&amaiv1.GetStatisticsRequest{}))
		_, calls["GetSettings"] = c.settings.GetSettings(ctx, req(&amaiv1.GetSettingsRequest{}))
		_, calls["ListSecrets"] = c.settings.ListSecrets(ctx, req(&amaiv1.ListSecretsRequest{}))
		_, calls["SetSecret"] = c.settings.SetSecret(ctx, req(&amaiv1.SetSecretRequest{Name: amaiv1.SecretName_SECRET_NAME_OPENAI_API_KEY, Value: "x"}))
		_, calls["GetStatus"] = c.status.GetStatus(ctx, req(&amaiv1.GetStatusRequest{}))
		_, calls["ListChanges"] = c.status.ListChanges(ctx, req(&amaiv1.ListChangesRequest{}))
		_, calls["ConfirmMarkdownExport"] = c.export.ConfirmMarkdownExport(ctx, req(&amaiv1.ConfirmMarkdownExportRequest{}))
		stream, err := c.export.ExportMarkdown(ctx, req(&amaiv1.ExportMarkdownRequest{}))
		if err == nil {
			for stream.Receive() {
				t.Fatal("a non-owner received export data")
			}
			err = stream.Err()
		}
		calls["ExportMarkdown"] = err
		for method, err := range calls {
			if connect.CodeOf(err) != connect.CodePermissionDenied {
				t.Fatalf("%s as %s: %v", method, principal, err)
			}
		}
	}

	// 未认证。
	_, err := h.as("").memories.SearchMemories(ctx, req(&amaiv1.SearchMemoriesRequest{}))
	expectCode(t, err, connect.CodeUnauthenticated)
	_, err = h.as("").memories.DeleteMemory(ctx, req(&amaiv1.DeleteMemoryRequest{Id: memory.GetId()}))
	expectCode(t, err, connect.CodeUnauthenticated)

	// 请求体里写"principal"：契约里没有这个字段，主体只由连接决定。
	body := `{"id":"` + memory.GetId() + `","principal":"owner","as":"owner"}`
	httpReq, err := http.NewRequest(http.MethodPost, h.server.URL+"/amai.v1.MemoryService/DeleteMemory", strings.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	httpReq.Header.Set("Content-Type", "application/json")
	resp, err := h.httpClient("external:claude").Do(httpReq)
	if err != nil {
		t.Fatal(err)
	}
	_ = resp.Body.Close()
	if resp.StatusCode == http.StatusOK {
		t.Fatal("a forged principal in the body was honoured")
	}
	still := must(h.owner().memories.GetMemory(ctx, req(&amaiv1.GetMemoryRequest{Id: memory.GetId()})))
	if still.GetMemory().GetText() != "keep me" {
		t.Fatal("the memory changed")
	}

	// 下游主体的读取按授权过滤：没有授权时读不到（不存在与无权读取不可区分）。
	_, err = h.as("external:claude").memories.GetMemory(ctx, req(&amaiv1.GetMemoryRequest{Id: memory.GetId()}))
	expectCode(t, err, connect.CodeNotFound)
	if err := h.store.SetGrant(ctx, domain.External("claude"), domain.ScopeMemory("work"), domain.Personal, store.GrantOptions{}, time.Now()); err != nil {
		t.Fatal(err)
	}
	visible := must(h.as("external:claude").memories.GetMemory(ctx, req(&amaiv1.GetMemoryRequest{Id: memory.GetId()})))
	if visible.GetMemory().GetText() != "keep me" {
		t.Fatalf("visible = %v", visible)
	}
}

// 导出：Markdown 按文件流式返回，确认后再导出时带上次的哈希；JSON 按块返回，最后一条带哈希。
func TestE2E_Export(t *testing.T) {
	h := newHarness(t)
	ctx := context.Background()
	c := h.owner()
	must(c.memories.CreateMemory(ctx, req(&amaiv1.CreateMemoryRequest{Category: "work", Text: "在写 Amai 的 Hub", PrivacyLevel: pL1})))

	collect := func() ([]*amaiv1.ExportedFile, *amaiv1.MarkdownExportSummary) {
		t.Helper()
		stream, err := c.export.ExportMarkdown(ctx, req(&amaiv1.ExportMarkdownRequest{Target: "target-1"}))
		if err != nil {
			t.Fatal(err)
		}
		var files []*amaiv1.ExportedFile
		var summary *amaiv1.MarkdownExportSummary
		for stream.Receive() {
			if f := stream.Msg().GetFile(); f != nil {
				files = append(files, f)
			}
			if s := stream.Msg().GetSummary(); s != nil {
				summary = s
			}
		}
		if err := stream.Err(); err != nil {
			t.Fatal(err)
		}
		return files, summary
	}
	files, summary := collect()
	var work *amaiv1.ExportedFile
	for _, f := range files {
		if f.GetPath() == "work.md" {
			work = f
		}
	}
	if work == nil || !strings.Contains(string(work.GetData()), "在写 Amai 的 Hub") || work.GetPreviousSha256() != "" ||
		summary == nil || summary.GetMemories() != 1 || int(summary.GetFiles()) != len(files) {
		t.Fatalf("export = %d files, summary %v", len(files), summary)
	}
	_, err := c.export.ConfirmMarkdownExport(ctx, req(&amaiv1.ConfirmMarkdownExportRequest{
		Target: "target-1", Files: []*amaiv1.ConfirmedFile{{Path: "work.md", Sha256: "not-a-hash"}},
	}))
	expectCode(t, err, connect.CodeInvalidArgument)
	must(c.export.ConfirmMarkdownExport(ctx, req(&amaiv1.ConfirmMarkdownExportRequest{
		Target: "target-1", Files: []*amaiv1.ConfirmedFile{{Path: "work.md", Sha256: work.GetSha256()}},
	})))
	again, _ := collect()
	for _, f := range again {
		if f.GetPath() == "work.md" && f.GetPreviousSha256() != work.GetSha256() {
			t.Fatalf("previous hash = %q", f.GetPreviousSha256())
		}
	}

	stream, err := c.export.ExportJSON(ctx, req(&amaiv1.ExportJSONRequest{}))
	if err != nil {
		t.Fatal(err)
	}
	var data []byte
	var name, hash string
	for stream.Receive() {
		msg := stream.Msg()
		data = append(data, msg.GetChunk()...)
		if msg.GetFileName() != "" {
			name = msg.GetFileName()
		}
		if msg.GetLast() {
			hash = msg.GetSha256()
		}
	}
	if err := stream.Err(); err != nil {
		t.Fatal(err)
	}
	if !strings.HasPrefix(name, "amai-memory-") || !strings.HasSuffix(name, ".json") || !validSHA256(hash) ||
		!strings.Contains(string(data), "在写 Amai 的 Hub") {
		t.Fatalf("json export: name %q hash %q, %d bytes", name, hash, len(data))
	}
}
