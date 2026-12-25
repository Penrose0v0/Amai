package ingest

import (
	"context"
	"strings"
	"testing"
	"time"

	"connectrpc.com/connect"
	"google.golang.org/protobuf/types/known/timestamppb"

	amaiv1 "github.com/Penrose0v0/Amai/src/hub/gen/amai/v1"
	"github.com/Penrose0v0/Amai/src/hub/internal/auth"
	it "github.com/Penrose0v0/Amai/src/hub/internal/ingest/ingesttest"
)

func (h *harness) eraseOwn(ctx context.Context, from, to float64) (*amaiv1.EraseDeviceRangeResponse, error) {
	response, err := h.svc.EraseDeviceRange(ctx, connect.NewRequest(&amaiv1.EraseDeviceRangeRequest{
		FromTime: timestamppb.New(it.At(from)), ToTime: timestamppb.New(it.At(to)),
	}))
	if err != nil {
		return nil, err
	}
	return response.Msg, nil
}

// 设备身份只来自认证：两台设备在同一时间段都有数据，各自只删得到自己的，也只收到对自己生效的墓碑。
func TestEraseDeviceRange_StopsAtTheCallersOwnData(t *testing.T) {
	h := newHarness(t)
	a, b := h.device("dev-a"), h.device("dev-b")
	line := "两台都有的内容 canaryword"
	for n := 1; n <= 3; n++ {
		at := float64(n * 10)
		expectDisposition(t, h.one(a, "sa", it.Record(int64(n), it.Batch(n, at, it.SurfaceSpec{Lines: []string{line}}))), dStored, "")
		expectDisposition(t, h.one(b, "sb", it.Record(int64(n), it.Batch(100+n, at, it.SurfaceSpec{Lines: []string{line}}))), dStored, "")
	}
	erased, err := h.eraseOwn(a, 15, 25)
	if err != nil || erased.GetCaptures() != 1 || erased.GetObservations() != 1 || erased.GetTombstoneSeq() == 0 {
		t.Fatalf("erase: %+v, %v", erased, err)
	}
	for n := 1; n <= 3; n++ {
		if (h.observation(it.SurfaceID(n, 0)) != nil) != (n != 2) {
			t.Fatalf("dev-a batch %d is wrong", n)
		}
		if h.observation(it.SurfaceID(100+n, 0)) == nil {
			t.Fatalf("dev-b lost batch %d", n)
		}
	}
	// 补传：A 的丢弃（有结论，水位前进），B 在同一时刻的照常保存。
	response := h.submit(a, "sa", it.Record(4, it.Batch(4, 20, it.SurfaceSpec{Lines: []string{line}})))
	expectDisposition(t, response.GetResults()[0], dDropped, "")
	if response.GetContiguousAck() != 4 || len(response.GetTombstones()) != 1 || response.GetTombstones()[0].GetSeq() != erased.GetTombstoneSeq() {
		t.Fatalf("dev-a: %+v", response)
	}
	response = h.submit(b, "sb", it.Record(4, it.Batch(104, 20, it.SurfaceSpec{Lines: []string{line}})))
	expectDisposition(t, response.GetResults()[0], dStored, "")
	if len(response.GetTombstones()) != 0 {
		t.Fatalf("dev-b was told to purge dev-a's range: %+v", response.GetTombstones())
	}
	for ctx, want := range map[context.Context]int64{a: erased.GetTombstoneSeq(), b: 0} {
		state, err := h.svc.GetStreamState(ctx, connect.NewRequest(&amaiv1.GetStreamStateRequest{StreamId: "x"}))
		if err != nil || state.Msg.GetLatestTombstoneSeq() != want {
			t.Fatalf("latest tombstone %+v, %v, want %d", state, err, want)
		}
	}
	// 重发（没有收到响应）：不多删任何东西。
	again, err := h.eraseOwn(a, 15, 25)
	if err != nil || again.GetCaptures() != 0 {
		t.Fatalf("erase again: %+v, %v", again, err)
	}
	if h.observation(it.SurfaceID(102, 0)) == nil || h.observation(it.SurfaceID(1, 0)) == nil {
		t.Fatal("the second erase removed something else")
	}
	if strings.Contains(h.logs.String(), "canaryword") {
		t.Fatal("content in the log")
	}
}

func TestEraseDeviceRange_NeedsTheSensorRoleAndAValidRange(t *testing.T) {
	h := newHarness(t)
	sensor := h.device("dev-a")
	expectDisposition(t, h.one(sensor, "s", it.Record(1, plain(1))), dStored, "")
	for name, c := range map[string]struct {
		ctx      context.Context
		from, to float64
		want     connect.Code
	}{
		"no caller":  {ctxBg, 0, 100, connect.CodeUnauthenticated},
		"owner only": {h.device("dev-o", auth.RoleOwner), 0, 100, connect.CodePermissionDenied},
		"backwards":  {sensor, 100, 0, connect.CodeInvalidArgument},
	} {
		if _, err := h.eraseOwn(c.ctx, c.from, c.to); connect.CodeOf(err) != c.want {
			t.Fatalf("%s: %v, want %v", name, err, c.want)
		}
	}
	if _, err := h.svc.EraseDeviceRange(sensor, connect.NewRequest(&amaiv1.EraseDeviceRangeRequest{})); connect.CodeOf(err) != connect.CodeInvalidArgument {
		t.Fatalf("a missing range: %v", err)
	}
	// 认证之后才被吊销：拒绝，什么都不删。
	if err := h.store.RevokeDevice(ctxBg, "dev-a", testNow.Add(time.Second)); err != nil {
		t.Fatal(err)
	}
	if _, err := h.eraseOwn(sensor, 0, 100); connect.CodeOf(err) != connect.CodePermissionDenied {
		t.Fatalf("revoked: %v", err)
	}
	if h.observation(it.SurfaceID(1, 0)) == nil {
		t.Fatal("a refused erase removed data")
	}
}

// 删除会清空图像的暂存区（暂存的图像不带时间与设备）：另一台设备已上传、还没提交的图像被要求重传，数据不丢。
func TestEraseDeviceRange_AnotherDevicesStagedImageIsUploadedAgain(t *testing.T) {
	h := newHarness(t)
	a, b := h.device("dev-a"), h.device("dev-b")
	img := it.PNG(1)
	h.stage(img)
	if _, err := h.eraseOwn(a, 0, 100); err != nil {
		t.Fatal(err)
	}
	record := it.Record(1, it.Batch(1, 10, it.SurfaceSpec{Lines: []string{"B 的内容"}, Image: img}))
	result := h.one(b, "sb", record)
	expectDisposition(t, result, dRetry, reasonMissingBlobs)
	h.stage(img)
	expectDisposition(t, h.one(b, "sb", record), dStored, "")
	if image := ownerImage(t, h, it.SurfaceID(1, 0)); image == nil || len(image.Data) == 0 {
		t.Fatal("dev-b lost its image")
	}
}
