package store

import (
	"strings"
	"testing"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 整条引用的证据范围（ADR-0024 决定二）：所写的内容能可靠定位时只按相关的行继承，否则保留按整屏最高等级的规则。

var scopeScreen = []struct {
	text  string
	level *domain.PrivacyLevel
}{
	{"评审会改到周四下午三点", l1},
	{"王芳：我上周确诊了甲状腺结节", l3},
	{"食堂菜单", l0},
}

// scopeStore 写入一屏内容，返回一个写记忆并取等级的函数。
func scopeStore(t *testing.T, opts ...captureOption) (*Store, func(text string, links ...LinkWrite) (string, int)) {
	t.Helper()
	s := openStore(t)
	var lines []string
	var levels []*domain.PrivacyLevel
	for _, l := range scopeScreen {
		lines, levels = append(lines, l.text), append(levels, l.level)
	}
	mustWrite(t, s, capture(0, append([]captureOption{withText(strings.Join(lines, "\n")), withLevels(levels...), withAppLevel(l0), withTitle("产品群"), withTitleLevel(l0)}, opts...)...))
	return s, func(text string, links ...LinkWrite) (string, int) {
		id := addMemory(t, s, memoryWrite(text, memPrivacy(inherited(l0))), append(links, KeyLink(ObservationTarget("o-c-0.0"))), agent)
		return id, first(derivedRow(t, s, "memory", id))
	}
}

func TestEvidenceScope_NarrowsOnlyWhenEveryWordIsFound(t *testing.T) {
	_, level := scopeStore(t)
	for _, c := range []struct {
		name, text string
		want       int
	}{
		{"literal", "评审会改到周四下午三点", 1},
		{"with narration", "用户查看了产品群，评审会改到周四", 1},
		{"the source's own date", "2026-10-19 评审会改到周四", 1},
		{"the sensitive line itself", "王芳确诊了甲状腺结节", 3},
		{"mentions a person from the sensitive line", "王芳的评审会改到周四", 3},
		// 以下都不能可靠定位：保留整屏最高的等级。
		{"paraphrase of the sensitive line", "她身体不太好，评审会改到周四", 3},
		{"translation", "Wang Fang was diagnosed with a thyroid nodule", 3},
		{"an inferred date", "评审会改到 10 月 22 日", 3},
		{"one extra word", "评审会改到周四，需要复查", 3},
		{"one extra Latin word", "评审会改到周四 thyroid", 3},
		{"nothing but narration", "用户查看了页面", 3},
		{"an unrelated name", "陈晨的评审会改到周四", 3},
	} {
		if _, got := level(c.text); got != c.want {
			t.Errorf("%s: %q = L%d, want L%d", c.name, c.text, got, c.want)
		}
	}
}

// 同样的信息在屏幕上别处有更高的等级时，按高的算。标题与应用始终计入。
func TestEvidenceScope_CountsEveryPlaceTheInformationAppears(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, capture(0, withText("评审会改到周四\n评审会改到周四 因为王芳住院"), withLevels(l0, l3), withTitle("群"), withTitleLevel(l0), withAppLevel(l0)))
	mustWrite(t, s, capture(10, withText("食堂菜单\n无关的一行"), withLevels(l0, l3), withTitle("私密的标题"), withTitleLevel(l2), withAppLevel(l0)))
	for observation, c := range map[string]struct {
		text string
		want int
	}{"o-c-0.0": {"评审会改到周四", 3}, "o-c-10.0": {"食堂菜单", 2}} {
		id := addMemory(t, s, memoryWrite(c.text, memPrivacy(inherited(l0))), []LinkWrite{KeyLink(ObservationTarget(observation))}, agent)
		equal(t, observation, first(derivedRow(t, s, "memory", id)), c.want)
	}
}

// 屏幕上有 L4 时不缩小：能不能发给云端模型不靠推断放宽。
func TestEvidenceScope_NeverNarrowsL4(t *testing.T) {
	s, level := scopeStore(t)
	id, got := level("评审会改到周四")
	equal(t, "before", got, 1)
	_, err := s.ApplyCloudCheck(ctxBg, []int64{blockIDsOf(t, s, "o-c-0.0")[2]}, nil, "rules-9")
	noError(t, err)
	equal(t, "after", first(derivedRow(t, s, "memory", id)), 4)
}

// 相关的行之后升级，派生数据跟着升；无关的行升级，不受影响。
func TestEvidenceScope_FollowsTheLocatedLines(t *testing.T) {
	s, level := scopeStore(t)
	id, _ := level("评审会改到周四")
	blocks := blockIDsOf(t, s, "o-c-0.0")
	setBlock(t, s, blocks[2], l3, testModel)
	equal(t, "an unrelated line", first(derivedRow(t, s, "memory", id)), 1)
	setBlock(t, s, blocks[0], l2, testModel)
	equal(t, "the located line", first(derivedRow(t, s, "memory", id)), 2)
}

// 改写之后不能再定位时回到原来的规则；之后再改回来也不重新缩小。模型的改写不能让等级降低。
func TestEvidenceScope_RewritesNeverLowerTheLevel(t *testing.T) {
	s, level := scopeStore(t)
	id, _ := level("评审会改到周四")
	rewrite := func(text string, author domain.WriteAuthor) int {
		_, err := s.UpdateMemory(ctxBg, id, MemoryChange{Text: &text, Floor: Floor(domain.Shareable)}, nil, author, at(1))
		noError(t, err)
		return first(derivedRow(t, s, "memory", id))
	}
	equal(t, "narrower text", rewrite("食堂菜单", agent), 1)
	equal(t, "not locatable", rewrite("大家都很忙", agent), 3)
	equal(t, "locatable again", rewrite("食堂菜单", agent), 3)
}

// 用户改写自己的记忆时同样重新判断。
func TestEvidenceScope_UserEditsAreReviewed(t *testing.T) {
	s, level := scopeStore(t)
	id, got := level("评审会改到周四")
	equal(t, "before", got, 1)
	text := "她最近身体不好"
	_, err := s.UpdateMemory(ctxBg, id, MemoryChange{Text: &text}, nil, user, at(1))
	noError(t, err)
	equal(t, "after", first(derivedRow(t, s, "memory", id)), 3)
}

// 感知数据到期之后，等级保持到期之前的值，不升到整屏的最高等级，也不降低。
func TestEvidenceScope_KeepsItsLevelWhenTheSourceExpires(t *testing.T) {
	s, level := scopeStore(t)
	narrowed, _ := level("评审会改到周四")
	whole, _ := level("大家都很忙")
	_, err := s.PurgeObservations(ctxBg, at(100))
	noError(t, err)
	// 等级从下限重新算一遍：并进下限的也只是相关的行。
	_, err = s.RecalculateInheritedPrivacy(ctxBg)
	noError(t, err)
	equal(t, "narrowed", first(derivedRow(t, s, "memory", narrowed)), 1)
	equal(t, "whole", first(derivedRow(t, s, "memory", whole)), 3)
}

// 合并进来的整条引用按保留的那条的文字判断：保留的那条能定位时照旧，不能（或是升级之前的旧数据）时按整屏计。
func TestEvidenceScope_MergedEvidenceIsJudgedByTheKeptText(t *testing.T) {
	for _, c := range []struct {
		text string
		old  bool
		want int
	}{{"另一屏的一行", false, 0}, {"大家都很忙", false, 3}, {"另一屏的一行", true, 3}} {
		s, level := scopeStore(t)
		mustWrite(t, s, capture(10, withText("另一屏的一行"), withLevels(l0), withTitleLevel(l0), withAppLevel(l0)))
		kept := addMemory(t, s, memoryWrite(c.text, memPrivacy(inherited(l0))), []LinkWrite{KeyLink(ObservationTarget("o-c-10.0"))}, agent)
		if c.old {
			exec(t, s, "UPDATE link SET located = 0 WHERE from_id = ?", kept)
		}
		merged, _ := level("评审会改到周四")
		noError(t, s.MergeMemories(ctxBg, kept, []string{merged}, agent, at(5)))
		if got := first(derivedRow(t, s, "memory", kept)); got != c.want {
			t.Errorf("%+v: L%d", c, got)
		}
	}
}
