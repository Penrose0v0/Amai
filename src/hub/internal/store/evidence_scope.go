package store

import (
	"database/sql"
	"slices"
	"strings"
	"unicode"

	"golang.org/x/text/unicode/norm"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 整条引用的证据范围（ADR-0024 决定二）。
//
// 一条活动或记忆整条引用一条感知数据时，等级缺省取整屏里最高的，同屏无关的内容也算在内。这里判断所写的内容能不能
// **可靠地**定位到屏幕上的某几行：能，就只按那几行（加上应用与标题）继承；不能，保留原来的规则。不调用模型。
//
// 可靠的条件是没有解释不了的内容：除了虚词与固定的叙述用语（"查看""在…中"），文字里的每一个词、每一个数字都要在
// 被引用的内容里原样出现。改写、概括、翻译、推算出来的日期都会让它不成立——那样的文字可能来自没有定位到的一行。
// 定位到的是**所有**含有其中任何一个词的行，不是最像的那几行：别处有同样的信息、等级更高时，自然按高的算。
// 判断的漏失率与触发率见 docs/permission-semantics-plan.md §7.2。

// scopeTerms 是一段文字里可以用来定位的词：数字、拉丁词、相邻两个中日文字。
type scopeTerms map[string]bool

func (t scopeTerms) sharesAny(other scopeTerms) bool {
	if len(t) > len(other) {
		t, other = other, t
	}
	for term := range t {
		if other[term] {
			return true
		}
	}
	return false
}

// narrationWords、narrationPhrases 是描述"用户在做什么"的固定用语与虚词：它们不携带屏幕上的信息，找不到来源也不算解释不了。
// 只能放意思固定、与内容无关的词；"预约""讨论""付款"这样说明了事情本身的词不能放进来。
var narrationWords = func() map[string]bool {
	m := map[string]bool{}
	for _, w := range strings.Fields(`the a an and or of to in on at for with by from as is are was were be been it its this that these those
		s user their they has had have viewed view opened open read reviewed looked saw seen showing shows shown while then also after before during
		said says noted states stated per according keeps now am pm`) {
		m[w] = true
	}
	return m
}()

var narrationPhrases = func() [][]rune {
	var out [][]rune
	for _, p := range strings.Fields(`用户 查看 打开 浏览 阅读 翻阅 看到 看了 显示 画面 屏幕 页面 窗口 应用 期间 之后 随后 然后 其中 其间 以及 并且
		决定 告知 通知 回复 提出 规定 计划 预计 记录 记有 原因 理由 群里 群中 频道 当天 当日 同日 当时 目前
		的 了 在 是 和 与 及 或 也 把 被 对 从 到 向 中 里 上 时 后 前 并 其 该 为 有 于 由 因 按 据 已 则 称 说 记 用 个 第 起
		年 月 日 点 分 周
		ユーザー 確認 表示 記録 した して する いる から まで を に は が の で と も へ`) {
		out = append(out, []rune(p))
	}
	slices.SortStableFunc(out, func(a, b []rune) int { return len(b) - len(a) })
	return out
}()

type scopeRun struct {
	kind byte // 'n' 数字，'w' 拉丁词，'c' 中日文
	text []rune
}

func scopeRuns(text string) []scopeRun {
	var out []scopeRun
	var current scopeRun
	flush := func() {
		if len(current.text) > 0 {
			out = append(out, current)
		}
		current = scopeRun{}
	}
	for _, r := range norm.NFKC.String(text) {
		var kind byte
		switch {
		case unicode.IsDigit(r):
			kind = 'n'
		case unicode.In(r, unicode.Han, unicode.Hiragana, unicode.Katakana) || r == 'ー' || r == '々':
			kind = 'c'
		case unicode.IsLetter(r) || unicode.IsNumber(r) || unicode.IsMark(r):
			kind = 'w'
		}
		if kind != current.kind {
			flush()
			current.kind = kind
		}
		if kind != 0 {
			current.text = append(current.text, unicode.ToLower(r))
		}
	}
	flush()
	return out
}

// numberTerm 去掉前导的零："05" 与 "5" 是同一个数。
func numberTerm(digits []rune) string {
	trimmed := strings.TrimLeft(string(digits), "0")
	if trimmed == "" {
		trimmed = "0"
	}
	return "#" + trimmed
}

func scopeTermsOf(texts ...string) scopeTerms {
	terms := scopeTerms{}
	for _, text := range texts {
		for _, run := range scopeRuns(text) {
			switch run.kind {
			case 'n':
				terms[numberTerm(run.text)] = true
			case 'w':
				terms[string(run.text)] = true
			case 'c':
				for i := 0; i+1 < len(run.text); i++ {
					terms[string(run.text[i:i+2])] = true
				}
			}
		}
	}
	return terms
}

// narrated 逐字标出一段中日文里的虚词与叙述用语。
func narrated(run []rune) []bool {
	out := make([]bool, len(run))
	for i := 0; i < len(run); {
		matched := 0
		for _, phrase := range narrationPhrases {
			if len(phrase) <= len(run)-i && slices.Equal(run[i:i+len(phrase)], phrase) {
				matched = len(phrase)
				break
			}
		}
		for j := i; j < i+matched; j++ {
			out[j] = true
		}
		i += max(1, matched)
	}
	return out
}

// contentTerms 是一段派生文字里用来定位内容块的词：叙述用语不算，它们到处都是。
func contentTerms(text string) scopeTerms {
	terms := scopeTerms{}
	for _, run := range scopeRuns(text) {
		switch run.kind {
		case 'n':
			terms[numberTerm(run.text)] = true
		case 'w':
			if term := string(run.text); !narrationWords[term] {
				terms[term] = true
			}
		case 'c':
			skip := narrated(run.text)
			for i := 0; i+1 < len(run.text); i++ {
				if !skip[i] || !skip[i+1] {
					terms[string(run.text[i:i+2])] = true
				}
			}
		}
	}
	return terms
}

// locatable 报告一段派生文字能否完全由 sources 解释。known 是不必在屏幕上出现的数字（感知数据自己的日期与时刻）。
func locatable(text string, sources scopeTerms, known map[string]bool) bool {
	located := false
	for _, run := range scopeRuns(text) {
		switch run.kind {
		case 'n':
			switch term := numberTerm(run.text); {
			case sources[term]:
				located = true
			case !known[term] && term != "#0": // "15 点"写成"15:00"时多出来的零
				return false
			}
		case 'w':
			switch term := string(run.text); {
			case narrationWords[term]:
			case sources[term]:
				located = true
			default:
				return false
			}
		case 'c':
			// 去掉叙述用语之后，每个字都要落在来源里出现过的某个相邻两字组合中。
			explained := narrated(run.text)
			skip := slices.Clone(explained)
			for i := 0; i+1 < len(run.text); i++ {
				if (!skip[i] || !skip[i+1]) && sources[string(run.text[i:i+2])] {
					explained[i], explained[i+1], located = true, true, true
				}
			}
			if slices.Contains(explained, false) {
				return false
			}
		}
	}
	return located
}

// MARK: 接入等级计算

// derivedText 是一条派生数据里会交付给读者的文字。
func derivedText(q querier, ref DerivedRef) (string, error) {
	if ref.IsActivity() {
		var title, summary string
		err := q.QueryRow("SELECT title, summary FROM activity WHERE id = ?", ref.id).Scan(&title, &summary)
		return title + "\n" + summary, err
	}
	var text, attributes string
	if err := q.QueryRow("SELECT text, attributes FROM memory WHERE id = ?", ref.id).Scan(&text, &attributes); err != nil {
		return "", err
	}
	for _, value := range decodeStringMap(attributes) {
		text += "\n" + value
	}
	return text, nil
}

// reviewEvidenceScope 判断一条派生数据整条引用的感知数据能不能缩小范围，结论记在关联上（link.located）。
// 结论只在内容或证据改变时重做；之后内容块的等级变化、部分证据到期都沿用它。
//
// 证据涉及的类别也在这里累计：两件事都在内容或证据改变之后做。
//
// 只有新建时（created）能从"不缩小"变成"缩小"：已有的派生数据不因此降低等级，迁移之前写下的也一样。
func reviewEvidenceScope(tx *sql.Tx, ref DerivedRef, created bool) error {
	if err := gatherEvidenceTopics(tx, ref); err != nil {
		return err
	}
	const wholeLinks = "from_kind = ? AND from_id = ? AND to_kind = 'observation' AND role = 'key' AND state = 'valid'"
	var links, located int
	if err := tx.QueryRow("SELECT COUNT(*), COALESCE(SUM(located), 0) FROM link WHERE "+wholeLinks, ref.kind, ref.id).Scan(&links, &located); err != nil {
		return err
	}
	if links == 0 || (!created && located == 0) {
		return nil
	}
	reliable, err := locatesEvidence(tx, ref)
	if err != nil {
		return err
	}
	_, err = tx.Exec("UPDATE link SET located = ? WHERE "+wholeLinks, reliable, ref.kind, ref.id)
	return err
}

func locatesEvidence(tx *sql.Tx, ref DerivedRef) (bool, error) {
	text, err := derivedText(tx, ref)
	if err != nil {
		return false, err
	}
	const cited = "SELECT to_id FROM link WHERE from_kind = ?1 AND from_id = ?2 AND role = 'key' AND state = 'valid' AND to_kind = "
	sources, err := queryStrings(tx,
		`SELECT b.text FROM observation o JOIN content_block cb ON cb.content_id IN (o.text_content_id, o.ax_content_id)
		   JOIN block b ON b.id = cb.block_id WHERE o.id IN (`+cited+`'observation')
		 UNION SELECT COALESCE(x.app_name, '') || ' ' || COALESCE(x.window_title, '') FROM observation o JOIN context x ON x.id = o.context_id
		   WHERE o.id IN (`+cited+`'observation')
		 UNION SELECT text FROM block WHERE id IN (SELECT CAST(to_id AS INTEGER) FROM (`+cited+`'block'))
		 UNION SELECT title || ' ' || summary FROM activity WHERE id IN (`+cited+`'activity')`, ref.kind, ref.id)
	if err != nil {
		return false, err
	}
	times, err := queryRows(tx, func(rows *sql.Rows) (float64, error) {
		var t float64
		err := rows.Scan(&t)
		return t, err
	}, "SELECT wall_time FROM observation WHERE id IN ("+cited+"'observation')", ref.kind, ref.id)
	if err != nil {
		return false, err
	}
	known := map[string]bool{}
	for _, t := range times {
		for _, run := range scopeRuns(fromUnix(t).Local().Format("2006-01-02 15:04")) {
			known[numberTerm(run.text)] = true
		}
	}
	return locatable(text, scopeTermsOf(sources...), known), nil
}

// linkMix 是一条关键证据给派生数据的等级。范围已经缩小的感知数据只算应用、标题与含有所写内容里任何一个词的行；
// 其中有 L4 时不缩小：能不能发给云端模型不靠推断放宽。terms 按需计算一次。
func linkMix(q querier, ref DerivedRef, kind, id string, located bool, terms *scopeTerms) (levelMix, bool, error) {
	whole, ok, err := targetMix(q, kind, id)
	if err != nil || !ok || !located || kind != "observation" || whole.isEmpty() || whole.highest.Int64 == int64(domain.CloudProhibited) {
		return whole, ok, err
	}
	if *terms == nil {
		text, err := derivedText(q, ref)
		if err != nil {
			return whole, false, err
		}
		*terms = contentTerms(text)
	}
	type row struct {
		text  sql.NullString
		level sql.NullInt64
	}
	rows, err := queryRows(q, func(rows *sql.Rows) (row, error) {
		var r row
		err := rows.Scan(&r.text, &r.level)
		return r, err
	}, `SELECT b.text, b.privacy_level FROM observation o JOIN content_block cb ON cb.content_id IN (o.text_content_id, o.ax_content_id)
	      JOIN block b ON b.id = cb.block_id WHERE o.id = ?1 AND b.privacy_level IS NOT NULL
	    UNION ALL
	    SELECT NULL, x.app_level FROM observation o JOIN context x ON x.id = o.context_id
	      WHERE o.id = ?1 AND (x.app_name IS NOT NULL OR x.bundle_id IS NOT NULL)
	    UNION ALL
	    SELECT NULL, x.title_level FROM observation o JOIN context x ON x.id = o.context_id WHERE o.id = ?1 AND x.window_title IS NOT NULL`, id)
	if err != nil {
		return whole, false, err
	}
	var mix levelMix
	for _, r := range rows {
		if !r.text.Valid || scopeTermsOf(r.text.String).sharesAny(*terms) {
			mix.add(r.level)
		}
	}
	return mix, true, nil
}
