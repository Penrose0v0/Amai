package query

import (
	"context"
	"errors"

	"connectrpc.com/connect"

	amaiv1 "github.com/Penrose0v0/Amai/src/hub/gen/amai/v1"
	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// activityService 对应 MemoryManagementEnvironment 的活动部分。
type activityService struct{ *server }

// dayPageSize 与 Swift 的 activities(day) 相同：每次读 500 条，直到不满一页。
const dayPageSize = 500

func (s activityService) ListDayActivities(
	ctx context.Context, req *connect.Request[amaiv1.ListDayActivitiesRequest],
) (*connect.Response[amaiv1.ListDayActivitiesResponse], error) {
	p, err := s.principal(ctx)
	if err != nil {
		return nil, err
	}
	day := req.Msg.GetDay()
	if day == "" {
		return nil, invalid("day is required")
	}
	q := store.ActivityQuery{Day: &day, Limit: dayPageSize}
	var all []store.ActivityRecord
	for {
		q.Offset = len(all)
		batch, err := s.store.SearchActivities(ctx, p, q)
		if err != nil {
			return nil, s.fail("ListDayActivities", err)
		}
		all = append(all, batch...)
		if len(batch) < q.Limit {
			break
		}
	}
	return connectResponse(&amaiv1.ListDayActivitiesResponse{Activities: activitiesToProto(all)}), nil
}

func (s activityService) GetActivity(
	ctx context.Context, req *connect.Request[amaiv1.GetActivityRequest],
) (*connect.Response[amaiv1.GetActivityResponse], error) {
	p, err := s.principal(ctx)
	if err != nil {
		return nil, err
	}
	id := req.Msg.GetId()
	record, err := s.store.Activity(ctx, p, id)
	if err := s.readOne("GetActivity", "activity", id, record != nil, err); err != nil {
		return nil, err
	}
	return connectResponse(&amaiv1.GetActivityResponse{Activity: activityToProto(*record)}), nil
}

func (s activityService) SearchActivities(
	ctx context.Context, req *connect.Request[amaiv1.SearchActivitiesRequest],
) (*connect.Response[amaiv1.SearchActivitiesResponse], error) {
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
	q := store.ActivityQuery{
		Categories: m.GetCategories(), Keywords: m.GetKeywords(), Match: matchFromProto(m.GetMatch()),
		Limit: size + 1, Offset: offset,
	}
	if q.From, err = timeFromProto(m.GetFromTime(), "from_time"); err != nil {
		return nil, err
	}
	if q.To, err = timeFromProto(m.GetToTime(), "to_time"); err != nil {
		return nil, err
	}
	records, err := s.store.SearchActivities(ctx, p, q)
	if err != nil {
		return nil, s.fail("SearchActivities", err)
	}
	records, next := page(records, offset, size)
	return connectResponse(&amaiv1.SearchActivitiesResponse{Activities: activitiesToProto(records), NextPageToken: next}), nil
}

func (s activityService) SaveActivity(
	ctx context.Context, req *connect.Request[amaiv1.SaveActivityRequest],
) (*connect.Response[amaiv1.SaveActivityResponse], error) {
	if err := s.owner(ctx); err != nil {
		return nil, err
	}
	write, err := activityFromProto(req.Msg.GetActivity())
	if err != nil {
		return nil, err
	}
	outcome, err := s.store.UpsertActivity(ctx, write, nil, domain.AuthorUser(), s.now())
	if err != nil {
		return nil, s.fail("SaveActivity", err)
	}
	return connectResponse(&amaiv1.SaveActivityResponse{
		Result: activityResultToProto(outcome.Kind), Id: outcome.ID, Reason: outcome.Reason,
	}), nil
}

func (s activityService) DeleteActivity(
	ctx context.Context, req *connect.Request[amaiv1.DeleteActivityRequest],
) (*connect.Response[amaiv1.DeleteActivityResponse], error) {
	if err := s.owner(ctx); err != nil {
		return nil, err
	}
	deleted, err := s.store.DeleteActivity(ctx, req.Msg.GetId(), domain.AuthorUser())
	if err != nil {
		return nil, s.fail("DeleteActivity", err)
	}
	return connectResponse(&amaiv1.DeleteActivityResponse{Deleted: deleted}), nil
}

func (s activityService) SetActivityPrivacy(
	ctx context.Context, req *connect.Request[amaiv1.SetActivityPrivacyRequest],
) (*connect.Response[amaiv1.SetActivityPrivacyResponse], error) {
	if err := s.owner(ctx); err != nil {
		return nil, err
	}
	level, err := requireLevel(req.Msg.GetLevel(), "level")
	if err != nil {
		return nil, err
	}
	if err := s.store.SetActivityPrivacy(ctx, req.Msg.GetId(), level); err != nil {
		return nil, s.fail("SetActivityPrivacy", err)
	}
	return connectResponse(&amaiv1.SetActivityPrivacyResponse{}), nil
}

func (s activityService) SetActivityTopics(
	ctx context.Context, req *connect.Request[amaiv1.SetActivityTopicsRequest],
) (*connect.Response[amaiv1.SetActivityTopicsResponse], error) {
	if err := s.owner(ctx); err != nil {
		return nil, err
	}
	var topics *domain.Topics
	if !req.Msg.GetAutomatic() {
		var chosen domain.Topics
		for _, name := range req.Msg.GetCategories() {
			topic, ok := domain.TopicOf(name)
			if !ok {
				return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("unknown category"))
			}
			chosen |= topic
		}
		topics = &chosen
	}
	if err := s.store.SetActivityTopics(ctx, req.Msg.GetId(), topics); err != nil {
		return nil, s.fail("SetActivityTopics", err)
	}
	return connectResponse(&amaiv1.SetActivityTopicsResponse{}), nil
}
