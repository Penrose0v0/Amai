//go:build amai_testcontrol

package testcontrol

import (
	"context"
	"errors"
	"io/fs"
	"path/filepath"
	"syscall"
	"time"

	"connectrpc.com/connect"
	"google.golang.org/protobuf/types/known/timestamppb"

	amaiv1 "github.com/Penrose0v0/Amai/host/gen/amai/v1"
	"github.com/Penrose0v0/Amai/host/internal/app"
	"github.com/Penrose0v0/Amai/host/internal/domain"
	"github.com/Penrose0v0/Amai/host/internal/overview"
	"github.com/Penrose0v0/Amai/host/internal/store"
	tcv1 "github.com/Penrose0v0/Amai/host/internal/testcontrol/gen/amai/v1"
	"github.com/Penrose0v0/Amai/host/internal/testcontrol/gen/amai/v1/testcontrolv1connect"
)

// errMemoryGenerationMissing：记忆生成（host/internal/memorygen）还没有移植进 Host。依赖它的入口返回 UNIMPLEMENTED，
// 评测把相应的评价项记为未测（amai-bench 的 --driver host 不接受 --engine 等选项）。
var errMemoryGenerationMissing = errors.New("memory generation is not part of this host yet (host/internal/memorygen has not been merged)")

// errClassificationDrainMissing：Host 还没有"把分类队列跑空"的批处理驱动（Swift 的 PrivacyClassificationWorker）。
var errClassificationDrainMissing = errors.New("the batch privacy classification worker is not part of this host yet")

type service struct {
	host     *app.Host
	counting *countingStore
	dataDir  string
}

var _ testcontrolv1connect.TestControlServiceHandler = (*service)(nil)

// requireOwner：测试控制的方法只给用户本人（本地令牌）调用；读取类的方法按 effectivePrincipal 读。
func requireOwner(ctx context.Context) error {
	if !callerIsOwner(ctx) {
		return connect.NewError(connect.CodePermissionDenied, errors.New("only the owner can call the test control service"))
	}
	return nil
}

// fail 把存储层的错误换成 connect 的错误码。说明只有类别，不含内容。
func fail(err error) error {
	var ce *connect.Error
	switch {
	case err == nil:
		return nil
	case errors.As(err, &ce):
		return err
	case errors.Is(err, domain.ErrAccessDenied):
		return connect.NewError(connect.CodePermissionDenied, errors.New("access denied"))
	case errors.Is(err, domain.ErrNotFound):
		return connect.NewError(connect.CodeNotFound, errors.New("not found"))
	case errors.Is(err, domain.ErrInvalidWrite), errors.Is(err, domain.ErrInvalidGrant):
		var de *domain.Error
		if errors.As(err, &de) {
			return connect.NewError(connect.CodeInvalidArgument, errors.New(de.Error()))
		}
		return connect.NewError(connect.CodeInvalidArgument, errors.New("invalid argument"))
	case errors.Is(err, context.Canceled):
		return connect.NewError(connect.CodeCanceled, errors.New("canceled"))
	}
	return connect.NewError(connect.CodeInternal, errors.New("internal error"))
}

func invalid(text string) error {
	return connect.NewError(connect.CodeInvalidArgument, errors.New(text))
}

func requireTime(t *timestamppb.Timestamp, field string) (time.Time, error) {
	if t == nil {
		return time.Time{}, invalid(field + " is required")
	}
	if err := t.CheckValid(); err != nil {
		return time.Time{}, invalid(field + " is not a valid time")
	}
	return t.AsTime(), nil
}

// levelFromProto：UNSPECIFIED 是未分类（nil）；L0–L4 是对应的等级。
func levelFromProto(level amaiv1.PrivacyLevel) (*domain.PrivacyLevel, error) {
	if level == amaiv1.PrivacyLevel_PRIVACY_LEVEL_UNSPECIFIED {
		return nil, nil
	}
	if level < amaiv1.PrivacyLevel_PRIVACY_LEVEL_L0 || level > amaiv1.PrivacyLevel_PRIVACY_LEVEL_L4 {
		return nil, invalid("level is not a privacy level")
	}
	l := domain.PrivacyLevel(int32(level) - 1)
	return &l, nil
}

// MARK: 概览

func (s *service) GetOverview(ctx context.Context, req *connect.Request[tcv1.GetOverviewRequest]) (*connect.Response[tcv1.GetOverviewResponse], error) {
	principal, ok := effectivePrincipal(ctx)
	if !ok {
		return nil, connect.NewError(connect.CodeUnauthenticated, errors.New("not authenticated"))
	}
	from, err := requireTime(req.Msg.GetFromTime(), "from_time")
	if err != nil {
		return nil, err
	}
	to, err := requireTime(req.Msg.GetToTime(), "to_time")
	if err != nil {
		return nil, err
	}
	if req.Msg.GetBudgetCharacters() <= 0 {
		return nil, invalid("budget_characters must be positive")
	}
	loc := time.Local
	if zone := req.Msg.GetRenderTimeZone(); zone != "" {
		if loc, err = time.LoadLocation(zone); err != nil {
			return nil, invalid("render_time_zone is not a time zone")
		}
	}
	started := time.Now()
	result, err := s.host.Store.PerceptionOverview(ctx, principal, from, to, overview.Characters(int(req.Msg.GetBudgetCharacters())))
	elapsed := time.Since(started)
	if err != nil {
		return nil, fail(err)
	}
	return connect.NewResponse(overviewToProto(&result, result.Render(loc), elapsed)), nil
}

func excerptToProto(e overview.Excerpt) *tcv1.OverviewExcerpt {
	return &tcv1.OverviewExcerpt{Text: e.Text, ObservationId: e.ObservationID, IsDraft: e.IsDraft, BlockId: e.BlockID}
}

func excerptsToProto(es []overview.Excerpt) []*tcv1.OverviewExcerpt {
	out := make([]*tcv1.OverviewExcerpt, 0, len(es))
	for _, e := range es {
		out = append(out, excerptToProto(e))
	}
	return out
}

func overviewToProto(o *overview.Overview, rendered string, elapsed time.Duration) *tcv1.GetOverviewResponse {
	out := &tcv1.GetOverviewResponse{
		CaptureCount:       int32(o.Statistics.CaptureCount),
		Rendered:           rendered,
		ServerMilliseconds: float64(elapsed.Nanoseconds()) / 1e6,
	}
	for _, app := range o.Statistics.Apps {
		out.Apps = append(out.Apps, &tcv1.OverviewAppShare{AppName: app.AppName, Seconds: app.Seconds})
	}
	for i := range o.Segments {
		segment := &o.Segments[i]
		ps := &tcv1.OverviewSegment{
			ObservationIds:  append([]string{}, segment.ObservationIDs...),
			GroupedByWindow: segment.GroupedByWindow,
			ContextCount:    int32(segment.ContextCount),
			Excerpts:        excerptsToProto(segment.Excerpts),
		}
		for _, c := range segment.Contexts {
			ps.Contexts = append(ps.Contexts, &tcv1.OverviewContext{AppName: c.AppName, WindowTitle: c.WindowTitle})
		}
		for _, w := range segment.Windows {
			ps.Windows = append(ps.Windows, &tcv1.OverviewWindow{
				AppName: w.AppName, WindowTitle: w.WindowTitle, ObservationIds: append([]string{}, w.ObservationIDs...), Excerpts: excerptsToProto(w.Excerpts),
			})
		}
		for _, b := range segment.BackgroundWindows {
			pb := &tcv1.OverviewBackgroundWindow{ObservationId: b.ObservationID, AppName: b.AppName, WindowTitle: b.WindowTitle}
			if b.Excerpt != nil {
				pb.Excerpt = excerptToProto(*b.Excerpt)
			}
			ps.BackgroundWindows = append(ps.BackgroundWindows, pb)
		}
		out.Segments = append(out.Segments, ps)
	}
	return out
}

// MARK: 摆放与授权

func (s *service) PlaceActivity(ctx context.Context, req *connect.Request[tcv1.PlaceActivityRequest]) (*connect.Response[tcv1.PlaceActivityResponse], error) {
	if err := requireOwner(ctx); err != nil {
		return nil, err
	}
	m := req.Msg
	start, err := requireTime(m.GetStartTime(), "start_time")
	if err != nil {
		return nil, err
	}
	end, err := requireTime(m.GetEndTime(), "end_time")
	if err != nil {
		return nil, err
	}
	level, err := levelFromProto(m.GetLevel())
	if err != nil {
		return nil, err
	}
	if m.GetRule() == "" {
		return nil, invalid("rule is required")
	}
	write := store.ActivityWrite{
		Day: m.GetDay(), Start: start, End: end, Title: m.GetTitle(), Summary: m.GetSummary(), Category: m.GetCategory(),
		Apps: append([]string{}, m.GetApps()...), Confidence: m.Confidence,
		Privacy: store.FixedPrivacy(domain.PrivacyVerdict{Level: level, Basis: domain.BasisRule(m.GetRule())}),
	}
	outcome, err := s.host.Store.UpsertActivity(ctx, write, nil, domain.AuthorSystem(m.GetRule()), time.Now())
	if err != nil {
		return nil, fail(err)
	}
	return connect.NewResponse(&tcv1.PlaceActivityResponse{Id: outcome.ID}), nil
}

func (s *service) PlaceMemory(ctx context.Context, req *connect.Request[tcv1.PlaceMemoryRequest]) (*connect.Response[tcv1.PlaceMemoryResponse], error) {
	if err := requireOwner(ctx); err != nil {
		return nil, err
	}
	m := req.Msg
	level, err := levelFromProto(m.GetLevel())
	if err != nil {
		return nil, err
	}
	if m.GetRule() == "" {
		return nil, invalid("rule is required")
	}
	write := store.MemoryWrite{
		Category: m.GetCategory(), Section: m.Section, Text: m.GetText(),
		Privacy: store.FixedPrivacy(domain.PrivacyVerdict{Level: level, Basis: domain.BasisRule(m.GetRule())}),
	}
	created, err := s.host.Store.CreateMemory(ctx, write, nil, domain.AuthorImporter(), time.Now())
	if err != nil {
		return nil, fail(err)
	}
	return connect.NewResponse(&tcv1.PlaceMemoryResponse{Id: created.ID}), nil
}

func (s *service) AuthorizeCloudEngine(
	ctx context.Context, req *connect.Request[tcv1.AuthorizeCloudEngineRequest],
) (*connect.Response[tcv1.AuthorizeCloudEngineResponse], error) {
	if err := requireOwner(ctx); err != nil {
		return nil, err
	}
	if req.Msg.GetName() == "" {
		return nil, invalid("name is required")
	}
	if err := s.host.Store.AuthorizeCloudEngine(ctx, req.Msg.GetName(), false, time.Now()); err != nil {
		return nil, fail(err)
	}
	return connect.NewResponse(&tcv1.AuthorizeCloudEngineResponse{}), nil
}

func (s *service) SyncAssistantDefaultGrants(
	ctx context.Context, _ *connect.Request[tcv1.SyncAssistantDefaultGrantsRequest],
) (*connect.Response[tcv1.SyncAssistantDefaultGrantsResponse], error) {
	if err := requireOwner(ctx); err != nil {
		return nil, err
	}
	if err := s.host.Store.SyncAssistantGrants(ctx, domain.DefaultAssistantAccess(), time.Now()); err != nil {
		return nil, fail(err)
	}
	return connect.NewResponse(&tcv1.SyncAssistantDefaultGrantsResponse{}), nil
}

// MARK: 计数、字节、资源

func (s *service) WaitIngestIdle(ctx context.Context, _ *connect.Request[tcv1.WaitIngestIdleRequest]) (*connect.Response[tcv1.WaitIngestIdleResponse], error) {
	if err := requireOwner(ctx); err != nil {
		return nil, err
	}
	if err := s.counting.waitIdle(ctx); err != nil {
		return nil, fail(err)
	}
	return connect.NewResponse(&tcv1.WaitIngestIdleResponse{}), nil
}

func (s *service) GetIngestStatistics(
	ctx context.Context, _ *connect.Request[tcv1.GetIngestStatisticsRequest],
) (*connect.Response[tcv1.GetIngestStatisticsResponse], error) {
	if err := requireOwner(ctx); err != nil {
		return nil, err
	}
	n := s.counting.snapshot()
	return connect.NewResponse(&tcv1.GetIngestStatisticsResponse{
		Batches: int32(n.batches), Observations: int32(n.observations), NewBlocks: int32(n.newBlocks),
		Duplicates: int32(n.duplicates), Tombstoned: int32(n.tombstoned),
		DeferredCompleted: int32(n.deferredCompleted), DeferredGone: int32(n.deferredGone),
	}), nil
}

func (s *service) GetStoreStatistics(
	ctx context.Context, _ *connect.Request[tcv1.GetStoreStatisticsRequest],
) (*connect.Response[tcv1.GetStoreStatisticsResponse], error) {
	if err := requireOwner(ctx); err != nil {
		return nil, err
	}
	stats, err := s.host.Store.Statistics(ctx)
	if err != nil {
		return nil, fail(err)
	}
	images, err := s.host.Store.ImageStatistics(ctx)
	if err != nil {
		return nil, fail(err)
	}
	return connect.NewResponse(&tcv1.GetStoreStatisticsResponse{
		Blocks: int32(stats.Blocks), BlockBytes: stats.BlockBytes, AxBlockBytes: stats.AXBlockBytes, IndexBytes: stats.IndexBytes,
		ImageBytes: images.ImageBytes, UnclassifiedBlocks: int32(stats.UnclassifiedBlocks),
	}), nil
}

func (s *service) GetDataDirectoryBytes(
	ctx context.Context, _ *connect.Request[tcv1.GetDataDirectoryBytesRequest],
) (*connect.Response[tcv1.GetDataDirectoryBytesResponse], error) {
	if err := requireOwner(ctx); err != nil {
		return nil, err
	}
	var total int64
	err := filepath.WalkDir(s.dataDir, func(_ string, d fs.DirEntry, err error) error {
		if err != nil {
			// 遍历途中消失的文件（WAL 检查点、暂存图像）不算错误。
			if errors.Is(err, fs.ErrNotExist) {
				return nil
			}
			return err
		}
		if !d.Type().IsRegular() {
			return nil
		}
		info, err := d.Info()
		if err != nil {
			if errors.Is(err, fs.ErrNotExist) {
				return nil
			}
			return err
		}
		total += info.Size()
		return nil
	})
	if err != nil {
		return nil, connect.NewError(connect.CodeInternal, errors.New("cannot walk the data directory"))
	}
	return connect.NewResponse(&tcv1.GetDataDirectoryBytesResponse{Bytes: total}), nil
}

func cpuSeconds(who int) (float64, error) {
	var usage syscall.Rusage
	if err := syscall.Getrusage(who, &usage); err != nil {
		return 0, err
	}
	return time.Duration(usage.Utime.Nano() + usage.Stime.Nano()).Seconds(), nil
}

func (s *service) GetResourceUsage(
	ctx context.Context, _ *connect.Request[tcv1.GetResourceUsageRequest],
) (*connect.Response[tcv1.GetResourceUsageResponse], error) {
	if err := requireOwner(ctx); err != nil {
		return nil, err
	}
	self, err := cpuSeconds(syscall.RUSAGE_SELF)
	if err != nil {
		return nil, connect.NewError(connect.CodeInternal, errors.New("getrusage failed"))
	}
	children, err := cpuSeconds(syscall.RUSAGE_CHILDREN)
	if err != nil {
		return nil, connect.NewError(connect.CodeInternal, errors.New("getrusage failed"))
	}
	return connect.NewResponse(&tcv1.GetResourceUsageResponse{CpuSeconds: self, ChildCpuSeconds: children}), nil
}

func (s *service) GetClassificationStatistics(
	ctx context.Context, _ *connect.Request[tcv1.GetClassificationStatisticsRequest],
) (*connect.Response[tcv1.GetClassificationStatisticsResponse], error) {
	if err := requireOwner(ctx); err != nil {
		return nil, err
	}
	groups, err := s.host.Store.PrivacyClassificationStats(ctx, time.Unix(0, 0))
	if err != nil {
		return nil, fail(err)
	}
	out := &tcv1.GetClassificationStatisticsResponse{}
	for _, g := range groups {
		out.Groups = append(out.Groups, &tcv1.ClassificationGroup{
			Trigger: g.Trigger, Events: int32(g.Events), Failed: int32(g.Failed), Partial: int32(g.Partial),
			InputTokens: int64(g.InputTokens), CachedInputTokens: int64(g.CachedInputTokens), OutputTokens: int64(g.OutputTokens),
		})
	}
	return connect.NewResponse(out), nil
}

// MARK: 记忆生成与分类（memorygen 合入之前没有实现）

func (s *service) GetGenerationDefaults(
	ctx context.Context, _ *connect.Request[tcv1.GetGenerationDefaultsRequest],
) (*connect.Response[tcv1.GetGenerationDefaultsResponse], error) {
	if err := requireOwner(ctx); err != nil {
		return nil, err
	}
	return nil, connect.NewError(connect.CodeUnimplemented, errMemoryGenerationMissing)
}

func (s *service) PlanGeneration(ctx context.Context, _ *connect.Request[tcv1.PlanGenerationRequest]) (*connect.Response[tcv1.PlanGenerationResponse], error) {
	if err := requireOwner(ctx); err != nil {
		return nil, err
	}
	return nil, connect.NewError(connect.CodeUnimplemented, errMemoryGenerationMissing)
}

func (s *service) RunGeneration(ctx context.Context, _ *connect.Request[tcv1.RunGenerationRequest]) (*connect.Response[tcv1.RunGenerationResponse], error) {
	if err := requireOwner(ctx); err != nil {
		return nil, err
	}
	return nil, connect.NewError(connect.CodeUnimplemented, errMemoryGenerationMissing)
}

func (s *service) GetToolCallTranscript(
	ctx context.Context, _ *connect.Request[tcv1.GetToolCallTranscriptRequest],
) (*connect.Response[tcv1.GetToolCallTranscriptResponse], error) {
	if err := requireOwner(ctx); err != nil {
		return nil, err
	}
	return nil, connect.NewError(connect.CodeUnimplemented, errMemoryGenerationMissing)
}

func (s *service) DrainClassificationQueue(
	ctx context.Context, _ *connect.Request[tcv1.DrainClassificationQueueRequest],
) (*connect.Response[tcv1.DrainClassificationQueueResponse], error) {
	if err := requireOwner(ctx); err != nil {
		return nil, err
	}
	return nil, connect.NewError(connect.CodeUnimplemented, errClassificationDrainMissing)
}
