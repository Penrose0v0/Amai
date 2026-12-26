package store

import (
	"fmt"
	"os"
	"path/filepath"
	"testing"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 一台设备删除它自己上报的数据（ADR-0025）：范围只到这台设备，其余与用户删除时间段是同一套保证。

var phoneSeq int64

// fromPhone 把一个批次放到 phone 设备名下（每次用新的序号）。
func fromPhone(batch SealedBatch) SealedBatch {
	phoneSeq++
	return onStream(batch, phoneSeq)
}

func eraseDevice(t *testing.T, s *Store, device string, from, to, now float64) EraseOutcome {
	t.Helper()
	outcome, err := s.EraseDevice(ctxBg, device, at(from), at(to), at(now))
	noError(t, err)
	return outcome
}

func deviceErased(t *testing.T, s *Store, device string, when float64) bool {
	t.Helper()
	hit, err := s.IsErased(ctxBg, device, at(when))
	noError(t, err)
	return hit
}

func TestEraseDevice_RemovesOnlyThatDevicesRange(t *testing.T) {
	dir := t.TempDir()
	s := openStoreAt(t, dir)
	registerPhone(t, s)
	img := screen(1)
	for _, when := range []float64{0, 100, 200} {
		// 同一时刻、同一段文字、同一张画面，两台设备各有一份。
		add(t, s, when, fmt.Sprintf("laptop-%g", when), img, surfaceText("两台都有的一行 sharedword"))
		add(t, s, when, fmt.Sprintf("phone-%g", when), img, surfaceText("两台都有的一行 sharedword"),
			fromDevice(StreamRef{DeviceID: "phone", StreamID: "img", Seq: int64(when) + 1}))
	}
	mustWrite(t, s, fromPhone(capture(100, withID("phone-secret"), withText("只在手机上的一行 phoneonlyword"), withTitle("只在手机上的标题"))))

	outcome := eraseDevice(t, s, "phone", 50, 150, 1000)
	equal(t, "captures", outcome.Report.Captures, 2)
	equal(t, "observations", outcome.Report.Observations, 2)
	for id, kept := range map[string]bool{
		"laptop-0": true, "laptop-100": true, "laptop-200": true, "phone-0": true, "phone-100": false, "phone-200": true, "o-phone-secret": false,
	} {
		if (observation(t, s, owner, id) != nil) != kept {
			t.Fatalf("%s kept = %v, want %v", id, !kept, kept)
		}
	}
	// 共用的文字与画面还有别处引用：都在。
	equal(t, "shared text", search(t, s, owner, keywords("sharedword"))[0].Count, 5)
	for _, id := range []string{"laptop-100", "phone-0"} {
		expectUnmasked(t, readImage(t, s, owner, id))
	}
	// 只属于被删数据的内容不在任何文件里。
	equal(t, "deleted text", len(search(t, s, owner, keywords("phoneonlyword"))), 0)
	if filesContain(t, dir, "phoneonlyword") || filesContain(t, dir, "只在手机上的标题") {
		t.Fatal("the erased content is still in the files")
	}
	problems, err := s.IntegrityProblems(ctxBg)
	noError(t, err)
	equal(t, "integrity problems", len(problems), 0)

	// 再删一次同一段：没有可删的，也不影响别的。
	again := eraseDevice(t, s, "phone", 50, 150, 1000)
	equal(t, "captures again", again.Report.Captures, 0)
	equal(t, "observations", stats(t, s).Observations, 5)
}

func TestEraseDevice_TheTombstoneBindsOnlyThatDevice(t *testing.T) {
	s := openStore(t)
	registerPhone(t, s)
	noError(t, s.RegisterDevice(ctxBg, Device{ID: "tablet", Name: "Tablet", Platform: "ios", Roles: []string{"sensor"}}, at(0)))
	own := eraseDevice(t, s, "phone", 0, 100, 1000).TombstoneSeq
	equal(t, "phone at 50", deviceErased(t, s, "phone", 50), true)
	equal(t, "phone at 101", deviceErased(t, s, "phone", 101), false)
	equal(t, "local at 50", deviceErased(t, s, LocalDeviceID, 50), false)
	// 补传：这台设备的丢弃，别的设备在同一时刻的照常写入。
	equal(t, "phone resend", mustWrite(t, s, fromPhone(capture(50, withID("p")))).Result, Tombstoned)
	expectWritten(t, mustWrite(t, s, capture(50, withID("l"))), 1, 1)

	everyone := erase(t, s, 200, 300, 1000).TombstoneSeq
	equal(t, "phone at 250", deviceErased(t, s, "phone", 250), true)
	equal(t, "tablet at 250", deviceErased(t, s, "tablet", 250), true)

	// 下发：对谁生效就只给谁。平板收到手机的墓碑会清掉自己没有删除的数据。
	seqs := func(device string) (out []int64) {
		list, err := s.DeviceTombstones(ctxBg, device, 0)
		noError(t, err)
		for _, x := range list {
			out = append(out, x.Seq)
		}
		return out
	}
	equalSlices(t, "phone", seqs("phone"), []int64{own, everyone})
	equalSlices(t, "tablet", seqs("tablet"), []int64{everyone})
	// 与自己无关的墓碑不算"尚未确认"。
	last := eraseDevice(t, s, "phone", 400, 500, 1000).TombstoneSeq
	noError(t, s.AcknowledgeTombstones(ctxBg, "tablet", everyone, at(1000)))
	behind, err := s.UnconfirmedTombstones(ctxBg)
	noError(t, err)
	equal(t, "behind", fmt.Sprint(behind), "map[local:1 phone:3]")
	noError(t, s.AcknowledgeTombstones(ctxBg, "phone", last, at(1000)))
	behind, err = s.UnconfirmedTombstones(ctxBg)
	noError(t, err)
	equal(t, "behind after the phone confirmed", fmt.Sprint(behind), "map[local:1]")
}

// 派生数据：只删依据全部来自这次删除的。时间段不属于这台设备，里面别的设备的活动要留下。
func TestEraseDevice_DerivedDataNeedsAllItsEvidenceGone(t *testing.T) {
	s := openStore(t)
	registerPhone(t, s)
	mustWrite(t, s, fromPhone(capture(110, withID("p"), withText("手机上的内容"))))
	mustWrite(t, s, capture(110, withID("l"), withText("电脑上的内容")))
	phone, laptop := ObservationTarget("o-p"), ObservationTarget("o-l")
	agent := domain.AuthorAgent("run")
	activity := func(title string, links ...LinkWrite) string {
		return addActivity(t, s, activityWrite(100, actDuration(50), actTitle(title)), links, agent)
	}
	onlyPhone := activity("只来自手机", KeyLink(phone))
	covered := activity("只有覆盖范围关联", LinkWrite{Target: phone, Role: LinkCoverage})
	both := activity("两台都有", KeyLink(phone), KeyLink(laptop))
	onlyLaptop := activity("只来自电脑", KeyLink(laptop))
	idle := addActivity(t, s, activityWrite(100, actDuration(50), actTitle("空闲")), nil, domain.AuthorSystem("rule:idle"))
	phoneMemory := addMemory(t, s, memoryWrite("来自手机的记忆"), []LinkWrite{KeyLink(ActivityTarget(onlyPhone))}, agent)
	bothMemory := addMemory(t, s, memoryWrite("来自两台的记忆"), []LinkWrite{KeyLink(phone), KeyLink(laptop)}, agent)
	laptopMemory := addMemory(t, s, memoryWrite("来自电脑的记忆"), []LinkWrite{KeyLink(ActivityTarget(onlyLaptop))}, agent)

	outcome := eraseDevice(t, s, "phone", 90, 200, 1000)
	equal(t, "deleted activities", outcome.Derived.DeletedActivities, 2)
	equal(t, "deleted memories", outcome.Derived.DeletedMemories, 1)
	for id, kept := range map[string]bool{onlyPhone: false, covered: false, both: true, onlyLaptop: true, idle: true} {
		record, err := s.Activity(ctxBg, owner, id)
		noError(t, err)
		if (record != nil) != kept {
			t.Fatalf("activity %s kept = %v, want %v", id, record != nil, kept)
		}
	}
	for id, kept := range map[string]bool{phoneMemory: false, bothMemory: true, laptopMemory: true} {
		record, err := s.Memory(ctxBg, owner, id)
		noError(t, err)
		if (record != nil) != kept {
			t.Fatalf("memory %s kept = %v, want %v", id, record != nil, kept)
		}
	}
}

// 删除发生时正在进行的运行可能已经读到被删的内容：它不能再写这段时间。之后开始的运行只读得到别的设备的数据，照常写。
func TestEraseDevice_OnlyRunsInProgressAreKeptOutOfTheRange(t *testing.T) {
	s := openStore(t)
	registerPhone(t, s)
	mustWrite(t, s, fromPhone(capture(110, withID("p"))))
	mustWrite(t, s, capture(110, withID("l")))
	noError(t, s.BeginRun(ctxBg, AgentRunStart{ID: "before", Mode: "incremental", Executor: "test"}, at(500)))
	eraseDevice(t, s, "phone", 90, 200, 1000)
	noError(t, s.BeginRun(ctxBg, AgentRunStart{ID: "after", Mode: "incremental", Executor: "test"}, at(1500)))
	write := func(author domain.WriteAuthor) ActivityOutcomeKind {
		outcome, err := s.UpsertActivity(ctxBg, activityWrite(100, actDuration(50)), []LinkWrite{KeyLink(ObservationTarget("o-l"))}, author, at(2000))
		noError(t, err)
		return outcome.Kind
	}
	equal(t, "run in progress", write(domain.AuthorAgent("before")), ActivityTombstoned)
	equal(t, "run without a record", write(domain.AuthorAgent("unknown")), ActivityTombstoned)
	equal(t, "later run", write(domain.AuthorAgent("after")), ActivityCreated)
	equal(t, "rule", write(domain.AuthorSystem("fallback:overview")), ActivityCreated)
	// 用户删除整个时间段照旧挡住所有非用户的写入。
	erase(t, s, 90, 200, 1000)
	equal(t, "after a user erase", write(domain.AuthorAgent("after")), ActivityTombstoned)
}

// 与用户删除相同：墓碑先进日志，中断后重放；恢复旧快照也不会让数据回来——而且重放时仍然只碰这台设备。
func TestEraseDevice_ReplaysFromTheJournalWithItsScope(t *testing.T) {
	dir := t.TempDir()
	s := openStoreAt(t, dir)
	registerPhone(t, s)
	mustWrite(t, s, fromPhone(capture(10, withID("p"), withText("手机 phoneghost"))))
	mustWrite(t, s, capture(10, withID("l"), withText("电脑 laptopword")))
	snapshot := filepath.Join(t.TempDir(), "snapshot.sqlite")
	noError(t, s.Backup(ctxBg, snapshot))
	s.failpoint = failAt("erase.after-journal")
	_, err := s.EraseDevice(ctxBg, "phone", at(0), at(50), at(1000))
	expectError(t, err, errInjected)
	equal(t, "observations before the replay", stats(t, s).Observations, 2)
	noError(t, s.Close())

	check := func(s *Store, what string) {
		t.Helper()
		if observation(t, s, owner, "o-p") != nil || observation(t, s, owner, "o-l") == nil {
			t.Fatalf("%s: the replay did not remove exactly the phone's data", what)
		}
		list, err := s.Tombstones(ctxBg, 0)
		noError(t, err)
		equal(t, what+": tombstones", len(list), 1)
		equal(t, what+": scope", list[0].DeviceID, "phone")
		equal(t, what+": resend", mustWrite(t, s, fromPhone(capture(10, withID("p")))).Result, Tombstoned)
		equal(t, what+": laptop erased", deviceErased(t, s, LocalDeviceID, 10), false)
		if filesContain(t, dir, "phoneghost") {
			t.Fatalf("%s: erased content is still in the files", what)
		}
		noError(t, s.Close())
	}
	check(openStoreAt(t, dir), "after a crash")

	for _, suffix := range []string{"", "-wal", "-shm"} {
		_ = os.Remove(filepath.Join(dir, DatabaseFileName+suffix))
	}
	data, err := os.ReadFile(snapshot)
	noError(t, err)
	noError(t, os.WriteFile(filepath.Join(dir, DatabaseFileName), data, 0o600))
	check(openStoreAt(t, dir), "after restoring an older backup")
	// 再开一次：日志与数据库一致，不重复重放、不多出墓碑。
	check(openStoreAt(t, dir), "opened again")

	// 撤回接管（v7 的墓碑没有设备列）：不能变成对全部设备生效。
	_, err = ReverseAdoption(ctxBg, dir)
	noError(t, err)
	db, err := openFile(filepath.Join(dir, DatabaseFileName), false, true)
	noError(t, err)
	defer db.Close()
	var left int
	noError(t, db.QueryRow("SELECT COUNT(*) FROM tombstone").Scan(&left))
	equal(t, "tombstones after the reversal", left, 0)
}

// 设备的时钟走得比 Hub 快：已上报的数据晚于 Hub 的现在，照样删得到；墓碑不越过它已有的数据，之后的采集不受影响。
func TestEraseDevice_UsesTheDeviceClock(t *testing.T) {
	s := openStore(t)
	registerPhone(t, s)
	mustWrite(t, s, fromPhone(capture(1300, withID("ahead"))))
	mustWrite(t, s, capture(900, withID("l")))
	equal(t, "captures", eraseDevice(t, s, "phone", 1200, 5000, 1000).Report.Captures, 1)
	equal(t, "at the last capture", deviceErased(t, s, "phone", 1300), true)
	expectWritten(t, mustWrite(t, s, fromPhone(capture(1301, withID("next")))), 1, 0)
	// 整个范围都在它的数据与现在之后：什么都不做。
	equal(t, "future", eraseDevice(t, s, "phone", 8000, 9000, 1000).TombstoneSeq, int64(0))
}

func TestEraseDevice_RefusesUnknownAndRevokedDevicesBeforeTheJournal(t *testing.T) {
	s := openStore(t)
	registerPhone(t, s)
	mustWrite(t, s, fromPhone(capture(10, withID("p"))))
	noError(t, s.RevokeDevice(ctxBg, "phone", at(500)))
	for _, device := range []string{"", "nobody", "phone"} {
		_, err := s.EraseDevice(ctxBg, device, at(0), at(50), at(1000))
		expectError(t, err, domain.ErrInvalidWrite)
	}
	equal(t, "journal entries", len(s.journal.all()), 0)
	equal(t, "observations", stats(t, s).Observations, 1)
}
