package store

import (
	"testing"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 上报与同步的语义（ADR-0021）：幂等、乱序、连续确认水位、缺口、晚到的数据。

func registerPhone(t *testing.T, s *Store) {
	t.Helper()
	noError(t, s.RegisterDevice(ctxBg, Device{ID: "phone", Name: "Phone", Platform: "ios", Roles: []string{"sensor"}, KeyFingerprint: "sha256:abc"}, at(0)))
}

// onStream 把一个批次放到 phone 设备的发件流 "s1" 的第 seq 条。
func onStream(batch SealedBatch, seq int64) SealedBatch {
	batch.Stream = StreamRef{DeviceID: "phone", StreamID: "s1", Seq: seq}
	return batch
}

func streamState(t *testing.T, s *Store, id string) *StreamState {
	t.Helper()
	state, err := s.StreamState(ctxBg, id)
	noError(t, err)
	return state
}

// 至少一次投递：任何记录都可以安全地重发任意次，每次都得到结论，水位不回退。
func TestSync_ResendingAnyRecordIsSafe(t *testing.T) {
	s := openStore(t)
	registerPhone(t, s)
	first := mustWrite(t, s, onStream(capture(0), 1))
	equal(t, "first", first.Result, Written)
	equal(t, "acked", first.AckedSeq, int64(1))
	for i := 0; i < 3; i++ {
		again := mustWrite(t, s, onStream(capture(0), 1))
		equal(t, "resend", again.Result, Duplicate)
		equal(t, "acked after resend", again.AckedSeq, int64(1))
	}
	st := stats(t, s)
	equal(t, "captures", st.Captures, 1)
	equal(t, "observations", st.Observations, 1)
	// 设备与流记在批次上；感知数据经批次得到设备。
	equal(t, "capture device", count(t, s, "SELECT COUNT(*) FROM capture WHERE device_id = 'phone' AND stream_id = 's1' AND stream_seq = 1"), 1)
	equal(t, "observation device", requireObservation(t, s, owner, "o-c-0.0").DeviceID, "phone")
}

// 允许乱序到达：一条记录不因前面的记录未到而被拒绝；水位只在空洞被填上之后前进，水位之上已到达的单独记着。
func TestSync_OutOfOrderArrivalAdvancesTheWatermarkOnlyWhenContiguous(t *testing.T) {
	s := openStore(t)
	registerPhone(t, s)
	equal(t, "seq 3 first", mustWrite(t, s, onStream(capture(30), 3)).AckedSeq, int64(0))
	equal(t, "seq 5", mustWrite(t, s, onStream(capture(50), 5)).AckedSeq, int64(0))
	equal(t, "seq 1", mustWrite(t, s, onStream(capture(10), 1)).AckedSeq, int64(1))
	state := streamState(t, s, "s1")
	equal(t, "device", state.DeviceID, "phone")
	equal(t, "acked", state.AckedSeq, int64(1))
	equalSlices(t, "arrived above", state.ArrivedAbove, []SeqRange{{3, 3}, {5, 5}})

	// 2 到了：1–3 连续，水位到 3；5 仍在水位之上。
	equal(t, "seq 2", mustWrite(t, s, onStream(capture(20), 2)).AckedSeq, int64(3))
	equalSlices(t, "arrived above", streamState(t, s, "s1").ArrivedAbove, []SeqRange{{5, 5}})
	equal(t, "seq 4", mustWrite(t, s, onStream(capture(40), 4)).AckedSeq, int64(5))
	equal(t, "arrived above", len(streamState(t, s, "s1").ArrivedAbove), 0)
	equal(t, "captures", stats(t, s).Captures, 5)
	// 不存在的流。
	if streamState(t, s, "never-seen") != nil {
		t.Fatal("state returned for an unknown stream")
	}
}

// 三种结论都推进水位：重复与因墓碑丢弃的记录，Client 同样可以删除本地副本。
func TestSync_DuplicatesAndTombstonedRecordsAlsoAdvanceTheWatermark(t *testing.T) {
	s := openStore(t)
	registerPhone(t, s)
	erase(t, s, 100, 200, 1000)
	equal(t, "written", mustWrite(t, s, onStream(capture(0), 1)).AckedSeq, int64(1))
	dropped := mustWrite(t, s, onStream(capture(150), 2))
	equal(t, "tombstoned", dropped.Result, Tombstoned)
	equal(t, "acked after tombstoned", dropped.AckedSeq, int64(2))
	// 同一个批次换了一个序号重发（Client 重装后的新流也会这样）：重复，照常有结论。
	again := mustWrite(t, s, onStream(capture(0), 3))
	equal(t, "duplicate", again.Result, Duplicate)
	equal(t, "acked after duplicate", again.AckedSeq, int64(3))
	equal(t, "captures", stats(t, s).Captures, 1)
	// 永久拒绝的记录由摄入层记为有结论：不阻塞后续记录。
	acked, err := s.ConcludeRecord(ctxBg, StreamRef{DeviceID: "phone", StreamID: "s1", Seq: 4}, at(5))
	noError(t, err)
	equal(t, "acked after reject", acked, int64(4))
}

// 缺口声明占用序号区间、让水位前进并保存下来；序号跳过而没有声明时水位停在跳过处。重复声明幂等。
func TestSync_GapsOccupySequenceRangesAndAreKept(t *testing.T) {
	s := openStore(t)
	registerPhone(t, s)
	mustWrite(t, s, onStream(capture(0), 1))
	equal(t, "seq 7 before the gap", mustWrite(t, s, onStream(capture(70), 7)).AckedSeq, int64(1))

	start, end := at(10), at(60)
	declaration := GapDeclaration{
		Stream: StreamRef{DeviceID: "phone", StreamID: "s1"}, FirstSeq: 2, LastSeq: 6,
		Start: &start, End: &end, Reason: "capacity", Dropped: 5,
	}
	acked, err := s.DeclareGap(ctxBg, declaration, at(100))
	noError(t, err)
	equal(t, "acked after the gap", acked, int64(7))
	acked, err = s.DeclareGap(ctxBg, declaration, at(101))
	noError(t, err)
	equal(t, "acked after the repeated gap", acked, int64(7))

	gaps, err := s.Gaps(ctxBg)
	noError(t, err)
	equal(t, "gaps", len(gaps), 1)
	g := gaps[0]
	equal(t, "gap range", [2]int64{g.FirstSeq, g.LastSeq}, [2]int64{2, 6})
	equal(t, "gap device", g.DeviceID, "phone")
	equal(t, "gap start", *g.Start, start)
	equal(t, "gap end", *g.End, end)
	equal(t, "gap reason", g.Reason, "capacity")
	equal(t, "gap dropped", g.Dropped, 5)
	equal(t, "declared by host", g.ByHost, false)

	// Host 从备份恢复后把不可恢复的一段记为缺口。
	_, err = s.DeclareGap(ctxBg, GapDeclaration{
		Stream: StreamRef{DeviceID: "phone", StreamID: "s1"}, FirstSeq: 8, LastSeq: 9, Reason: "host-restore", DeclaredByHost: true,
	}, at(102))
	noError(t, err)
	gaps, err = s.Gaps(ctxBg)
	noError(t, err)
	equal(t, "gaps", len(gaps), 2)
	equal(t, "declared by host", gaps[1].ByHost, true)
	equal(t, "watermark", streamState(t, s, "s1").AckedSeq, int64(9))

	// 不合法的声明。
	_, err = s.DeclareGap(ctxBg, GapDeclaration{Stream: StreamRef{DeviceID: "phone", StreamID: "s1"}, FirstSeq: 5, LastSeq: 3, Reason: "x"}, at(103))
	expectError(t, err, domain.ErrInvalidWrite)
	_, err = s.DeclareGap(ctxBg, GapDeclaration{Stream: StreamRef{DeviceID: "phone"}, FirstSeq: 1, LastSeq: 1, Reason: "x"}, at(103))
	expectError(t, err, domain.ErrInvalidWrite)
}

// 设备身份由连接的认证得出：未登记或已吊销的设备不能写；一个流只属于开始它的那台设备。被拒绝的写入不改变任何状态。
func TestSync_DeviceAndStreamOwnershipAreEnforced(t *testing.T) {
	s := openStore(t)
	registerPhone(t, s)
	mustWrite(t, s, onStream(capture(0), 1))

	hijack := capture(10)
	hijack.Stream = StreamRef{DeviceID: LocalDeviceID, StreamID: "s1", Seq: 2}
	_, err := s.Write(ctxBg, hijack)
	expectError(t, err, domain.ErrInvalidWrite)
	_, err = s.Write(ctxBg, onStream(capture(20), 0))
	expectError(t, err, domain.ErrInvalidWrite)
	equal(t, "captures", stats(t, s).Captures, 1)
	equal(t, "watermark", streamState(t, s, "s1").AckedSeq, int64(1))

	noError(t, s.RevokeDevice(ctxBg, "phone", at(50)))
	_, err = s.Write(ctxBg, onStream(capture(30), 2))
	expectError(t, err, domain.ErrInvalidWrite)
	expectError(t, s.RevokeDevice(ctxBg, "nobody", at(50)), domain.ErrNotFound)
	// 吊销不删除该设备已上报的数据；再次登记不会让它恢复。
	equal(t, "captures after revoking", stats(t, s).Captures, 1)
	registerPhone(t, s)
	_, err = s.Write(ctxBg, onStream(capture(30), 2))
	expectError(t, err, domain.ErrInvalidWrite)
	devices, err := s.Devices(ctxBg)
	noError(t, err)
	for _, d := range devices {
		if d.ID == "phone" {
			if d.RevokedAt == nil || *d.RevokedAt != at(50) {
				t.Fatalf("revoked at = %v", d.RevokedAt)
			}
			equal(t, "fingerprint", d.KeyFingerprint, "sha256:abc")
			equalSlices(t, "roles", d.Roles, []string{"sensor"})
		}
	}
}

// 改写角色只对未吊销的已登记设备生效。
func TestSync_SetDeviceRoles(t *testing.T) {
	s := openStore(t)
	registerPhone(t, s)
	noError(t, s.SetDeviceRoles(ctxBg, "phone", []string{"sensor", "owner"}))
	devices, err := s.Devices(ctxBg)
	noError(t, err)
	for _, d := range devices {
		if d.ID == "phone" {
			equalSlices(t, "roles", d.Roles, []string{"sensor", "owner"})
		}
	}
	expectError(t, s.SetDeviceRoles(ctxBg, "nobody", []string{"sensor"}), domain.ErrNotFound)
	expectError(t, s.SetDeviceRoles(ctxBg, "phone", nil), domain.ErrInvalidWrite)
	noError(t, s.RevokeDevice(ctxBg, "phone", at(50)))
	expectError(t, s.SetDeviceRoles(ctxBg, "phone", []string{"sensor"}), domain.ErrNotFound)
}

// 晚到的数据：批次时间早于记忆生成已经处理到的位置时照常保存，时间范围记入待补做（与写入同一个事务）；
// 只在一次覆盖它的运行成功之后才移除。
func TestSync_LateCapturesAreKeptAndQueuedForRegeneration(t *testing.T) {
	s := openStore(t)
	registerPhone(t, s)
	// 还没有游标（记忆生成从未运行）：没有"晚到"。
	equal(t, "before any cursor", mustWrite(t, s, onStream(capture(0), 1)).Late, false)
	noError(t, s.SetCursor(ctxBg, MemoryGenerationCursor, at(10_000), at(10_000)))

	// 离线设备补传：三个相邻的批次，一个隔得很远的批次，一个不晚的批次。
	for i, when := range []float64{1000, 1060, 1120} {
		outcome := mustWrite(t, s, onStream(capture(when), int64(i+2)))
		equal(t, "late", outcome.Late, true)
		equal(t, "result", outcome.Result, Written)
	}
	equal(t, "far late", mustWrite(t, s, onStream(capture(5000), 5)).Late, true)
	equal(t, "not late", mustWrite(t, s, onStream(capture(10_000), 6)).Late, false)
	// 本机的晚到数据另成一个范围：范围是按设备的。
	equal(t, "local late", mustWrite(t, s, capture(1090)).Late, true)
	// 重复的批次不再记一次。
	equal(t, "duplicate", mustWrite(t, s, onStream(capture(1000), 7)).Late, false)

	pending, err := s.PendingRegenerations(ctxBg)
	noError(t, err)
	equal(t, "pending ranges", len(pending), 3)
	equal(t, "phone range", [2]float64{toUnix(pending[0].Start), toUnix(pending[0].End)}, [2]float64{toUnix(at(1000)), toUnix(at(1120))})
	equal(t, "phone device", pending[0].DeviceID, "phone")
	equal(t, "local range device", pending[1].DeviceID, LocalDeviceID)
	equal(t, "far range", pending[2].Start, at(5000))
	equal(t, "reason", pending[2].Reason, "late-capture")
	// 晚到的数据照常保存、可检索。
	equal(t, "captures", stats(t, s).Captures, 7)

	// 只覆盖了一部分的运行不移除范围；完全覆盖的才移除。
	removed, err := s.ResolvePendingRegenerations(ctxBg, at(900), at(1100))
	noError(t, err)
	equal(t, "partially covered", removed, 1) // 只有本机的那个点范围（1090）被完全覆盖
	removed, err = s.ResolvePendingRegenerations(ctxBg, at(900), at(2000))
	noError(t, err)
	equal(t, "covered", removed, 1)
	pending, err = s.PendingRegenerations(ctxBg)
	noError(t, err)
	equal(t, "remaining", len(pending), 1)
	equal(t, "remaining start", pending[0].Start, at(5000))
}

// 事后识别的补写晚于记忆生成时，同样记入待补做；补写在流里的位置同样得到确认。
func TestSync_LateDeferredCompletionsAreQueuedAndAcknowledged(t *testing.T) {
	s := openStore(t)
	registerPhone(t, s)
	mustWrite(t, s, onStream(deferredCapture(0), 1))
	noError(t, s.SetCursor(ctxBg, MemoryGenerationCursor, at(500), at(500)))
	outcome, err := s.CompleteDeferredRecognition(ctxBg, []DeferredTextWrite{deferredText("o-0.0", "late text")},
		StreamRef{DeviceID: "phone", StreamID: "s1", Seq: 2}, at(600))
	noError(t, err)
	equal(t, "completed", outcome.Completed, 1)
	equal(t, "acked", outcome.AckedSeq, int64(2))
	pending, err := s.PendingRegenerations(ctxBg)
	noError(t, err)
	equal(t, "pending", len(pending), 1)
	equal(t, "pending device", pending[0].DeviceID, "phone")
	equal(t, "pending start", pending[0].Start, at(0))
}

// 同一段文字在两台设备的同一应用同一标题下出现：内容块只存一份、等级一致；两条感知数据各自保留（§5.6）。
func TestSync_BlocksAreSharedAcrossDevicesButObservationsAreNot(t *testing.T) {
	s := openStore(t)
	registerPhone(t, s)
	expectWritten(t, mustWrite(t, s, capture(0, withID("from-laptop"))), 1, 1)
	expectWritten(t, mustWrite(t, s, onStream(capture(5, withID("from-phone")), 1)), 1, 0)
	st := stats(t, s)
	equal(t, "blocks", st.Blocks, 1)
	equal(t, "contexts", st.Contexts, 1)
	equal(t, "observations", st.Observations, 2)
	equal(t, "laptop", requireObservation(t, s, owner, "o-from-laptop").DeviceID, LocalDeviceID)
	equal(t, "phone", requireObservation(t, s, owner, "o-from-phone").DeviceID, "phone")
}
