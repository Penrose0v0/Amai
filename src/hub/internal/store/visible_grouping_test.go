package store

import (
	"fmt"
	"math/rand"
	"slices"
	"strings"
	"testing"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 检索结果的合并按访问主体看得见的内容判断（ADR-0024 决定三）：看不见的部分变了，结果不多出一条；匹配与排序不变。

func observationGrant(t *testing.T, s *Store, level domain.PrivacyLevel) {
	t.Helper()
	noError(t, s.SetGrant(ctxBg, downstream, domain.ScopeObservation, level, GrantOptions{SensitiveConfirmed: true}, at(0)))
}

func TestVisibleGrouping_HiddenChangesDoNotSplitResults(t *testing.T) {
	s := openStore(t)
	observationGrant(t, s, domain.Personal)
	write := func(t float64, title, hidden string, titleLevel *domain.PrivacyLevel) SealedBatch {
		return capture(t, withText("公开的一行 openword\n"+hidden), withLevels(l1, l3), withTitle(title), withAppLevel(l0), withTitleLevel(titleLevel))
	}
	for _, batch := range []SealedBatch{
		write(0, "标题一", "隐藏的第一版", l3), write(60, "标题二", "隐藏的第二版", l3), write(120, "标题二", "隐藏的第三版", l3),
		// 可见的标题不同：另一份。
		write(180, "公开的标题", "隐藏的第三版", l0),
	} {
		mustWrite(t, s, batch)
	}
	hits := search(t, s, downstream, nil)
	equal(t, "downstream hits", len(hits), 2)
	equal(t, "merged count", hits[1].Count, 3)
	equal(t, "merged from", hits[1].FirstSeen, at(0))
	equal(t, "merged until", hits[1].LastSeen, at(120))
	equal(t, "with keywords", len(search(t, s, downstream, keywords("openword"))), 2)
	// 用户本人看得到全部，仍按整份内容合并。
	equal(t, "owner hits", len(search(t, s, owner, nil)), 4)
	// 用户本人的结果里，隐藏的内容照样能检索到；下游不能。
	equal(t, "owner finds hidden", len(search(t, s, owner, keywords("隐藏的第二版"))) > 0, true)
	equal(t, "downstream does not", len(search(t, s, downstream, keywords("隐藏的第二版"))), 0)
}

// 随机数据：与逐条推算的结果一致；分页拼起来与一次取完相同；没有任何隐藏内容时与用户本人的结果相同。
func TestVisibleGrouping_MatchesADirectComputation(t *testing.T) {
	for seed := range int64(6) {
		rng := rand.New(rand.NewSource(seed))
		s := openStore(t)
		observationGrant(t, s, domain.Personal)
		levels := []*domain.PrivacyLevel{l0, l1, l3, nil}
		if seed%2 == 1 {
			levels = levels[:2]
		}
		type row struct {
			id, key string
			time    float64
		}
		var rows []row
		now := 0.0
		n := 150
		if seed == 0 {
			n = 1200 // 超过一页
		}
		for range n {
			now += float64(rng.Intn(4) * 90)
			var texts, visible []string
			var chosen []*domain.PrivacyLevel
			for range 2 {
				// 等级由文字决定：同一个内容块只有一个等级。
				k := rng.Intn(6)
				level := levels[k%len(levels)]
				text := fmt.Sprintf("第 %d 种内容的文字", k)
				texts, chosen = append(texts, text), append(chosen, level)
				if level != nil && *level <= domain.Personal {
					visible = append(visible, text)
				}
			}
			titleKey := rng.Intn(3)
			title, titleLevel := fmt.Sprintf("标题%d", titleKey), levels[titleKey%len(levels)]
			id := fmt.Sprintf("c-%05d", len(rows))
			mustWrite(t, s, capture(now, withID(id), withText(strings.Join(texts, "\n")), withLevels(chosen...), withTitle(title), withTitleLevel(titleLevel), withAppLevel(l0)))
			key := strings.Join(visible, "|")
			if titleLevel != nil && *titleLevel <= domain.Personal {
				key += "#" + title
			}
			rows = append(rows, row{"o-" + id, key, now})
		}
		type group struct {
			id          string
			first, last float64
			count       int
		}
		var want []group
		slices.SortStableFunc(rows, func(a, b row) int {
			if a.time != b.time {
				return int(b.time - a.time)
			}
			return strings.Compare(a.id, b.id)
		})
		latest := map[string]int{}
		for _, r := range rows {
			if i, ok := latest[r.key]; ok && want[i].first-r.time <= mergeGap {
				want[i].first, want[i].count = r.time, want[i].count+1
				continue
			}
			latest[r.key] = len(want)
			want = append(want, group{r.id, r.time, r.time, 1})
		}
		fetch := func(principal domain.Principal, limit, offset int) []string {
			hits, err := trySearch(s, principal, func(q *ObservationQuery) { q.Limit, q.Offset = limit, offset })
			noError(t, err)
			out := make([]string, len(hits))
			for i, h := range hits {
				out[i] = fmt.Sprint(h.ID, h.FirstSeen, h.LastSeen, h.Count)
			}
			return out
		}
		expected := make([]string, len(want))
		for i, g := range want {
			expected[i] = fmt.Sprint(g.id, at(g.first), at(g.last), g.count)
		}
		all := fetch(downstream, 10_000, 0)
		equalSlices(t, fmt.Sprint("seed ", seed), all, expected)
		var paged []string
		for offset := 0; offset < len(all)+7; offset += 7 {
			paged = append(paged, fetch(downstream, 7, offset)...)
		}
		equalSlices(t, "paged", paged, all)
		if seed%2 == 1 {
			equalSlices(t, "same as the owner", all, fetch(owner, 10_000, 0))
		}
	}
}
