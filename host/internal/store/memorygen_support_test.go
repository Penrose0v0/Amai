package store

import (
	"database/sql"
	"testing"
	"time"
)

// memorygen_support.go 的存储层支持：入库水位、待补做范围的覆盖、退避的持久化。全部是合成数据。

func msDevice(t *testing.T, s *Store, id string) {
	t.Helper()
	if err := s.RegisterDevice(ctxBg, Device{ID: id, Name: id, Platform: "test", Roles: []string{"sensor"}}, at(0)); err != nil {
		t.Fatal(err)
	}
}

func msStreamed(t *testing.T, s *Store, device string, seq int64, wall, received float64) {
	t.Helper()
	batch := capture(wall, withID(device+"-"+time.Duration(seq).String()))
	batch.Stream = StreamRef{DeviceID: device, StreamID: device + "-s", Seq: seq}
	batch.ReceivedAt = at(received)
	mustWrite(t, s, batch)
}

func msState(t *testing.T, s *Store, device string) DeviceIngestState {
	t.Helper()
	states, err := s.DeviceIngestStates(ctxBg)
	if err != nil {
		t.Fatal(err)
	}
	for _, state := range states {
		if state.DeviceID == device {
			return state
		}
	}
	t.Fatalf("no state for %s", device)
	return DeviceIngestState{}
}

// 已确认到的时间只看连续确认水位以内的记录；乱序先到的不算；缺口声明让水位前进并带上它的结束时间。
func TestMemorygenSupport_deviceIngestStatesFollowTheContiguousWatermark(t *testing.T) {
	s := openStore(t)
	msDevice(t, s, "phone")
	if state := msState(t, s, "phone"); state.Streams != 0 || state.ConfirmedThrough != nil || state.LastConfirmedAt != nil {
		t.Fatalf("registered device = %+v", state)
	}
	if state := msState(t, s, LocalDeviceID); state.Streams != 0 {
		t.Fatalf("local device = %+v", state)
	}
	msStreamed(t, s, "phone", 1, 10, 20)
	msStreamed(t, s, "phone", 2, 11, 21)
	// 序号 4 先到（3 缺着）：水位停在 2。
	msStreamed(t, s, "phone", 4, 40, 22)
	state := msState(t, s, "phone")
	if state.Streams != 1 || state.ConfirmedThrough == nil || !state.ConfirmedThrough.Equal(at(11)) || !state.LastConfirmedAt.Equal(at(22)) {
		t.Fatalf("state = %+v", state)
	}
	// 3 声明为缺口（30–35 秒）：水位越过 4。
	start, end := at(30), at(35)
	if _, err := s.DeclareGap(ctxBg, GapDeclaration{
		Stream: StreamRef{DeviceID: "phone", StreamID: "phone-s"}, FirstSeq: 3, LastSeq: 3, Start: &start, End: &end, Reason: "capacity",
	}, at(23)); err != nil {
		t.Fatal(err)
	}
	if state := msState(t, s, "phone"); !state.ConfirmedThrough.Equal(at(40)) {
		t.Fatalf("state after the gap = %+v", state)
	}
	if err := s.RevokeDevice(ctxBg, "phone", at(24)); err != nil {
		t.Fatal(err)
	}
	if state := msState(t, s, "phone"); !state.Revoked {
		t.Fatalf("revoked state = %+v", state)
	}
}

// 晚到的数据：只按实际覆盖的部分移除；运行开始之后才收到的不算覆盖；重新做日终的行另外移除。
func TestMemorygenSupport_coverPendingRegenerations(t *testing.T) {
	s := openStore(t)
	msDevice(t, s, "phone")
	if err := s.SetCursor(ctxBg, MemoryGenerationCursor, at(1000), at(0)); err != nil {
		t.Fatal(err)
	}
	msStreamed(t, s, "phone", 1, 100, 1100)
	msStreamed(t, s, "phone", 2, 500, 1100)
	msStreamed(t, s, "phone", 3, 900, 1100)
	pending, err := s.PendingRegenerations(ctxBg)
	if err != nil || len(pending) != 3 {
		t.Fatalf("pending = %+v, %v", pending, err)
	}

	// 覆盖 [0, 600)：前两条移除，第三条留着。
	coverage, err := s.CoverPendingRegenerations(ctxBg, at(0), at(600), at(1200), nil, at(1300))
	if err != nil || coverage.Removed != 2 || coverage.Trimmed != 0 || !coverage.CoveredUntil.Equal(at(600)) {
		t.Fatalf("coverage = %+v, %v", coverage, err)
	}
	// 运行开始（1200）之后才收到 950 秒的数据（摄入时与 900 并成一个范围 [900, 950]）：覆盖到 950 为止，
	// 范围缩成 [950, 950]。
	msStreamed(t, s, "phone", 4, 950, 1250)
	coverage, err = s.CoverPendingRegenerations(ctxBg, at(600), at(1000), at(1200), &PendingDayClose{Start: at(0), End: at(86400)}, at(1300))
	if err != nil || coverage.Removed != 0 || coverage.Trimmed != 1 || !coverage.CoveredUntil.Equal(at(950)) || !coverage.FollowUpAdded {
		t.Fatalf("coverage = %+v, %v", coverage, err)
	}
	pending, _ = s.PendingRegenerations(ctxBg)
	if len(pending) != 2 {
		t.Fatalf("pending = %+v", pending)
	}
	var late, day *PendingRegeneration
	for i := range pending {
		if pending[i].Reason == PendingReasonDayClose {
			day = &pending[i]
		} else {
			late = &pending[i]
		}
	}
	if late == nil || !late.Start.Equal(at(950)) || day == nil || !day.Start.Equal(at(0)) || !day.End.Equal(at(86400)) {
		t.Fatalf("pending = %+v", pending)
	}
	// 同一天不重复记"重新做日终"。
	coverage, _ = s.CoverPendingRegenerations(ctxBg, at(940), at(1000), at(1300), &PendingDayClose{Start: at(0), End: at(86400)}, at(1300))
	if coverage.Removed != 1 || coverage.FollowUpAdded {
		t.Fatalf("coverage = %+v", coverage)
	}
	// 只覆盖了中间一段的长范围拆成两段。
	if err := s.write(ctxBg, func(tx *sql.Tx) error {
		_, err := tx.Exec("INSERT INTO pending_regeneration (device_id, start_time, end_time, reason, created_at, updated_at) VALUES ('phone', ?, ?, 'late-capture', 0, 0)",
			toUnix(at(2000)), toUnix(at(3000)))
		return err
	}); err != nil {
		t.Fatal(err)
	}
	coverage, _ = s.CoverPendingRegenerations(ctxBg, at(2400), at(2600), at(5000), nil, at(5000))
	if coverage.Trimmed != 1 {
		t.Fatalf("coverage = %+v", coverage)
	}
	pending, _ = s.PendingRegenerations(ctxBg)
	var pieces []PendingRegeneration
	for _, p := range pending {
		if p.Reason != PendingReasonDayClose {
			pieces = append(pieces, p)
		}
	}
	if len(pieces) != 2 || !pieces[0].End.Equal(at(2400)) || !pieces[1].Start.Equal(at(2600)) || !pieces[1].End.Equal(at(3000)) {
		t.Fatalf("pieces = %+v", pieces)
	}
	if removed, err := s.ResolvePendingDayClose(ctxBg, at(0)); err != nil || removed != 1 {
		t.Fatalf("resolved = %d, %v", removed, err)
	}
}

// 退避：写进游标表，重新打开之后还在；计数累加；成功之后清掉。种类只能是短代码。
func TestMemorygenSupport_generationBackoffPersists(t *testing.T) {
	dir := t.TempDir()
	s := openStoreAt(t, dir)
	if state, err := s.GenerationBackoff(ctxBg); err != nil || state != nil {
		t.Fatalf("initial = %+v, %v", state, err)
	}
	if _, err := s.RecordGenerationFailure(ctxBg, at(1800), "retries_exhausted", at(0)); err != nil {
		t.Fatal(err)
	}
	state, err := s.RecordGenerationFailure(ctxBg, at(3600), "not_retryable", at(1800))
	if err != nil || state.ConsecutiveFailures != 2 || state.LastFailureKind != "not_retryable" || !state.Until.Equal(at(3600)) {
		t.Fatalf("state = %+v, %v", state, err)
	}
	if err := s.Close(); err != nil {
		t.Fatal(err)
	}
	s = openStoreAt(t, dir)
	reopened, err := s.GenerationBackoff(ctxBg)
	if err != nil || reopened == nil || *reopened != state {
		t.Fatalf("reopened = %+v, %v", reopened, err)
	}
	if _, err := s.RecordGenerationFailure(ctxBg, at(1), "has spaces", at(0)); err == nil {
		t.Fatalf("a kind with spaces was accepted")
	}
	if err := s.ClearGenerationBackoff(ctxBg); err != nil {
		t.Fatal(err)
	}
	if state, _ := s.GenerationBackoff(ctxBg); state != nil {
		t.Fatalf("not cleared: %+v", state)
	}
	// 退避的行不是游标：记忆生成的游标不受影响。
	if cursor, _ := s.Cursor(ctxBg, MemoryGenerationCursor); cursor != nil {
		t.Fatalf("cursor = %v", cursor)
	}
}
