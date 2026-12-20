package overview

import (
	"fmt"
	"reflect"
	"strings"
	"testing"
	"time"
)

// 从 Tests/AmaiStoreTests/OverviewTests.swift 移植的 `OverviewAccessTests`。
//
// 访问主体的判定（授权、访问被拒）在取数层，不在本包：这里用测试替身按 Swift 的 `Visibility` 规则把数据投影成 Source，
// 验证的是"算法只由可见的东西算出结果"。对应关系：用户本人 = ownerPrincipal；本机 / 用户选定的云端引擎 = enginePrincipal；
// 授权到 L1 的外部主体 = externalPrincipal(personal)。

var cloudPrincipal = externalPrincipal(personal)

// mixed：三段活动接连发生——一段各等级混在一起（0–120 秒）；一段应用与内容可见、标题是 L2（120–240 秒）；
// 一段对任何模型都不可见，是 L4 的密码管理器（240–540 秒）。之后五分钟的采集被隐私策略跳过（540–830 秒）。
func mixed() *fakeStore {
	store := newStore()
	text := "公开的发布说明 release notes\n我的项目笔记 project plan\n工资条明细 salary slip\n保险箱口令 vault phrase\n来历不明的一行 unknown line"
	for index := 0; index < 12; index++ {
		shot(float64(index)*10, text).in("Safari", "混合页面").withLevels(shareable, personal, sensitive, restricted, unclassified).write(store)
	}
	for index := 0; index < 12; index++ {
		s := shot(120+float64(index)*10, "季度计划第一条 roadmap\n体检报告摘要 checkup").in("备忘录", "体检与计划").withLevels(personal, sensitive)
		s.titleLevel = sensitive
		s.write(store)
	}
	for index := 0; index < 30; index++ {
		s := shot(240+float64(index)*10, "银行卡主密码 master key").in("密码管理器", "保险库").withLevels(cloudProhibited)
		s.appLevel, s.titleLevel = cloudProhibited, cloudProhibited
		s.write(store)
	}
	for index := 0; index < 30; index++ {
		skippedShot(540+float64(index)*10, "excludedApp").write(store)
	}
	return store
}

func appNames(shares []ContextShare) []string {
	out := make([]string, len(shares))
	for i := range shares {
		out[i] = sv(shares[i].AppName)
	}
	return out
}

func windowTitles(shares []ContextShare) []string {
	out := make([]string, len(shares))
	for i := range shares {
		out[i] = sv(shares[i].WindowTitle)
	}
	return out
}

var accessTests = []portedTest{
	{"externalPrincipalWithoutGrantIsDenied", func(h *harness) {
		// Swift 的这个测试验证没有授权的外部主体得到 `StoreError.accessDenied`。授权在取数层判定，本包没有可以移植的行为。
		h.t.Skip("访问被拒由取数层（授权）决定，不属于算法包")
	}},
	{"ownerSeesEverything", func(h *harness) {
		result := h.overview(mixed(), 0, 1000, Tokens(4000), ownerPrincipal, nil)
		equal(h, kinds(result), []Kind{KindActivity, KindActivity, KindActivity, KindSkipped, KindGap}, "kinds")
		h.expect(!result.IsFiltered, "not filtered")
		all := everything(result)
		for _, expected := range []string{"release notes", "salary slip", "vault phrase", "unknown line", "checkup", "master key",
			"混合页面", "体检与计划", "密码管理器", "保险库", "excludedApp"} {
			h.expect(strings.Contains(all, expected), "%s missing", expected)
		}
		equal(h, result.Statistics.CaptureCount, 84, "captureCount")
	}},
	// Amai 自己的引擎（本机，或用户选定的云端模型）：读得到 L0–L3 与尚未分类的内容，读不到 L4；被跳过的时段看得到（只有原因）。
	// Swift 里对两种引擎主体各跑一遍；两者在取数层得到同一种可见性（`Visibility.engine`），这里只有一种。
	{"enginesSeeEverythingButCloudProhibited", func(h *harness) {
		result := h.overview(mixed(), 0, 1000, Tokens(4000), enginePrincipal, nil)
		h.expect(result.IsFiltered, "filtered")
		all := everything(result)
		for _, expected := range []string{"release notes", "salary slip", "vault phrase", "unknown line", "checkup", "混合页面", "体检与计划", "excludedApp"} {
			h.expect(strings.Contains(all, expected), "%s missing", expected)
		}
		for _, hidden := range []string{"master key", "银行卡", "密码管理器", "保险库"} {
			h.expect(!strings.Contains(all, hidden), "%s leaked", hidden)
		}
		// 密码管理器那五分钟没有任何可见的东西：落在空档里，写成"无可见数据"。
		want := []Kind{KindActivity, KindActivity, KindGap, KindSkipped, KindGap}
		if equal(h, kinds(result), want, "kinds"); len(result.Segments) != len(want) {
			return
		}
		equal(h, result.Segments[2].Start, at(230), "gap start")
		equal(h, result.Segments[2].End, at(540), "gap end")
		equal(h, result.Segments[3].SkipReasons, []string{"excludedApp"}, "skipReasons")
		equal(h, result.Statistics.CaptureCount, 54, "captureCount")
		h.expect(strings.Contains(all, "无可见数据"), "gap label for filtered readers")
		h.expect(!strings.Contains(all, "无采集"), "gap label for the owner must not appear")
	}},
	// 授权到 L1 的外部主体：L2、L3、未分类的块，被隐藏的标题与应用，被跳过的时段，都不出现在任何字段里。
	{"externalPrincipalSeesOnlyWhatItMayRead", func(h *harness) {
		store := mixed()
		for _, budget := range []Budget{Tokens(400), Tokens(4000), Characters(800)} {
			result := h.overview(store, 0, 1000, budget, cloudPrincipal, nil)
			h.expect(result.IsFiltered, "filtered")
			all := everything(result)
			for _, hidden := range []string{"salary", "工资条", "vault", "保险箱", "unknown", "来历不明", "checkup", "体检", "master key", "银行卡",
				"密码管理器", "保险库", "excludedApp", "隐私跳过"} {
				h.expect(!strings.Contains(all, hidden), "%s leaked with %v", hidden, budget)
			}
			want := []Kind{KindActivity, KindActivity, KindGap}
			if equal(h, kinds(result), want, "kinds"); len(result.Segments) != len(want) {
				return
			}
			equal(h, excerptTexts(result.Segments[0].Excerpts), []string{"公开的发布说明 release notes", "我的项目笔记 project plan"}, "first excerpts")
			equal(h, result.Segments[0].NewBlockCount, 2, "first newBlockCount")
			equal(h, windowTitles(result.Segments[0].Contexts), []string{"混合页面"}, "first titles")
			// 标题是 L2：应用可见，标题不给。
			equal(h, appNames(result.Segments[1].Contexts), []string{"备忘录"}, "second apps")
			equal(h, windowTitles(result.Segments[1].Contexts), []string{"<nil>"}, "second titles")
			equal(h, excerptTexts(result.Segments[1].Excerpts), []string{"季度计划第一条 roadmap"}, "second excerpts")
			// 密码管理器与被跳过的时段合在一个空档里，与"没有采集"不可区分。
			equal(h, result.Segments[2].Start, at(230), "gap start")
			equal(h, result.Segments[2].End, at(1000), "gap end")
			equal(h, result.Segments[2].CaptureCount, 0, "gap captures")
			equal(h, result.Statistics.CaptureCount, 24, "captureCount")
			equal(h, result.Statistics.SkippedSeconds, 0.0, "skippedSeconds")
			apps := make([]string, len(result.Statistics.Apps))
			for i, app := range result.Statistics.Apps {
				apps[i] = sv(app.AppName)
			}
			equal(h, apps, []string{"Safari", "备忘录"}, "apps")
		}
	}},
	// 概览给出的每个标识，同一个主体都能用读取接口取到，取到的内容里有那一行摘录。
	{"identifiersInTheOverviewAreReadableByTheSamePrincipal", func(h *harness) {
		store := mixed()
		for _, principal := range []visibility{ownerPrincipal, enginePrincipal, cloudPrincipal} {
			result := h.overview(store, 0, 1000, Tokens(4000), principal, nil)
			h.expect(len(allExcerpts(result)) > 0, "no excerpts for %v", principal)
			for i := range result.Segments {
				segment := &result.Segments[i]
				for _, id := range segment.ObservationIDs {
					_, _, _, ok := store.observation(id, principal)
					h.expect(ok, "observation %s is not readable by %v", id, principal)
				}
				for _, excerpt := range segment.Excerpts {
					wallTime, blocks, _, ok := store.observation(excerpt.ObservationID, principal)
					if !ok {
						h.t.Errorf("observation %s of an excerpt is not readable by %v", excerpt.ObservationID, principal)
						continue
					}
					found := false
					for _, block := range blocks {
						if block.ID == excerpt.BlockID && block.Text == excerpt.Text {
							found = true
						}
					}
					h.expect(found, "block %d %q not in observation %s for %v", excerpt.BlockID, excerpt.Text, excerpt.ObservationID, principal)
					equal(h, wallTime, excerpt.Time, "excerpt time")
				}
			}
		}
	}},

	// 以下三个测试是同一种做法：两份数据只在访问主体**看不到**的地方不同，它得到的概览必须相同
	//（内容块标识除外：标识随数据库里别的数据的多少变化）。

	// 被隐藏的标题来回变：不能在输出里留下任何痕迹——不切段、不计切换、不多出"窗口"。
	{"hiddenTitleChangesLeaveNoTrace", func(h *harness) {
		build := func(titles []string) *fakeStore {
			store := newStore()
			for index := 0; index < 60; index++ {
				s := shot(float64(index)*10, page(fmt.Sprintf("公开文档第 %d 部分", index/20), 12)).in("Safari", titles[(index/3)%len(titles)])
				s.titleLevel = sensitive
				s.write(store)
			}
			return store
		}
		steady := build([]string{"工资单"})
		changing := build([]string{"工资单", "体检报告", "离职协议", "贷款合同"})
		a := h.overview(steady, 0, 600, Tokens(4000), cloudPrincipal, nil)
		b := h.overview(changing, 0, 600, Tokens(4000), cloudPrincipal, nil)
		equal(h, shape(a), shape(b), "shape")
		equal(h, withoutBlockIDs(a.Render(time.UTC)), withoutBlockIDs(b.Render(time.UTC)), "rendered")
		equal(h, len(a.Segments), 3, "segments")
		for i := range a.Segments {
			segment := &a.Segments[i]
			h.expect(segment.SwitchCount == 0 && segment.ContextCount == 1 && segment.Contexts[0].WindowTitle == nil, "segment %d shows a trace", i)
		}
		h.expect(!strings.Contains(everything(b), "体检报告"), "hidden title leaked")
		// 对照：用户本人看得到标题的变化。
		owner := h.overview(changing, 0, 600, Tokens(4000), ownerPrincipal, nil)
		equal(h, owner.Statistics.ContentSegmentCount, 22, "owner contentSegmentCount")
		switches := 0
		titles := map[string]bool{}
		for i := range owner.Segments {
			switches += owner.Segments[i].SwitchCount
			for _, context := range owner.Segments[i].Contexts {
				if context.WindowTitle != nil {
					titles[*context.WindowTitle] = true
				}
			}
		}
		h.expect(switches > 10, "owner switches: %d", switches)
		h.expect(len(titles) >= 3, "owner titles: %d", len(titles))
		h.expect(!reflect.DeepEqual(shape(owner), shape(h.overview(steady, 0, 600, Tokens(4000), ownerPrincipal, nil))), "owner sees the difference")
	}},
	// 看不到的内容块整屏更替，而看得到的那几行没变：不切段，新增内容数也不变。
	{"hiddenContentChangesLeaveNoTrace", func(h *harness) {
		build := func(changing bool) *fakeStore {
			store := newStore()
			for index := 0; index < 40; index++ {
				var lines []string
				var levels []int
				for i := 1; i <= 4; i++ {
					lines = append(lines, fmt.Sprintf("看板上公开的第 %d 行指标说明", i))
					levels = append(levels, personal)
				}
				customer := 0
				if changing {
					customer = index / 2
				}
				for i := 1; i <= 20; i++ {
					lines = append(lines, fmt.Sprintf("客户 %d 的第 %d 笔交易明细与金额", customer, i))
					levels = append(levels, sensitive)
				}
				shot(float64(index)*10, strings.Join(lines, "\n")).in("Numbers", "看板").withLevels(levels...).write(store)
			}
			return store
		}
		steady := build(false)
		changing := build(true)
		a := h.overview(steady, 0, 400, Tokens(4000), cloudPrincipal, nil)
		b := h.overview(changing, 0, 400, Tokens(4000), cloudPrincipal, nil)
		equal(h, shape(a), shape(b), "shape")
		equal(h, withoutBlockIDs(a.Render(time.UTC)), withoutBlockIDs(b.Render(time.UTC)), "rendered")
		equal(h, len(a.Segments), 1, "segments")
		equal(h, a.Statistics.NewBlockCount, 4, "newBlockCount")
		equal(h, a.Statistics.ContentSegmentCount, 1, "contentSegmentCount")
		// 对照：用户本人眼里内容每二十秒整屏更替一次，会被切开。
		equal(h, h.overview(changing, 0, 400, Tokens(4000), ownerPrincipal, nil).Statistics.ContentSegmentCount, 20, "owner, changing")
		equal(h, h.overview(steady, 0, 400, Tokens(4000), ownerPrincipal, nil).Statistics.ContentSegmentCount, 1, "owner, steady")
	}},
	// 完全不可见的活动与被跳过的时段：与"那些采集根本不存在"得到同样的概览。
	{"invisibleCapturesAreIndistinguishableFromNoCaptures", func(h *harness) {
		build := func(withHidden bool) *fakeStore {
			store := newStore()
			holdDefault(store, 0, 20, page("上午的公开文档", 12))
			if withHidden {
				// 未分类的应用里未分类的内容，再加一段被跳过的采集。
				levels := make([]int, 12)
				for i := range levels {
					levels[i] = unclassified
				}
				for index := 0; index < 30; index++ {
					s := shot(200+float64(index)*10, page("未分类应用里的内容", 12)).in("某个应用", "某个窗口").withLevels(levels...)
					s.appLevel, s.titleLevel = unclassified, unclassified
					s.write(store)
				}
				for index := 0; index < 10; index++ {
					skippedShot(500+float64(index)*10, "userPaused").write(store)
				}
			}
			holdDefault(store, 600, 20, page("下午的公开文档", 12))
			return store
		}
		hidden := build(true)
		absent := build(false)
		a := h.overview(hidden, 0, 800, Tokens(4000), cloudPrincipal, nil)
		b := h.overview(absent, 0, 800, Tokens(4000), cloudPrincipal, nil)
		equal(h, shape(a), shape(b), "shape")
		equal(h, withoutBlockIDs(a.Render(time.UTC)), withoutBlockIDs(b.Render(time.UTC)), "rendered")
		equal(h, kinds(a), []Kind{KindActivity, KindGap, KindActivity}, "kinds")
		equal(h, a.Statistics.CaptureCount, 40, "captureCount")
		h.expect(strings.Contains(a.Render(time.UTC), "#2 03:03–03:10 7m 无可见数据\n"), "gap line:\n%s", a.Render(time.UTC))
		// 对照：本机主体读得到未分类的内容与跳过的原因。
		local := h.overview(hidden, 0, 800, Tokens(4000), enginePrincipal, nil)
		equal(h, kinds(local), []Kind{KindActivity, KindActivity, KindSkipped, KindActivity}, "local kinds")
		equal(h, local.Statistics.CaptureCount, 80, "local captureCount")
	}},
}

func TestOverviewAccess(t *testing.T) { runPorted(t, "OverviewAccessTests", accessTests, nil) }
