//go:build amai_testcontrol

package testcontrol

import (
	"context"
	"errors"
	"io"
	"log/slog"
	"net/http"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"connectrpc.com/connect"
	"google.golang.org/protobuf/types/known/timestamppb"

	amaiv1 "github.com/Penrose0v0/Amai/host/gen/amai/v1"
	"github.com/Penrose0v0/Amai/host/gen/amai/v1/amaiv1connect"
	"github.com/Penrose0v0/Amai/host/internal/app"
	"github.com/Penrose0v0/Amai/host/internal/app/apptest"
	"github.com/Penrose0v0/Amai/host/internal/auth"
	"github.com/Penrose0v0/Amai/host/internal/ingest/ingesttest"
	tcv1 "github.com/Penrose0v0/Amai/host/internal/testcontrol/gen/amai/v1"
	"github.com/Penrose0v0/Amai/host/internal/testcontrol/gen/amai/v1/testcontrolv1connect"
	"github.com/Penrose0v0/Amai/host/internal/transport"
)

type fixture struct {
	host  *app.Host
	http  *http.Client
	token string
}

func start(t *testing.T) *fixture {
	t.Helper()
	dir := t.TempDir()
	cfg := app.Config{
		DataDir:    dir,
		SocketPath: filepath.Join(apptest.ShortDir(t), "h.sock"),
		Logger:     slog.New(slog.NewJSONHandler(io.Discard, nil)),
	}
	Install(&cfg)
	host, err := app.Start(context.Background(), cfg)
	if err != nil {
		t.Fatalf("start: %v", err)
	}
	t.Cleanup(func() {
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		_ = host.Shutdown(ctx)
	})
	token, err := auth.ReadLocalToken(dir)
	if err != nil {
		t.Fatal(err)
	}
	return &fixture{host: host, http: apptest.UnixClient(host.Transport.SocketPath()), token: token}
}

// headers 加上令牌、协议版本与（可选的）读取主体。
func headers(token, principal string) connect.ClientOption {
	return connect.WithInterceptors(connect.UnaryInterceptorFunc(func(next connect.UnaryFunc) connect.UnaryFunc {
		return func(ctx context.Context, req connect.AnyRequest) (connect.AnyResponse, error) {
			req.Header().Set("Authorization", "Bearer "+token)
			req.Header().Set(transport.ProtocolVersionHeader, strconv.Itoa(transport.ProtocolVersion))
			if principal != "" {
				req.Header().Set(PrincipalHeader, principal)
			}
			return next(ctx, req)
		}
	}))
}

func (f *fixture) control(principal string) testcontrolv1connect.TestControlServiceClient {
	return testcontrolv1connect.NewTestControlServiceClient(f.http, apptest.UnixBaseURL, headers(f.token, principal))
}

func (f *fixture) observations(principal string) amaiv1connect.ObservationServiceClient {
	return amaiv1connect.NewObservationServiceClient(f.http, apptest.UnixBaseURL, headers(f.token, principal))
}

func (f *fixture) memories(principal string) amaiv1connect.MemoryServiceClient {
	return amaiv1connect.NewMemoryServiceClient(f.http, apptest.UnixBaseURL, headers(f.token, principal))
}

func (f *fixture) submit(t *testing.T, seq int64, batch *amaiv1.SealedBatch) *amaiv1.SubmitResponse {
	t.Helper()
	client := amaiv1connect.NewIngestServiceClient(f.http, apptest.UnixBaseURL, headers(f.token, ""))
	resp, err := client.Submit(context.Background(), connect.NewRequest(&amaiv1.SubmitRequest{
		StreamId: "stream-1", Records: []*amaiv1.StreamRecord{ingesttest.Record(seq, batch)},
	}))
	if err != nil {
		t.Fatalf("submit: %v", err)
	}
	return resp.Msg
}

func TestIngestCountsAndOverview(t *testing.T) {
	f := start(t)
	ctx := context.Background()
	batch := ingesttest.Batch(1, 10, ingesttest.SurfaceSpec{App: "Notes", Title: "Plan", Lines: []string{"first line", "second line"}})
	f.submit(t, 1, batch)
	f.submit(t, 2, batch) // 同一个批次再交一次：重复

	if _, err := f.control("").WaitIngestIdle(ctx, connect.NewRequest(&tcv1.WaitIngestIdleRequest{})); err != nil {
		t.Fatal(err)
	}
	stats, err := f.control("").GetIngestStatistics(ctx, connect.NewRequest(&tcv1.GetIngestStatisticsRequest{}))
	if err != nil {
		t.Fatal(err)
	}
	if got := stats.Msg; got.Batches != 1 || got.Observations != 1 || got.NewBlocks != 2 || got.Duplicates != 1 {
		t.Fatalf("ingest statistics: %+v", got)
	}
	store, err := f.control("").GetStoreStatistics(ctx, connect.NewRequest(&tcv1.GetStoreStatisticsRequest{}))
	if err != nil {
		t.Fatal(err)
	}
	if store.Msg.Blocks != 2 || store.Msg.UnclassifiedBlocks != 2 {
		t.Fatalf("store statistics: %+v", store.Msg)
	}

	request := &tcv1.GetOverviewRequest{
		FromTime: timestamppb.New(ingesttest.At(0)), ToTime: timestamppb.New(ingesttest.At(600)), BudgetCharacters: 6000, RenderTimeZone: "UTC",
	}
	overview, err := f.control("device:amai-bench").GetOverview(ctx, connect.NewRequest(request))
	if err != nil {
		t.Fatal(err)
	}
	if overview.Msg.CaptureCount != 1 || !strings.Contains(overview.Msg.Rendered, "first line") {
		t.Fatalf("overview for the on-device engine: count %d, rendered %q", overview.Msg.CaptureCount, overview.Msg.Rendered)
	}
	// 下游主体没有授权：看不到这段内容（未分类的内容不向下游开放）。
	external, err := f.control("external:agent").GetOverview(ctx, connect.NewRequest(request))
	if err == nil && strings.Contains(external.Msg.Rendered, "first line") {
		t.Fatal("an external agent without a grant read unclassified content through the overview")
	}

	bytes, err := f.control("").GetDataDirectoryBytes(ctx, connect.NewRequest(&tcv1.GetDataDirectoryBytesRequest{}))
	if err != nil || bytes.Msg.Bytes <= 0 {
		t.Fatalf("data directory bytes: %v %v", bytes, err)
	}
	usage, err := f.control("").GetResourceUsage(ctx, connect.NewRequest(&tcv1.GetResourceUsageRequest{}))
	if err != nil || usage.Msg.CpuSeconds <= 0 {
		t.Fatalf("resource usage: %v %v", usage, err)
	}
}

func TestPrincipalHeaderSwitchesTheReader(t *testing.T) {
	f := start(t)
	ctx := context.Background()
	batch := ingesttest.Batch(1, 10, ingesttest.SurfaceSpec{Lines: []string{"visible to the engine only"}})
	f.submit(t, 1, batch)
	id := ingesttest.SurfaceID(1, 0)

	owner, err := f.observations("").GetObservation(ctx, connect.NewRequest(&amaiv1.GetObservationRequest{Id: id}))
	if err != nil || len(owner.Msg.GetObservation().GetBlocks()) != 1 {
		t.Fatalf("owner read: %v %v", owner, err)
	}
	// 未分类的内容：下游主体读不到（不存在与无权读取同样是 NOT_FOUND）。
	_, err = f.observations("external:agent").GetObservation(ctx, connect.NewRequest(&amaiv1.GetObservationRequest{Id: id}))
	if connect.CodeOf(err) != connect.CodeNotFound {
		t.Fatalf("an external agent reading an unclassified observation: %v, want NOT_FOUND", err)
	}
	if _, err := f.observations("nobody").GetObservation(ctx, connect.NewRequest(&amaiv1.GetObservationRequest{Id: id})); connect.CodeOf(err) != connect.CodeInvalidArgument {
		t.Fatalf("a malformed principal header: %v", err)
	}
}

func TestPlacementAndGrants(t *testing.T) {
	f := start(t)
	ctx := context.Background()
	l1 := amaiv1.PrivacyLevel_PRIVACY_LEVEL_L1
	if _, err := f.control("").PlaceMemory(ctx, connect.NewRequest(&tcv1.PlaceMemoryRequest{Category: "work", Text: "placed at L1", Level: l1, Rule: "bench"})); err != nil {
		t.Fatal(err)
	}
	day := ingesttest.At(0)
	if _, err := f.control("").PlaceActivity(ctx, connect.NewRequest(&tcv1.PlaceActivityRequest{
		Day: day.UTC().Format("2006-01-02"), StartTime: timestamppb.New(day), EndTime: timestamppb.New(day.Add(time.Minute)),
		Title: "placed", Summary: "s", Category: "work", Level: l1, Rule: "bench",
	})); err != nil {
		t.Fatal(err)
	}
	search := func(principal string) int {
		resp, err := f.memories(principal).SearchMemories(ctx, connect.NewRequest(&amaiv1.SearchMemoriesRequest{PageSize: 10}))
		if err != nil {
			return 0
		}
		return len(resp.Msg.GetMemories())
	}
	if n := search("assistant"); n != 0 {
		t.Fatalf("the assistant read %d memories before it had a grant", n)
	}
	if _, err := f.control("").SyncAssistantDefaultGrants(ctx, connect.NewRequest(&tcv1.SyncAssistantDefaultGrantsRequest{})); err != nil {
		t.Fatal(err)
	}
	if n := search("assistant"); n != 1 {
		t.Fatalf("the assistant read %d memories with the default grants, want 1", n)
	}
	if _, err := f.control("").AuthorizeCloudEngine(ctx, connect.NewRequest(&tcv1.AuthorizeCloudEngineRequest{Name: "claude-code"})); err != nil {
		t.Fatal(err)
	}
	if n := search("engine:claude-code"); n != 1 {
		t.Fatalf("the authorized cloud engine read %d memories, want 1", n)
	}
}

func TestMemoryGenerationIsUnimplemented(t *testing.T) {
	f := start(t)
	_, err := f.control("").RunGeneration(context.Background(), connect.NewRequest(&tcv1.RunGenerationRequest{}))
	if connect.CodeOf(err) != connect.CodeUnimplemented {
		t.Fatalf("RunGeneration: %v", err)
	}
	var ce *connect.Error
	if !errors.As(err, &ce) || !strings.Contains(ce.Message(), "memorygen") {
		t.Fatalf("the error does not say what is missing: %v", err)
	}
}

func TestOnlyTheOwnerSwitchesPrincipals(t *testing.T) {
	f := start(t)
	ctx := context.Background()
	// 配对一台只有 sensor 角色的设备：它带请求头也不能切换主体，也不能调用测试控制服务。
	info, err := apptest.Endpoint{HTTP: f.http, BaseURL: apptest.UnixBaseURL}.PairingCode(f.token, auth.RoleSensor)
	if err != nil {
		t.Skipf("pairing over the unix socket is not available: %v", err)
	}
	device, err := apptest.NewDevice()
	if err != nil {
		t.Fatal(err)
	}
	endpoint := apptest.Endpoint{HTTP: f.http, BaseURL: apptest.UnixBaseURL}
	if err := device.Pair(ctx, endpoint, info.PairingCode, "sensor"); err != nil {
		t.Fatal(err)
	}
	token, err := device.Login(ctx, endpoint)
	if err != nil {
		t.Fatal(err)
	}
	client := testcontrolv1connect.NewTestControlServiceClient(f.http, apptest.UnixBaseURL, headers(token, "owner"))
	if _, err := client.GetIngestStatistics(ctx, connect.NewRequest(&tcv1.GetIngestStatisticsRequest{})); connect.CodeOf(err) != connect.CodePermissionDenied {
		t.Fatalf("a sensor device with the principal header: %v", err)
	}
	client = testcontrolv1connect.NewTestControlServiceClient(f.http, apptest.UnixBaseURL, headers(token, ""))
	if _, err := client.GetIngestStatistics(ctx, connect.NewRequest(&tcv1.GetIngestStatisticsRequest{})); connect.CodeOf(err) != connect.CodePermissionDenied {
		t.Fatalf("a sensor device without the principal header: %v", err)
	}
}
