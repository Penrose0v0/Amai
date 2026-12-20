package ingest

import (
	"context"
	"fmt"
	"math/rand/v2"
	"testing"

	amaiv1 "github.com/Penrose0v0/Amai/src/hub/gen/amai/v1"
	it "github.com/Penrose0v0/Amai/src/hub/internal/ingest/ingesttest"
)

// 性质测试：对随机生成的"提交、重发、乱序、拆分成不同请求、中途失败后重试"的序列，
// 存储的最终状态与按序各提交一次相同，水位正确。
//
// 做法：一个模拟的 Client（simClient）持有一条发件流的全部记录，按协议行事——
// 只依据 Host 的逐条结论把记录标为完成；缺图像时上传后重发；引用的内容 Host 不认识时改为内联重发；其余的重试。
// 同一个 Client 以两种方式各跑一遍：按序、每条一次（参照）；随机乱序、拆分、重发，并让存储随机失败（被测）。

// simRecord 是发件流里的一条记录。
type simRecord struct {
	seq int64
	// build 生成这条记录；inline 为 true 时不用内容引用。
	build  func(inline bool) *amaiv1.StreamRecord
	images []*it.Image
	// done：Host 给过结论。inline：Host 说过不认识它引用的内容。
	done   bool
	inline bool
	final  amaiv1.RecordResult_Disposition
}

type scenario struct {
	records    []*simRecord
	surfaceIDs []string
	// erase：开始之前用户已经删除的时间段（秒）。
	eraseFrom, eraseTo float64
	lastSeq            int64
}

// newScenario 生成一条发件流。种类：普通批次、带图像的批次、沿用更早内容的批次、待事后识别的批次与它的补写、
// 缺口、会被永久拒绝的批次、落在已删除时间段里的批次、被跳过的批次。
func newScenario(rng *rand.Rand, size int) *scenario {
	s := &scenario{}
	pool := []string{"会议纪要", "password: hidden", "第三行", "another line", "购物清单", "TODO 写测试"}
	lines := func() []string {
		n := 1 + rng.IntN(3)
		out := make([]string, n)
		for i := range out {
			out[i] = pool[rng.IntN(len(pool))]
		}
		return out
	}
	// 被删除的时间段落在流的中间。
	s.eraseFrom, s.eraseTo = float64(size)*10*0.4, float64(size)*10*0.5
	type earlier struct {
		lines []string
		hash  string
	}
	var contents []earlier
	type pendingCompletion struct {
		surface string
		n       int
	}
	var completions []pendingCompletion
	seq := int64(0)
	next := func() int64 { seq++; return seq }
	add := func(r *simRecord) { s.records = append(s.records, r) }

	for n := 1; seq < int64(size); n++ {
		seconds := float64(n) * 10
		title := fmt.Sprintf("窗口 %d", rng.IntN(3))
		window := uint32(7 + rng.IntN(3))
		switch kind := rng.IntN(100); {
		case kind < 30: // 普通批次
			l := lines()
			batch := it.Batch(n, seconds, it.SurfaceSpec{Title: title, Lines: l, AX: []string{"工具栏"}, WindowID: window})
			contents = append(contents, earlier{lines: l, hash: it.TextContentHash(batch.Surfaces[0].Text.Blocks)})
			s.surfaceIDs = append(s.surfaceIDs, it.SurfaceID(n, 0))
			sq := next()
			add(&simRecord{seq: sq, build: func(bool) *amaiv1.StreamRecord {
				return it.Record(sq, it.Batch(n, seconds, it.SurfaceSpec{Title: title, Lines: l, AX: []string{"工具栏"}, WindowID: window}))
			}})
		case kind < 48: // 带图像的批次（每张图像都不同：同屏去重与到达顺序有关，另有专门的测试）
			l := lines()
			img, second := it.PNG(n), it.PNG(n+100000)
			withheld := ""
			if rng.IntN(4) == 0 {
				withheld = "masking_failed"
			}
			s.surfaceIDs = append(s.surfaceIDs, it.SurfaceID(n, 0), it.SurfaceID(n, 1))
			sq := next()
			add(&simRecord{seq: sq, images: []*it.Image{img, second}, build: func(bool) *amaiv1.StreamRecord {
				spec := it.SurfaceSpec{Title: title, Lines: []string{"副屏"}, WindowID: window + 10, Image: second}
				if withheld != "" {
					spec.Image, spec.ImageWithheld = nil, withheld
				}
				return it.Record(sq, it.Batch(n, seconds, it.SurfaceSpec{Title: title, Lines: l, WindowID: window, Image: img}, spec))
			}})
		case kind < 62 && len(contents) > 0: // 沿用更早的内容
			ref := contents[rng.IntN(len(contents))]
			s.surfaceIDs = append(s.surfaceIDs, it.SurfaceID(n, 0))
			sq := next()
			add(&simRecord{seq: sq, build: func(inline bool) *amaiv1.StreamRecord {
				if !inline {
					return it.Record(sq, it.Batch(n, seconds, it.SurfaceSpec{Title: title, TextRef: ref.hash, WindowID: window}))
				}
				batch := it.Batch(n, seconds, it.SurfaceSpec{Title: title, Lines: ref.lines, WindowID: window})
				batch.Surfaces[0].Text.State = amaiv1.TextContent_STATE_REUSED
				return it.Record(sq, batch)
			}})
		case kind < 72: // 待事后识别
			s.surfaceIDs = append(s.surfaceIDs, it.SurfaceID(n, 0))
			sq := next()
			add(&simRecord{seq: sq, build: func(bool) *amaiv1.StreamRecord {
				return it.Record(sq, it.Batch(n, seconds, it.SurfaceSpec{Title: title, Deferred: true, AX: []string{"播放"}, WindowID: window}))
			}})
			completions = append(completions, pendingCompletion{surface: it.SurfaceID(n, 0), n: n})
		case kind < 80 && len(completions) > 0: // 补写（针对更早的一条待识别）
			i := rng.IntN(len(completions))
			target := completions[i]
			completions = append(completions[:i], completions[i+1:]...)
			l := lines()
			var img *it.Image
			var images []*it.Image
			if rng.IntN(2) == 0 {
				img = it.PNG(target.n + 200000)
				images = []*it.Image{img}
			}
			sq := next()
			add(&simRecord{seq: sq, images: images, build: func(bool) *amaiv1.StreamRecord {
				return it.CompletionRecord(sq, target.surface, l, img)
			}})
		case kind < 87: // 缺口
			from := next()
			to := from
			for extra := rng.IntN(3); extra > 0; extra-- {
				to = next()
			}
			add(&simRecord{seq: to, build: func(bool) *amaiv1.StreamRecord { return it.GapRecord(from, to) }})
		case kind < 92: // 会被永久拒绝
			sq := next()
			add(&simRecord{seq: sq, build: func(bool) *amaiv1.StreamRecord {
				batch := it.Batch(n, seconds, it.SurfaceSpec{Title: title, Lines: []string{"不会被保存"}})
				batch.RedactionVersion = 1
				return it.Record(sq, batch)
			}})
			s.surfaceIDs = append(s.surfaceIDs, it.SurfaceID(n, 0))
		case kind < 96: // 被跳过的批次
			sq := next()
			add(&simRecord{seq: sq, build: func(bool) *amaiv1.StreamRecord {
				batch := it.Batch(n, seconds)
				batch.SkipReason = "locked"
				return it.Record(sq, batch)
			}})
		default: // 时间落在已删除的时间段里
			sq := next()
			when := s.eraseFrom + rng.Float64()*(s.eraseTo-s.eraseFrom)
			img := it.PNG(n + 300000)
			s.surfaceIDs = append(s.surfaceIDs, it.SurfaceID(n, 0))
			add(&simRecord{seq: sq, images: []*it.Image{img}, build: func(bool) *amaiv1.StreamRecord {
				return it.Record(sq, it.Batch(n, when, it.SurfaceSpec{Title: title, Lines: []string{"已删除时段里的内容"}, Image: img}))
			}})
		}
	}
	s.lastSeq = seq
	return s
}

// clone 复制一份发件流（两次运行各用各的状态）。
func (s *scenario) clone() *scenario {
	out := *s
	out.records = make([]*simRecord, len(s.records))
	for i, r := range s.records {
		copied := *r
		out.records[i] = &copied
	}
	return &out
}

// simClient 是按协议行事的 Client。
type simClient struct {
	t        *testing.T
	h        *harness
	ctx      context.Context
	stream   string
	scenario *scenario
	// lastAck：上一次响应里的水位。sentMax：发出过的最大序号。tombstoneAck：已处理到的墓碑编号。
	lastAck, sentMax, tombstoneAck int64
	requests                       int
}

// send 发出一个请求并按结果更新发件流。请求整体失败（Host 不可用）时什么都不变，之后重试。
func (c *simClient) send(records []*simRecord) {
	c.t.Helper()
	wire := make([]*amaiv1.StreamRecord, len(records))
	for i, r := range records {
		wire[i] = r.build(r.inline)
		c.sentMax = max(c.sentMax, r.seq)
	}
	c.requests++
	response, err := c.h.trySubmit(c.ctx, c.stream, c.tombstoneAck, wire...)
	if err != nil {
		return
	}
	if len(response.GetResults()) != len(records) {
		c.t.Fatalf("%d results for %d records", len(response.GetResults()), len(records))
	}
	for i, result := range response.GetResults() {
		r := records[i]
		switch result.GetDisposition() {
		case dStored, dDuplicate, dDropped, dRejected:
			if !r.done {
				r.done, r.final = true, result.GetDisposition()
			}
		case dRetry:
			for _, sha := range result.GetMissingBlobs() {
				found := false
				for _, img := range r.images {
					if img.SHA256 == sha {
						c.h.stage(img)
						found = true
					}
				}
				if !found {
					c.t.Fatalf("seq %d: the host asked for an image this record does not reference", r.seq)
				}
			}
			if len(result.GetUnknownContentHashes()) > 0 {
				r.inline = true
			}
		default:
			c.t.Fatalf("seq %d: unspecified disposition", r.seq)
		}
	}
	// 水位只前进不后退，也不会越过从未发出过的序号。
	ack := response.GetContiguousAck()
	if ack < c.lastAck {
		c.t.Fatalf("the watermark went backwards: %d after %d", ack, c.lastAck)
	}
	if ack > c.sentMax {
		c.t.Fatalf("the watermark (%d) is beyond anything ever sent (%d)", ack, c.sentMax)
	}
	c.lastAck = ack
	// 协议允许 Client 依据水位删除本地记录：序号不大于水位的都算完成，即使它自己的那次响应丢了。
	for _, r := range c.scenario.records {
		if !r.done && r.seq <= ack {
			r.done = true
		}
	}
	for _, tombstone := range response.GetTombstones() {
		c.tombstoneAck = max(c.tombstoneAck, tombstone.GetSeq())
	}
}

func (c *simClient) pending() []*simRecord {
	var out []*simRecord
	for _, r := range c.scenario.records {
		if !r.done {
			out = append(out, r)
		}
	}
	return out
}

// runInOrder：按序、一条一个请求；只在协议要求时重发（缺图像、内容不认识、补写在等它的批次）。
func (c *simClient) runInOrder() {
	c.t.Helper()
	for _, r := range c.scenario.records {
		for attempt := 0; !r.done; attempt++ {
			if attempt > 4 {
				c.t.Fatalf("seq %d did not settle in order", r.seq)
			}
			c.send([]*simRecord{r})
		}
	}
}

// runChaotically：随机挑一部分还没完成的记录（偶尔混进已经完成的），打乱顺序，拆成随机大小的请求。
func (c *simClient) runChaotically(rng *rand.Rand) {
	c.t.Helper()
	for round := 0; len(c.pending()) > 0; round++ {
		if round > 5000 {
			c.t.Fatalf("%d records never settled", len(c.pending()))
		}
		var chosen []*simRecord
		for _, r := range c.scenario.records {
			switch {
			case !r.done && rng.IntN(3) == 0:
				chosen = append(chosen, r)
			case r.done && rng.IntN(25) == 0:
				chosen = append(chosen, r)
			}
		}
		rng.Shuffle(len(chosen), func(i, j int) { chosen[i], chosen[j] = chosen[j], chosen[i] })
		for len(chosen) > 0 {
			n := 1 + rng.IntN(min(len(chosen), 6))
			// 偶尔在同一个请求里把同一条记录发两遍。
			request := chosen[:n]
			if rng.IntN(10) == 0 {
				request = append(append([]*simRecord{}, request...), request[0])
			}
			c.send(request)
			chosen = chosen[n:]
		}
	}
}

func runScenario(t *testing.T, s *scenario, chaos *rand.Rand, faultRate float64) (*harness, *simClient) {
	t.Helper()
	h := newHarnessWith(t, chaos != nil)
	ctx := h.device("dev-a")
	h.erase(s.eraseFrom, s.eraseTo)
	client := &simClient{t: t, h: h, ctx: ctx, stream: "s1", scenario: s}
	if chaos == nil {
		client.runInOrder()
		return h, client
	}
	h.faults.reset(func(int, string) faultMode {
		switch roll := chaos.Float64(); {
		case roll < faultRate/2:
			return failBefore
		case roll < faultRate:
			return failAfter
		}
		return noFault
	})
	client.runChaotically(chaos)
	h.faults.reset(nil)
	return h, client
}

// finish 是两次运行共同的收尾：确认墓碑，检查水位与设备的墓碑确认位置。
func finish(t *testing.T, h *harness, c *simClient) {
	t.Helper()
	response, err := h.trySubmit(c.ctx, c.stream, c.tombstoneAck)
	if err != nil {
		t.Fatal(err)
	}
	if response.GetContiguousAck() != c.scenario.lastSeq {
		t.Fatalf("final watermark %d, want %d", response.GetContiguousAck(), c.scenario.lastSeq)
	}
	if len(response.GetTombstones()) != 0 {
		t.Fatalf("unacknowledged tombstones remain: %+v", response.GetTombstones())
	}
	state, _ := h.store.StreamState(ctxBg, c.stream)
	if state == nil || len(state.ArrivedAbove) != 0 {
		t.Fatalf("arrivals left above the watermark: %+v", state)
	}
}

func TestProperty_AnyDeliveryOrderConvergesToTheInOrderState(t *testing.T) {
	seeds := 40
	if testing.Short() {
		seeds = 8
	}
	for seed := 1; seed <= seeds; seed++ {
		t.Run(fmt.Sprintf("seed-%d", seed), func(t *testing.T) {
			t.Parallel()
			template := newScenario(rand.New(rand.NewPCG(uint64(seed), 1)), 30+seed%25)

			reference, referenceClient := runScenario(t, template.clone(), nil, 0)
			finish(t, reference, referenceClient)
			want := snapshot(t, reference.store, template.surfaceIDs)

			// 故障率随种子变化：从没有故障到每五次存储调用失败一次。
			chaos := rand.New(rand.NewPCG(uint64(seed), 2))
			subject, subjectClient := runScenario(t, template.clone(), chaos, float64(seed%5)*0.05)
			finish(t, subject, subjectClient)
			got := snapshot(t, subject.store, template.surfaceIDs)
			if got != want {
				t.Fatalf("the final state differs from the in-order run (%d requests)\n--- in order\n%s--- chaotic\n%s",
					subjectClient.requests, want, got)
			}

			// 每条记录的结论与按序运行相同（已保存的可能被报告成重复——那是同一条记录的重发）。
			for i, r := range subjectClient.scenario.records {
				ref := referenceClient.scenario.records[i].final
				// final 为零值：这条记录是依据水位完成的（它自己的响应因为注入的故障丢了）。
				same := r.final == ref || r.final == 0 || (ref == dStored && r.final == dDuplicate)
				if !same {
					t.Errorf("seq %d: concluded %v, in order it was %v", r.seq, r.final, ref)
				}
			}

			// 全部重发一遍：没有任何东西改变，被删除的不复活。
			for _, r := range subjectClient.scenario.records {
				r.inline = false
				result := subject.one(subjectClient.ctx, "s1", r.build(false))
				if result.GetDisposition() == dStored {
					t.Errorf("seq %d was stored again on a full replay", r.seq)
				}
			}
			if again := snapshot(t, subject.store, template.surfaceIDs); again != want {
				t.Fatalf("a full replay changed the store\n--- before\n%s--- after\n%s", want, again)
			}
			// 被删除时间段里没有任何感知数据。
			has, err := subject.store.HasRecordedContent(ctxBg, it.At(template.eraseFrom), it.At(template.eraseTo))
			if err != nil {
				t.Fatal(err)
			}
			if has {
				t.Fatal("content exists inside the erased range")
			}
		})
	}
}

// 故障：一个固定的场景里，让第 k 次存储调用失败（两种方式：没有执行就失败；执行并提交了却报告失败），
// 对每一个 k 都验证：重试到全部有结论之后，状态与没有故障时相同。每个事务边界都被覆盖到。
func TestFaults_AFailureAtEveryStoreCallIsRecoveredByRetrying(t *testing.T) {
	build := func() *scenario {
		s := &scenario{eraseFrom: 1000, eraseTo: 1100}
		imgA, imgB, imgC := it.PNG(1), it.PNG(2), it.PNG(3)
		lines := []string{"第一行", "password: hidden"}
		first := it.Batch(1, 10, it.SurfaceSpec{Title: "文档", Lines: lines})
		hash := it.TextContentHash(first.Surfaces[0].Text.Blocks)
		records := []*simRecord{
			{seq: 1, build: func(bool) *amaiv1.StreamRecord {
				return it.Record(1, it.Batch(1, 10, it.SurfaceSpec{Title: "文档", Lines: lines}))
			}},
			{seq: 2, images: []*it.Image{imgA, imgB}, build: func(bool) *amaiv1.StreamRecord {
				return it.Record(2, it.Batch(2, 20,
					it.SurfaceSpec{Title: "图一", Lines: []string{"左"}, Image: imgA, WindowID: 7},
					it.SurfaceSpec{Title: "图二", Lines: []string{"右"}, Image: imgB, WindowID: 8}))
			}},
			{seq: 3, build: func(inline bool) *amaiv1.StreamRecord {
				if inline {
					batch := it.Batch(3, 30, it.SurfaceSpec{Title: "文档 2", Lines: lines})
					batch.Surfaces[0].Text.State = amaiv1.TextContent_STATE_REUSED
					return it.Record(3, batch)
				}
				return it.Record(3, it.Batch(3, 30, it.SurfaceSpec{Title: "文档 2", TextRef: hash}))
			}},
			{seq: 4, build: func(bool) *amaiv1.StreamRecord {
				return it.Record(4, it.Batch(4, 40, it.SurfaceSpec{Title: "视频", Deferred: true}))
			}},
			{seq: 6, build: func(bool) *amaiv1.StreamRecord { return it.GapRecord(5, 6) }},
			{seq: 7, images: []*it.Image{imgC}, build: func(bool) *amaiv1.StreamRecord {
				return it.CompletionRecord(7, it.SurfaceID(4, 0), []string{"补上的文字"}, imgC)
			}},
			{seq: 8, build: func(bool) *amaiv1.StreamRecord {
				batch := it.Batch(8, 80, it.SurfaceSpec{Lines: []string{"被拒绝"}})
				batch.RedactionVersion = 1
				return it.Record(8, batch)
			}},
			{seq: 9, build: func(bool) *amaiv1.StreamRecord {
				return it.Record(9, it.Batch(9, 1050, it.SurfaceSpec{Lines: []string{"已删除时段"}}))
			}},
		}
		s.records, s.lastSeq = records, 9
		s.surfaceIDs = []string{it.SurfaceID(1, 0), it.SurfaceID(2, 0), it.SurfaceID(2, 1), it.SurfaceID(3, 0), it.SurfaceID(4, 0), it.SurfaceID(8, 0), it.SurfaceID(9, 0)}
		return s
	}

	// 没有故障的一遍：得到参照状态与存储调用的总次数。
	clean := newHarnessWith(t, true)
	cleanClient := &simClient{t: t, h: clean, ctx: clean.device("dev-a"), stream: "s1", scenario: build()}
	clean.erase(1000, 1100)
	clean.faults.reset(nil)
	cleanClient.runInOrder()
	calls := clean.faults.count()
	finish(t, clean, cleanClient)
	want := snapshot(t, clean.store, cleanClient.scenario.surfaceIDs)
	if calls < 40 {
		t.Fatalf("only %d store calls in the clean run; the scenario is not exercising the store", calls)
	}

	for _, mode := range []faultMode{failBefore, failAfter} {
		for k := 1; k <= calls; k++ {
			h := newHarnessWith(t, true)
			client := &simClient{t: t, h: h, ctx: h.device("dev-a"), stream: "s1", scenario: build()}
			h.erase(1000, 1100)
			failedMethod := ""
			h.faults.reset(func(call int, method string) faultMode {
				if call == k {
					failedMethod = method
					return mode
				}
				return noFault
			})
			// 按序提交；失败的那一次由后面的重试补上。
			for round := 0; len(client.pending()) > 0; round++ {
				if round > 20 {
					t.Fatalf("mode %d, call %d (%s): %d records never settled", mode, k, failedMethod, len(client.pending()))
				}
				for _, r := range client.pending() {
					client.send([]*simRecord{r})
				}
			}
			h.faults.reset(nil)
			finish(t, h, client)
			if got := snapshot(t, h.store, client.scenario.surfaceIDs); got != want {
				t.Fatalf("mode %d, failure at store call %d (%s): the final state differs\n--- clean\n%s--- with the failure\n%s",
					mode, k, failedMethod, want, got)
			}
		}
	}
}
