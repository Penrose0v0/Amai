package ingest

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"sort"
	"strings"
	"sync"
	"testing"
	"time"

	"connectrpc.com/connect"

	amaiv1 "github.com/Penrose0v0/Amai/src/hub/gen/amai/v1"
	"github.com/Penrose0v0/Amai/src/hub/internal/auth"
	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	it "github.com/Penrose0v0/Amai/src/hub/internal/ingest/ingesttest"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

var ctxBg = context.Background()

// testNow：Hub 的时钟，在合成数据的一天之后（批次都在过去，墓碑不会被截断到未来）。
var testNow = it.Base.Add(24 * time.Hour)

type harness struct {
	t     *testing.T
	store *store.Store
	svc   *Service
	logs  *lockedBuffer
	// faults 不为 nil 时，摄入服务经它访问存储。
	faults *faultyStore
}

type lockedBuffer struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (b *lockedBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.Write(p)
}

func (b *lockedBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.String()
}

func newHarness(t *testing.T) *harness {
	t.Helper()
	return newHarnessWith(t, false)
}

func newHarnessWith(t *testing.T, withFaults bool) *harness {
	t.Helper()
	h := &harness{t: t, logs: &lockedBuffer{}}
	st, err := store.Open(ctxBg, t.TempDir(), store.Options{
		Logger: slog.New(slog.NewTextHandler(io.Discard, nil)),
		Now:    func() time.Time { return testNow },
	})
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	t.Cleanup(func() { _ = st.Close() })
	h.store = st
	var backing Store = st
	if withFaults {
		h.faults = &faultyStore{Store: st}
		backing = h.faults
	}
	h.svc = New(backing, Options{
		Now:    func() time.Time { return testNow },
		Logger: slog.New(slog.NewJSONHandler(h.logs, &slog.HandlerOptions{Level: slog.LevelDebug})),
	})
	return h
}

// device 登记一台设备，返回带它身份的 context（相当于经过了认证拦截器）。
func (h *harness) device(id string, roles ...string) context.Context {
	h.t.Helper()
	if len(roles) == 0 {
		roles = []string{auth.RoleSensor}
	}
	if err := h.store.RegisterDevice(ctxBg, store.Device{ID: id, Name: id, Platform: "macos", Roles: roles}, testNow); err != nil {
		h.t.Fatalf("register device: %v", err)
	}
	device := auth.Device{ID: id, Name: id, Platform: "macos", Roles: roles}
	caller := auth.Caller{Device: device}
	caller.Principal, caller.HasPrincipal = device.Principal()
	return auth.WithCaller(ctxBg, caller)
}

func (h *harness) trySubmit(ctx context.Context, stream string, ackedTombstone int64, records ...*amaiv1.StreamRecord) (*amaiv1.SubmitResponse, error) {
	response, err := h.svc.Submit(ctx, connect.NewRequest(&amaiv1.SubmitRequest{
		StreamId: stream, Records: records, AcknowledgedTombstoneSeq: ackedTombstone,
	}))
	if err != nil {
		return nil, err
	}
	return response.Msg, nil
}

func (h *harness) submit(ctx context.Context, stream string, records ...*amaiv1.StreamRecord) *amaiv1.SubmitResponse {
	h.t.Helper()
	response, err := h.trySubmit(ctx, stream, 0, records...)
	if err != nil {
		h.t.Fatalf("submit: %v", err)
	}
	if len(response.GetResults()) != len(records) {
		h.t.Fatalf("%d results for %d records", len(response.GetResults()), len(records))
	}
	for i, result := range response.GetResults() {
		if result.GetSeq() != records[i].GetSeq() {
			h.t.Fatalf("result %d has seq %d, want %d", i, result.GetSeq(), records[i].GetSeq())
		}
	}
	return response
}

// one 提交一条记录并返回它的结果。
func (h *harness) one(ctx context.Context, stream string, record *amaiv1.StreamRecord) *amaiv1.RecordResult {
	h.t.Helper()
	return h.submit(ctx, stream, record).GetResults()[0]
}

func (h *harness) stage(img *it.Image) {
	h.t.Helper()
	if _, err := h.store.StageImage(ctxBg, img.SHA256, img.ContentType, img.Data); err != nil {
		h.t.Fatalf("stage image: %v", err)
	}
}

func (h *harness) erase(from, to float64) int64 {
	h.t.Helper()
	outcome, err := h.store.Erase(ctxBg, it.At(from), it.At(to), testNow)
	if err != nil {
		h.t.Fatalf("erase: %v", err)
	}
	return outcome.TombstoneSeq
}

func (h *harness) observation(id string) *store.ObservationDetail {
	h.t.Helper()
	detail, err := h.store.Observation(ctxBg, domain.Owner(), id)
	if err != nil {
		h.t.Fatalf("read observation: %v", err)
	}
	return detail
}

func (h *harness) ack(stream string) int64 {
	h.t.Helper()
	state, err := h.store.StreamState(ctxBg, stream)
	if err != nil {
		h.t.Fatal(err)
	}
	if state == nil {
		return 0
	}
	return state.AckedSeq
}

func (h *harness) counter(name string) int64 { return h.svc.Counters()[name] }

func expectDisposition(t *testing.T, result *amaiv1.RecordResult, want amaiv1.RecordResult_Disposition, reason string) {
	t.Helper()
	if result.GetDisposition() != want || (reason != "" && result.GetReason() != reason) {
		t.Fatalf("got %v (%q), want %v (%q)", result.GetDisposition(), result.GetReason(), want, reason)
	}
}

const (
	dStored    = amaiv1.RecordResult_DISPOSITION_STORED
	dDuplicate = amaiv1.RecordResult_DISPOSITION_DUPLICATE
	dDropped   = amaiv1.RecordResult_DISPOSITION_DROPPED_TOMBSTONE
	dRejected  = amaiv1.RecordResult_DISPOSITION_REJECTED
	dRetry     = amaiv1.RecordResult_DISPOSITION_RETRY_LATER
)

func blockTexts(blocks []store.ObservationBlock) []string {
	out := make([]string, len(blocks))
	for i, b := range blocks {
		out[i] = b.Text
	}
	return out
}

// snapshot 把存储里与一组面有关的最终状态写成一段确定的文字：感知数据的内容与状态、图像、容量统计、缺口、各流的水位。
// 不含接收时间、内部的行号这类与到达顺序有关而与语义无关的东西。
func snapshot(t *testing.T, st *store.Store, surfaceIDs []string) string {
	t.Helper()
	var b strings.Builder
	states, err := st.ObservationIngestStates(ctxBg, surfaceIDs)
	if err != nil {
		t.Fatal(err)
	}
	ids := append([]string(nil), surfaceIDs...)
	sort.Strings(ids)
	for _, id := range ids {
		detail, err := st.Observation(ctxBg, domain.Owner(), id)
		if err != nil {
			t.Fatal(err)
		}
		state, exists := states[store.CanonicalID(id)]
		if detail == nil && !exists {
			fmt.Fprintf(&b, "%s absent\n", id)
			continue
		}
		fmt.Fprintf(&b, "%s capture=%s device=%s image=%s awaiting=%v", id, state.CaptureID, state.DeviceID, state.ImageState, state.AwaitingRecognition)
		if detail != nil {
			title := "<nil>"
			if detail.WindowTitle != nil {
				title = *detail.WindowTitle
			}
			fmt.Fprintf(&b, " ocr=%s ax=%s title=%q text=%q axtext=%q levels=", detail.OCRState, detail.AXState, title,
				blockTexts(detail.Blocks), blockTexts(detail.AXBlocks))
			for _, block := range detail.Blocks {
				if block.PrivacyLevel == nil {
					b.WriteString("-")
				} else {
					fmt.Fprintf(&b, "%d", int(*block.PrivacyLevel))
				}
			}
			image, err := st.ObservationImage(ctxBg, domain.Owner(), id, store.ImageReadOptions{})
			if err != nil {
				t.Fatal(err)
			}
			if image != nil && image.Status == store.ImageAvailable {
				fmt.Fprintf(&b, " imagebytes=%d", len(image.Data))
			}
		}
		b.WriteString("\n")
	}
	stats, err := st.Statistics(ctxBg)
	if err != nil {
		t.Fatal(err)
	}
	images, err := st.ImageStatistics(ctxBg)
	if err != nil {
		t.Fatal(err)
	}
	fmt.Fprintf(&b, "captures=%d skipped=%d observations=%d contexts=%d contents=%d blocks=%d refs=%d deferred=%d images=%d imagebytes=%d withheld=%d\n",
		stats.Captures, stats.SkippedCaptures, stats.Observations, stats.Contexts, stats.Contents, stats.Blocks, stats.BlockReferences,
		stats.DeferredObservations, images.Images, images.ImageBytes, images.WithheldImages)
	gaps, err := st.Gaps(ctxBg)
	if err != nil {
		t.Fatal(err)
	}
	for _, g := range gaps {
		fmt.Fprintf(&b, "gap %s/%s %d-%d %s dropped=%d\n", g.DeviceID, g.StreamID, g.FirstSeq, g.LastSeq, g.Reason, g.Dropped)
	}
	streams, err := st.StreamStates(ctxBg)
	if err != nil {
		t.Fatal(err)
	}
	for _, s := range streams {
		fmt.Fprintf(&b, "stream %s/%s ack=%d above=%v\n", s.DeviceID, s.StreamID, s.AckedSeq, s.ArrivedAbove)
	}
	return b.String()
}

// MARK: 故障注入

var errInjected = errors.New("injected store failure")

// faultyStore 在摄入服务与存储之间注入故障。每次调用（有错误返回值的方法）计数一次；
// decide 决定这一次调用怎样失败：before（没有执行就返回错误）、after（执行并提交了，却返回错误——相当于响应丢了）。
type faultyStore struct {
	Store
	mu     sync.Mutex
	calls  int
	decide func(call int, method string) faultMode
}

type faultMode int

const (
	noFault faultMode = iota
	failBefore
	failAfter
)

func (f *faultyStore) next(method string) faultMode {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.calls++
	if f.decide == nil {
		return noFault
	}
	return f.decide(f.calls, method)
}

func (f *faultyStore) reset(decide func(call int, method string) faultMode) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.calls, f.decide = 0, decide
}

func (f *faultyStore) count() int {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.calls
}

func inject[T any](f *faultyStore, method string, call func() (T, error)) (T, error) {
	var zero T
	switch f.next(method) {
	case failBefore:
		return zero, errInjected
	case failAfter:
		if _, err := call(); err != nil {
			return zero, err
		}
		return zero, errInjected
	}
	return call()
}

func (f *faultyStore) Write(ctx context.Context, batch store.SealedBatch) (store.WriteOutcome, error) {
	return inject(f, "Write", func() (store.WriteOutcome, error) { return f.Store.Write(ctx, batch) })
}

func (f *faultyStore) CompleteDeferredRecognition(ctx context.Context, results []store.DeferredTextWrite, ref store.StreamRef, now time.Time) (store.DeferredCompletionOutcome, error) {
	return inject(f, "CompleteDeferredRecognition", func() (store.DeferredCompletionOutcome, error) {
		return f.Store.CompleteDeferredRecognition(ctx, results, ref, now)
	})
}

func (f *faultyStore) ConcludeRecord(ctx context.Context, ref store.StreamRef, now time.Time) (int64, error) {
	return inject(f, "ConcludeRecord", func() (int64, error) { return f.Store.ConcludeRecord(ctx, ref, now) })
}

func (f *faultyStore) DeclareGap(ctx context.Context, g store.GapDeclaration, now time.Time) (int64, error) {
	return inject(f, "DeclareGap", func() (int64, error) { return f.Store.DeclareGap(ctx, g, now) })
}

func (f *faultyStore) StreamState(ctx context.Context, streamID string) (*store.StreamState, error) {
	return inject(f, "StreamState", func() (*store.StreamState, error) { return f.Store.StreamState(ctx, streamID) })
}

func (f *faultyStore) DeviceTombstones(ctx context.Context, deviceID string, afterSeq int64) ([]store.Tombstone, error) {
	return inject(f, "DeviceTombstones", func() ([]store.Tombstone, error) { return f.Store.DeviceTombstones(ctx, deviceID, afterSeq) })
}

func (f *faultyStore) AcknowledgeTombstones(ctx context.Context, deviceID string, seq int64, now time.Time) error {
	_, err := inject(f, "AcknowledgeTombstones", func() (struct{}, error) {
		return struct{}{}, f.Store.AcknowledgeTombstones(ctx, deviceID, seq, now)
	})
	return err
}

func (f *faultyStore) Devices(ctx context.Context) ([]store.Device, error) {
	return inject(f, "Devices", func() ([]store.Device, error) { return f.Store.Devices(ctx) })
}

func (f *faultyStore) ObservationIngestStates(ctx context.Context, ids []string) (map[string]store.ObservationIngestState, error) {
	return inject(f, "ObservationIngestStates", func() (map[string]store.ObservationIngestState, error) {
		return f.Store.ObservationIngestStates(ctx, ids)
	})
}

func (f *faultyStore) IsErased(ctx context.Context, deviceID string, t time.Time) (bool, error) {
	return inject(f, "IsErased", func() (bool, error) { return f.Store.IsErased(ctx, deviceID, t) })
}

func (f *faultyStore) AttachImage(ctx context.Context, observationID string, ref store.ImageRef) (store.ImageAttachOutcome, error) {
	return inject(f, "AttachImage", func() (store.ImageAttachOutcome, error) { return f.Store.AttachImage(ctx, observationID, ref) })
}

func (f *faultyStore) MarkImageWithheld(ctx context.Context, observationID string, reason store.ImageWithheldReason) (bool, error) {
	return inject(f, "MarkImageWithheld", func() (bool, error) { return f.Store.MarkImageWithheld(ctx, observationID, reason) })
}
