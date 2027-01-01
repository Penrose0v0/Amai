package query

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"connectrpc.com/connect"

	"github.com/Penrose0v0/Amai/src/hub/gen/amai/v1/amaiv1connect"
	"github.com/Penrose0v0/Amai/src/hub/internal/blob"
	"github.com/Penrose0v0/Amai/src/hub/internal/blob/blobtest"
	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/secrets"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// 端到端测试的夹具：真实的 store（临时目录、合成数据）+ httptest 起的 Connect handler + 生成的 connect-go 客户端。
// 主体由一个模拟 transport 的中间件按请求头注入 context（真实的 transport 按连接的认证注入），请求体里没有主体。

var base = time.Date(2026, 10, 19, 3, 0, 0, 0, time.UTC)

func at(seconds float64) time.Time { return base.Add(time.Duration(seconds * float64(time.Second))) }

const principalHeader = "X-Test-Principal"

type principalKey struct{}

// fakeTransport 模拟 transport：按请求头决定主体。没有请求头 = 没有通过认证。
func fakeTransport(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var p domain.Principal
		switch v := r.Header.Get(principalHeader); {
		case v == "owner":
			p = domain.Owner()
		case v == "assistant":
			p = domain.Assistant()
		case strings.HasPrefix(v, "external:"):
			p = domain.External(strings.TrimPrefix(v, "external:"))
		}
		if p.IsValid() {
			r = r.WithContext(context.WithValue(r.Context(), principalKey{}, p))
		}
		next.ServeHTTP(w, r)
	})
}

var testPrincipals = PrincipalFunc(func(ctx context.Context) (domain.Principal, bool) {
	p, ok := ctx.Value(principalKey{}).(domain.Principal)
	return p, ok
})

// syncBuffer 是并发安全的日志缓冲。
type syncBuffer struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (b *syncBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.Write(p)
}

func (b *syncBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.String()
}

func discardLogger() *slog.Logger { return slog.New(slog.NewTextHandler(io.Discard, nil)) }

type harness struct {
	t       *testing.T
	store   *store.Store
	server  *httptest.Server
	secrets *secrets.Memory
	logs    *syncBuffer
}

type harnessOption func(*Deps)

func newHarness(t *testing.T, opts ...harnessOption) *harness {
	t.Helper()
	logs := &syncBuffer{}
	logger := slog.New(slog.NewTextHandler(logs, &slog.HandlerOptions{Level: slog.LevelDebug}))
	s, err := store.Open(context.Background(), t.TempDir(), store.Options{Logger: logger})
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	t.Cleanup(func() { _ = s.Close() })
	keys := secrets.NewMemory()
	deps := Deps{Store: s, Principals: testPrincipals, Secrets: keys, Logger: logger, WatchInterval: 20 * time.Millisecond}
	for _, o := range opts {
		o(&deps)
	}
	mux := http.NewServeMux()
	if err := Register(mux, deps); err != nil {
		t.Fatal(err)
	}
	server := httptest.NewServer(fakeTransport(mux))
	t.Cleanup(server.Close)
	return &harness{t: t, store: s, server: server, secrets: keys, logs: logs}
}

// asPrincipal 给请求加上主体的请求头。空字符串 = 不带认证。
type asPrincipal struct {
	principal string
	base      http.RoundTripper
}

func (a asPrincipal) RoundTrip(r *http.Request) (*http.Response, error) {
	r = r.Clone(r.Context())
	if a.principal != "" {
		r.Header.Set(principalHeader, a.principal)
	}
	return a.base.RoundTrip(r)
}

func (h *harness) httpClient(principal string) *http.Client {
	return &http.Client{Transport: asPrincipal{principal: principal, base: h.server.Client().Transport}}
}

type clients struct {
	observations amaiv1connect.ObservationServiceClient
	activities   amaiv1connect.ActivityServiceClient
	memories     amaiv1connect.MemoryServiceClient
	notes        amaiv1connect.NoteServiceClient
	evidence     amaiv1connect.EvidenceServiceClient
	people       amaiv1connect.PeopleServiceClient
	privacy      amaiv1connect.PrivacyServiceClient
	settings     amaiv1connect.SettingsServiceClient
	status       amaiv1connect.StatusServiceClient
	export       amaiv1connect.ExportServiceClient
	accounts     amaiv1connect.ModelAccountServiceClient
}

func (h *harness) as(principal string) clients {
	c, url := h.httpClient(principal), h.server.URL
	return clients{
		observations: amaiv1connect.NewObservationServiceClient(c, url),
		activities:   amaiv1connect.NewActivityServiceClient(c, url),
		memories:     amaiv1connect.NewMemoryServiceClient(c, url),
		notes:        amaiv1connect.NewNoteServiceClient(c, url),
		evidence:     amaiv1connect.NewEvidenceServiceClient(c, url),
		people:       amaiv1connect.NewPeopleServiceClient(c, url),
		privacy:      amaiv1connect.NewPrivacyServiceClient(c, url),
		settings:     amaiv1connect.NewSettingsServiceClient(c, url),
		status:       amaiv1connect.NewStatusServiceClient(c, url),
		export:       amaiv1connect.NewExportServiceClient(c, url),
		accounts:     amaiv1connect.NewModelAccountServiceClient(c, url),
	}
}

func (h *harness) owner() clients { return h.as("owner") }

// MARK: 合成数据

// surface 是一次感知、一个面：每行一个带坐标的内容块（与 store 测试里的 surface 相同的版式），levels 与行一一对应。
func surface(when time.Time, id, app string, lines []string, levels []*domain.PrivacyLevel, appLevel *domain.PrivacyLevel) store.SealedBatch {
	var blocks []store.BlockWrite
	for i, line := range lines {
		confidence := float32(0.9)
		b := store.BlockWrite{
			Text: line, Confidence: &confidence, CloudCheck: "test",
			Box: &store.Box{X: 0.1, Y: 0.05 * float64(i), Width: 0.5, Height: 0.03},
		}
		if levels != nil {
			b.Privacy = &domain.PrivacyVerdict{Level: levels[i], Basis: domain.BasisAuto("test")}
		}
		blocks = append(blocks, b)
	}
	display := uint32(1)
	bundle := "com.example." + app
	return store.SealedBatch{Capture: store.CaptureWrite{
		ID: "c-" + id, WallTime: when, MonoTime: uint64(when.UnixNano()), TriggerKind: "timer", Origin: "test",
		Observations: []store.ObservationWrite{{
			ID: id, Scope: "display", DisplayID: &display,
			Context: store.ContextWrite{
				AppName: &app, BundleID: &bundle, CloudCheck: "test",
				AppPrivacy: &domain.PrivacyVerdict{Level: appLevel, Basis: domain.BasisAuto("test")},
			},
			IsFocused: true, OCRState: "fresh", RedactionVersion: 1, Blocks: blocks,
		}},
	}}
}

func (h *harness) write(batch store.SealedBatch) {
	h.t.Helper()
	if _, err := h.store.Write(context.Background(), batch); err != nil {
		h.t.Fatalf("write: %v", err)
	}
}

// attachImage 上传并附上一张合成画面（JPEG），与设备的顺序相同：先传图像，再引用它。
func (h *harness) attachImage(observationID string) {
	h.t.Helper()
	h.attachImageData(observationID, blob.JPEG, blobtest.JPEG(blobtest.DefaultScreen(0), 90))
}

// attachImageData 保存一张给定编码的图像；data 是 blobtest.DefaultScreen(0) 的编码。
func (h *harness) attachImageData(observationID string, format blob.Format, data []byte) {
	h.t.Helper()
	pixels := blobtest.DefaultScreen(0)
	sum := sha256.Sum256(data)
	digest := sha256.New()
	_ = binary.Write(digest, binary.LittleEndian, uint64(pixels.Rect.Dx()))
	_ = binary.Write(digest, binary.LittleEndian, uint64(pixels.Rect.Dy()))
	digest.Write(pixels.Pix)
	ref := store.ImageRef{
		SHA256: hex.EncodeToString(sum[:]), ContentType: format.ContentType(),
		Width: pixels.Rect.Dx(), Height: pixels.Rect.Dy(), Bytes: int64(len(data)),
		RedactionVersion: 1, RedactionState: store.ImageRedactionNoneNeeded, PixelDigest: digest.Sum(nil),
	}
	ctx := context.Background()
	if _, err := h.store.StageImage(ctx, ref.SHA256, ref.ContentType, data); err != nil {
		h.t.Fatalf("stage: %v", err)
	}
	outcome, err := h.store.AttachImage(ctx, observationID, ref)
	if err != nil || outcome.Result != store.ImageStored {
		h.t.Fatalf("attach: %+v %v", outcome, err)
	}
}

// MARK: 断言

// must 取出响应；出错时 panic（测试随之失败，栈里有调用的位置）。用 panic 而不是 t.Fatal：
// Go 不允许把多返回值的调用与别的参数一起传给函数。
func must[T any](resp *connect.Response[T], err error) *T {
	if err != nil {
		panic(fmt.Sprintf("unexpected error: %v", err))
	}
	return resp.Msg
}

func expectCode(t *testing.T, err error, code connect.Code) {
	t.Helper()
	if connect.CodeOf(err) != code {
		t.Fatalf("error = %v, want %v", err, code)
	}
}

func req[T any](msg *T) *connect.Request[T] { return connect.NewRequest(msg) }

var (
	l0 = domain.Level(domain.Shareable)
	l1 = domain.Level(domain.Personal)
	l4 = domain.Level(domain.CloudProhibited)
)
