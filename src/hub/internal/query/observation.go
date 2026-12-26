package query

import (
	"context"
	"time"

	"connectrpc.com/connect"
	"google.golang.org/protobuf/types/known/timestamppb"

	amaiv1 "github.com/Penrose0v0/Amai/src/hub/gen/amai/v1"
	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// observationService 对应 ObservationBrowserEnvironment 与 MemoryManagementEnvironment 的 frames / latestObservation。
type observationService struct{ *server }

func (s observationService) SearchObservations(
	ctx context.Context, req *connect.Request[amaiv1.SearchObservationsRequest],
) (*connect.Response[amaiv1.SearchObservationsResponse], error) {
	p, err := s.principal(ctx)
	if err != nil {
		return nil, err
	}
	m := req.Msg
	size, err := pageSize(m.GetPageSize(), 20, 500)
	if err != nil {
		return nil, err
	}
	offset, err := decodePageToken(m.GetPageToken())
	if err != nil {
		return nil, err
	}
	q := store.ObservationQuery{
		BundleIDs: m.GetBundleIds(), AppName: m.GetAppName(), WindowTitle: m.GetWindowTitle(), Keywords: m.GetKeywords(),
		Match: matchFromProto(m.GetMatch()), TriggerKind: m.GetTriggerKind(), Limit: size + 1, Offset: offset,
	}
	if q.From, err = timeFromProto(m.GetFromTime(), "from_time"); err != nil {
		return nil, err
	}
	if q.To, err = timeFromProto(m.GetToTime(), "to_time"); err != nil {
		return nil, err
	}
	hits, err := s.store.SearchObservations(ctx, p, q)
	if err != nil {
		return nil, s.fail("SearchObservations", err)
	}
	hits, next := page(hits, offset, size)
	out := &amaiv1.SearchObservationsResponse{NextPageToken: next}
	for _, h := range hits {
		out.Hits = append(out.Hits, hitToProto(h))
	}
	return connectResponse(out), nil
}

func (s observationService) GetObservation(
	ctx context.Context, req *connect.Request[amaiv1.GetObservationRequest],
) (*connect.Response[amaiv1.GetObservationResponse], error) {
	p, err := s.principal(ctx)
	if err != nil {
		return nil, err
	}
	id := req.Msg.GetId()
	detail, err := s.store.Observation(ctx, p, id)
	if err := s.readOne("GetObservation", "observation", id, detail != nil, err); err != nil {
		return nil, err
	}
	return connectResponse(&amaiv1.GetObservationResponse{Observation: detailToProto(*detail)}), nil
}

func (s observationService) ListFrames(
	ctx context.Context, req *connect.Request[amaiv1.ListFramesRequest],
) (*connect.Response[amaiv1.ListFramesResponse], error) {
	p, err := s.principal(ctx)
	if err != nil {
		return nil, err
	}
	from, err := requireTime(req.Msg.GetFromTime(), "from_time")
	if err != nil {
		return nil, err
	}
	to, err := requireTime(req.Msg.GetToTime(), "to_time")
	if err != nil {
		return nil, err
	}
	limit, err := pageSize(req.Msg.GetLimit(), 24, 500)
	if err != nil {
		return nil, err
	}
	frames, err := s.store.ActivityFrames(ctx, p, req.Msg.GetActivityId(), from, to, limit)
	if err != nil {
		return nil, s.fail("ListFrames", err)
	}
	out := &amaiv1.ListFramesResponse{}
	for _, f := range frames {
		out.Frames = append(out.Frames, frameToProto(f))
	}
	return connectResponse(out), nil
}

func (s observationService) GetLatestObservationTime(
	ctx context.Context, req *connect.Request[amaiv1.GetLatestObservationTimeRequest],
) (*connect.Response[amaiv1.GetLatestObservationTimeResponse], error) {
	p, err := s.principal(ctx)
	if err != nil {
		return nil, err
	}
	q := store.ObservationQuery{Limit: 1}
	if q.From, err = timeFromProto(req.Msg.GetFromTime(), "from_time"); err != nil {
		return nil, err
	}
	if q.To, err = timeFromProto(req.Msg.GetToTime(), "to_time"); err != nil {
		return nil, err
	}
	// 与 Swift 的 latestObservation 相同：检索结果（按末次出现时间从新到旧）第一条的末次出现时间。
	// LatestObservationTime 给出同一个值，但沿时间索引找，不做合并检索。
	latest, err := s.store.LatestObservationTime(ctx, p, q)
	if err != nil {
		return nil, s.fail("GetLatestObservationTime", err)
	}
	out := &amaiv1.GetLatestObservationTimeResponse{}
	if latest != nil {
		out.LatestTime = ts(*latest)
	}
	return connectResponse(out), nil
}

func (s observationService) SetBlockPrivacy(
	ctx context.Context, req *connect.Request[amaiv1.SetBlockPrivacyRequest],
) (*connect.Response[amaiv1.SetBlockPrivacyResponse], error) {
	if err := s.owner(ctx); err != nil {
		return nil, err
	}
	level, err := requireLevel(req.Msg.GetLevel(), "level")
	if err != nil {
		return nil, err
	}
	n, err := s.store.SetBlockPrivacy(ctx, req.Msg.GetBlockIds(), &level, domain.BasisUser, store.PrivacyWriteOptions{})
	if err != nil {
		return nil, s.fail("SetBlockPrivacy", err)
	}
	return connectResponse(&amaiv1.SetBlockPrivacyResponse{Updated: int32(n)}), nil
}

func (s observationService) SetContextPrivacy(
	ctx context.Context, req *connect.Request[amaiv1.SetContextPrivacyRequest],
) (*connect.Response[amaiv1.SetContextPrivacyResponse], error) {
	if err := s.owner(ctx); err != nil {
		return nil, err
	}
	level, err := requireLevel(req.Msg.GetLevel(), "level")
	if err != nil {
		return nil, err
	}
	var field store.ContextField
	switch req.Msg.GetField() {
	case amaiv1.ContextField_CONTEXT_FIELD_APP:
		field = store.ContextApp
	case amaiv1.ContextField_CONTEXT_FIELD_TITLE:
		field = store.ContextTitle
	default:
		return nil, invalid("field must be app or title")
	}
	changed, err := s.store.SetContextPrivacy(ctx, req.Msg.GetObservationId(), field, &level, domain.BasisUser, store.PrivacyWriteOptions{})
	if err != nil {
		return nil, s.fail("SetContextPrivacy", err)
	}
	return connectResponse(&amaiv1.SetContextPrivacyResponse{Changed: changed}), nil
}

func (s observationService) SetObservationPrivacy(
	ctx context.Context, req *connect.Request[amaiv1.SetObservationPrivacyRequest],
) (*connect.Response[amaiv1.SetObservationPrivacyResponse], error) {
	if err := s.owner(ctx); err != nil {
		return nil, err
	}
	level, err := requireLevel(req.Msg.GetLevel(), "level")
	if err != nil {
		return nil, err
	}
	if err := s.store.SetObservationPrivacy(ctx, req.Msg.GetObservationId(), &level, domain.BasisUser, store.PrivacyWriteOptions{}); err != nil {
		return nil, s.fail("SetObservationPrivacy", err)
	}
	return connectResponse(&amaiv1.SetObservationPrivacyResponse{}), nil
}

// timeRange 是删除与预览共用的时间段：两端必填，起点不晚于终点。
func timeRange(fromTS, toTS *timestamppb.Timestamp) (time.Time, time.Time, error) {
	from, err := requireTime(fromTS, "from_time")
	if err != nil {
		return time.Time{}, time.Time{}, err
	}
	to, err := requireTime(toTS, "to_time")
	if err != nil {
		return time.Time{}, time.Time{}, err
	}
	if to.Before(from) {
		return time.Time{}, time.Time{}, invalid("to_time is before from_time")
	}
	return from, to, nil
}

func (s observationService) PreviewErase(
	ctx context.Context, req *connect.Request[amaiv1.PreviewEraseRequest],
) (*connect.Response[amaiv1.PreviewEraseResponse], error) {
	if err := s.owner(ctx); err != nil {
		return nil, err
	}
	from, to, err := timeRange(req.Msg.GetFromTime(), req.Msg.GetToTime())
	if err != nil {
		return nil, err
	}
	preview, err := s.store.PreviewErase(ctx, domain.Owner(), from, to)
	if err != nil {
		return nil, s.fail("PreviewErase", err)
	}
	return connectResponse(&amaiv1.PreviewEraseResponse{
		Counts:             eraseCountsToProto(preview.Report),
		DeletedActivities:  previewItemsToProto(preview.DeletedActivities),
		DeletedMemories:    previewItemsToProto(preview.DeletedMemories),
		RetainedActivities: previewItemsToProto(preview.RetainedActivities),
		RetainedMemories:   previewItemsToProto(preview.RetainedMemories),
		DeletedPeople:      previewItemsToProto(preview.DeletedPeople),
	}), nil
}

func (s observationService) EraseRange(
	ctx context.Context, req *connect.Request[amaiv1.EraseRangeRequest],
) (*connect.Response[amaiv1.EraseRangeResponse], error) {
	if err := s.owner(ctx); err != nil {
		return nil, err
	}
	from, to, err := timeRange(req.Msg.GetFromTime(), req.Msg.GetToTime())
	if err != nil {
		return nil, err
	}
	outcome, err := s.store.Erase(ctx, from, to, s.now())
	if err != nil {
		return nil, s.fail("EraseRange", err)
	}
	s.log.Info("query: erased a time range", "observations", outcome.Report.Observations,
		"activities", outcome.Derived.DeletedActivities, "memories", outcome.Derived.DeletedMemories)
	return connectResponse(&amaiv1.EraseRangeResponse{
		Counts:             eraseCountsToProto(outcome.Report),
		DeletedActivities:  int32(outcome.Derived.DeletedActivities),
		DeletedMemories:    int32(outcome.Derived.DeletedMemories),
		RetainedActivities: int32(outcome.Derived.RetainedActivities),
		RetainedMemories:   int32(outcome.Derived.RetainedMemories),
		DeletedPeople:      int32(outcome.Derived.DeletedPeople),
		TombstoneSeq:       outcome.TombstoneSeq,
	}), nil
}
