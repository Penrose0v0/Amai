package store

import (
	"fmt"
	"testing"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// MARK: ObservationFramesTests（ObservationFramesTests.swift）
// 时间线用的"这段时间里有哪些截图"（ObservationFrames）。合成数据。

// windowSurface 同 surface，可以设定是否焦点窗口、用哪个应用。对应 ObservationFramesTests.window。
func windowSurface(focused bool, app string) []surfaceOption {
	window := uint32(2)
	opts := []surfaceOption{surfaceApp(app), surfaceText("第一行\n第二行")}
	if focused {
		window = 1
	} else {
		opts = append(opts, unfocused())
	}
	return append(opts, inWindow(window))
}

func frames(t *testing.T, s *Store, principal domain.Principal, from, to float64, limit int) []ObservationFrame {
	t.Helper()
	out, err := s.ObservationFrames(ctxBg, principal, at(from), at(to), limit)
	noError(t, err)
	return out
}

func frameIDs(frames []ObservationFrame) []string {
	out := make([]string, len(frames))
	for i, f := range frames {
		out[i] = f.ID
	}
	return out
}

func TestObservationFrames_FramesInTheRangeAreEvenlySampled(t *testing.T) {
	s := openStore(t)
	var all []string
	for i := 0; i < 10; i++ {
		id := fmt.Sprintf("o-%d", i)
		add(t, s, float64(i)*10, id, screen(i%2))
		all = append(all, id)
	}
	// 没有图像的不列。
	mustWrite(t, s, surface(15, "no-image"))
	listed := frames(t, s, owner, 0, 90, 100)
	equalSlices(t, "all", frameIDs(listed), all)
	equal(t, "app", str(listed[0].AppName), "Notes")
	equal(t, "time", listed[3].Time.Equal(at(30)), true)
	equal(t, "focused", listed[0].IsFocused, true)
	equalSlices(t, "sampled", frameIDs(frames(t, s, owner, 0, 90, 4)), []string{"o-0", "o-3", "o-6", "o-9"})
	equalSlices(t, "one", frameIDs(frames(t, s, owner, 0, 90, 1)), []string{"o-5"})
	equalSlices(t, "range", frameIDs(frames(t, s, owner, 25, 45, 10)), []string{"o-3", "o-4"})
	// 没有可取的数量、或范围倒置：空。
	equal(t, "zero limit", len(frames(t, s, owner, 0, 90, 0)), 0)
	equal(t, "inverted range", len(frames(t, s, owner, 90, 0, 10)), 0)
}

func TestObservationFrames_FocusedWindowsArePreferred(t *testing.T) {
	s := openStore(t)
	add(t, s, 0, "bg-1", screen(0), windowSurface(false, "Monitor")...)
	add(t, s, 10, "fg", screen(1), windowSurface(true, "Notes")...)
	add(t, s, 20, "bg-2", screen(0), windowSurface(false, "Monitor")...)
	equalSlices(t, "focused", frameIDs(frames(t, s, owner, 0, 20, 5)), []string{"fg"})
	// 没有焦点窗口的画面时取其他的。
	equalSlices(t, "background", frameIDs(frames(t, s, owner, 15, 20, 5)), []string{"bg-2"})
}

// 没有图像授权的云端引擎连有哪些时刻有图也拿不到。
func TestObservationFrames_PrincipalsWithoutImageAccessGetNothing(t *testing.T) {
	s := openStore(t)
	add(t, s, 0, "o-1", screen(0))
	noError(t, s.AuthorizeCloudEngine(ctxBg, "cloud", false, at(0)))
	equal(t, "cloud engine", len(frames(t, s, domain.CloudEngine("cloud"), 0, 10, 5)), 0)
	equalSlices(t, "local engine", frameIDs(frames(t, s, imageEngine, 0, 10, 5)), []string{"o-1"})
	// 没有被选为引擎的云端模型、没有授权的下游 Agent：明确拒绝，不是空结果。
	_, err := s.ObservationFrames(ctxBg, domain.CloudEngine("other"), at(0), at(10), 5)
	expectError(t, err, domain.ErrAccessDenied)
	_, err = s.ObservationFrames(ctxBg, imageAgent, at(0), at(10), 5)
	expectError(t, err, domain.ErrAccessDenied)
}

// MARK: Host 特有

// 应用名与标题按访问主体过滤；应用与标题都看不到的画面不列出。
func TestObservationFrames_NamesAreFilteredByPrincipal(t *testing.T) {
	s := openStore(t)
	imageGrant(t, s, domain.Personal)
	add(t, s, 0, "both", screen(0), surfaceApp("A"), appLevel(l0), titled("可见的标题", l1))
	add(t, s, 10, "app-only", screen(1), surfaceApp("B"), appLevel(l1), titled("敏感的标题", l2))
	add(t, s, 20, "title-only", screen(2), surfaceApp("C"), appLevel(l3), titled("另一个标题", l0))
	add(t, s, 30, "neither", screen(3), surfaceApp("D"), appLevel(l3), titled("看不到", l3))
	add(t, s, 40, "unclassified", screen(4), surfaceApp("E"))
	listed := frames(t, s, imageAgent, 0, 100, 10)
	equalSlices(t, "agent", frameIDs(listed), []string{"both", "app-only", "title-only"})
	equal(t, "both app", str(listed[0].AppName), "A")
	equal(t, "both title", str(listed[0].WindowTitle), "可见的标题")
	equal(t, "app-only title", str(listed[1].WindowTitle), "<nil>")
	equal(t, "title-only app", str(listed[2].AppName), "<nil>")
	equal(t, "title-only title", str(listed[2].WindowTitle), "另一个标题")
	equal(t, "owner", len(frames(t, s, owner, 0, 100, 10)), 5)
	// 引擎看得到未分类与 L3。
	equal(t, "engine", len(frames(t, s, imageEngine, 0, 100, 10)), 5)
}

func TestEvenlySampled_KeepsTheEndsAndRoundsHalfAwayFromZero(t *testing.T) {
	items := []int{0, 1, 2, 3, 4, 5, 6, 7}
	equalSlices(t, "under the limit", evenlySampled(items, 8), items)
	equalSlices(t, "three", evenlySampled(items, 3), []int{0, 4, 7})
	equalSlices(t, "two", evenlySampled(items, 2), []int{0, 7})
	equalSlices(t, "one", evenlySampled(items, 1), []int{4})
	equalSlices(t, "five", evenlySampled(items, 5), []int{0, 2, 4, 5, 7})
}
