package store

import (
	"bytes"
	"encoding/hex"
	"errors"
	"os"
	"path/filepath"
	"testing"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 摄入层用到的几项辅助（ingest_support.go）与设备公钥一列。

func registerDevice(t *testing.T, s *Store, id string) {
	t.Helper()
	noError(t, s.RegisterDevice(ctxBg, Device{ID: id, Name: id, Platform: "macos", Roles: []string{"sensor"}}, at(0)))
}

// contentRefOf 取一条感知数据的识别内容的哈希（测试里代替设备自己的计算）。
func contentRefOf(t *testing.T, s *Store, observationID string) []byte {
	t.Helper()
	var hash []byte
	noError(t, s.readDB.QueryRow(
		"SELECT c.hash FROM observation o JOIN content c ON c.id = o.text_content_id WHERE o.id = ?", observationID).Scan(&hash))
	return hash
}

func TestDevices_PublicKeyRoundTripsAndLocalDevicesHaveNone(t *testing.T) {
	s := openStore(t)
	key := bytes.Repeat([]byte{4}, 65)
	noError(t, s.RegisterDevice(ctxBg, Device{
		ID: "dev-a", Name: "a", Platform: "macos", Roles: []string{"sensor", "owner"}, KeyFingerprint: "abc", PublicKey: key,
	}, at(0)))
	devices, err := s.Devices(ctxBg)
	noError(t, err)
	for _, d := range devices {
		switch d.ID {
		case "dev-a":
			if !bytes.Equal(d.PublicKey, key) || d.KeyFingerprint != "abc" {
				t.Fatalf("device %+v", d)
			}
		case LocalDeviceID:
			if d.PublicKey != nil {
				t.Fatalf("the local device has a key: %v", d.PublicKey)
			}
		}
	}
}

// 按哈希沿用：同一个上下文里复用同一行 content；别的上下文里建出同样的块，哈希逐块相同（不因落盘的坐标精度而漂移）。
func TestContentRefs_ResolveToTheSameBlocksInAnyContext(t *testing.T) {
	s := openStore(t)
	registerDevice(t, s, "dev-a")
	ref := StreamRef{DeviceID: "dev-a"}
	original := surface(10, "o1", fromDevice(ref), editObservation(func(o *ObservationWrite) {
		// 位置选在量化的边界附近：千分之一与万分之一两种取整在这里会分叉。
		o.Blocks = []BlockWrite{
			{Text: "第一行", Box: &Box{X: 0.12345, Y: 0.00049, Width: 0.50005, Height: 0.03335}, Confidence: f32(0.57), CloudCheck: "rules-2"},
			{Text: "password: hidden", Box: &Box{X: 0.1, Y: 0.1, Width: 0.5, Height: 0.03}, CloudCheck: "rules-2"},
		}
	}))
	mustWrite(t, s, original)
	hash := contentRefOf(t, s, "o1")
	before := stats(t, s)

	same := surface(20, "o2", fromDevice(ref), noText(), editObservation(func(o *ObservationWrite) { o.ContentRef, o.OCRState = hash, "reused" }))
	mustWrite(t, s, same)
	after := stats(t, s)
	equal(t, "contents after a same-context reference", after.Contents, before.Contents)
	equal(t, "blocks after a same-context reference", after.Blocks, before.Blocks)
	equalSlices(t, "resolved text", blockTexts(requireObservation(t, s, owner, "o2").Blocks), []string{"第一行", "password: hidden"})

	// 另一个上下文（标题不同）：新的 content 行，哈希与原来的相同。
	other := surface(30, "o3", fromDevice(ref), noText(), titled("另一个标题", nil),
		editObservation(func(o *ObservationWrite) { o.ContentRef, o.OCRState = hash, "reused" }))
	mustWrite(t, s, other)
	if got := contentRefOf(t, s, "o3"); !bytes.Equal(got, hash) {
		t.Fatalf("the content hash drifted across contexts: %x vs %x", got, hash)
	}
	resolved := requireObservation(t, s, owner, "o3")
	source := requireObservation(t, s, owner, "o1")
	for i := range source.Blocks {
		a, b := source.Blocks[i], resolved.Blocks[i]
		if a.Text != b.Text || *a.Box != *b.Box || (a.Confidence == nil) != (b.Confidence == nil) {
			t.Fatalf("block %d differs: %+v vs %+v", i, a, b)
		}
	}
	// 带凭据字样的一行在新的上下文里仍是 L4。
	equal(t, "resolved L4", levelInt(resolved.Blocks[1].PrivacyLevel), 4)
	// 内联重发同样的块：与解析出来的去重到同一行。
	inline := surface(40, "o4", fromDevice(ref), titled("另一个标题", nil), editObservation(func(o *ObservationWrite) {
		o.Blocks = original.Capture.Observations[0].Blocks
	}))
	withRef := stats(t, s)
	mustWrite(t, s, inline)
	equal(t, "contents after the inline resend", stats(t, s).Contents, withRef.Contents)
}

func TestContentRefs_UnknownAndForeignReferencesWriteNothing(t *testing.T) {
	s := openStore(t)
	registerDevice(t, s, "dev-a")
	registerDevice(t, s, "dev-b")
	mustWrite(t, s, surface(10, "o1", fromDevice(StreamRef{DeviceID: "dev-a"})))
	hash := contentRefOf(t, s, "o1")
	before := stats(t, s)

	expectUnknown := func(batch SealedBatch, want []byte) {
		t.Helper()
		_, err := s.Write(ctxBg, batch)
		var unknown *UnknownContentError
		if !errors.As(err, &unknown) || len(unknown.Hashes) != 1 || unknown.Hashes[0] != hex.EncodeToString(want) {
			t.Fatalf("got %v, want an unknown content error for %x", err, want)
		}
	}
	missing := bytes.Repeat([]byte{0xab}, ContentRefLength)
	expectUnknown(surface(20, "o2", fromDevice(StreamRef{DeviceID: "dev-a", StreamID: "s", Seq: 1}), noText(),
		editObservation(func(o *ObservationWrite) { o.ContentRef = missing })), missing)
	// 别的设备上报过的内容：对这台设备是"不认识"。
	expectUnknown(surface(30, "o3", fromDevice(StreamRef{DeviceID: "dev-b"}), noText(),
		editObservation(func(o *ObservationWrite) { o.ContentRef = hash })), hash)
	// 识别内容的哈希不能当成辅助功能内容来引用。
	expectUnknown(surface(40, "o4", fromDevice(StreamRef{DeviceID: "dev-a"}), noText(),
		editObservation(func(o *ObservationWrite) { o.AXContentRef = hash })), hash)

	after := stats(t, s)
	equal(t, "captures", after.Captures, before.Captures)
	state, err := s.StreamState(ctxBg, "s")
	noError(t, err)
	if state != nil {
		t.Fatalf("a failed write touched the stream: %+v", state)
	}
	// 长度不对的引用是不合法的写入。
	_, err = s.Write(ctxBg, surface(50, "o5", fromDevice(StreamRef{DeviceID: "dev-a"}), noText(),
		editObservation(func(o *ObservationWrite) { o.ContentRef = []byte{1, 2, 3} })))
	expectError(t, err, domain.ErrInvalidWrite)
}

// 暂缓确认：批次写入了，水位不动；之后 ConcludeRecord 推进。
func TestDeferAck_WritesWithoutAdvancingTheStream(t *testing.T) {
	s := openStore(t)
	registerDevice(t, s, "dev-a")
	ref := StreamRef{DeviceID: "dev-a", StreamID: "s", Seq: 1}
	batch := surface(10, "o1", fromDevice(ref))
	batch.DeferAck = true
	outcome := mustWrite(t, s, batch)
	equal(t, "result", outcome.Result, Written)
	equal(t, "acked", outcome.AckedSeq, int64(0))
	state, err := s.StreamState(ctxBg, "s")
	noError(t, err)
	if state != nil {
		t.Fatalf("a deferred acknowledgement created the stream state: %+v", state)
	}
	// 流的归属仍然记在批次上。
	equal(t, "capture stream", count(t, s, "SELECT COUNT(*) FROM capture WHERE stream_id = 's' AND stream_seq = 1"), 1)
	acked, err := s.ConcludeRecord(ctxBg, ref, at(11))
	noError(t, err)
	equal(t, "acked after conclude", acked, int64(1))
}

func TestObservationIngestStates_ReportStatesWithoutContent(t *testing.T) {
	s := openStore(t)
	registerDevice(t, s, "dev-a")
	mustWrite(t, s, surface(10, "0b3d1e5a-0000-4000-8000-0000000000a1", fromDevice(StreamRef{DeviceID: "dev-a"})))
	mustWrite(t, s, surface(20, "o2", ocrState("deferred"), noText(), editObservation(func(o *ObservationWrite) {
		o.Deferred = &DeferredOCRWrite{Reason: "deferred", RawRef: "device"}
	})))
	states, err := s.ObservationIngestStates(ctxBg, []string{"0b3d1e5a-0000-4000-8000-0000000000a1", "o2", "missing"})
	noError(t, err)
	equal(t, "states", len(states), 2)
	first := states[CanonicalID("0b3d1e5a-0000-4000-8000-0000000000a1")]
	if first.DeviceID != "dev-a" || first.CaptureID != "c-0b3d1e5a-0000-4000-8000-0000000000a1" || first.OCRState != "fresh" ||
		first.ImageState != "none" || first.AwaitingRecognition || !first.WallTime.Equal(at(10)) {
		t.Fatalf("state %+v", first)
	}
	if second := states["o2"]; second.DeviceID != LocalDeviceID || second.OCRState != "deferred" || !second.AwaitingRecognition {
		t.Fatalf("state %+v", second)
	}
	empty, err := s.ObservationIngestStates(ctxBg, nil)
	noError(t, err)
	equal(t, "no ids", len(empty), 0)
}

func TestStreamStates_ListEveryStreamWithItsArrivals(t *testing.T) {
	s := openStore(t)
	registerDevice(t, s, "dev-a")
	registerDevice(t, s, "dev-b")
	mustWrite(t, s, surface(10, "o1", fromDevice(StreamRef{DeviceID: "dev-a", StreamID: "sa", Seq: 1})))
	mustWrite(t, s, surface(20, "o2", fromDevice(StreamRef{DeviceID: "dev-a", StreamID: "sa", Seq: 4})))
	mustWrite(t, s, surface(30, "o3", fromDevice(StreamRef{DeviceID: "dev-b", StreamID: "sb", Seq: 2})))
	streams, err := s.StreamStates(ctxBg)
	noError(t, err)
	equal(t, "streams", len(streams), 2)
	if a := streams[0]; a.StreamID != "sa" || a.DeviceID != "dev-a" || a.AckedSeq != 1 || len(a.ArrivedAbove) != 1 || a.ArrivedAbove[0] != (SeqRange{4, 4}) {
		t.Fatalf("stream %+v", a)
	}
	if b := streams[1]; b.StreamID != "sb" || b.AckedSeq != 0 || len(b.ArrivedAbove) != 1 {
		t.Fatalf("stream %+v", b)
	}
	latest, err := s.LatestTombstoneSeq(ctxBg)
	noError(t, err)
	equal(t, "no tombstones", latest, int64(0))
	outcome, err := s.Erase(ctxBg, at(0), at(5), at(1000))
	noError(t, err)
	latest, err = s.LatestTombstoneSeq(ctxBg)
	noError(t, err)
	equal(t, "latest tombstone", latest, outcome.TombstoneSeq)
}

// 数据目录的来历：只读地看，不做任何改动。
func TestInspectLineage_TellsWhoCreatedTheDatabaseWithoutTouchingIt(t *testing.T) {
	empty := t.TempDir()
	lineage, err := InspectLineage(ctxBg, empty)
	noError(t, err)
	equal(t, "empty directory", lineage, LineageAbsent)
	if entries, _ := os.ReadDir(empty); len(entries) != 0 {
		t.Fatalf("inspecting created files: %v", entries)
	}
	lineage, err = InspectLineage(ctxBg, filepath.Join(empty, "does-not-exist"))
	noError(t, err)
	equal(t, "missing directory", lineage, LineageAbsent)

	// Swift 应用的数据库：认出来，文件一个字节都不变。
	swift := fixtureDir(t, "grdb-attribution-window")
	file := filepath.Join(swift, DatabaseFileName)
	before, err := os.ReadFile(file)
	noError(t, err)
	lineage, err = InspectLineage(ctxBg, swift)
	noError(t, err)
	equal(t, "swift database", lineage, LineageSwift)
	after, err := os.ReadFile(file)
	noError(t, err)
	if !bytes.Equal(before, after) {
		t.Fatal("inspecting modified the Swift database")
	}
	// 接管之后是 Host 的。
	noError(t, openStoreAt(t, swift).Close())
	lineage, err = InspectLineage(ctxBg, swift)
	noError(t, err)
	equal(t, "adopted database", lineage, LineageHost)

	fresh := t.TempDir()
	noError(t, openStoreAt(t, fresh).Close())
	lineage, err = InspectLineage(ctxBg, fresh)
	noError(t, err)
	equal(t, "host database", lineage, LineageHost)

	garbage := t.TempDir()
	noError(t, os.WriteFile(filepath.Join(garbage, DatabaseFileName), []byte("this is not a database, just some bytes"), 0o600))
	lineage, err = InspectLineage(ctxBg, garbage)
	noError(t, err)
	equal(t, "garbage", lineage, LineageUnknown)
}
