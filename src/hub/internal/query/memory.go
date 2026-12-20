package query

import (
	"context"

	"connectrpc.com/connect"

	amaiv1 "github.com/Penrose0v0/Amai/src/hub/gen/amai/v1"
	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// memoryService 对应 MemoryManagementEnvironment 的记忆部分（10 个方法）。
type memoryService struct{ *server }

func (s memoryService) SearchMemories(
	ctx context.Context, req *connect.Request[amaiv1.SearchMemoriesRequest],
) (*connect.Response[amaiv1.SearchMemoriesResponse], error) {
	p, err := s.principal(ctx)
	if err != nil {
		return nil, err
	}
	m := req.Msg
	size, err := pageSize(m.GetPageSize(), 50, 500)
	if err != nil {
		return nil, err
	}
	offset, err := decodePageToken(m.GetPageToken())
	if err != nil {
		return nil, err
	}
	q := store.MemoryQuery{
		Categories: m.GetCategories(), Section: m.Section, Keywords: m.GetKeywords(), Match: matchFromProto(m.GetMatch()),
		Limit: size + 1, Offset: offset,
	}
	if m.GetOrder() == amaiv1.MemoryOrder_MEMORY_ORDER_RECENTLY_UPDATED {
		q.Order = store.MemoryOrderRecentlyUpdated
	}
	for _, st := range m.GetStatuses() {
		status, ok := memoryStatusFromProto(st)
		if !ok {
			return nil, invalid("statuses contains an unknown status")
		}
		q.Statuses = append(q.Statuses, status)
	}
	if len(q.Statuses) == 0 {
		q.Statuses = []store.MemoryStatus{store.MemoryActive}
	}
	records, err := s.store.SearchMemories(ctx, p, q)
	if err != nil {
		return nil, s.fail("SearchMemories", err)
	}
	records, next := page(records, offset, size)
	return connectResponse(&amaiv1.SearchMemoriesResponse{Memories: memoriesToProto(records), NextPageToken: next}), nil
}

func (s memoryService) GetMemory(
	ctx context.Context, req *connect.Request[amaiv1.GetMemoryRequest],
) (*connect.Response[amaiv1.GetMemoryResponse], error) {
	p, err := s.principal(ctx)
	if err != nil {
		return nil, err
	}
	id := req.Msg.GetId()
	record, err := s.store.Memory(ctx, p, id)
	if err := s.readOne("GetMemory", "memory", id, record != nil, err); err != nil {
		return nil, err
	}
	return connectResponse(&amaiv1.GetMemoryResponse{Memory: memoryToProto(*record)}), nil
}

func (s memoryService) CreateMemory(
	ctx context.Context, req *connect.Request[amaiv1.CreateMemoryRequest],
) (*connect.Response[amaiv1.CreateMemoryResponse], error) {
	if err := s.owner(ctx); err != nil {
		return nil, err
	}
	m := req.Msg
	level, err := requireLevel(m.GetPrivacyLevel(), "privacy_level")
	if err != nil {
		return nil, err
	}
	write := store.MemoryWrite{
		Category: m.GetCategory(), Section: m.Section, Text: m.GetText(), Attributes: copyMap(m.GetAttributes()),
		SourceDays: m.GetSourceDays(),
		Privacy:    store.FixedPrivacy(domain.PrivacyVerdict{Level: &level, Basis: domain.BasisUser}),
	}
	creation, err := s.store.CreateMemory(ctx, write, nil, domain.AuthorUser(), s.now())
	if err != nil {
		return nil, s.fail("CreateMemory", err)
	}
	return connectResponse(&amaiv1.CreateMemoryResponse{Id: creation.ID, AlreadyExisted: creation.AlreadyExisted}), nil
}

func (s memoryService) UpdateMemory(
	ctx context.Context, req *connect.Request[amaiv1.UpdateMemoryRequest],
) (*connect.Response[amaiv1.UpdateMemoryResponse], error) {
	if err := s.owner(ctx); err != nil {
		return nil, err
	}
	m := req.Msg
	change := store.MemoryChange{Text: m.Text, MoveSection: m.GetMoveSection(), Section: m.Section}
	if m.GetAttributes() != nil {
		change.Attributes = copyMap(m.GetAttributes().GetValues())
		if change.Attributes == nil {
			change.Attributes = map[string]string{}
		}
	}
	changed, err := s.store.UpdateMemory(ctx, m.GetId(), change, nil, domain.AuthorUser(), s.now())
	if err != nil {
		return nil, s.fail("UpdateMemory", err)
	}
	return connectResponse(&amaiv1.UpdateMemoryResponse{Changed: changed}), nil
}

func (s memoryService) ConfirmMemory(
	ctx context.Context, req *connect.Request[amaiv1.ConfirmMemoryRequest],
) (*connect.Response[amaiv1.ConfirmMemoryResponse], error) {
	if err := s.owner(ctx); err != nil {
		return nil, err
	}
	if err := s.store.ConfirmMemory(ctx, req.Msg.GetId(), s.now()); err != nil {
		return nil, s.fail("ConfirmMemory", err)
	}
	return connectResponse(&amaiv1.ConfirmMemoryResponse{}), nil
}

func (s memoryService) RetireMemory(
	ctx context.Context, req *connect.Request[amaiv1.RetireMemoryRequest],
) (*connect.Response[amaiv1.RetireMemoryResponse], error) {
	if err := s.owner(ctx); err != nil {
		return nil, err
	}
	retired, err := s.store.RetireMemory(ctx, req.Msg.GetId(), domain.AuthorUser(), s.now())
	if err != nil {
		return nil, s.fail("RetireMemory", err)
	}
	return connectResponse(&amaiv1.RetireMemoryResponse{Retired: retired}), nil
}

func (s memoryService) DeleteMemory(
	ctx context.Context, req *connect.Request[amaiv1.DeleteMemoryRequest],
) (*connect.Response[amaiv1.DeleteMemoryResponse], error) {
	if err := s.owner(ctx); err != nil {
		return nil, err
	}
	deleted, err := s.store.DeleteMemory(ctx, req.Msg.GetId(), domain.AuthorUser())
	if err != nil {
		return nil, s.fail("DeleteMemory", err)
	}
	return connectResponse(&amaiv1.DeleteMemoryResponse{Deleted: deleted}), nil
}

func (s memoryService) SetMemoryPrivacy(
	ctx context.Context, req *connect.Request[amaiv1.SetMemoryPrivacyRequest],
) (*connect.Response[amaiv1.SetMemoryPrivacyResponse], error) {
	if err := s.owner(ctx); err != nil {
		return nil, err
	}
	level, err := requireLevel(req.Msg.GetLevel(), "level")
	if err != nil {
		return nil, err
	}
	if err := s.store.SetMemoryPrivacy(ctx, req.Msg.GetId(), level); err != nil {
		return nil, s.fail("SetMemoryPrivacy", err)
	}
	return connectResponse(&amaiv1.SetMemoryPrivacyResponse{}), nil
}

func (s memoryService) ListMemoryRevisions(
	ctx context.Context, req *connect.Request[amaiv1.ListMemoryRevisionsRequest],
) (*connect.Response[amaiv1.ListMemoryRevisionsResponse], error) {
	if err := s.owner(ctx); err != nil {
		return nil, err
	}
	revisions, err := s.store.MemoryRevisions(ctx, domain.Owner(), req.Msg.GetId())
	if err != nil {
		return nil, s.fail("ListMemoryRevisions", err)
	}
	out := &amaiv1.ListMemoryRevisionsResponse{}
	for _, r := range revisions {
		out.Revisions = append(out.Revisions, revisionToProto(r))
	}
	return connectResponse(out), nil
}

func (s memoryService) ListMergedMemories(
	ctx context.Context, req *connect.Request[amaiv1.ListMergedMemoriesRequest],
) (*connect.Response[amaiv1.ListMergedMemoriesResponse], error) {
	p, err := s.principal(ctx)
	if err != nil {
		return nil, err
	}
	records, err := s.store.MergedMemories(ctx, p, req.Msg.GetId())
	if err != nil {
		return nil, s.fail("ListMergedMemories", err)
	}
	return connectResponse(&amaiv1.ListMergedMemoriesResponse{Memories: memoriesToProto(records)}), nil
}
