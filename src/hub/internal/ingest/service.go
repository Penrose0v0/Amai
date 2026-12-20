// Package ingest 实现摄入服务（amai.v1.IngestService）：把 Client 上报的已封装批次、事后识别的补写与缺口声明
// 校验、复检并写入存储，逐条给出结论（ADR-0021）。
//
// 语义：
//   - 至少一次投递，任何记录可以重发任意次；判重在存储层（批次标识）。
//   - 允许乱序；连续确认水位只因"已有结论"前进：已保存、重复、因墓碑丢弃、永久拒绝、缺口声明。
//     稍后重试的记录没有结论，水位不越过它。
//   - 带图像的批次：图像没到齐就不写（稍后重试并列出缺的图像）；文字与图像都落定之后才算有结论。
//   - 设备身份只来自连接的认证（auth.CallerFrom）；消息体里没有、也不接受任何身份声明。
//
// 这一层不调用任何模型，也不记录任何内容：日志与计数里只有类别、标识与数量。
package ingest

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"sort"
	"sync"
	"sync/atomic"
	"time"

	"connectrpc.com/connect"
	"google.golang.org/protobuf/types/known/timestamppb"

	amaiv1 "github.com/Penrose0v0/Amai/src/hub/gen/amai/v1"
	"github.com/Penrose0v0/Amai/src/hub/gen/amai/v1/amaiv1connect"
	"github.com/Penrose0v0/Amai/src/hub/internal/auth"
	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
	"github.com/Penrose0v0/Amai/src/hub/internal/textrules"
)

const (
	// DefaultClockSkewThreshold：设备时间与 Host 接收时间相差超过它时计数并记一条日志。时间本身不改写：
	// 离线缓冲后补传的批次本来就"晚"，所以只看设备时间领先 Host 的情形与落后超过 DefaultStaleThreshold 的情形。
	DefaultClockSkewThreshold = 5 * time.Minute
	// DefaultStaleThreshold：批次时间比接收时间早这么久以上时计入"陈旧"（长时间离线后的补传，或设备时钟错误）。
	DefaultStaleThreshold = 30 * 24 * time.Hour

	// maxTombstonesPerResponse：一次响应里下发的墓碑个数上限；设备确认之后下一次再给后面的。
	maxTombstonesPerResponse = 256
	// maxReceivedAboveAck：GetStreamState 里列出的水位之上的序号个数上限。
	maxReceivedAboveAck = 10000

	retryMissingBlobs  = 0
	retryAwaitingBatch = 5
	retryUnavailable   = 5
	retryHostUpgrade   = 3600
)

// Store 是摄入服务用到的存储接口（*store.Store 满足它）。测试用它注入故障。
type Store interface {
	Write(ctx context.Context, batch store.SealedBatch) (store.WriteOutcome, error)
	CompleteDeferredRecognition(ctx context.Context, results []store.DeferredTextWrite, ref store.StreamRef, now time.Time) (store.DeferredCompletionOutcome, error)
	ConcludeRecord(ctx context.Context, ref store.StreamRef, now time.Time) (int64, error)
	DeclareGap(ctx context.Context, g store.GapDeclaration, now time.Time) (int64, error)
	StreamState(ctx context.Context, streamID string) (*store.StreamState, error)
	Tombstones(ctx context.Context, afterSeq int64) ([]store.Tombstone, error)
	LatestTombstoneSeq(ctx context.Context) (int64, error)
	AcknowledgeTombstones(ctx context.Context, deviceID string, seq int64, now time.Time) error
	Devices(ctx context.Context) ([]store.Device, error)
	ObservationIngestStates(ctx context.Context, ids []string) (map[string]store.ObservationIngestState, error)
	IsErased(ctx context.Context, t time.Time) (bool, error)
	HasStagedImage(sha256Hex, contentType string) bool
	AttachImage(ctx context.Context, observationID string, ref store.ImageRef) (store.ImageAttachOutcome, error)
	AttachImageKeepingUpload(ctx context.Context, observationID string, ref store.ImageRef) (store.ImageAttachOutcome, error)
	MarkImageWithheld(ctx context.Context, observationID string, reason store.ImageWithheldReason) (bool, error)
	DiscardStagedImage(sha256Hex, contentType string) error
}

// Options 是摄入服务的选项。零值可用。
type Options struct {
	// Now 是可注入的时钟；为 nil 时用 time.Now。
	Now func() time.Time
	// Logger 为 nil 时用 slog.Default()。
	Logger *slog.Logger
	// MinRedactionVersion：接受的最低脱敏规则版本；为 0 时取 Host 自己的版本（textrules.RedactionVersion）。
	MinRedactionVersion int
	// ConfigVersion 返回 Host 侧配置的版本号；为 nil 时恒为 0（还没有配置下发）。
	ConfigVersion func() int64
	// ClockSkewThreshold、StaleThreshold：见 DefaultClockSkewThreshold、DefaultStaleThreshold。
	ClockSkewThreshold time.Duration
	StaleThreshold     time.Duration
}

// Service 实现 amaiv1connect.IngestServiceHandler。并发安全。
type Service struct {
	store         Store
	now           func() time.Time
	log           *slog.Logger
	minRedaction  int
	hostL4Rules   int
	configVersion func() int64
	skew, stale   time.Duration

	locks    streamLocks
	counters counters
}

var _ amaiv1connect.IngestServiceHandler = (*Service)(nil)

// New 构造摄入服务。
func New(st Store, opts Options) *Service {
	s := &Service{
		store: st, now: opts.Now, log: opts.Logger,
		minRedaction: opts.MinRedactionVersion, configVersion: opts.ConfigVersion,
		skew: opts.ClockSkewThreshold, stale: opts.StaleThreshold,
	}
	if s.now == nil {
		s.now = time.Now
	}
	if s.log == nil {
		s.log = slog.Default()
	}
	if s.minRedaction <= 0 {
		s.minRedaction = textrules.RedactionVersion
	}
	if s.configVersion == nil {
		s.configVersion = func() int64 { return 0 }
	}
	if s.skew <= 0 {
		s.skew = DefaultClockSkewThreshold
	}
	if s.stale <= 0 {
		s.stale = DefaultStaleThreshold
	}
	s.hostL4Rules, _ = l4RulesNumber(textrules.L4RulesVersion)
	s.locks.held = map[string]*streamLock{}
	return s
}

// MinRedactionVersion 返回接受的最低脱敏规则版本（Hello 的响应用）。
func (s *Service) MinRedactionVersion() int { return s.minRedaction }

// MARK: 计数

// counters 是进程内的计数器：只有类别与数量。
type counters struct {
	mu     sync.Mutex
	values map[string]*atomic.Int64
}

func (c *counters) add(name string, n int64) {
	c.mu.Lock()
	if c.values == nil {
		c.values = map[string]*atomic.Int64{}
	}
	v := c.values[name]
	if v == nil {
		v = &atomic.Int64{}
		c.values[name] = v
	}
	c.mu.Unlock()
	v.Add(n)
}

// Counters 返回计数器的快照（名称 → 数量），供诊断使用。名称是固定的类别，例如
// records.stored、records.rejected.<原因>、resealed（Host 复检补做的脱敏处数）、clock_skew。
func (s *Service) Counters() map[string]int64 {
	s.counters.mu.Lock()
	defer s.counters.mu.Unlock()
	out := make(map[string]int64, len(s.counters.values))
	for name, v := range s.counters.values {
		out[name] = v.Load()
	}
	return out
}

// MARK: 每个流串行

// streamLocks 让同一个流的请求串行处理：并发的请求不会给出乱序的确认。不同的流（不同设备）互不阻塞。
type streamLocks struct {
	mu   sync.Mutex
	held map[string]*streamLock
}

type streamLock struct {
	mu   sync.Mutex
	refs int
}

func (l *streamLocks) lock(ctx context.Context, key string) (unlock func(), err error) {
	l.mu.Lock()
	entry := l.held[key]
	if entry == nil {
		entry = &streamLock{}
		l.held[key] = entry
	}
	entry.refs++
	l.mu.Unlock()

	release := func() {
		l.mu.Lock()
		entry.refs--
		if entry.refs == 0 {
			delete(l.held, key)
		}
		l.mu.Unlock()
	}
	// 等锁的时候请求可能已经被取消：不让一个被放弃的请求继续排队占着位置。
	acquired := make(chan struct{})
	go func() {
		entry.mu.Lock()
		close(acquired)
	}()
	select {
	case <-acquired:
		return func() {
			entry.mu.Unlock()
			release()
		}, nil
	case <-ctx.Done():
		go func() {
			<-acquired
			entry.mu.Unlock()
			release()
		}()
		return nil, ctx.Err()
	}
}

// MARK: Submit

// fatal 是让整个请求失败的错误（而不是某一条记录的结论）：设备被吊销、流属于别的设备、请求被取消。
type fatal struct{ err error }

func sensorCaller(ctx context.Context) (auth.Caller, error) {
	caller, ok := auth.CallerFrom(ctx)
	if !ok {
		return auth.Caller{}, connect.NewError(connect.CodeUnauthenticated, errors.New("not authenticated"))
	}
	if !caller.Device.HasRole(auth.RoleSensor) {
		return auth.Caller{}, connect.NewError(connect.CodePermissionDenied, errors.New("the device does not have the sensor role"))
	}
	return caller, nil
}

// Submit 提交发件流里的一条或多条记录。每条记录各自得到一个结果。
func (s *Service) Submit(ctx context.Context, req *connect.Request[amaiv1.SubmitRequest]) (*connect.Response[amaiv1.SubmitResponse], error) {
	caller, err := sensorCaller(ctx)
	if err != nil {
		return nil, err
	}
	deviceID := caller.Device.ID
	msg := req.Msg
	if !streamIDPattern.MatchString(msg.GetStreamId()) {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("stream_id must be 1-128 characters of [A-Za-z0-9._:-]"))
	}
	if len(msg.GetRecords()) > MaxRecordsPerRequest {
		return nil, connect.NewError(connect.CodeInvalidArgument, fmt.Errorf("at most %d records per request", MaxRecordsPerRequest))
	}
	unlock, err := s.locks.lock(ctx, deviceID+"\x00"+msg.GetStreamId())
	if err != nil {
		return nil, connect.NewError(connect.CodeCanceled, err)
	}
	defer unlock()

	// 一个流只属于开始它的那台设备。
	state, err := s.store.StreamState(ctx, msg.GetStreamId())
	if err != nil {
		return nil, s.unavailable(ctx, err)
	}
	if state != nil && state.DeviceID != deviceID {
		return nil, connect.NewError(connect.CodePermissionDenied, errors.New("the stream belongs to another device"))
	}

	now := s.now()
	// 设备确认处理到的墓碑编号写回存储。编号超出已有的范围（设备弄错了）时不采纳，也不让整个请求失败。
	if seq := msg.GetAcknowledgedTombstoneSeq(); seq > 0 {
		if err := s.store.AcknowledgeTombstones(ctx, deviceID, seq, now); err != nil {
			if !errors.Is(err, domain.ErrInvalidWrite) {
				return nil, s.unavailable(ctx, err)
			}
			s.counters.add("tombstone_ack.out_of_range", 1)
		}
	}

	ref := store.StreamRef{DeviceID: deviceID, StreamID: msg.GetStreamId()}
	results := make([]*amaiv1.RecordResult, 0, len(msg.GetRecords()))
	for _, record := range msg.GetRecords() {
		if err := ctx.Err(); err != nil {
			return nil, connect.NewError(connect.CodeCanceled, err)
		}
		ref.Seq = record.GetSeq()
		result, stop := s.process(ctx, ref, record, now)
		if stop != nil {
			return nil, stop.err
		}
		result.Seq = record.GetSeq()
		s.count(result)
		results = append(results, result)
	}

	response := &amaiv1.SubmitResponse{Results: results, ConfigVersion: s.configVersion()}
	state, err = s.store.StreamState(ctx, msg.GetStreamId())
	if err != nil {
		return nil, s.unavailable(ctx, err)
	}
	if state != nil {
		response.ContiguousAck = state.AckedSeq
	}
	tombstones, err := s.pendingTombstones(ctx, deviceID)
	if err != nil {
		return nil, s.unavailable(ctx, err)
	}
	response.Tombstones = tombstones
	return connect.NewResponse(response), nil
}

func (s *Service) count(result *amaiv1.RecordResult) {
	switch result.GetDisposition() {
	case amaiv1.RecordResult_DISPOSITION_STORED:
		s.counters.add("records.stored", 1)
	case amaiv1.RecordResult_DISPOSITION_DUPLICATE:
		s.counters.add("records.duplicate", 1)
	case amaiv1.RecordResult_DISPOSITION_DROPPED_TOMBSTONE:
		s.counters.add("records.dropped_tombstone", 1)
	case amaiv1.RecordResult_DISPOSITION_REJECTED:
		s.counters.add("records.rejected."+result.GetReason(), 1)
	case amaiv1.RecordResult_DISPOSITION_RETRY_LATER:
		s.counters.add("records.retry_later."+result.GetReason(), 1)
	}
}

// unavailable 把存储层的故障变成可重试的传输层错误。错误的文字不回给调用方（可能带 SQL 片段），只进日志。
func (s *Service) unavailable(ctx context.Context, err error) error {
	if ctxErr := ctx.Err(); ctxErr != nil {
		return connect.NewError(connect.CodeCanceled, ctxErr)
	}
	s.log.Error("ingest: the store is unavailable", "error_kind", errorKind(err))
	return connect.NewError(connect.CodeUnavailable, errors.New("the host store is temporarily unavailable"))
}

// errorKind 给日志一个不含内容的错误类别。
func errorKind(err error) string {
	var de *domain.Error
	if errors.As(err, &de) {
		return de.Error()
	}
	return fmt.Sprintf("%T", err)
}

// pendingTombstones 返回这台设备尚未确认的墓碑（按编号，有个数上限）。
func (s *Service) pendingTombstones(ctx context.Context, deviceID string) ([]*amaiv1.Tombstone, error) {
	devices, err := s.store.Devices(ctx)
	if err != nil {
		return nil, err
	}
	var acked int64
	for _, d := range devices {
		if d.ID == deviceID {
			acked = d.TombstoneAcked
		}
	}
	pending, err := s.store.Tombstones(ctx, acked)
	if err != nil {
		return nil, err
	}
	if len(pending) > maxTombstonesPerResponse {
		pending = pending[:maxTombstonesPerResponse]
	}
	out := make([]*amaiv1.Tombstone, 0, len(pending))
	for _, t := range pending {
		out = append(out, &amaiv1.Tombstone{Seq: t.Seq, StartTime: timestamppb.New(t.Start), EndTime: timestamppb.New(t.End)})
	}
	return out, nil
}

// MARK: 逐条处理

func stored() *amaiv1.RecordResult {
	return &amaiv1.RecordResult{Disposition: amaiv1.RecordResult_DISPOSITION_STORED}
}

func duplicate() *amaiv1.RecordResult {
	return &amaiv1.RecordResult{Disposition: amaiv1.RecordResult_DISPOSITION_DUPLICATE}
}

func dropped(reason string) *amaiv1.RecordResult {
	return &amaiv1.RecordResult{Disposition: amaiv1.RecordResult_DISPOSITION_DROPPED_TOMBSTONE, Reason: reason}
}

func retryLater(reason string, seconds int32) *amaiv1.RecordResult {
	return &amaiv1.RecordResult{Disposition: amaiv1.RecordResult_DISPOSITION_RETRY_LATER, Reason: reason, RetryAfterSeconds: seconds}
}

// process 处理一条记录，返回它的结果；stop 不为 nil 时整个请求失败。
func (s *Service) process(ctx context.Context, ref store.StreamRef, record *amaiv1.StreamRecord, now time.Time) (*amaiv1.RecordResult, *fatal) {
	if ref.Seq < 1 {
		// 序号不合法的记录没有位置可以记结论；它不占用任何序号，也就不挡水位。
		return &amaiv1.RecordResult{Disposition: amaiv1.RecordResult_DISPOSITION_REJECTED, Reason: reasonSeqInvalid}, nil
	}
	switch body := record.GetBody().(type) {
	case *amaiv1.StreamRecord_Batch:
		return s.processBatch(ctx, ref, body.Batch, now)
	case *amaiv1.StreamRecord_Recognition:
		return s.processCompletion(ctx, ref, body.Recognition, now)
	case *amaiv1.StreamRecord_Gap:
		return s.processGap(ctx, ref, body.Gap, now)
	default:
		return s.rejected(ctx, ref, reasonEmptyRecord, now)
	}
}

// rejected 给一条永久拒绝的记录记下结论：它不阻塞后续记录，水位照常前进（ADR-0021 第 2 条）。
func (s *Service) rejected(ctx context.Context, ref store.StreamRef, reason string, now time.Time) (*amaiv1.RecordResult, *fatal) {
	if _, err := s.store.ConcludeRecord(ctx, ref, now); err != nil {
		return s.failed(ctx, ref, err, now)
	}
	return &amaiv1.RecordResult{Disposition: amaiv1.RecordResult_DISPOSITION_REJECTED, Reason: reason}, nil
}

// conclude 给一条暂缓确认的记录（带图像的批次、补写）记下结论，然后返回 result。
func (s *Service) conclude(ctx context.Context, ref store.StreamRef, result *amaiv1.RecordResult, now time.Time) (*amaiv1.RecordResult, *fatal) {
	if _, err := s.store.ConcludeRecord(ctx, ref, now); err != nil {
		return s.failed(ctx, ref, err, now)
	}
	return result, nil
}

// failed 把存储层返回的错误变成这条记录的结果。
//
//   - 请求被取消、设备被吊销或未登记、流属于别的设备：整个请求失败。
//   - 写入不合法（domain.ErrInvalidWrite）：永久拒绝，并记下结论。
//   - 其余（数据库忙、磁盘故障等）：稍后重试，不记结论。
func (s *Service) failed(ctx context.Context, ref store.StreamRef, err error, now time.Time) (*amaiv1.RecordResult, *fatal) {
	if ctxErr := ctx.Err(); ctxErr != nil {
		return nil, &fatal{connect.NewError(connect.CodeCanceled, ctxErr)}
	}
	var de *domain.Error
	if errors.As(err, &de) && de.Kind == domain.KindInvalidWrite {
		switch de.Reason {
		case "unknown device", "device is revoked":
			return nil, &fatal{connect.NewError(connect.CodePermissionDenied, errors.New("the device is not allowed to write"))}
		case "stream belongs to another device":
			return nil, &fatal{connect.NewError(connect.CodePermissionDenied, errors.New("the stream belongs to another device"))}
		}
		if _, concludeErr := s.store.ConcludeRecord(ctx, ref, now); concludeErr != nil {
			if ctx.Err() != nil {
				return nil, &fatal{connect.NewError(connect.CodeCanceled, ctx.Err())}
			}
			s.log.Error("ingest: could not conclude a rejected record", "device", ref.DeviceID, "error_kind", errorKind(concludeErr))
			return retryLater(reasonHostUnavailable, retryUnavailable), nil
		}
		return &amaiv1.RecordResult{Disposition: amaiv1.RecordResult_DISPOSITION_REJECTED, Reason: reasonInvalidWrite}, nil
	}
	s.log.Error("ingest: a record could not be processed", "device", ref.DeviceID, "error_kind", errorKind(err))
	return retryLater(reasonHostUnavailable, retryUnavailable), nil
}

// checkVersions 是规则版本的两条检查。
//
//   - 脱敏规则版本低于 Host 要求的最低版本：永久拒绝（Client 需要升级；重发同样的内容也不会被接受）。
//   - L4 规则版本比 Host 认识的新：稍后重试（Host 需要升级）。存储层的存量重检会按 Host 的规则放开
//     "本地检测给的 L4"，所以不能让较新的 Client 判的 L4 落到较旧的 Host 手里被放开。
//   - 没有声明 L4 规则版本：接受，存储层把这些内容按"没检测过"保存成 L4。
func (s *Service) checkVersions(redactionVersion int32, l4Version string) (retry *amaiv1.RecordResult, rejected *rejection) {
	if redactionVersion <= 0 {
		return nil, reject(reasonRedactionMissing)
	}
	if int(redactionVersion) < s.minRedaction {
		return nil, reject(reasonRedactionOld)
	}
	if l4Version != "" {
		n, ok := l4RulesNumber(l4Version)
		if !ok {
			return nil, reject(reasonL4Version)
		}
		if n > s.hostL4Rules {
			return retryLater(reasonHostUpgradeRequired, retryHostUpgrade), nil
		}
	}
	return nil, nil
}

func (s *Service) processBatch(ctx context.Context, ref store.StreamRef, msg *amaiv1.SealedBatch, now time.Time) (*amaiv1.RecordResult, *fatal) {
	if msg == nil {
		return s.rejected(ctx, ref, reasonEmptyRecord, now)
	}
	// 被跳过的批次不含内容，不受规则版本约束。
	if msg.GetSkipReason() == "" || len(msg.GetSurfaces()) > 0 {
		retry, rejected := s.checkVersions(msg.GetRedactionVersion(), msg.GetL4RulesVersion())
		if rejected != nil {
			return s.rejected(ctx, ref, rejected.reason, now)
		}
		if retry != nil {
			return retry, nil
		}
	}
	converted, rejected := convertBatch(msg, ref, now)
	if rejected != nil {
		return s.rejected(ctx, ref, rejected.reason, now)
	}
	if converted.resealed > 0 {
		// Client 的封装有缺陷：内容已用脱敏后的结果入库，这里只计数上报。
		s.counters.add("resealed", int64(converted.resealed))
		s.log.Warn("ingest: a sealed batch still contained unredacted credentials; they were redacted before storing",
			"device", ref.DeviceID, "replacements", converted.resealed)
	}
	s.noteClock(ref.DeviceID, converted.batch.Capture.WallTime, now)

	// 面的标识是否已经被别的批次或别的设备占用。
	states, err := s.store.ObservationIngestStates(ctx, converted.surfaceIDs)
	if err != nil {
		return s.failed(ctx, ref, err, now)
	}
	captureID := store.CanonicalID(converted.batch.Capture.ID)
	for _, id := range converted.surfaceIDs {
		if state, ok := states[id]; ok && (state.CaptureID != captureID || state.DeviceID != ref.DeviceID) {
			return s.rejected(ctx, ref, reasonSurfaceIDConflict, now)
		}
	}

	// 落在用户已删除的时间段里的批次不需要图像：直接让存储层丢弃。
	erased, err := s.store.IsErased(ctx, converted.batch.Capture.WallTime)
	if err != nil {
		return s.failed(ctx, ref, err, now)
	}
	if !erased {
		if missing := s.missingImages(converted.images, states); len(missing) > 0 {
			result := retryLater(reasonMissingBlobs, retryMissingBlobs)
			result.MissingBlobs = missing
			return result, nil
		}
	}

	// 带图像的批次暂缓确认：图像附上之后才算有结论。
	converted.batch.DeferAck = len(converted.images) > 0
	outcome, err := s.store.Write(ctx, converted.batch)
	if err != nil {
		var unknown *store.UnknownContentError
		if errors.As(err, &unknown) {
			result := retryLater(reasonUnknownContent, 0)
			result.UnknownContentHashes = unknown.Hashes
			return result, nil
		}
		// 两次查询之间别的流先占用了面的标识：主键冲突表现为一般的数据库错误。再看一次，能认出来就永久拒绝。
		if states, stateErr := s.store.ObservationIngestStates(ctx, converted.surfaceIDs); stateErr == nil {
			for _, id := range converted.surfaceIDs {
				if state, ok := states[id]; ok && (state.CaptureID != captureID || state.DeviceID != ref.DeviceID) {
					return s.rejected(ctx, ref, reasonSurfaceIDConflict, now)
				}
			}
		}
		return s.failed(ctx, ref, err, now)
	}

	var result *amaiv1.RecordResult
	switch outcome.Result {
	case store.Tombstoned:
		for _, image := range converted.images {
			if image.ref != nil {
				_ = s.store.DiscardStagedImage(image.ref.SHA256, image.ref.ContentType)
			}
		}
		result = dropped("")
	case store.Duplicate:
		result = duplicate()
	default:
		result = stored()
		if outcome.Late {
			s.counters.add("late_batches", 1)
		}
	}
	if !converted.batch.DeferAck {
		return result, nil
	}
	if outcome.Result != store.Tombstoned {
		// 重发的批次（Duplicate）：只给确实属于这个批次、这台设备、图像还没有结论的面附图。
		// 已有结论的面不再碰：存储层对"已有结论"的附图请求会把暂存里的那份上传删掉，
		// 而同一张上传可能正等着被这个批次里的另一个面引用。
		attachable := func(id string) bool {
			if outcome.Result == store.Written {
				return true
			}
			state, ok := states[id]
			return ok && state.CaptureID == captureID && state.DeviceID == ref.DeviceID && state.ImageState == "none"
		}
		if retry, stop := s.attachImages(ctx, ref, converted.images, attachable, now); retry != nil || stop != nil {
			return retry, stop
		}
	}
	return s.conclude(ctx, ref, result, now)
}

// missingImages 返回批次引用了、但 Host 上没有的图像（内容哈希，不重复）。
// 已经有结论的面（重发的批次，图像上一次已经附上或已标为未保存）不再需要它的图像。
func (s *Service) missingImages(images []surfaceImage, states map[string]store.ObservationIngestState) []string {
	var missing []string
	seen := map[string]bool{}
	for _, image := range images {
		if image.ref == nil || seen[image.ref.SHA256] {
			continue
		}
		if state, ok := states[image.surfaceID]; ok && state.ImageState != "none" {
			continue
		}
		if !s.store.HasStagedImage(image.ref.SHA256, image.ref.ContentType) {
			seen[image.ref.SHA256] = true
			missing = append(missing, image.ref.SHA256)
		}
	}
	return missing
}

// attachImages 给已经写入的面附上图像，或记下"设备没有保存图像"的原因。
// 有图像在这期间不见了（被别的引用用掉、被清扫）时返回稍后重试并列出它们：记录还没有结论，设备重新上传后重发。
func (s *Service) attachImages(
	ctx context.Context, ref store.StreamRef, images []surfaceImage, attachable func(id string) bool, now time.Time,
) (*amaiv1.RecordResult, *fatal) {
	var missing []string
	// 同一个图像文件被这一批的几个面引用时，暂存的上传留到最后一个引用才用掉（之前的复制一份）。
	lastUse := map[string]int{}
	for i, image := range images {
		if image.ref != nil && attachable(image.surfaceID) {
			lastUse[image.ref.SHA256] = i
		}
	}
	for i, image := range images {
		if !attachable(image.surfaceID) {
			continue
		}
		if image.ref == nil {
			reason := store.ImageWithheldReason(image.withheld)
			if !reason.Valid() {
				// 这个版本不认识的原因：不写进库里（那一列只收枚举值），计数。
				s.counters.add("images.withheld_reason_unknown", 1)
				continue
			}
			if _, err := s.store.MarkImageWithheld(ctx, image.surfaceID, reason); err != nil {
				return s.failed(ctx, ref, err, now)
			}
			continue
		}
		attach := s.store.AttachImage
		if lastUse[image.ref.SHA256] != i {
			attach = s.store.AttachImageKeepingUpload
		}
		outcome, err := attach(ctx, image.surfaceID, *image.ref)
		if err != nil {
			if errors.Is(err, domain.ErrInvalidWrite) && ctx.Err() == nil {
				// 声明与上传的文件对不上（尺寸、字节数、格式）：这张图像不保存，文字照常保留。重发也不会成功，所以不重试。
				s.counters.add("images.rejected", 1)
				_ = s.store.DiscardStagedImage(image.ref.SHA256, image.ref.ContentType)
				continue
			}
			return s.failed(ctx, ref, err, now)
		}
		switch outcome.Result {
		case store.ImageStored:
			s.counters.add("images.stored", 1)
		case store.ImageReused:
			s.counters.add("images.reused", 1)
		case store.ImageNotUploaded:
			missing = append(missing, image.ref.SHA256)
		}
	}
	if len(missing) > 0 {
		sort.Strings(missing)
		result := retryLater(reasonMissingBlobs, retryMissingBlobs)
		for i, sha := range missing {
			if i == 0 || missing[i-1] != sha {
				result.MissingBlobs = append(result.MissingBlobs, sha)
			}
		}
		return result, nil
	}
	return nil, nil
}

// noteClock 记下设备时间与 Host 接收时间的偏差。只计数与记日志，不改写时间：
// 墓碑按设备时间比较，与用户在界面上看到的一致（ADR-0021 的"设备时钟错误"一条）；接收时间另存在 capture.received_at。
func (s *Service) noteClock(deviceID string, deviceTime, received time.Time) {
	switch delta := deviceTime.Sub(received); {
	case delta > s.skew:
		s.counters.add("clock_skew.ahead", 1)
		s.log.Warn("ingest: a batch is timestamped ahead of the host clock", "device", deviceID, "ahead_seconds", int64(delta.Seconds()))
	case -delta > s.stale:
		s.counters.add("clock_skew.stale", 1)
	}
}

func (s *Service) processCompletion(ctx context.Context, ref store.StreamRef, msg *amaiv1.RecognitionCompletion, now time.Time) (*amaiv1.RecordResult, *fatal) {
	if msg == nil {
		return s.rejected(ctx, ref, reasonEmptyRecord, now)
	}
	// 补写的规则版本（契约：l4_rules_version = 4、redaction_version = 5）。
	// 没有声明 L4 规则版本的补写按"没有做过 L4 判定"处理：补上的内容按 L4 保存（与批次相同的 fail-closed 规则）。
	// 声明了脱敏版本时与批次同样检查；只声明了 L4 版本时只检查它是否比 Host 认识的新。
	if msg.GetRedactionVersion() != 0 {
		retry, rejected := s.checkVersions(msg.GetRedactionVersion(), msg.GetL4RulesVersion())
		if rejected != nil {
			return s.rejected(ctx, ref, rejected.reason, now)
		}
		if retry != nil {
			return retry, nil
		}
	} else if v := msg.GetL4RulesVersion(); v != "" {
		n, ok := l4RulesNumber(v)
		if !ok {
			return s.rejected(ctx, ref, reasonL4Version, now)
		}
		if n > s.hostL4Rules {
			return retryLater(reasonHostUpgradeRequired, retryHostUpgrade), nil
		}
	}
	write, image, resealed, rejected := convertCompletion(msg, msg.GetL4RulesVersion())
	if rejected != nil {
		return s.rejected(ctx, ref, rejected.reason, now)
	}
	if resealed > 0 {
		s.counters.add("resealed", int64(resealed))
		s.log.Warn("ingest: a recognition completion still contained unredacted credentials; they were redacted before storing",
			"device", ref.DeviceID, "replacements", resealed)
	}
	if msg.GetText().GetContentHash() != "" && len(write.Blocks) == 0 && write.OCRState == "empty" &&
		msg.GetText().GetState() == amaiv1.TextContent_STATE_FRESH {
		// 补写不支持按哈希引用：让设备内联重发。
		result := retryLater(reasonUnknownContent, 0)
		result.UnknownContentHashes = []string{msg.GetText().GetContentHash()}
		return result, nil
	}

	states, err := s.store.ObservationIngestStates(ctx, []string{write.ObservationID})
	if err != nil {
		return s.failed(ctx, ref, err, now)
	}
	state, exists := states[write.ObservationID]
	if !exists {
		// 这个面不在：要么它的批次还没到（乱序），要么已经有了结论而不在了（被用户删除、被拒绝、被声明为缺口）。
		// 同一个流里批次先于它的补写：前面的序号全部有结论时，批次不会再来了，这条补写也就没有对象。
		streamState, err := s.store.StreamState(ctx, ref.StreamID)
		if err != nil {
			return s.failed(ctx, ref, err, now)
		}
		if streamState == nil || streamState.AckedSeq < ref.Seq-1 {
			return retryLater(reasonAwaitingBatch, retryAwaitingBatch), nil
		}
		return s.conclude(ctx, ref, dropped(reasonSurfaceGone), now)
	}
	if state.DeviceID != ref.DeviceID {
		return s.rejected(ctx, ref, reasonSurfaceNotOwned, now)
	}
	erased, err := s.store.IsErased(ctx, state.WallTime)
	if err != nil {
		return s.failed(ctx, ref, err, now)
	}
	var images []surfaceImage
	if image != nil {
		images = []surfaceImage{*image}
	}
	if !erased {
		if missing := s.missingImages(images, states); len(missing) > 0 {
			result := retryLater(reasonMissingBlobs, retryMissingBlobs)
			result.MissingBlobs = missing
			return result, nil
		}
	}
	// 补写本身不带流的位置（暂缓确认）：图像附上之后再记结论。
	outcome, err := s.store.CompleteDeferredRecognition(ctx, []store.DeferredTextWrite{write}, store.StreamRef{DeviceID: ref.DeviceID}, now)
	if err != nil {
		return s.failed(ctx, ref, err, now)
	}
	result := stored()
	switch {
	case erased:
		result = dropped("")
	case outcome.Completed == 0:
		// 已经被填过（重发），或已经不在等待中。
		result = duplicate()
	}
	if erased {
		if image != nil && image.ref != nil {
			_ = s.store.DiscardStagedImage(image.ref.SHA256, image.ref.ContentType)
		}
	} else if retry, stop := s.attachImages(ctx, ref, images, func(string) bool { return state.ImageState == "none" }, now); retry != nil || stop != nil {
		return retry, stop
	}
	return s.conclude(ctx, ref, result, now)
}

func (s *Service) processGap(ctx context.Context, ref store.StreamRef, msg *amaiv1.GapNotice, now time.Time) (*amaiv1.RecordResult, *fatal) {
	if msg == nil {
		return s.rejected(ctx, ref, reasonEmptyRecord, now)
	}
	gap, rejected := convertGap(msg, ref.Seq, ref)
	if rejected != nil {
		return s.rejected(ctx, ref, rejected.reason, now)
	}
	before, err := s.store.StreamState(ctx, ref.StreamID)
	if err != nil {
		return s.failed(ctx, ref, err, now)
	}
	if _, err := s.store.DeclareGap(ctx, gap, now); err != nil {
		return s.failed(ctx, ref, err, now)
	}
	if before != nil && before.AckedSeq >= gap.LastSeq {
		return duplicate(), nil
	}
	s.counters.add("gaps.declared", 1)
	if msg.GetDroppedImages() > 0 {
		s.counters.add("gaps.dropped_images", int64(msg.GetDroppedImages()))
	}
	return stored(), nil
}

// MARK: GetStreamState

// GetStreamState 读取 Host 对某个发件流的确认状态。不存在的流、别的设备的流都返回零值（两者不可区分）。
func (s *Service) GetStreamState(ctx context.Context, req *connect.Request[amaiv1.GetStreamStateRequest]) (*connect.Response[amaiv1.GetStreamStateResponse], error) {
	caller, err := sensorCaller(ctx)
	if err != nil {
		return nil, err
	}
	if !streamIDPattern.MatchString(req.Msg.GetStreamId()) {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("stream_id must be 1-128 characters of [A-Za-z0-9._:-]"))
	}
	response := &amaiv1.GetStreamStateResponse{}
	latest, err := s.store.LatestTombstoneSeq(ctx)
	if err != nil {
		return nil, s.unavailable(ctx, err)
	}
	response.LatestTombstoneSeq = latest
	state, err := s.store.StreamState(ctx, req.Msg.GetStreamId())
	if err != nil {
		return nil, s.unavailable(ctx, err)
	}
	if state != nil && state.DeviceID == caller.Device.ID {
		response.ContiguousAck = state.AckedSeq
	list:
		for _, r := range state.ArrivedAbove {
			for seq := r.First; seq <= r.Last; seq++ {
				if len(response.ReceivedAboveAck) >= maxReceivedAboveAck {
					break list
				}
				response.ReceivedAboveAck = append(response.ReceivedAboveAck, seq)
			}
		}
	}
	return connect.NewResponse(response), nil
}
