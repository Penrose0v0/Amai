package query

import (
	"context"
	"errors"

	"connectrpc.com/connect"

	amaiv1 "github.com/Penrose0v0/Amai/src/hub/gen/amai/v1"
	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// peopleService 对应 PeopleEnvironment（ADR-0016）。
type peopleService struct{ *server }

func (s peopleService) ListPeopleOverview(
	ctx context.Context, _ *connect.Request[amaiv1.ListPeopleOverviewRequest],
) (*connect.Response[amaiv1.ListPeopleOverviewResponse], error) {
	p, err := s.principal(ctx)
	if err != nil {
		return nil, err
	}
	rows, err := s.store.PeopleOverview(ctx, p)
	if err != nil {
		return nil, s.fail("ListPeopleOverview", err)
	}
	out := &amaiv1.ListPeopleOverviewResponse{}
	for _, r := range rows {
		out.People = append(out.People, &amaiv1.PersonOverview{
			Person: personToProto(r.Person), MemoryCount: int32(r.MemoryCount), LastMemoryTime: tsPtr(r.LastMemoryAt),
		})
	}
	return connectResponse(out), nil
}

func (s peopleService) GetPerson(
	ctx context.Context, req *connect.Request[amaiv1.GetPersonRequest],
) (*connect.Response[amaiv1.GetPersonResponse], error) {
	p, err := s.principal(ctx)
	if err != nil {
		return nil, err
	}
	id := req.Msg.GetId()
	record, err := s.store.Person(ctx, p, id)
	if err := s.readOne("GetPerson", "person", id, record != nil, err); err != nil {
		return nil, err
	}
	return connectResponse(&amaiv1.GetPersonResponse{Person: personToProto(*record)}), nil
}

func (s peopleService) ListPersonMemories(
	ctx context.Context, req *connect.Request[amaiv1.ListPersonMemoriesRequest],
) (*connect.Response[amaiv1.ListPersonMemoriesResponse], error) {
	p, err := s.principal(ctx)
	if err != nil {
		return nil, err
	}
	id := req.Msg.GetPersonId()
	memories, found, err := s.store.MemoriesOfPerson(ctx, p, id)
	if err := s.readOne("ListPersonMemories", "person", id, found, err); err != nil {
		return nil, err
	}
	return connectResponse(&amaiv1.ListPersonMemoriesResponse{Memories: memoriesToProto(memories)}), nil
}

func (s peopleService) ListLinkedPeople(
	ctx context.Context, req *connect.Request[amaiv1.ListLinkedPeopleRequest],
) (*connect.Response[amaiv1.ListLinkedPeopleResponse], error) {
	p, err := s.principal(ctx)
	if err != nil {
		return nil, err
	}
	linked, err := s.store.PeopleLinkedTo(ctx, p, req.Msg.GetMemoryIds())
	if err != nil {
		return nil, s.fail("ListLinkedPeople", err)
	}
	out := &amaiv1.ListLinkedPeopleResponse{People: map[string]*amaiv1.PersonList{}}
	for memory, people := range linked {
		out.People[memory] = &amaiv1.PersonList{People: peopleToProto(people)}
	}
	return connectResponse(out), nil
}

func (s peopleService) ListPersonLinks(
	ctx context.Context, _ *connect.Request[amaiv1.ListPersonLinksRequest],
) (*connect.Response[amaiv1.ListPersonLinksResponse], error) {
	p, err := s.principal(ctx)
	if err != nil {
		return nil, err
	}
	links, err := s.store.PersonLinks(ctx, p)
	if err != nil {
		return nil, s.fail("ListPersonLinks", err)
	}
	out := &amaiv1.ListPersonLinksResponse{Links: map[string]*amaiv1.PersonIdList{}}
	for memory, people := range links {
		out.Links[memory] = &amaiv1.PersonIdList{PersonIds: append([]string(nil), people...)}
	}
	return connectResponse(out), nil
}

func (s peopleService) ListPersonSources(
	ctx context.Context, req *connect.Request[amaiv1.ListPersonSourcesRequest],
) (*connect.Response[amaiv1.ListPersonSourcesResponse], error) {
	p, err := s.principal(ctx)
	if err != nil {
		return nil, err
	}
	sources, err := s.store.PersonSources(ctx, p, req.Msg.GetPersonId())
	if err != nil {
		return nil, s.fail("ListPersonSources", err)
	}
	return connectResponse(&amaiv1.ListPersonSourcesResponse{Sources: linksToProto(sources)}), nil
}

func (s peopleService) ListPersonRevisions(
	ctx context.Context, req *connect.Request[amaiv1.ListPersonRevisionsRequest],
) (*connect.Response[amaiv1.ListPersonRevisionsResponse], error) {
	if err := s.owner(ctx); err != nil {
		return nil, err
	}
	revisions, err := s.store.PersonRevisions(ctx, domain.Owner(), req.Msg.GetPersonId())
	if err != nil {
		return nil, s.fail("ListPersonRevisions", err)
	}
	out := &amaiv1.ListPersonRevisionsResponse{}
	for _, r := range revisions {
		out.Revisions = append(out.Revisions, personRevisionToProto(r))
	}
	return connectResponse(out), nil
}

func (s peopleService) SearchPeople(
	ctx context.Context, req *connect.Request[amaiv1.SearchPeopleRequest],
) (*connect.Response[amaiv1.SearchPeopleResponse], error) {
	p, err := s.principal(ctx)
	if err != nil {
		return nil, err
	}
	size, err := pageSize(req.Msg.GetPageSize(), 50, 500)
	if err != nil {
		return nil, err
	}
	offset, err := decodePageToken(req.Msg.GetPageToken())
	if err != nil {
		return nil, err
	}
	records, err := s.store.SearchPeople(ctx, p, store.PersonQuery{
		Keywords: req.Msg.GetKeywords(), Match: matchFromProto(req.Msg.GetMatch()), Limit: size + 1, Offset: offset,
	})
	if err != nil {
		return nil, s.fail("SearchPeople", err)
	}
	records, next := page(records, offset, size)
	return connectResponse(&amaiv1.SearchPeopleResponse{People: peopleToProto(records), NextPageToken: next}), nil
}

func (s peopleService) ListPersonMerges(
	ctx context.Context, req *connect.Request[amaiv1.ListPersonMergesRequest],
) (*connect.Response[amaiv1.ListPersonMergesResponse], error) {
	// 合并记录里有 Agent 写的理由，只有用户本人可读（存储层同样要求）。
	if err := s.owner(ctx); err != nil {
		return nil, err
	}
	var statuses []store.PersonMergeStatus
	for _, st := range req.Msg.GetStatuses() {
		status, ok := mergeStatusFromProto(st)
		if !ok {
			return nil, invalid("statuses contains an unknown status")
		}
		statuses = append(statuses, status)
	}
	if len(statuses) == 0 {
		statuses = []store.PersonMergeStatus{
			store.PersonMergeProposed, store.PersonMergeMerged, store.PersonMergeRejected, store.PersonMergeUndone,
		}
	}
	merges, err := s.store.PersonMerges(ctx, domain.Owner(), statuses, req.Msg.Involving)
	if err != nil {
		return nil, s.fail("ListPersonMerges", err)
	}
	out := &amaiv1.ListPersonMergesResponse{}
	for _, m := range merges {
		out.Merges = append(out.Merges, mergeToProto(m))
	}
	return connectResponse(out), nil
}

func (s peopleService) ListMergedProfiles(
	ctx context.Context, req *connect.Request[amaiv1.ListMergedProfilesRequest],
) (*connect.Response[amaiv1.ListMergedProfilesResponse], error) {
	p, err := s.principal(ctx)
	if err != nil {
		return nil, err
	}
	records, err := s.store.ProfilesMergedInto(ctx, p, req.Msg.GetPersonId())
	if err != nil {
		return nil, s.fail("ListMergedProfiles", err)
	}
	return connectResponse(&amaiv1.ListMergedProfilesResponse{People: peopleToProto(records)}), nil
}

func (s peopleService) CreatePerson(
	ctx context.Context, req *connect.Request[amaiv1.CreatePersonRequest],
) (*connect.Response[amaiv1.CreatePersonResponse], error) {
	if err := s.owner(ctx); err != nil {
		return nil, err
	}
	m := req.Msg
	level, err := requireLevel(m.GetPrivacyLevel(), "privacy_level")
	if err != nil {
		return nil, err
	}
	write := store.PersonWrite{
		DisplayName: m.GetDisplayName(), Aliases: append([]string(nil), m.GetAliases()...), Attributes: copyMap(m.GetAttributes()),
		Privacy: store.FixedPrivacy(domain.PrivacyVerdict{Level: &level, Basis: domain.BasisUser}),
	}
	record, err := s.store.CreatePerson(ctx, write, nil, m.GetMemoryIds(), domain.AuthorUser(), s.now())
	if err != nil {
		return nil, s.fail("CreatePerson", err)
	}
	return connectResponse(&amaiv1.CreatePersonResponse{Person: personToProto(record)}), nil
}

func (s peopleService) UpdatePerson(
	ctx context.Context, req *connect.Request[amaiv1.UpdatePersonRequest],
) (*connect.Response[amaiv1.UpdatePersonResponse], error) {
	if err := s.owner(ctx); err != nil {
		return nil, err
	}
	m := req.Msg
	change := store.PersonChange{DisplayName: m.DisplayName}
	if m.GetAliases() != nil {
		change.Aliases = append([]string{}, m.GetAliases().GetValues()...)
	}
	if m.GetAttributes() != nil {
		change.Attributes = copyMap(m.GetAttributes().GetValues())
		if change.Attributes == nil {
			change.Attributes = map[string]string{}
		}
	}
	changed, err := s.store.UpdatePerson(ctx, m.GetId(), change, nil, domain.AuthorUser(), s.now())
	if err != nil {
		return nil, s.fail("UpdatePerson", err)
	}
	return connectResponse(&amaiv1.UpdatePersonResponse{Changed: changed}), nil
}

func (s peopleService) DeletePerson(
	ctx context.Context, req *connect.Request[amaiv1.DeletePersonRequest],
) (*connect.Response[amaiv1.DeletePersonResponse], error) {
	if err := s.owner(ctx); err != nil {
		return nil, err
	}
	deleted, err := s.store.DeletePerson(ctx, req.Msg.GetId(), domain.AuthorUser(), s.now())
	if err != nil {
		return nil, s.fail("DeletePerson", err)
	}
	return connectResponse(&amaiv1.DeletePersonResponse{Deleted: deleted}), nil
}

func (s peopleService) SetPersonPrivacy(
	ctx context.Context, req *connect.Request[amaiv1.SetPersonPrivacyRequest],
) (*connect.Response[amaiv1.SetPersonPrivacyResponse], error) {
	if err := s.owner(ctx); err != nil {
		return nil, err
	}
	level, err := requireLevel(req.Msg.GetLevel(), "level")
	if err != nil {
		return nil, err
	}
	if err := s.store.SetPersonPrivacy(ctx, req.Msg.GetId(), level); err != nil {
		return nil, s.fail("SetPersonPrivacy", err)
	}
	return connectResponse(&amaiv1.SetPersonPrivacyResponse{}), nil
}

func (s peopleService) LinkPersonMemory(
	ctx context.Context, req *connect.Request[amaiv1.LinkPersonMemoryRequest],
) (*connect.Response[amaiv1.LinkPersonMemoryResponse], error) {
	if err := s.owner(ctx); err != nil {
		return nil, err
	}
	outcome, err := s.store.LinkPersonMemory(ctx, req.Msg.GetPersonId(), req.Msg.GetMemoryId(), domain.AuthorUser(), s.now())
	if err != nil {
		return nil, s.fail("LinkPersonMemory", err)
	}
	return connectResponse(&amaiv1.LinkPersonMemoryResponse{AlreadyLinked: outcome == store.PersonAlreadyLinked}), nil
}

func (s peopleService) UnlinkPersonMemory(
	ctx context.Context, req *connect.Request[amaiv1.UnlinkPersonMemoryRequest],
) (*connect.Response[amaiv1.UnlinkPersonMemoryResponse], error) {
	if err := s.owner(ctx); err != nil {
		return nil, err
	}
	unlinked, err := s.store.UnlinkPersonMemory(ctx, req.Msg.GetPersonId(), req.Msg.GetMemoryId(), domain.AuthorUser(), s.now())
	if err != nil {
		return nil, s.fail("UnlinkPersonMemory", err)
	}
	return connectResponse(&amaiv1.UnlinkPersonMemoryResponse{Unlinked: unlinked}), nil
}

// mergeFailure：合并与撤销里"状态不允许"（存储层的写入不合法、用户标为不同的人）是前置条件，不是参数错误。
func (s peopleService) mergeFailure(method string, err error) error {
	if errors.Is(err, domain.ErrInvalidWrite) || errors.Is(err, domain.ErrUserProtected) {
		return connect.NewError(connect.CodeFailedPrecondition, publicError(err))
	}
	return s.fail(method, err)
}

func (s peopleService) MergePeople(
	ctx context.Context, req *connect.Request[amaiv1.MergePeopleRequest],
) (*connect.Response[amaiv1.MergePeopleResponse], error) {
	if err := s.owner(ctx); err != nil {
		return nil, err
	}
	var proposal *int64
	if id := req.Msg.GetProposalId(); id != 0 {
		proposal = &id
	}
	record, err := s.store.MergePeople(ctx, req.Msg.GetKeepingId(), req.Msg.GetMergingId(), domain.AuthorUser(), proposal, s.now())
	if err != nil {
		return nil, s.mergeFailure("MergePeople", err)
	}
	return connectResponse(&amaiv1.MergePeopleResponse{Merge: mergeToProto(record)}), nil
}

func (s peopleService) UndoPersonMerge(
	ctx context.Context, req *connect.Request[amaiv1.UndoPersonMergeRequest],
) (*connect.Response[amaiv1.UndoPersonMergeResponse], error) {
	if err := s.owner(ctx); err != nil {
		return nil, err
	}
	if err := s.store.UndoPersonMerge(ctx, req.Msg.GetMergeId(), s.now()); err != nil {
		return nil, s.mergeFailure("UndoPersonMerge", err)
	}
	return connectResponse(&amaiv1.UndoPersonMergeResponse{}), nil
}

func (s peopleService) RejectPersonMerge(
	ctx context.Context, req *connect.Request[amaiv1.RejectPersonMergeRequest],
) (*connect.Response[amaiv1.RejectPersonMergeResponse], error) {
	if err := s.owner(ctx); err != nil {
		return nil, err
	}
	if err := s.store.RejectPersonMerge(ctx, req.Msg.GetMergeId(), s.now()); err != nil {
		return nil, s.mergeFailure("RejectPersonMerge", err)
	}
	return connectResponse(&amaiv1.RejectPersonMergeResponse{}), nil
}

func (s peopleService) IdentifyPeople(
	ctx context.Context, _ *connect.Request[amaiv1.IdentifyPeopleRequest],
) (*connect.Response[amaiv1.IdentifyPeopleResponse], error) {
	if err := s.owner(ctx); err != nil {
		return nil, err
	}
	if s.identify == nil {
		return nil, connect.NewError(connect.CodeUnimplemented, errors.New("memory generation is not attached to this host"))
	}
	result, err := s.identify(ctx)
	if err != nil {
		return nil, s.fail("IdentifyPeople", err)
	}
	return connectResponse(&amaiv1.IdentifyPeopleResponse{Result: result}), nil
}
