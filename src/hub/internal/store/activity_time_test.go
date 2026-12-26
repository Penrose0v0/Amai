package store

import (
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

func TestTimeOfActivities_OverlapCountsOnce(t *testing.T) {
	span := func(from, to float64, origin string) ActivityRecord {
		return ActivityRecord{Start: at(from * 60), End: at(to * 60), Origin: origin}
	}
	idle := span(0, 500, "agent:1")
	idle.Category = "idle"
	got := TimeOfActivities([]ActivityRecord{
		span(0, 40, "agent:1"), span(10, 30, "agent:1"), span(20, 50, "agent:2"), // 0–50，其中 10–40 不止一件
		span(50, 60, "user"),       // 首尾相接：不算同时
		span(100, 110, "agent:1"),  // 中间有空档
		span(60, 100, "rule:idle"), // 离开与空闲不算活动
		idle, span(120, 120, "agent:1"),
	})
	equal(t, "total", got.Total, 70*time.Minute)
	equal(t, "parallel", got.Parallel, 30*time.Minute)
	equal(t, "none", TimeOfActivities(nil), ActivityTime{})
}

// 同时进行的两件事各取各的画面：按证据所在的设备与窗口，不只按时间。
func TestActivityFrames_ComeFromTheActivitysOwnWindows(t *testing.T) {
	s := openStore(t)
	registerDevice(t, s, "air")
	for i := 0; i < 5; i++ {
		when, n := float64(i)*10, string(rune('0'+i))
		add(t, s, when, "code-"+n, screen(i%2), surfaceApp("Xcode"), surfaceText("第 "+n+" 行"), inWindow(1))
		add(t, s, when+1, "talk-"+n, screen(i%2), surfaceApp("Safari"), surfaceText("字幕 "+n), inWindow(2), unfocused())
		// 另一台设备上同名的窗口。
		add(t, s, when+2, "air-"+n, screen(i%2), surfaceApp("Xcode"), surfaceText("行 "+n), inWindow(1), fromDevice(StreamRef{DeviceID: "air", StreamID: "s", Seq: int64(i) + 1}))
	}
	activity := func(title string, links ...LinkWrite) string {
		t.Helper()
		outcome, err := s.UpsertActivity(ctxBg, ActivityWrite{
			Day: "2026-10-19", Start: at(0), End: at(50), Title: title, Category: "other", Status: ActivityClosed, Privacy: InheritedPrivacy(PrivacyFloor{}),
		}, links, domain.AuthorAgent("run"), at(60))
		noError(t, err)
		return outcome.ID
	}
	list := func(id string) []string {
		t.Helper()
		found, err := s.ActivityFrames(ctxBg, owner, id, at(0), at(50), 100)
		noError(t, err)
		return frameIDs(found)
	}
	code := activity("写代码", KeyLink(ObservationTarget("code-2")))
	talk := activity("看讲座", KeyLink(BlockTarget(blockIDs(requireObservation(t, s, owner, "talk-1").Blocks)[0])))
	remote := activity("在另一台上写代码", KeyLink(ObservationTarget("air-3")))
	equalSlices(t, "code", list(code), []string{"code-0", "code-1", "code-2", "code-3", "code-4"})
	equalSlices(t, "talk", list(talk), []string{"talk-0", "talk-1", "talk-2", "talk-3", "talk-4"})
	equalSlices(t, "remote", list(remote), []string{"air-0", "air-1", "air-2", "air-3", "air-4"})
	// 证据所在的窗口在这段时间里没有图像：取那台设备上的其他窗口，不取另一台的。
	mustWrite(t, s, surface(45, "no-image", surfaceApp("Mail"), inWindow(3)))
	equal(t, "same device", len(list(activity("写邮件", KeyLink(ObservationTarget("no-image"))))), 5)
	// 没有证据、或没有这条活动：只按时间取（有焦点的优先）。
	equal(t, "no evidence", len(list(activity("我自己写的"))), 10)
	equal(t, "unknown activity", len(list("nope")), 10)
}
