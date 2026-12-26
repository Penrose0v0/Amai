package ingest

import (
	"bytes"
	"math"
	"strings"
	"sync"
	"testing"
	"time"

	"connectrpc.com/connect"
	"google.golang.org/protobuf/proto"
	"google.golang.org/protobuf/types/known/timestamppb"

	amaiv1 "github.com/Penrose0v0/Amai/src/hub/gen/amai/v1"
	"github.com/Penrose0v0/Amai/src/hub/internal/auth"
	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	it "github.com/Penrose0v0/Amai/src/hub/internal/ingest/ingesttest"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// unredactedSecret 是一段会被凭据脱敏规则命中的合成字符串（封装有缺陷的 Node 才会把它原样送来）。
const unredactedSecret = "sk-ant-api03-CANARYZx9Kq2LmN8vB4tRw7YpD3s"

func plain(n int, lines ...string) *amaiv1.SealedBatch {
	if len(lines) == 0 {
		lines = []string{"第一行", "第二行", "third line"}
	}
	return it.Batch(n, float64(n)*10, it.SurfaceSpec{Title: "笔记", Lines: lines, AX: []string{"工具栏", "正文区域"}})
}

// MARK: 基本路径

func TestSubmit_StoresABatchAndTheOwnerReadsItBack(t *testing.T) {
	h := newHarness(t)
	ctx := h.device("dev-a")
	response := h.submit(ctx, "s1", it.Record(1, plain(1)))
	expectDisposition(t, response.GetResults()[0], dStored, "")
	if response.GetContiguousAck() != 1 {
		t.Fatalf("ack %d, want 1", response.GetContiguousAck())
	}

	detail := h.observation(it.SurfaceID(1, 0))
	if detail == nil {
		t.Fatal("the observation is not readable by the owner")
	}
	if got := strings.Join(blockTexts(detail.Blocks), "|"); got != "第一行|第二行|third line" {
		t.Fatalf("text %q", got)
	}
	if got := strings.Join(blockTexts(detail.AXBlocks), "|"); got != "工具栏|正文区域" {
		t.Fatalf("ax text %q", got)
	}
	if detail.DeviceID != "dev-a" || detail.CaptureID != store.CanonicalID(it.BatchID(1)) || detail.Scope != "window" ||
		detail.OCRState != "fresh" || detail.AXState != "fresh" || detail.TriggerKind != "timer" ||
		*detail.WindowTitle != "笔记" || *detail.AppName != "Notes" || *detail.BundleID != "com.example.Notes" ||
		!detail.WallTime.Equal(it.At(10)) || !detail.IsFocused || *detail.AXBlocks[0].Role != "AXStaticText" {
		t.Fatalf("detail %+v", detail)
	}
	if detail.Blocks[0].Box == nil || math.Abs(detail.Blocks[1].Box.Y-0.05) > 1e-4 || *detail.Blocks[0].Confidence != 0.9 {
		t.Fatalf("block geometry %+v", detail.Blocks[0])
	}

	// 重发：重复，水位不变，内容没有多出来。
	before := snapshot(t, h.store, []string{it.SurfaceID(1, 0)})
	expectDisposition(t, h.one(ctx, "s1", it.Record(1, plain(1))), dDuplicate, "")
	if after := snapshot(t, h.store, []string{it.SurfaceID(1, 0)}); after != before {
		t.Fatalf("a resend changed the store:\n%s\n%s", before, after)
	}
}

func TestSubmit_SkippedAndAppOnlyBatches(t *testing.T) {
	h := newHarness(t)
	ctx := h.device("dev-a")
	skipped := it.Batch(1, 10)
	skipped.SkipReason = "private_browsing"
	// 被跳过的批次不含内容，也不需要规则版本。
	skipped.RedactionVersion, skipped.L4RulesVersion = 0, ""
	expectDisposition(t, h.one(ctx, "s1", it.Record(1, skipped)), dStored, "")

	appOnly := it.Batch(2, 20, it.SurfaceSpec{})
	appOnly.Surfaces[0].Scope = amaiv1.Surface_SCOPE_APP
	appOnly.Surfaces[0].Text, appOnly.Surfaces[0].Window, appOnly.Surfaces[0].WindowId = nil, nil, nil
	expectDisposition(t, h.one(ctx, "s1", it.Record(2, appOnly)), dStored, "")
	states, err := h.store.ObservationIngestStates(ctxBg, []string{it.SurfaceID(2, 0)})
	if err != nil {
		t.Fatal(err)
	}
	if state := states[store.CanonicalID(it.SurfaceID(2, 0))]; state.OCRState != "skipped:none" {
		t.Fatalf("app-only surface ocr state %q", state.OCRState)
	}
	stats, _ := h.store.Statistics(ctxBg)
	if stats.Captures != 2 || stats.SkippedCaptures != 1 {
		t.Fatalf("stats %+v", stats)
	}
}

// MARK: 乱序、水位、缺口

func TestWatermark_OutOfOrderArrivalAndGaps(t *testing.T) {
	h := newHarness(t)
	ctx := h.device("dev-a")
	// 先到 2、3、6：水位停在 0。
	response := h.submit(ctx, "s1", it.Record(3, plain(3)), it.Record(2, plain(2)), it.Record(6, plain(6)))
	if response.GetContiguousAck() != 0 {
		t.Fatalf("ack %d, want 0", response.GetContiguousAck())
	}
	state, err := h.svc.GetStreamState(ctx, connect.NewRequest(&amaiv1.GetStreamStateRequest{StreamId: "s1"}))
	if err != nil {
		t.Fatal(err)
	}
	if got := state.Msg.GetReceivedAboveAck(); len(got) != 3 || got[0] != 2 || got[1] != 3 || got[2] != 6 || state.Msg.GetContiguousAck() != 0 {
		t.Fatalf("stream state %+v", state.Msg)
	}
	// 补上 1：水位到 3。
	if ack := h.submit(ctx, "s1", it.Record(1, plain(1))).GetContiguousAck(); ack != 3 {
		t.Fatalf("ack %d, want 3", ack)
	}
	// 4–5 声明为缺口：水位越过它们，连同已经到达的 6。
	response = h.submit(ctx, "s1", it.GapRecord(4, 5))
	expectDisposition(t, response.GetResults()[0], dStored, "")
	if response.GetContiguousAck() != 6 {
		t.Fatalf("ack %d, want 6", response.GetContiguousAck())
	}
	gaps, _ := h.store.Gaps(ctxBg)
	if len(gaps) != 1 || gaps[0].FirstSeq != 4 || gaps[0].LastSeq != 5 || gaps[0].Reason != "capacity" || gaps[0].Dropped != 2 ||
		gaps[0].DeviceID != "dev-a" || !gaps[0].Start.Equal(it.At(4)) {
		t.Fatalf("gaps %+v", gaps)
	}
	// 重复声明：重复，只有一条。
	expectDisposition(t, h.one(ctx, "s1", it.GapRecord(4, 5)), dDuplicate, "")
	if gaps, _ := h.store.Gaps(ctxBg); len(gaps) != 1 {
		t.Fatalf("%d gaps after a repeated declaration", len(gaps))
	}
	// 序号跳过而没有缺口声明：水位停在跳过处。
	if ack := h.submit(ctx, "s1", it.Record(9, plain(9))).GetContiguousAck(); ack != 6 {
		t.Fatalf("ack %d, want 6", ack)
	}
}

func TestGap_InvalidDeclarationsAreRejectedWithAConclusion(t *testing.T) {
	h := newHarness(t)
	ctx := h.device("dev-a")
	backwards := it.GapRecord(1, 1)
	backwards.GetGap().SeqFrom, backwards.GetGap().SeqTo = 5, 1
	expectDisposition(t, h.one(ctx, "s1", backwards), dRejected, reasonGapRange)
	outside := it.GapRecord(3, 4)
	outside.Seq = 2
	expectDisposition(t, h.one(ctx, "s1", outside), dRejected, reasonGapRange)
	times := it.GapRecord(3, 3)
	times.GetGap().StartTime, times.GetGap().EndTime = timestamppb.New(it.At(50)), timestamppb.New(it.At(40))
	expectDisposition(t, h.one(ctx, "s1", times), dRejected, reasonGapTime)
	// 三条都有结论（1、2、3），水位到 3；没有缺口被保存。
	if ack := h.ack("s1"); ack != 3 {
		t.Fatalf("ack %d, want 3", ack)
	}
	if gaps, _ := h.store.Gaps(ctxBg); len(gaps) != 0 {
		t.Fatalf("gaps %+v", gaps)
	}
}

// MARK: 校验

func TestValidation_PermanentRejectionsHaveAConclusionAndStoreNothing(t *testing.T) {
	big := strings.Repeat("字", MaxTextBytes/3/2+1)
	cases := []struct {
		name   string
		reason string
		edit   func(b *amaiv1.SealedBatch)
	}{
		{"batch id", reasonBatchID, func(b *amaiv1.SealedBatch) { b.BatchId = "not-a-uuid" }},
		{"missing time", reasonTimeMissing, func(b *amaiv1.SealedBatch) { b.Time.WallTime = nil }},
		{"invalid time", reasonTimeMissing, func(b *amaiv1.SealedBatch) { b.Time.WallTime = &timestamppb.Timestamp{Seconds: 1, Nanos: -5} }},
		{"time zone", reasonTimeZone, func(b *amaiv1.SealedBatch) { b.Time.TimeZone = "Asia/Tokyo; DROP" }},
		{"trigger", reasonTrigger, func(b *amaiv1.SealedBatch) { b.Trigger = nil }},
		{"idle", reasonIdle, func(b *amaiv1.SealedBatch) { v := math.NaN(); b.IdleSeconds = &v }},
		{"modality", reasonModality, func(b *amaiv1.SealedBatch) { b.Modality = 7 }},
		{"skip with surfaces", reasonSkipWithSurfaces, func(b *amaiv1.SealedBatch) { b.SkipReason = "locked" }},
		{"surface id", reasonSurfaceID, func(b *amaiv1.SealedBatch) { b.Surfaces[0].SurfaceId = "x" }},
		{"repeated surface id", reasonSurfaceIDRepeated, func(b *amaiv1.SealedBatch) {
			b.Surfaces = append(b.Surfaces, proto.Clone(b.Surfaces[0]).(*amaiv1.Surface))
		}},
		{"scope", reasonScope, func(b *amaiv1.SealedBatch) { b.Surfaces[0].Scope = amaiv1.Surface_SCOPE_UNSPECIFIED }},
		{"too many surfaces", reasonTooManySurfaces, func(b *amaiv1.SealedBatch) {
			for i := 0; i <= MaxSurfaces; i++ {
				b.Surfaces = append(b.Surfaces, it.Surface(it.UUID(9, i), it.SurfaceSpec{}))
			}
		}},
		{"title too long", reasonTitleTooLong, func(b *amaiv1.SealedBatch) {
			title := strings.Repeat("t", MaxTitleBytes+1)
			b.Surfaces[0].WindowTitle = &title
		}},
		{"text state", reasonTextState, func(b *amaiv1.SealedBatch) { b.Surfaces[0].Text.State = amaiv1.TextContent_STATE_UNSPECIFIED }},
		{"text too large", reasonTextTooLarge, func(b *amaiv1.SealedBatch) {
			b.Surfaces[0].Text.Blocks = it.TextBlocks([]string{big, big}, nil)
		}},
		{"text not utf-8", reasonInvalidUTF8, func(b *amaiv1.SealedBatch) { b.Surfaces[0].Text.Blocks[0].Text = "\xff\xfe" }},
		{"box not finite", reasonBox, func(b *amaiv1.SealedBatch) { b.Surfaces[0].Text.Blocks[0].Box.X = math.Inf(1) }},
		{"box absurd", reasonBox, func(b *amaiv1.SealedBatch) { b.Surfaces[0].Text.Blocks[0].Box.Width = 1e9 }},
		{"confidence", reasonConfidence, func(b *amaiv1.SealedBatch) { v := int32(140); b.Surfaces[0].Text.Blocks[0].Confidence = &v }},
		{"ax too many blocks", reasonAXBlocks, func(b *amaiv1.SealedBatch) {
			b.Surfaces[0].Accessibility.Blocks = it.AXBlocks(make([]string, MaxAXBlocks+1))
		}},
		{"ax too large", reasonAXTooLarge, func(b *amaiv1.SealedBatch) {
			b.Surfaces[0].Accessibility.Blocks = it.AXBlocks([]string{strings.Repeat("a", MaxAXTextBytes+1)})
		}},
		{"ax state", reasonAXState, func(b *amaiv1.SealedBatch) { b.Surfaces[0].Accessibility.State = "invented" }},
		{"ax focus", reasonAXFocus, func(b *amaiv1.SealedBatch) {
			role, ordinal := "AXTextField", int32(-1)
			b.Surfaces[0].Accessibility.FocusRole, b.Surfaces[0].Accessibility.FocusOrdinal = &role, &ordinal
		}},
		{"geometry", reasonGeometry, func(b *amaiv1.SealedBatch) { b.Surfaces[0].Window.VisibleFraction = 1.5 }},
		{"content hash", reasonContentHash, func(b *amaiv1.SealedBatch) {
			b.Surfaces[0].Text = &amaiv1.TextContent{State: amaiv1.TextContent_STATE_REUSED, ContentHash: "XYZ"}
		}},
		{"image content type", reasonImageContentType, func(b *amaiv1.SealedBatch) {
			b.Surfaces[0].Image = it.PNG(1).Ref()
			b.Surfaces[0].Image.ContentType = "image/webp"
		}},
		{"image without a redaction claim", reasonImageRef, func(b *amaiv1.SealedBatch) {
			b.Surfaces[0].Image = it.PNG(1).Ref()
			b.Surfaces[0].Image.RedactionState = ""
		}},
		{"image sha", reasonImageRef, func(b *amaiv1.SealedBatch) {
			b.Surfaces[0].Image = it.PNG(1).Ref()
			b.Surfaces[0].Image.Sha256 = strings.ToUpper(b.Surfaces[0].Image.Sha256)
		}},
		{"redaction version too old", reasonRedactionOld, func(b *amaiv1.SealedBatch) { b.RedactionVersion = 1 }},
		{"redaction version missing", reasonRedactionMissing, func(b *amaiv1.SealedBatch) { b.RedactionVersion = 0 }},
		{"l4 version format", reasonL4Version, func(b *amaiv1.SealedBatch) { b.L4RulesVersion = "latest" }},
	}
	h := newHarness(t)
	ctx := h.device("dev-a")
	for i, c := range cases {
		batch := plain(i + 1)
		c.edit(batch)
		result := h.one(ctx, "s1", it.Record(int64(i+1), batch))
		if result.GetDisposition() != dRejected || result.GetReason() != c.reason {
			t.Errorf("%s: got %v (%q), want rejected (%q)", c.name, result.GetDisposition(), result.GetReason(), c.reason)
		}
	}
	// 每一条都有结论：水位走到最后，不堵队列；什么都没有保存。
	if ack := h.ack("s1"); ack != int64(len(cases)) {
		t.Fatalf("ack %d, want %d", ack, len(cases))
	}
	stats, _ := h.store.Statistics(ctxBg)
	if stats.Captures != 0 || stats.Blocks != 0 {
		t.Fatalf("rejected records left data behind: %+v", stats)
	}
	// 没有正文的记录、序号不合法的记录。
	expectDisposition(t, h.one(ctx, "s1", &amaiv1.StreamRecord{Seq: int64(len(cases) + 1)}), dRejected, reasonEmptyRecord)
	expectDisposition(t, h.one(ctx, "s1", it.Record(0, plain(999))), dRejected, reasonSeqInvalid)
	if ack := h.ack("s1"); ack != int64(len(cases)+1) {
		t.Fatalf("ack %d", ack)
	}
}

func TestValidation_RequestLevelLimits(t *testing.T) {
	h := newHarness(t)
	ctx := h.device("dev-a")
	_, err := h.trySubmit(ctx, "bad stream id!", 0)
	if connect.CodeOf(err) != connect.CodeInvalidArgument {
		t.Fatalf("bad stream id: %v", err)
	}
	records := make([]*amaiv1.StreamRecord, MaxRecordsPerRequest+1)
	for i := range records {
		records[i] = it.GapRecord(int64(i+1), int64(i+1))
	}
	_, err = h.trySubmit(ctx, "s1", 0, records...)
	if connect.CodeOf(err) != connect.CodeInvalidArgument {
		t.Fatalf("too many records: %v", err)
	}
	if ack := h.ack("s1"); ack != 0 {
		t.Fatalf("an oversized request was partly processed: ack %d", ack)
	}
}

// MARK: 规则版本与 Hub 的复检

func TestRuleVersions_NewerL4RulesWaitForAHubUpgrade(t *testing.T) {
	h := newHarness(t)
	ctx := h.device("dev-a")
	batch := plain(1)
	batch.L4RulesVersion = "rules-99"
	result := h.one(ctx, "s1", it.Record(1, batch))
	expectDisposition(t, result, dRetry, reasonHubUpgradeRequired)
	if result.GetRetryAfterSeconds() <= 0 {
		t.Fatal("no retry hint")
	}
	// 没有结论：水位不动，什么都没存；后面的记录不受它阻塞，但水位停在它前面。
	expectDisposition(t, h.one(ctx, "s1", it.Record(2, plain(2))), dStored, "")
	if ack := h.ack("s1"); ack != 0 {
		t.Fatalf("ack %d, want 0", ack)
	}
	if h.observation(it.SurfaceID(1, 0)) != nil {
		t.Fatal("a batch sealed with newer L4 rules was stored")
	}
	// 较旧的 L4 规则版本：接受（Hub 用自己的规则复检，存量重检会补上）。
	older := plain(3)
	older.L4RulesVersion = "rules-1"
	expectDisposition(t, h.one(ctx, "s1", it.Record(3, older)), dStored, "")
}

// 上一版规则的 Node 名单里还没有的应用：照常接受，由 Hub 的名单收紧成 L4。
func TestRuleVersions_AnEarlierNodeMissesAnAppThatTheHubKnows(t *testing.T) {
	h := newHarness(t)
	ctx := h.device("dev-a")
	for i, c := range []struct {
		app string
		l4  bool
	}{
		{"1Password.exe", true}, {"Agilebits.1Password_amwd9z03whsfe!1Password", true}, {"notepad.exe", false},
	} {
		n := i + 1
		batch := it.Batch(n, float64(n), it.SurfaceSpec{App: "Example", AppID: c.app, Title: "合成窗口", Lines: []string{"普通的一行"}, AX: []string{"另一行"}})
		batch.L4RulesVersion = "rules-2"
		batch.Surfaces[0].App.Platform = "windows"
		expectDisposition(t, h.one(ctx, "s1", it.Record(int64(n), batch)), dStored, "")
		detail := h.observation(it.SurfaceID(n, 0))
		for _, block := range append(detail.Blocks, detail.AXBlocks...) {
			if got := block.PrivacyLevel != nil && *block.PrivacyLevel == domain.CloudProhibited; got != c.l4 {
				t.Errorf("%s: block is L4 = %v, want %v", c.app, got, c.l4)
			}
		}
		if got := detail.TitlePrivacyLevel != nil && *detail.TitlePrivacyLevel == domain.CloudProhibited; got != c.l4 {
			t.Errorf("%s: title is L4 = %v, want %v", c.app, got, c.l4)
		}
	}
}

func TestRuleVersions_ContentWithoutAnL4CheckIsStoredAsL4(t *testing.T) {
	h := newHarness(t)
	ctx := h.device("dev-a")
	batch := plain(1)
	batch.L4RulesVersion = ""
	expectDisposition(t, h.one(ctx, "s1", it.Record(1, batch)), dStored, "")
	detail := h.observation(it.SurfaceID(1, 0))
	for _, block := range append(detail.Blocks, detail.AXBlocks...) {
		if block.PrivacyLevel == nil || *block.PrivacyLevel != domain.CloudProhibited {
			t.Fatalf("an unchecked block was stored below L4: %+v", block)
		}
	}
	if detail.TitlePrivacyLevel == nil || *detail.TitlePrivacyLevel != domain.CloudProhibited {
		t.Fatal("an unchecked title was stored below L4")
	}
	// 引擎（L4 之外的全部）读不到它。
	engine, err := h.store.Observation(ctxBg, domain.OnDevice("gemma"), it.SurfaceID(1, 0))
	if err != nil {
		t.Fatal(err)
	}
	if engine != nil && (len(engine.Blocks) > 0 || engine.WindowTitle != nil) {
		t.Fatalf("the engine can read unchecked content: %+v", engine)
	}
}

// 设备标了 L4 的块按 L4 保存；设备没标而 Hub 的规则判为 L4 的也按 L4 保存（存储层的复检）。
func TestRuleVersions_L4FlagsAndTheHubRecheck(t *testing.T) {
	h := newHarness(t)
	ctx := h.device("dev-a")
	batch := it.Batch(1, 10, it.SurfaceSpec{Title: "设置", Lines: []string{"普通的一行", "设备判为敏感的一行", "password: hidden"}, L4Lines: []int{1}})
	expectDisposition(t, h.one(ctx, "s1", it.Record(1, batch)), dStored, "")
	detail := h.observation(it.SurfaceID(1, 0))
	levels := make([]int, len(detail.Blocks))
	for i, block := range detail.Blocks {
		levels[i] = -1
		if block.PrivacyLevel != nil {
			levels[i] = int(*block.PrivacyLevel)
		}
	}
	if levels[0] != -1 || levels[1] != 4 || levels[2] != 4 {
		t.Fatalf("levels %v, want [-1 4 4]", levels)
	}
}

// Node 的封装有缺陷，批次里还带着未脱敏的凭据：用脱敏后的结果入库，计数上报，不原样保存。
func TestReseal_UnredactedCredentialsNeverReachTheStore(t *testing.T) {
	h := newHarness(t)
	ctx := h.device("dev-a")
	title := "token " + unredactedSecret
	batch := it.Batch(1, 10, it.SurfaceSpec{
		Title: title,
		Lines: []string{"export KEY=" + unredactedSecret, "第二行"},
		AX:    []string{"字段", unredactedSecret},
	})
	expectDisposition(t, h.one(ctx, "s1", it.Record(1, batch)), dStored, "")
	detail := h.observation(it.SurfaceID(1, 0))
	all := strings.Join(append(blockTexts(detail.Blocks), blockTexts(detail.AXBlocks)...), "\n") + "\n" + *detail.WindowTitle
	if strings.Contains(all, "CANARY") {
		t.Fatalf("an unredacted credential was stored: %q", all)
	}
	if !strings.Contains(detail.Blocks[0].Text, "[已脱敏]") || detail.Blocks[1].Text != "第二行" || detail.Blocks[0].Box == nil {
		t.Fatalf("blocks %+v", detail.Blocks)
	}
	if got := h.counter("resealed"); got != 3 {
		t.Fatalf("resealed counter %d, want 3", got)
	}
	if detail.RedactionCount != 1 {
		t.Fatalf("redaction count %d, want 1", detail.RedactionCount)
	}
	// 磁盘上任何文件里都没有它；日志里也没有。
	if strings.Contains(h.logs.String(), "CANARY") {
		t.Fatal("the credential reached the log")
	}

	// 已经脱敏的内容不会被再次改动。
	sealed := it.Batch(2, 20, it.SurfaceSpec{Title: "笔记", Lines: []string{"export KEY=[已脱敏]", "第二行"}})
	expectDisposition(t, h.one(ctx, "s1", it.Record(2, sealed)), dStored, "")
	if got := h.counter("resealed"); got != 3 {
		t.Fatalf("a sealed batch was resealed: counter %d", got)
	}
}

// 跨行的密钥（PEM）只有整段连起来才认得出：复检按整段做。行数因此变化时，块不带位置并全部按 L4 保存。
func TestReseal_MultiLineSecretsAreCaughtAcrossBlocks(t *testing.T) {
	h := newHarness(t)
	ctx := h.device("dev-a")
	pem := []string{
		"-----BEGIN RSA PRIVATE KEY-----",
		"MIIEowIBAAKCAQEAr3CANARYq8v2Zx9Kq2LmN8vB4tRw7YpD3sFh6JcA1eGu0oIiUyTr",
		"EwQaSdFgHjKlZx9Kq2LmN8vB4tRw7YpD3sFh6JcA1eGu0oIiUyTrEwQaSdFgHjKlAbCd",
		"-----END RSA PRIVATE KEY-----",
	}
	batch := it.Batch(1, 10, it.SurfaceSpec{Title: "终端", Lines: append([]string{"cat key.pem"}, pem...)})
	expectDisposition(t, h.one(ctx, "s1", it.Record(1, batch)), dStored, "")
	detail := h.observation(it.SurfaceID(1, 0))
	text := strings.Join(blockTexts(detail.Blocks), "\n")
	if strings.Contains(text, "CANARY") || strings.Contains(text, "MIIEow") {
		t.Fatalf("a multi-line key survived: %q", text)
	}
	if h.counter("resealed") == 0 {
		t.Fatal("the reseal was not counted")
	}
	if len(detail.Blocks) != 5 {
		// 行数变了：位置对不上，全部按 L4。
		for _, block := range detail.Blocks {
			if block.Box != nil || block.PrivacyLevel == nil || *block.PrivacyLevel != domain.CloudProhibited {
				t.Fatalf("a re-split block kept a stale box or is below L4: %+v", block)
			}
		}
	}
}

// MARK: 时间

func TestClock_SkewIsCountedAndTheDeviceTimeIsKept(t *testing.T) {
	h := newHarness(t)
	ctx := h.device("dev-a")
	ahead := plain(1)
	ahead.Time.WallTime = timestamppb.New(testNow.Add(2 * time.Hour))
	expectDisposition(t, h.one(ctx, "s1", it.Record(1, ahead)), dStored, "")
	if h.counter("clock_skew.ahead") != 1 {
		t.Fatalf("counters %v", h.svc.Counters())
	}
	if detail := h.observation(it.SurfaceID(1, 0)); !detail.WallTime.Equal(testNow.Add(2 * time.Hour)) {
		t.Fatalf("the device time was rewritten: %v", detail.WallTime)
	}
	stale := plain(2)
	stale.Time.WallTime = timestamppb.New(testNow.Add(-90 * 24 * time.Hour))
	expectDisposition(t, h.one(ctx, "s1", it.Record(2, stale)), dStored, "")
	if h.counter("clock_skew.stale") != 1 {
		t.Fatalf("counters %v", h.svc.Counters())
	}
	// 正常的离线补传（一天前）不算偏差。
	if h.one(ctx, "s1", it.Record(3, plain(3))); h.counter("clock_skew.ahead") != 1 || h.counter("clock_skew.stale") != 1 {
		t.Fatalf("counters %v", h.svc.Counters())
	}
}

// MARK: 墓碑

func TestTombstones_ErasedRangesDropRecordsAndNeverReviveThem(t *testing.T) {
	h := newHarness(t)
	ctx := h.device("dev-a")
	img := it.PNG(1)
	h.stage(img)
	expectDisposition(t, h.one(ctx, "s1", it.Record(1, it.Batch(1, 10, it.SurfaceSpec{Lines: []string{"会被删除"}, Image: img}))), dStored, "")
	expectDisposition(t, h.one(ctx, "s1", it.Record(2, it.Batch(2, 20, it.SurfaceSpec{Deferred: true}))), dStored, "")
	expectDisposition(t, h.one(ctx, "s1", it.Record(3, plain(3))), dStored, "")

	// 用户删除 [5, 25]：批次 1、2 没了，3 还在。
	seq := h.erase(5, 25)
	if h.observation(it.SurfaceID(1, 0)) != nil || h.observation(it.SurfaceID(3, 0)) == nil {
		t.Fatal("erase did not remove exactly the range")
	}

	// 重发被删除的批次（设备还不知道）：丢弃，不复活；它带的图像也不留下。
	h.stage(img)
	response := h.submit(ctx, "s1", it.Record(1, it.Batch(1, 10, it.SurfaceSpec{Lines: []string{"会被删除"}, Image: img})))
	expectDisposition(t, response.GetResults()[0], dDropped, "")
	if h.observation(it.SurfaceID(1, 0)) != nil {
		t.Fatal("an erased batch came back")
	}
	if h.store.HasStagedImage(img.SHA256, img.ContentType) {
		t.Fatal("the image of a dropped batch was kept")
	}
	// 落在墓碑里的新批次（晚到的）：同样丢弃，并且有结论。
	late := it.Batch(4, 15, it.SurfaceSpec{Lines: []string{"晚到的"}})
	response = h.submit(ctx, "s1", it.Record(4, late))
	expectDisposition(t, response.GetResults()[0], dDropped, "")
	if response.GetContiguousAck() != 4 {
		t.Fatalf("ack %d, want 4", response.GetContiguousAck())
	}
	// 被删除的面的事后识别补写：丢弃。
	expectDisposition(t, h.one(ctx, "s1", it.CompletionRecord(5, it.SurfaceID(2, 0), []string{"补上的文字"}, nil)), dDropped, reasonSurfaceGone)
	if h.observation(it.SurfaceID(2, 0)) != nil {
		t.Fatal("a completion revived an erased observation")
	}

	// 响应里带着设备尚未确认的墓碑，直到设备确认。
	if got := response.GetTombstones(); len(got) != 1 || got[0].GetSeq() != seq ||
		!got[0].GetStartTime().AsTime().Equal(it.At(5)) || !got[0].GetEndTime().AsTime().Equal(it.At(25)) {
		t.Fatalf("tombstones %+v", got)
	}
	acked, err := h.trySubmit(ctx, "s1", seq)
	if err != nil {
		t.Fatal(err)
	}
	if len(acked.GetTombstones()) != 0 {
		t.Fatalf("tombstones after the acknowledgement: %+v", acked.GetTombstones())
	}
	if behind, err := h.store.UnconfirmedTombstones(ctxBg); err != nil || behind["dev-a"] != 0 {
		t.Fatalf("the acknowledgement was not written back: %v, %v", behind, err)
	}
	// 设备声称确认了一个不存在的编号：不采纳，请求照常完成。
	if _, err := h.trySubmit(ctx, "s1", seq+100); err != nil {
		t.Fatalf("an out-of-range acknowledgement failed the request: %v", err)
	}
	if h.counter("tombstone_ack.out_of_range") != 1 {
		t.Fatalf("counters %v", h.svc.Counters())
	}
	state, _ := h.svc.GetStreamState(ctx, connect.NewRequest(&amaiv1.GetStreamStateRequest{StreamId: "s1"}))
	if state.Msg.GetLatestTombstoneSeq() != seq || state.Msg.GetContiguousAck() != 5 {
		t.Fatalf("stream state %+v", state.Msg)
	}
}

// MARK: 图像

func ownerImage(t *testing.T, h *harness, id string) *store.ObservationImage {
	t.Helper()
	image, err := h.store.ObservationImage(ctxBg, domain.Owner(), id, store.ImageReadOptions{})
	if err != nil {
		t.Fatal(err)
	}
	return image
}

func TestImages_ABatchWaitsForItsImagesInEitherOrder(t *testing.T) {
	h := newHarness(t)
	ctx := h.device("dev-a")
	first, second := it.PNG(1), it.PNG(2)
	batch := func() *amaiv1.SealedBatch {
		return it.Batch(1, 10,
			it.SurfaceSpec{Lines: []string{"窗口一"}, Image: first, WindowID: 7},
			it.SurfaceSpec{Lines: []string{"窗口二"}, Image: second, WindowID: 8})
	}
	// 批次先到，图像一张都没有：稍后重试，列出缺的两张；什么都没写，水位不动。
	result := h.one(ctx, "s1", it.Record(1, batch()))
	expectDisposition(t, result, dRetry, reasonMissingBlobs)
	if got := result.GetMissingBlobs(); len(got) != 2 || got[0] != first.SHA256 || got[1] != second.SHA256 {
		t.Fatalf("missing blobs %v", got)
	}
	if h.observation(it.SurfaceID(1, 0)) != nil || h.ack("s1") != 0 {
		t.Fatal("a batch with missing images was stored or acknowledged")
	}
	// 只补了一张：还缺另一张。
	h.stage(first)
	result = h.one(ctx, "s1", it.Record(1, batch()))
	expectDisposition(t, result, dRetry, reasonMissingBlobs)
	if got := result.GetMissingBlobs(); len(got) != 1 || got[0] != second.SHA256 {
		t.Fatalf("missing blobs %v", got)
	}
	// 都到了：保存，图像可以由用户本人读回，字节与上传的相同。
	h.stage(second)
	expectDisposition(t, h.one(ctx, "s1", it.Record(1, batch())), dStored, "")
	for k, img := range []*it.Image{first, second} {
		got := ownerImage(t, h, it.SurfaceID(1, k))
		if got == nil || got.Status != store.ImageAvailable || !bytes.Equal(got.Data, img.Data) {
			t.Fatalf("image %d: %+v", k, got)
		}
	}
	if h.ack("s1") != 1 {
		t.Fatalf("ack %d", h.ack("s1"))
	}
	// 重发：重复。图像已经不在暂存里，但这些面的图像已有结论，不再要求上传。
	expectDisposition(t, h.one(ctx, "s1", it.Record(1, batch())), dDuplicate, "")
	if h.counter("images.stored") != 2 {
		t.Fatalf("counters %v", h.svc.Counters())
	}
}

// 写入与附图之间中断（相当于崩溃）：水位没有越过这条记录；重发时批次是"重复"，图像这时才附上。
func TestImages_AnInterruptedAttachIsFinishedByTheResend(t *testing.T) {
	h := newHarnessWith(t, true)
	ctx := h.device("dev-a")
	img := it.PNG(1)
	h.stage(img)
	batch := func() *amaiv1.StreamRecord {
		return it.Record(1, it.Batch(1, 10, it.SurfaceSpec{Lines: []string{"一行"}, Image: img}))
	}
	h.faults.reset(func(_ int, method string) faultMode {
		if method == "AttachImage" {
			return failBefore
		}
		return noFault
	})
	expectDisposition(t, h.one(ctx, "s1", batch()), dRetry, reasonHubUnavailable)
	if h.observation(it.SurfaceID(1, 0)) == nil {
		t.Fatal("the text was not written")
	}
	if h.ack("s1") != 0 {
		t.Fatalf("the watermark passed a record whose image is not attached: %d", h.ack("s1"))
	}
	h.faults.reset(nil)
	expectDisposition(t, h.one(ctx, "s1", batch()), dDuplicate, "")
	if got := ownerImage(t, h, it.SurfaceID(1, 0)); got == nil || got.Status != store.ImageAvailable {
		t.Fatalf("image after the resend: %+v", got)
	}
	if h.ack("s1") != 1 {
		t.Fatalf("ack %d", h.ack("s1"))
	}
}

func TestImages_SameSurfaceDedupWithheldAndMismatchedImages(t *testing.T) {
	h := newHarness(t)
	ctx := h.device("dev-a")
	img := it.PNG(1)

	// 同一个面、像素相同的两次感知：第二次复用第一张，磁盘上只有一张。
	h.stage(img)
	expectDisposition(t, h.one(ctx, "s1", it.Record(1, it.Batch(1, 10, it.SurfaceSpec{Lines: []string{"画面"}, Image: img}))), dStored, "")
	h.stage(img)
	expectDisposition(t, h.one(ctx, "s1", it.Record(2, it.Batch(2, 20, it.SurfaceSpec{Lines: []string{"画面"}, Image: img}))), dStored, "")
	stats, _ := h.store.ImageStatistics(ctxBg)
	if stats.Images != 1 || stats.ObservationsWithImage != 2 || h.counter("images.reused") != 1 {
		t.Fatalf("image stats %+v, counters %v", stats, h.svc.Counters())
	}

	// 设备决定不保存图像：记下原因。这个版本不认识的原因不写进库里，只计数；两种情况批次都照常保存。
	expectDisposition(t, h.one(ctx, "s1", it.Record(3, it.Batch(3, 30, it.SurfaceSpec{Lines: []string{"a"}, ImageWithheld: "masking_failed"}))), dStored, "")
	if got := ownerImage(t, h, it.SurfaceID(3, 0)); got == nil || got.Unavailable != store.ImageUnavailableWithheld {
		t.Fatalf("withheld image: %+v", got)
	}
	expectDisposition(t, h.one(ctx, "s1", it.Record(4, it.Batch(4, 40, it.SurfaceSpec{Lines: []string{"b"}, ImageWithheld: "reason_from_the_future"}))), dStored, "")
	if h.counter("images.withheld_reason_unknown") != 1 {
		t.Fatalf("counters %v", h.svc.Counters())
	}

	// 声明的尺寸与上传的文件对不上：图像不保存，文字照常保留，记录有结论。
	other := it.PNG(5)
	h.stage(other)
	wrong := it.Batch(5, 50, it.SurfaceSpec{Lines: []string{"c"}, Image: other, WindowID: 9})
	wrong.Surfaces[0].Image.Width = 999
	expectDisposition(t, h.one(ctx, "s1", it.Record(5, wrong)), dStored, "")
	if got := ownerImage(t, h, it.SurfaceID(5, 0)); got == nil || got.Status == store.ImageAvailable {
		t.Fatalf("a mismatched image was stored: %+v", got)
	}
	if h.counter("images.rejected") != 1 || h.store.HasStagedImage(other.SHA256, other.ContentType) {
		t.Fatalf("counters %v", h.svc.Counters())
	}
	if h.ack("s1") != 5 {
		t.Fatalf("ack %d", h.ack("s1"))
	}
}

// 同一张图像在一个批次里被几个面引用（不同的窗口，没有同屏去重）：暂存的上传留到最后一个引用才用掉，
// 一轮就全部附上，不需要设备再传。重发是"重复"，不再碰图像；暂存里不留东西。
func TestImages_OneUploadReferencedByManySurfacesAttachesInOneRound(t *testing.T) {
	for _, withDigest := range []bool{false, true} {
		h := newHarness(t)
		ctx := h.device("dev-a")
		img := it.PNG(3)
		batch := func() *amaiv1.StreamRecord {
			b := it.Batch(1, 10,
				it.SurfaceSpec{Lines: []string{"左"}, Image: img, WindowID: 7},
				it.SurfaceSpec{Lines: []string{"中"}, Image: img, WindowID: 8},
				it.SurfaceSpec{Lines: []string{"右"}, Image: img, WindowID: 9})
			if !withDigest {
				for _, s := range b.Surfaces {
					s.Image.PixelDigest = nil
				}
			}
			return it.Record(1, b)
		}
		h.stage(img)
		expectDisposition(t, h.one(ctx, "s1", batch()), dStored, "")
		for k := 0; k < 3; k++ {
			if got := ownerImage(t, h, it.SurfaceID(1, k)); got == nil || got.Status != store.ImageAvailable {
				t.Fatalf("digest %v: surface %d has no image", withDigest, k)
			}
		}
		if h.ack("s1") != 1 {
			t.Fatalf("digest %v: ack %d", withDigest, h.ack("s1"))
		}
		if h.store.HasStagedImage(img.SHA256, img.ContentType) {
			t.Fatalf("digest %v: the staged upload was not used up by the last reference", withDigest)
		}
		expectDisposition(t, h.one(ctx, "s1", batch()), dDuplicate, "")
	}
}

// MARK: 控件的角色

func TestAccessibilityRoles(t *testing.T) {
	h := newHarness(t)
	ctx := h.device("dev-a")
	for i, c := range []struct {
		name                  string
		platformRole, neutral string
		stored                string
		editable              bool
	}{
		{"a macOS name alone", "AXTextField", "", "AXTextField", true},
		{"a macOS name with the neutral role", "AXTextArea", "text_area", "AXTextArea", true},
		{"a Windows edit control", "UIA.Edit", "text_field", "text_field", true},
		{"a Windows document that can be edited", "UIA.Document", "text_area", "text_area", true},
		{"a Windows document that cannot", "UIA.Document", "", "UIA.Document", false},
		{"only the neutral role", "", "search_field", "search_field", true},
		{"a neutral role that this hub does not know", "UIA.Slider", "slider", "UIA.Slider", false},
		{"a static text", "AXStaticText", "text", "AXStaticText", false},
	} {
		t.Run(c.name, func(t *testing.T) {
			batch := it.Batch(i+1, float64(i+1), it.SurfaceSpec{Title: "合成窗口", Lines: []string{"普通的一行"}, AX: []string{"第一个", "第二个"}})
			accessibility := batch.Surfaces[0].Accessibility
			for _, block := range accessibility.Blocks {
				block.PlatformRole, block.Role = c.platformRole, c.neutral
			}
			ordinal := int32(1)
			if c.platformRole != "" {
				accessibility.FocusRole = &c.platformRole
			}
			accessibility.FocusEditableRole, accessibility.FocusOrdinal = c.neutral, &ordinal
			expectDisposition(t, h.one(ctx, "s1", it.Record(int64(i+1), batch)), dStored, "")
			detail := h.observation(it.SurfaceID(i+1, 0))
			for _, block := range detail.AXBlocks {
				if block.Role == nil || *block.Role != c.stored || block.IsEditable() != c.editable {
					t.Errorf("block role %v editable %t, want %s %t", block.Role, block.IsEditable(), c.stored, c.editable)
				}
			}
			focus := detail.AXFocus
			if focus == nil || focus.Role != c.stored || focus.IsEditable() != c.editable || focus.BlockID == nil || *focus.BlockID != detail.AXBlocks[1].ID {
				t.Errorf("focus %+v, want role %s on the second block", focus, c.stored)
			}
		})
	}

	// 同一份 macOS 内容，带不带平台无关的角色都是同一份：换一个 Node 之后不会存成两份。
	one := func(n int, neutral string) *amaiv1.SealedBatch {
		batch := it.Batch(n, float64(n), it.SurfaceSpec{Title: "同一个窗口", Lines: []string{"普通的一行"}, AX: []string{"草稿"}})
		batch.Surfaces[0].Accessibility.Blocks[0].PlatformRole, batch.Surfaces[0].Accessibility.Blocks[0].Role = "AXTextField", neutral
		return batch
	}
	expectDisposition(t, h.one(ctx, "s1", it.Record(101, one(101, ""))), dStored, "")
	expectDisposition(t, h.one(ctx, "s1", it.Record(102, one(102, "text_field"))), dStored, "")
	first, second := h.observation(it.SurfaceID(101, 0)), h.observation(it.SurfaceID(102, 0))
	if first.AXBlocks[0].ID != second.AXBlocks[0].ID {
		t.Errorf("the same macOS content was stored twice: blocks %d and %d", first.AXBlocks[0].ID, second.AXBlocks[0].ID)
	}
}

// MARK: 内容引用

func TestContentRefs_ReuseByHashIsEquivalentToResendingInline(t *testing.T) {
	h := newHarness(t)
	ctx := h.device("dev-a")
	lines := []string{"会议纪要", "password: hidden", "第三行"}
	ax := []string{"侧边栏", "正文"}
	original := it.Batch(1, 10, it.SurfaceSpec{Title: "文档", Lines: lines, AX: ax})
	textHash := it.TextContentHash(original.Surfaces[0].Text.Blocks)
	axHash := it.AXContentHash(original.Surfaces[0].Accessibility.Blocks)
	expectDisposition(t, h.one(ctx, "s1", it.Record(1, original)), dStored, "")
	before, _ := h.store.Statistics(ctxBg)

	// 同一个上下文里按哈希沿用：保存，没有任何新的内容行或内容块。
	expectDisposition(t, h.one(ctx, "s1", it.Record(2, it.Batch(2, 20, it.SurfaceSpec{Title: "文档", TextRef: textHash, AXRef: axHash}))), dStored, "")
	after, _ := h.store.Statistics(ctxBg)
	if after.Contents != before.Contents || after.Blocks != before.Blocks || after.Observations != before.Observations+1 {
		t.Fatalf("a reference in the same context created content: before %+v after %+v", before, after)
	}
	reused := h.observation(it.SurfaceID(2, 0))
	if strings.Join(blockTexts(reused.Blocks), "|") != strings.Join(lines, "|") || strings.Join(blockTexts(reused.AXBlocks), "|") != strings.Join(ax, "|") ||
		reused.OCRState != "reused" || reused.AXState != "reused" {
		t.Fatalf("reused observation %+v", reused)
	}

	// 标题变了（另一个上下文）：引用照样成立，结果与内联重发逐项相同。
	expectDisposition(t, h.one(ctx, "s1", it.Record(3, it.Batch(3, 30, it.SurfaceSpec{Title: "文档 — 已编辑", TextRef: textHash, AXRef: axHash}))), dStored, "")
	inline := it.Batch(4, 40, it.SurfaceSpec{Title: "文档 — 已编辑", Lines: lines, AX: ax})
	inline.Surfaces[0].Text.State, inline.Surfaces[0].Accessibility.State = amaiv1.TextContent_STATE_REUSED, "reused"
	withRef, _ := h.store.Statistics(ctxBg)
	expectDisposition(t, h.one(ctx, "s1", it.Record(4, inline)), dStored, "")
	withInline, _ := h.store.Statistics(ctxBg)
	if withInline.Contents != withRef.Contents || withInline.Blocks != withRef.Blocks {
		t.Fatalf("the inline resend did not dedupe against the resolved reference: %+v vs %+v", withRef, withInline)
	}
	byRef, byInline := h.observation(it.SurfaceID(3, 0)), h.observation(it.SurfaceID(4, 0))
	for i := range byRef.Blocks {
		a, b := byRef.Blocks[i], byInline.Blocks[i]
		if a.ID != b.ID || a.Text != b.Text {
			t.Fatalf("block %d differs: %+v vs %+v", i, a, b)
		}
	}
	// L4 不因沿用而放开：带凭据字样的那一行在新的上下文里仍是 L4。
	if level := byRef.Blocks[1].PrivacyLevel; level == nil || *level != domain.CloudProhibited {
		t.Fatalf("a resolved L4 block was stored below L4: %+v", byRef.Blocks[1])
	}
}

func TestContentRefs_UnknownHashesAskForAnInlineResend(t *testing.T) {
	h := newHarness(t)
	ctxA, ctxB := h.device("dev-a"), h.device("dev-b")
	lines := []string{"只在设备 A 上出现过的内容"}
	original := it.Batch(1, 10, it.SurfaceSpec{Lines: lines})
	hash := it.TextContentHash(original.Surfaces[0].Text.Blocks)
	expectDisposition(t, h.one(ctxA, "sa", it.Record(1, original)), dStored, "")

	// Hub 没见过的哈希。
	unknown := strings.Repeat("ab", 16)
	result := h.one(ctxA, "sa", it.Record(2, it.Batch(2, 20, it.SurfaceSpec{TextRef: unknown})))
	expectDisposition(t, result, dRetry, reasonUnknownContent)
	if got := result.GetUnknownContentHashes(); len(got) != 1 || got[0] != unknown {
		t.Fatalf("unknown hashes %v", got)
	}
	if h.ack("sa") != 1 || h.observation(it.SurfaceID(2, 0)) != nil {
		t.Fatal("a batch with an unknown reference was stored or acknowledged")
	}
	// 别的设备上报过的内容：对这台设备来说同样是"不认识"（一台设备不能把别的设备的内容挂到自己名下）。
	result = h.one(ctxB, "sb", it.Record(1, it.Batch(3, 30, it.SurfaceSpec{TextRef: hash})))
	expectDisposition(t, result, dRetry, reasonUnknownContent)
	// 内联重发：保存。
	expectDisposition(t, h.one(ctxB, "sb", it.Record(1, it.Batch(3, 30, it.SurfaceSpec{Lines: lines}))), dStored, "")
	// 此后这台设备可以引用它了。
	expectDisposition(t, h.one(ctxB, "sb", it.Record(2, it.Batch(4, 40, it.SurfaceSpec{TextRef: hash}))), dStored, "")

	// 内容被用户删除之后，引用不再成立。
	h.erase(0, 100)
	result = h.one(ctxA, "sa", it.Record(3, it.Batch(5, 500, it.SurfaceSpec{TextRef: hash})))
	expectDisposition(t, result, dRetry, reasonUnknownContent)
}

// MARK: 事后识别

func TestDeferred_CompletionFillsTheTextOnceAndInAnyOrder(t *testing.T) {
	h := newHarness(t)
	ctx := h.device("dev-a")
	img := it.PNG(1)
	deferred := func() *amaiv1.StreamRecord {
		return it.Record(1, it.Batch(1, 10, it.SurfaceSpec{Title: "视频", Deferred: true, AX: []string{"播放"}}))
	}
	completion := func() *amaiv1.StreamRecord {
		return it.CompletionRecord(2, it.SurfaceID(1, 0), []string{"事后识别的一行", "又一行"}, img)
	}
	// 补写先到（乱序），它的批次还没有结论：稍后重试，不记结论。
	expectDisposition(t, h.one(ctx, "s1", completion()), dRetry, reasonAwaitingBatch)
	if h.ack("s1") != 0 {
		t.Fatalf("ack %d", h.ack("s1"))
	}
	// 批次到了：以"待识别"入库，辅助功能的文字立即可用。
	expectDisposition(t, h.one(ctx, "s1", deferred()), dStored, "")
	detail := h.observation(it.SurfaceID(1, 0))
	if detail.OCRState != "deferred" || len(detail.Blocks) != 0 || len(detail.AXBlocks) != 1 {
		t.Fatalf("deferred observation %+v", detail)
	}
	// 补写带图像，图像还没上传：稍后重试。
	result := h.one(ctx, "s1", completion())
	expectDisposition(t, result, dRetry, reasonMissingBlobs)
	if len(result.GetMissingBlobs()) != 1 || h.observation(it.SurfaceID(1, 0)).OCRState != "deferred" {
		t.Fatalf("result %+v", result)
	}
	h.stage(img)
	expectDisposition(t, h.one(ctx, "s1", completion()), dStored, "")
	detail = h.observation(it.SurfaceID(1, 0))
	if detail.OCRState != "fresh" || strings.Join(blockTexts(detail.Blocks), "|") != "事后识别的一行|又一行" {
		t.Fatalf("completed observation %+v", detail)
	}
	if got := ownerImage(t, h, it.SurfaceID(1, 0)); got == nil || got.Status != store.ImageAvailable {
		t.Fatalf("image %+v", got)
	}
	if h.ack("s1") != 2 {
		t.Fatalf("ack %d", h.ack("s1"))
	}
	// 重发补写：重复，内容不变。
	expectDisposition(t, h.one(ctx, "s1", completion()), dDuplicate, "")
	// 重发批次（仍然声明"待识别"）：重复，已经补上的文字不被冲掉。
	expectDisposition(t, h.one(ctx, "s1", deferred()), dDuplicate, "")
	if got := h.observation(it.SurfaceID(1, 0)); got.OCRState != "fresh" || len(got.Blocks) != 2 {
		t.Fatalf("a resend undid the completion: %+v", got)
	}
}

func TestDeferred_CompletionsWithoutATargetGetAConclusion(t *testing.T) {
	h := newHarness(t)
	ctxA, ctxB := h.device("dev-a"), h.device("dev-b")
	// 批次被永久拒绝了（它不会再来）：它的补写在前面的序号都有结论之后被丢弃，不无限重试。
	rejected := it.Batch(1, 10, it.SurfaceSpec{Deferred: true})
	rejected.RedactionVersion = 1
	expectDisposition(t, h.one(ctxA, "sa", it.Record(1, rejected)), dRejected, reasonRedactionOld)
	expectDisposition(t, h.one(ctxA, "sa", it.CompletionRecord(2, it.SurfaceID(1, 0), []string{"文字"}, nil)), dDropped, reasonSurfaceGone)
	if h.ack("sa") != 2 {
		t.Fatalf("ack %d", h.ack("sa"))
	}
	// 给别的设备的面补写：永久拒绝，那个面不受影响。
	expectDisposition(t, h.one(ctxA, "sa", it.Record(3, it.Batch(3, 30, it.SurfaceSpec{Deferred: true}))), dStored, "")
	expectDisposition(t, h.one(ctxB, "sb", it.CompletionRecord(1, it.SurfaceID(3, 0), []string{"别人写的"}, nil)), dRejected, reasonSurfaceNotOwned)
	if got := h.observation(it.SurfaceID(3, 0)); got.OCRState != "deferred" {
		t.Fatalf("another device completed this observation: %+v", got)
	}
	// 补写必须给出结论：仍然"待识别"的不是补写。
	bad := it.CompletionRecord(4, it.SurfaceID(3, 0), nil, nil)
	bad.GetRecognition().Text.State = amaiv1.TextContent_STATE_DEFERRED
	expectDisposition(t, h.one(ctxA, "sa", bad), dRejected, reasonTextState)
	// 设备报告识别失败：等待结束，状态如实记下。
	failed := it.CompletionRecord(5, it.SurfaceID(3, 0), nil, nil)
	failed.GetRecognition().Text = &amaiv1.TextContent{State: amaiv1.TextContent_STATE_FAILED, Reason: "raw_expired"}
	expectDisposition(t, h.one(ctxA, "sa", failed), dStored, "")
	states, _ := h.store.ObservationIngestStates(ctxBg, []string{it.SurfaceID(3, 0)})
	if state := states[store.CanonicalID(it.SurfaceID(3, 0))]; state.OCRState != "failed:raw_expired" || state.AwaitingRecognition {
		t.Fatalf("state %+v", state)
	}
}

// MARK: 身份

func TestIdentity_ComesFromTheConnectionOnly(t *testing.T) {
	h := newHarness(t)
	ctxA, ctxB := h.device("dev-a"), h.device("dev-b")

	// 没有经过认证的 context。
	_, err := h.trySubmit(ctxBg, "s1", 0, it.Record(1, plain(1)))
	if connect.CodeOf(err) != connect.CodeUnauthenticated {
		t.Fatalf("unauthenticated submit: %v", err)
	}
	// 只有 owner 角色的设备不能上报。
	viewer := h.device("dev-viewer", auth.RoleOwner)
	_, err = h.trySubmit(viewer, "s1", 0, it.Record(1, plain(1)))
	if connect.CodeOf(err) != connect.CodePermissionDenied {
		t.Fatalf("owner-only submit: %v", err)
	}
	_, err = h.svc.GetStreamState(viewer, connect.NewRequest(&amaiv1.GetStreamStateRequest{StreamId: "s1"}))
	if connect.CodeOf(err) != connect.CodePermissionDenied {
		t.Fatalf("owner-only stream state: %v", err)
	}

	// 数据落在认证得出的设备名下。
	expectDisposition(t, h.one(ctxA, "sa", it.Record(1, plain(1))), dStored, "")
	if got := h.observation(it.SurfaceID(1, 0)); got.DeviceID != "dev-a" {
		t.Fatalf("device %q", got.DeviceID)
	}
	// 一个流只属于开始它的那台设备：别的设备不能往里写，也读不到它的状态。
	_, err = h.trySubmit(ctxB, "sa", 0, it.Record(2, plain(2)))
	if connect.CodeOf(err) != connect.CodePermissionDenied {
		t.Fatalf("foreign stream: %v", err)
	}
	state, err := h.svc.GetStreamState(ctxB, connect.NewRequest(&amaiv1.GetStreamStateRequest{StreamId: "sa"}))
	if err != nil || state.Msg.GetContiguousAck() != 0 || len(state.Msg.GetReceivedAboveAck()) != 0 {
		t.Fatalf("foreign stream state: %+v %v", state, err)
	}
	if h.ack("sa") != 1 || h.observation(it.SurfaceID(2, 0)) != nil {
		t.Fatal("a foreign device wrote into the stream")
	}
	// 面的标识已经被别的设备的批次占用：永久拒绝，原来的数据不变。
	clash := it.Batch(50, 500, it.SurfaceSpec{Lines: []string{"冒名的内容"}})
	clash.Surfaces[0].SurfaceId = it.SurfaceID(1, 0)
	expectDisposition(t, h.one(ctxB, "sb", it.Record(1, clash)), dRejected, reasonSurfaceIDConflict)
	if got := h.observation(it.SurfaceID(1, 0)); got.DeviceID != "dev-a" || got.Blocks[0].Text != "第一行" {
		t.Fatalf("the original observation changed: %+v", got)
	}
	// 同一个批次标识由另一台设备重发、还想顺带给那个面附图：批次是"重复"，图像不会附到别人的面上。
	img := it.PNG(9)
	h.stage(img)
	replay := plain(1)
	replay.Surfaces[0].Image = img.Ref()
	expectDisposition(t, h.one(ctxB, "sb", it.Record(2, replay)), dRejected, reasonSurfaceIDConflict)
	if got := ownerImage(t, h, it.SurfaceID(1, 0)); got != nil && got.Status == store.ImageAvailable {
		t.Fatal("another device attached an image to this observation")
	}
}

func TestIdentity_ARevokedDeviceCannotWrite(t *testing.T) {
	h := newHarness(t)
	ctx := h.device("dev-a")
	expectDisposition(t, h.one(ctx, "s1", it.Record(1, plain(1))), dStored, "")
	if err := h.store.RevokeDevice(ctxBg, "dev-a", testNow); err != nil {
		t.Fatal(err)
	}
	// 即使令牌层还没来得及拦住，存储层也拒绝；整个请求失败，而不是把记录记成"永久拒绝"让设备删掉。
	_, err := h.trySubmit(ctx, "s1", 0, it.Record(2, plain(2)))
	if connect.CodeOf(err) != connect.CodePermissionDenied {
		t.Fatalf("revoked device: %v", err)
	}
	if h.ack("s1") != 1 {
		t.Fatalf("ack %d", h.ack("s1"))
	}
}

// MARK: 并发

// 同一个流的并发请求：每条记录恰好被保存一次，其余都是"重复"；每个响应里的水位都不超过当时已有结论的范围。
// 不同设备同时进行，互不影响。
func TestConcurrency_RequestsToOneStreamAreSerialized(t *testing.T) {
	h := newHarness(t)
	const devices, records, workers = 3, 30, 6
	var wg sync.WaitGroup
	storedCount := make([]map[int64]int, devices)
	var mu sync.Mutex
	for d := 0; d < devices; d++ {
		deviceID := "dev-" + string(rune('a'+d))
		ctx := h.device(deviceID)
		storedCount[d] = map[int64]int{}
		for w := 0; w < workers; w++ {
			wg.Add(1)
			go func() {
				defer wg.Done()
				// 每个 worker 以不同的步长走一遍全部序号，彼此大量重叠。
				for i := 0; i < records; i++ {
					seq := int64((i*(w+1)+w)%records + 1)
					n := d*1000 + int(seq)
					response, err := h.trySubmit(ctx, "stream-"+deviceID, 0, it.Record(seq, plain(n)))
					if err != nil {
						t.Errorf("submit: %v", err)
						return
					}
					result := response.GetResults()[0]
					mu.Lock()
					if result.GetDisposition() == dStored {
						storedCount[d][seq]++
					} else if result.GetDisposition() != dDuplicate {
						t.Errorf("seq %d: %v", seq, result.GetDisposition())
					}
					mu.Unlock()
					if response.GetContiguousAck() > records {
						t.Errorf("ack %d beyond the last record", response.GetContiguousAck())
					}
				}
			}()
		}
	}
	wg.Wait()
	for d := 0; d < devices; d++ {
		deviceID := "dev-" + string(rune('a'+d))
		for seq := int64(1); seq <= records; seq++ {
			if storedCount[d][seq] != 1 {
				t.Fatalf("device %d seq %d was stored %d times", d, seq, storedCount[d][seq])
			}
		}
		if ack := h.ack("stream-" + deviceID); ack != records {
			t.Fatalf("device %d ack %d", d, ack)
		}
	}
	stats, _ := h.store.Statistics(ctxBg)
	if stats.Captures != devices*records {
		t.Fatalf("captures %d", stats.Captures)
	}
}

// MARK: 日志

// 提交含独特字符串的批次（保存、拒绝、重试、复检各一遍）之后，摄入层的日志里不出现它们。
func TestLogs_NeverContainContent(t *testing.T) {
	h := newHarness(t)
	ctx := h.device("dev-a")
	canaries := []string{"CANARY-TITLE-7731", "CANARY-TEXT-9142", "CANARY-AX-5520", "CANARY-APP-3318", "CANARY-DETAIL-6604"}
	build := func(n int) *amaiv1.SealedBatch {
		b := it.Batch(n, float64(n)*10, it.SurfaceSpec{
			App: canaries[3], Title: canaries[0], Lines: []string{canaries[1], "key " + unredactedSecret}, AX: []string{canaries[2]},
		})
		b.Trigger.Detail = canaries[4]
		return b
	}
	h.one(ctx, "s1", it.Record(1, build(1)))
	rejected := build(2)
	rejected.RedactionVersion = 1
	h.one(ctx, "s1", it.Record(2, rejected))
	retry := build(3)
	retry.L4RulesVersion = "rules-99"
	h.one(ctx, "s1", it.Record(3, retry))
	missing := build(4)
	missing.Surfaces[0].Image = it.PNG(1).Ref()
	h.one(ctx, "s1", it.Record(4, missing))
	ahead := build(5)
	ahead.Time.WallTime = timestamppb.New(testNow.Add(3 * time.Hour))
	h.one(ctx, "s1", it.Record(5, ahead))

	logs := h.logs.String()
	if logs == "" {
		t.Fatal("nothing was logged; the scan would be vacuous")
	}
	for _, canary := range append(canaries, "CANARYZx9") {
		if strings.Contains(logs, canary) {
			t.Fatalf("the log contains %q:\n%s", canary, logs)
		}
	}
	for name := range h.svc.Counters() {
		for _, canary := range canaries {
			if strings.Contains(name, canary) {
				t.Fatalf("a counter name contains content: %q", name)
			}
		}
	}
}

// 没有声明 L4 规则版本的补写按"没有做过 L4 判定"处理：补上的文字按 L4 保存（与批次相同的 fail-closed 规则，
// 存储层不变式 3）。声明了版本的补写按普通内容保存。
func TestDeferred_ACompletionWithoutRuleVersionsIsStoredAsL4(t *testing.T) {
	h := newHarness(t)
	ctxA := h.device("dev-a")
	expectDisposition(t, h.one(ctxA, "sa", it.Record(1, it.Batch(1, 10, it.SurfaceSpec{Deferred: true}))), dStored, "")
	expectDisposition(t, h.one(ctxA, "sa", it.Record(2, it.Batch(2, 20, it.SurfaceSpec{Deferred: true}))), dStored, "")

	undeclared := it.CompletionRecord(3, it.SurfaceID(1, 0), []string{"没有声明版本的一行"}, nil)
	undeclared.GetRecognition().L4RulesVersion = ""
	undeclared.GetRecognition().RedactionVersion = 0
	expectDisposition(t, h.one(ctxA, "sa", undeclared), dStored, "")
	declared := it.CompletionRecord(4, it.SurfaceID(2, 0), []string{"声明了版本的一行"}, nil)
	expectDisposition(t, h.one(ctxA, "sa", declared), dStored, "")

	check := func(id, text string, wantL4 bool) {
		t.Helper()
		detail := h.observation(id)
		if detail == nil || len(detail.Blocks) != 1 || detail.Blocks[0].Text != text {
			t.Fatalf("%s: blocks %+v", id, detail)
		}
		level := detail.Blocks[0].PrivacyLevel
		isL4 := level != nil && *level == domain.CloudProhibited
		if isL4 != wantL4 {
			t.Fatalf("%s: level %v, want L4 = %v", id, level, wantL4)
		}
	}
	check(it.SurfaceID(1, 0), "没有声明版本的一行", true)
	check(it.SurfaceID(2, 0), "声明了版本的一行", false)

	// 只声明了 L4 版本、而且比 Hub 认识的新：稍后重试（提示升级 Hub）。
	newer := it.CompletionRecord(5, it.SurfaceID(2, 0), []string{"x"}, nil)
	newer.GetRecognition().RedactionVersion = 0
	newer.GetRecognition().L4RulesVersion = "rules-999"
	if got := h.one(ctxA, "sa", newer); got.GetDisposition() != amaiv1.RecordResult_DISPOSITION_RETRY_LATER {
		t.Fatalf("disposition %v", got.GetDisposition())
	}
}
