package query

import (
	"context"
	"encoding/base64"
	"strconv"
	"strings"
	"time"

	"connectrpc.com/connect"

	amaiv1 "github.com/Penrose0v0/Amai/src/hub/gen/amai/v1"
	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// statusService 取代 AppModel 每 2 秒的轮询：运行状态（GetStatus）与变更（ListChanges / WatchChanges）。
type statusService struct{ *server }

// fallbackGenerationCursor 是没有模型时的占位时间线的进度（Swift 的 MemoryGenerationScheduler.fallbackIncrementalCursor）。
// 界面的"已经整理到"取两者中较晚的一个（AppModel.recordingStatus）。
const fallbackGenerationCursor = "memory-generation.fallback.incremental"

// classificationMaxAttempts 与 privacy.DefaultRetryPolicy 的 MaxAttempts 相同：失败满这么多次的上下文算作"长间隔重试"。
const classificationMaxAttempts = 4

func (s statusService) GetStatus(
	ctx context.Context, _ *connect.Request[amaiv1.GetStatusRequest],
) (*connect.Response[amaiv1.GetStatusResponse], error) {
	if err := s.owner(ctx); err != nil {
		return nil, err
	}
	now := s.now()
	out := &amaiv1.GetStatusResponse{HostTime: ts(now)}

	snap, err := s.store.Settings(ctx)
	if err != nil {
		return nil, s.fail("GetStatus", err)
	}
	out.SettingsVersion = snap.Version

	generation := &amaiv1.MemoryGenerationStatus{Enabled: snap.Settings.MemoryGenerationEnabled}
	if s.running != nil {
		generation.Running = s.running()
	}
	var processed *time.Time
	for _, name := range []string{store.MemoryGenerationCursor, fallbackGenerationCursor} {
		position, err := s.store.Cursor(ctx, name)
		if err != nil {
			return nil, s.fail("GetStatus", err)
		}
		if position != nil && (processed == nil || position.After(*processed)) {
			processed = position
		}
	}
	generation.ProcessedUntil = tsPtr(processed)
	pending, err := s.store.PendingRegenerations(ctx)
	if err != nil {
		return nil, s.fail("GetStatus", err)
	}
	generation.PendingRegenerations = int32(len(pending))
	runs, err := s.store.RecentAgentRuns(ctx, domain.Owner(), 1)
	if err != nil {
		return nil, s.fail("GetStatus", err)
	}
	if len(runs) > 0 {
		run := runs[0]
		generation.LastRunStatus = string(run.Status)
		generation.LastRunFinishTime = tsPtr(run.FinishedAt)
		if run.Status != store.RunCompleted && run.Status != store.RunRunning {
			// 只给结论的类别，不给错误的文字（可能带模型的输出）。
			generation.LastErrorCategory = string(run.Status)
		}
	}
	if s.report != nil {
		if report, ok := s.report(ctx); ok {
			generation.EngineReadiness = report.Readiness
			generation.AgentRuns, generation.FallbackRuns = int32(report.AgentRuns), int32(report.FallbackRuns)
			generation.ConsecutiveFailures = int32(report.ConsecutiveFailures)
			generation.LastRunTime = tsPtr(report.LastRunAt)
		}
	}
	out.MemoryGeneration = generation

	classification, err := s.store.PrivacyClassificationStatus(ctx, now, classificationMaxAttempts)
	if err != nil {
		return nil, s.fail("GetStatus", err)
	}
	out.PrivacyClassification = &amaiv1.PrivacyClassificationStatus{
		PendingContexts: int32(classification.PendingContexts), PendingBlocks: int32(classification.PendingBlocks),
		PendingFields: int32(classification.PendingFields), BackingOff: int32(classification.BackingOff),
		Parked: int32(classification.Parked), ClassifiedBlocks: int32(classification.ClassifiedBlocks),
	}

	devices, err := s.store.Devices(ctx)
	if err != nil {
		return nil, s.fail("GetStatus", err)
	}
	behind, err := s.store.DevicesBehindTombstones(ctx)
	if err != nil {
		return nil, s.fail("GetStatus", err)
	}
	gaps, err := s.store.Gaps(ctx)
	if err != nil {
		return nil, s.fail("GetStatus", err)
	}
	gapCount := map[string]int32{}
	for _, g := range gaps {
		gapCount[g.DeviceID]++
	}
	behindSet := map[string]bool{}
	for _, id := range behind {
		behindSet[id] = true
	}
	for _, d := range devices {
		out.Devices = append(out.Devices, &amaiv1.DeviceSyncStatus{
			DeviceId: d.ID, Name: d.Name, Platform: d.Platform, Roles: append([]string(nil), d.Roles...),
			LastSeenTime: tsPtr(d.LastSeenAt), Revoked: d.RevokedAt != nil, TombstoneAcked: d.TombstoneAcked,
			BehindTombstones: behindSet[d.ID], Gaps: gapCount[d.ID],
		})
	}
	tombstones, err := s.store.Tombstones(ctx, 0)
	if err != nil {
		return nil, s.fail("GetStatus", err)
	}
	for _, t := range tombstones {
		out.LatestTombstoneSeq = max(out.LatestTombstoneSeq, t.Seq)
	}
	_, recognitions, err := s.store.DeferredRecognitionCounts(ctx)
	if err != nil {
		return nil, s.fail("GetStatus", err)
	}
	out.DeferredRecognitions = int32(recognitions)

	seq, err := s.store.ChangeSeq(ctx)
	if err != nil {
		return nil, s.fail("GetStatus", err)
	}
	out.ChangeCursor = encodeCursor(seq)
	return connectResponse(out), nil
}

// MARK: 变更

// 变更游标是不透明的：base64url("c<序号>")。
const cursorPrefix = "c"

func encodeCursor(seq int64) string {
	return base64.RawURLEncoding.EncodeToString([]byte(cursorPrefix + strconv.FormatInt(seq, 10)))
}

// decodeCursor：空游标表示"从当前位置开始"（ok 为 false）。
func decodeCursor(cursor string) (seq int64, ok bool, err error) {
	if cursor == "" {
		return 0, false, nil
	}
	raw, err := base64.RawURLEncoding.DecodeString(cursor)
	if err != nil {
		return 0, false, invalid("cursor is malformed")
	}
	value, found := strings.CutPrefix(string(raw), cursorPrefix)
	if !found {
		return 0, false, invalid("cursor is malformed")
	}
	seq, err = strconv.ParseInt(value, 10, 64)
	if err != nil || seq < 0 {
		return 0, false, invalid("cursor is malformed")
	}
	return seq, true, nil
}

// changeKinds 把存储层的种类映射成契约的枚举。认不出的种类不发给 Client（只会出现在更新的 Host 写下的库里）。
var changeKinds = map[string]amaiv1.ChangeKind{
	store.ChangeObservation:        amaiv1.ChangeKind_CHANGE_KIND_OBSERVATION,
	store.ChangeObservationPrivacy: amaiv1.ChangeKind_CHANGE_KIND_OBSERVATION_PRIVACY,
	store.ChangeActivity:           amaiv1.ChangeKind_CHANGE_KIND_ACTIVITY,
	store.ChangeMemory:             amaiv1.ChangeKind_CHANGE_KIND_MEMORY,
	store.ChangeNote:               amaiv1.ChangeKind_CHANGE_KIND_NOTE,
	store.ChangePerson:             amaiv1.ChangeKind_CHANGE_KIND_PERSON,
	store.ChangePersonLink:         amaiv1.ChangeKind_CHANGE_KIND_PERSON_LINK,
	store.ChangePersonMerge:        amaiv1.ChangeKind_CHANGE_KIND_PERSON_MERGE,
	store.ChangeGrant:              amaiv1.ChangeKind_CHANGE_KIND_GRANT,
	store.ChangeSettings:           amaiv1.ChangeKind_CHANGE_KIND_SETTINGS,
	store.ChangeDevice:             amaiv1.ChangeKind_CHANGE_KIND_DEVICE,
	store.ChangeTombstone:          amaiv1.ChangeKind_CHANGE_KIND_TOMBSTONE,
	store.ChangeGap:                amaiv1.ChangeKind_CHANGE_KIND_GAP,
	store.ChangeEvidence:           amaiv1.ChangeKind_CHANGE_KIND_EVIDENCE,
}

func changesToProto(changes []store.Change) []*amaiv1.Change {
	out := make([]*amaiv1.Change, 0, len(changes))
	for _, c := range changes {
		kind, ok := changeKinds[c.Kind]
		if !ok {
			continue
		}
		out = append(out, &amaiv1.Change{Seq: c.Seq, Kind: kind, Id: c.EntityID, Deleted: c.Deleted})
	}
	return out
}

// changesAfter 读游标之后的变更；空游标从当前位置开始（返回空列表）。
func (s *server) changesAfter(ctx context.Context, cursor string, limit int) (store.ChangePage, error) {
	seq, ok, err := decodeCursor(cursor)
	if err != nil {
		return store.ChangePage{}, err
	}
	if !ok {
		current, err := s.store.ChangeSeq(ctx)
		if err != nil {
			return store.ChangePage{}, err
		}
		return store.ChangePage{Next: current}, nil
	}
	return s.store.ChangesSince(ctx, seq, limit)
}

func (s statusService) ListChanges(
	ctx context.Context, req *connect.Request[amaiv1.ListChangesRequest],
) (*connect.Response[amaiv1.ListChangesResponse], error) {
	if err := s.owner(ctx); err != nil {
		return nil, err
	}
	limit, err := pageSize(req.Msg.GetLimit(), 500, 5000)
	if err != nil {
		return nil, err
	}
	pageOut, err := s.changesAfter(ctx, req.Msg.GetCursor(), limit)
	if err != nil {
		return nil, s.fail("ListChanges", err)
	}
	return connectResponse(&amaiv1.ListChangesResponse{
		Changes: changesToProto(pageOut.Changes), NextCursor: encodeCursor(pageOut.Next),
		HasMore: pageOut.HasMore, ResetRequired: pageOut.ResetRequired,
	}), nil
}

// watchBatch 是 WatchChanges 每条消息至多带的变更数。
const watchBatch = 1000

// WatchChanges 先发一条游标之后已有的变更，之后按间隔检查变更序号，有新的变更就发。
// 检查只读一个整数（change_state.seq），代价很小；不依赖进程内的通知，所以摄入、记忆生成或另一个进程的写入都能看到。
// 流只是加速通道：断开后 Client 用最后的游标调用 ListChanges 补齐。
func (s statusService) WatchChanges(
	ctx context.Context, req *connect.Request[amaiv1.WatchChangesRequest], stream *connect.ServerStream[amaiv1.WatchChangesResponse],
) error {
	if err := s.owner(ctx); err != nil {
		return err
	}
	cursor := req.Msg.GetCursor()
	if _, _, err := decodeCursor(cursor); err != nil {
		return err
	}
	ticker := time.NewTicker(s.interval)
	defer ticker.Stop()
	first := true
	for {
		pageOut, err := s.changesAfter(ctx, cursor, watchBatch)
		if err != nil {
			if ctx.Err() != nil {
				return nil
			}
			return s.fail("WatchChanges", err)
		}
		next := encodeCursor(pageOut.Next)
		if first || len(pageOut.Changes) > 0 || pageOut.ResetRequired {
			if err := stream.Send(&amaiv1.WatchChangesResponse{
				Changes: changesToProto(pageOut.Changes), NextCursor: next, ResetRequired: pageOut.ResetRequired,
			}); err != nil {
				if ctx.Err() != nil {
					return nil
				}
				return err
			}
			first = false
		}
		cursor = next
		if pageOut.HasMore {
			continue
		}
		select {
		case <-ctx.Done():
			// 客户端取消（或连接断开）是正常结束。
			return nil
		case <-ticker.C:
		}
	}
}
