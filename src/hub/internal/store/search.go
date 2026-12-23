package store

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"errors"
	"fmt"
	"slices"
	"strings"
	"time"

	"github.com/rivo/uniseg"
	"golang.org/x/text/cases"
	"golang.org/x/text/width"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/textrules"
)

// mergeGap：同一份内容的两次出现相隔多久以内算"连续"（秒）。采集的定时兜底最长是 60 秒乘以省电系数 3，留出余量。
const mergeGap = 300

// SearchObservations 按时间、应用、窗口标题、关键词、触发原因的任意组合检索。结果按末次出现时间从新到旧。
// 对应 AmaiDatabase+Observations.swift 的 searchObservations。
//
// 逐块过滤：只有访问主体有权看到的内容块参与匹配与摘录；看不到的应用与标题既不返回，也不参与匹配与分组；
// 一条感知数据里没有任何可见内容时整条不返回。没有授权的主体得到 domain.ErrAccessDenied，而不是空结果。
func (s *Store) SearchObservations(ctx context.Context, principal domain.Principal, query ObservationQuery) ([]ObservationHit, error) {
	// 这两个提前返回在判定授权之前，与 Swift 的顺序相同。
	if query.Limit <= 0 {
		return nil, nil
	}
	var phrases [][]string
	if keywords := strings.TrimSpace(query.Keywords); keywords != "" {
		phrases = textrules.QueryPhrases(keywords)
		// 关键词全是停用词或符号：没有可检索的词，返回空，而不是退化成不带关键词的查询。
		if len(phrases) == 0 {
			return nil, nil
		}
	}
	needles := make([]string, len(phrases))
	for i, phrase := range phrases {
		if len(phrase) == 1 {
			needles[i] = phrase[0]
		} else {
			needles[i] = joinedPhrase(phrase)
		}
	}
	var hits []ObservationHit
	err := s.read(ctx, func(tx *sql.Tx) error {
		vis, err := visibilityFor(tx, principal, domain.ScopeObservation)
		if err != nil {
			return err
		}
		fetched, err := groupedObservations(tx, vis, query, phrases)
		if err != nil {
			return err
		}
		hits = make([]ObservationHit, 0, len(fetched))
		for _, r := range fetched {
			var disclosure Disclosure
			visibleBytes, hidden := 0, false
			// 一份内容里访问主体可见的块的文字；摘录取自这些块，披露的等级按全部可见的块计，宁可偏高。
			visibleLines := func(contentID sql.NullInt64) ([]string, error) {
				if !contentID.Valid {
					return nil, nil
				}
				all, err := blocksOf(tx, contentID.Int64)
				if err != nil {
					return nil, err
				}
				var lines []string
				for _, b := range all {
					if !vis.allowsBlock(b) {
						hidden = true
						continue
					}
					visibleBytes += len(b.Text)
					lines = append(lines, b.Text)
					disclosure.Include(b.PrivacyLevel)
				}
				return lines, nil
			}
			visibleText, err := visibleLines(r.textContent)
			if err != nil {
				return err
			}
			visibleAX, err := visibleLines(r.axContent)
			if err != nil {
				return err
			}
			// 摘录优先取文字识别的内容（用户看到的画面）；关键词只在辅助功能的内容里命中、或没有识别内容时才取后者。
			matchesText := len(needles) == 0 || anyLineContains(visibleText, needles)
			source := visibleText
			if len(visibleText) == 0 || (!matchesText && len(visibleAX) > 0) {
				source = visibleAX
			}
			appVisible := vis.allows(r.appLevel, r.appTopics)
			titleVisible := vis.allows(r.titleLevel, r.titleTopics)
			if appVisible && (r.app.Valid || r.bundle.Valid) {
				disclosure.Include(levelPointer(r.appLevel))
			}
			if titleVisible && r.title.Valid {
				disclosure.Include(levelPointer(r.titleLevel))
			}
			hit := ObservationHit{
				ID: r.id, FirstSeen: fromUnix(r.firstSeen), LastSeen: fromUnix(r.lastSeen), Count: r.count, Scope: r.scope,
				Excerpt: excerpt(source, needles, 200), VisibleBytes: visibleBytes,
				IsPartial:  hidden || !appVisible || (r.title.Valid && !titleVisible),
				Disclosure: disclosure,
			}
			if appVisible {
				hit.AppName, hit.BundleID = stringPointer(r.app), stringPointer(r.bundle)
			}
			if titleVisible {
				hit.WindowTitle = stringPointer(r.title)
			}
			hits = append(hits, hit)
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	return hits, nil
}

// groupedRow 是检索结果的一组：连续出现的同一份内容，以其中最新的一条代表。
type groupedRow struct {
	id, scope              string
	textContent, axContent sql.NullInt64
	app, bundle, title     sql.NullString
	appLevel, titleLevel   sql.NullInt64
	appTopics, titleTopics sql.NullInt64
	firstSeen, lastSeen    float64
	count                  int
}

// groupedObservations 找出符合条件的感知数据，把同一份内容的**连续**出现合并成一条（画面不变时每次感知都有一行）。
// 相隔超过 mergeGap 的两次出现是两条：上午和下午各看了一眼同一个页面，不能合成"从上午到下午"。
func groupedObservations(tx *sql.Tx, vis visibility, query ObservationQuery, phrases [][]string) ([]groupedRow, error) {
	conditions, args := observationConditions(vis, query, phrases)
	if vis.kind != visibleEverything {
		return groupedByVisibleContent(tx, vis, query, conditions, args)
	}
	args = append(args, query.Limit, max(0, query.Offset))
	where := ""
	if len(conditions) > 0 {
		where = "WHERE " + strings.Join(conditions, " AND ")
	}
	// 有文字识别的内容时以它为准（画面相同就是同一份）；只有辅助功能的内容时用后者（取负，不与前者的 id 相撞）。
	const key = "group_content, context_id, scope"
	sqlText := `
			WITH filtered AS (
			    SELECT o.id, o.scope, o.context_id, o.wall_time, o.text_content_id, o.ax_content_id, COALESCE(o.text_content_id, -o.ax_content_id) AS group_content,
			           x.app_name, x.bundle_id, x.window_title, x.app_level, x.title_level, x.app_topics, x.title_topics
			    FROM observation o JOIN context x ON x.id = o.context_id
			    ` + where + `
			), marked AS (
			    SELECT *, CASE WHEN wall_time - LAG(wall_time) OVER (PARTITION BY ` + key + ` ORDER BY wall_time, id) > ` + fmt.Sprint(mergeGap) + `
			                   THEN 1 ELSE 0 END AS starts_run
			    FROM filtered
			), runs AS (
			    SELECT *, SUM(starts_run) OVER (PARTITION BY ` + key + ` ORDER BY wall_time, id ROWS UNBOUNDED PRECEDING) AS run
			    FROM marked
			), grouped AS (
			    SELECT *, MIN(wall_time) OVER g AS first_seen, MAX(wall_time) OVER g AS last_seen, COUNT(*) OVER g AS n,
			           ROW_NUMBER() OVER (PARTITION BY ` + key + `, run ORDER BY wall_time DESC, id) AS position
			    FROM runs
			    WINDOW g AS (PARTITION BY ` + key + `, run)
			)
			SELECT id, scope, text_content_id, ax_content_id, app_name, bundle_id, window_title, app_level, title_level, app_topics, title_topics,
			       first_seen, last_seen, n
			FROM grouped WHERE position = 1
			ORDER BY last_seen DESC, id
			LIMIT ? OFFSET ?`
	return queryRows(tx, func(rows *sql.Rows) (groupedRow, error) {
		var r groupedRow
		err := rows.Scan(&r.id, &r.scope, &r.textContent, &r.axContent, &r.app, &r.bundle, &r.title,
			&r.appLevel, &r.titleLevel, &r.appTopics, &r.titleTopics, &r.firstSeen, &r.lastSeen, &r.count)
		return r, err
	}, sqlText, args...)
}

// groupPage 是按可见内容分组时一次读入的行数。
const groupPage = 500

// groupedByVisibleContent 与上面的合并规则相同，只是"同一份内容"按这个主体**看得见**的部分判断：可见的应用、窗口标题与可见的
// 文字都相同就是同一份，哪怕看不见的部分不同。按整份内容判断时，隐藏内容的每次变化都会让结果多出一条，条数与时间就泄漏了它
// （ADR-0024 决定三）。匹配条件与排序不变。
//
// 从新到旧逐页读，凑够要返回的组、并且它们都不可能再合并进更早的行时停下，不必算出全部历史的可见内容。
func groupedByVisibleContent(tx *sql.Tx, vis visibility, query ObservationQuery, conditions []string, args []any) ([]groupedRow, error) {
	type key struct {
		scope, app, bundle, title string
		content                   [sha256.Size]byte
	}
	contents := map[int64][sha256.Size]byte{}
	var none [sha256.Size]byte
	signature := func(contentID sql.NullInt64) ([sha256.Size]byte, error) {
		if !contentID.Valid {
			return none, nil
		}
		if known, ok := contents[contentID.Int64]; ok {
			return known, nil
		}
		levelSQL, levelArgs := vis.condition("b.privacy_level", "b.topics")
		texts, err := queryStrings(tx, "SELECT b.text FROM content_block cb JOIN block b ON b.id = cb.block_id WHERE cb.content_id = ? AND "+
			levelSQL+" ORDER BY cb.ordinal", append([]any{contentID.Int64}, levelArgs...)...)
		if err != nil {
			return none, err
		}
		found := none
		if len(texts) > 0 {
			found = sha256.Sum256([]byte(strings.Join(texts, unitSeparator)))
		}
		contents[contentID.Int64] = found
		return found, nil
	}
	// 看不见的字段与没有这个字段写成一样：两者对访问主体不应可区分。
	visibleField := func(value sql.NullString, level, topics sql.NullInt64) string {
		if !value.Valid || !vis.allows(level, topics) {
			return ""
		}
		return "=" + value.String
	}

	offset := max(0, query.Offset)
	need := offset + query.Limit
	var groups []*groupedRow
	open := map[key]*groupedRow{}
	// settled：前 need 组都不会再有更早的行并进来。
	settled := func(wallTime float64) bool {
		if len(groups) < need {
			return false
		}
		for _, g := range groups[:need] {
			if g.firstSeen-wallTime <= mergeGap {
				return false
			}
		}
		return true
	}
	page := append(slices.Clone(conditions), "1")
	pageArgs := args
	for {
		rows, err := queryRows(tx, func(rows *sql.Rows) (groupedRow, error) {
			r := groupedRow{count: 1}
			err := rows.Scan(&r.id, &r.scope, &r.lastSeen, &r.textContent, &r.axContent, &r.app, &r.bundle, &r.title,
				&r.appLevel, &r.titleLevel, &r.appTopics, &r.titleTopics)
			r.firstSeen = r.lastSeen
			return r, err
		}, `SELECT o.id, o.scope, o.wall_time, o.text_content_id, o.ax_content_id, x.app_name, x.bundle_id, x.window_title,
		           x.app_level, x.title_level, x.app_topics, x.title_topics
		    FROM observation o JOIN context x ON x.id = o.context_id WHERE `+strings.Join(page, " AND ")+`
		    ORDER BY o.wall_time DESC, o.id LIMIT ?`, append(slices.Clone(pageArgs), groupPage)...)
		if err != nil {
			return nil, err
		}
		for i := range rows {
			r := &rows[i]
			if settled(r.lastSeen) {
				rows = nil
				break
			}
			k := key{
				scope: r.scope, app: visibleField(r.app, r.appLevel, r.appTopics), bundle: visibleField(r.bundle, r.appLevel, r.appTopics), title: visibleField(r.title, r.titleLevel, r.titleTopics),
			}
			// 有可见的识别文字时以它为准，否则用辅助功能的内容。
			if k.content, err = signature(r.textContent); err != nil {
				return nil, err
			}
			if k.content == none {
				if k.content, err = signature(r.axContent); err != nil {
					return nil, err
				}
			}
			if g := open[k]; g != nil && g.firstSeen-r.lastSeen <= mergeGap {
				g.firstSeen = r.firstSeen
				g.count++
				continue
			}
			open[k] = r
			groups = append(groups, r)
		}
		if len(rows) < groupPage {
			break
		}
		last := rows[len(rows)-1]
		page[len(page)-1] = "(o.wall_time < ? OR (o.wall_time = ? AND o.id > ?))"
		pageArgs = append(slices.Clone(args), last.lastSeen, last.lastSeen, last.id)
	}
	out := make([]groupedRow, 0, query.Limit)
	for i := offset; i < min(need, len(groups)); i++ {
		out = append(out, *groups[i])
	}
	return out, nil
}

// visibleContentSQL：一份内容（o.<column>）里有访问主体可见的内容块。
func visibleContentSQL(column, blockSQL string) string {
	return `EXISTS (SELECT 1 FROM content_block cb JOIN block b ON b.id = cb.block_id
	        WHERE cb.content_id = o.` + column + ` AND ` + blockSQL + `)`
}

// observationConditions 是 SearchObservations 与 LatestObservationTime 共用的筛选（observation o JOIN context x 上的 WHERE 条件）：
// 访问主体至少能看到一样东西（某个内容块、应用或标题），加上查询里的时间、应用、标题、触发原因与关键词。
// 两者看到的是同一个行集合：最新时间就是检索结果里第一条的末次出现时间。
func observationConditions(vis visibility, query ObservationQuery, phrases [][]string) ([]string, []any) {
	blockSQL, blockArgs := vis.condition("b.privacy_level", "b.topics")
	appSQL, appArgs := vis.condition("x.app_level", "x.app_topics")
	titleSQL, titleArgs := vis.condition("x.title_level", "x.title_topics")
	var conditions []string
	var args []any
	if vis.kind != visibleEverything {
		visibleText, visibleAX := visibleContentSQL("text_content_id", blockSQL), visibleContentSQL("ax_content_id", blockSQL)
		// 至少有一样东西可见：某个内容块，或"用了哪个应用"，或标题。
		conditions = append(conditions, "("+visibleText+" OR "+visibleAX+" OR "+appSQL+" OR (x.window_title IS NOT NULL AND "+titleSQL+"))")
		args = append(args, blockArgs...)
		args = append(args, blockArgs...)
		args = append(args, appArgs...)
		args = append(args, titleArgs...)
	}
	if query.From != nil {
		conditions = append(conditions, "o.wall_time >= ?")
		args = append(args, toUnix(*query.From))
	}
	if query.To != nil {
		conditions = append(conditions, "o.wall_time <= ?")
		args = append(args, toUnix(*query.To))
	}
	if len(query.BundleIDs) > 0 {
		conditions = append(conditions, "x.bundle_id IN ("+placeholders(len(query.BundleIDs))+") AND "+appSQL)
		args = append(args, anySlice(query.BundleIDs)...)
		args = append(args, appArgs...)
	}
	if query.AppName != "" {
		conditions = append(conditions, `x.app_name LIKE ? ESCAPE '\' AND `+appSQL)
		args = append(args, likePattern(query.AppName))
		args = append(args, appArgs...)
	}
	if query.WindowTitle != "" {
		conditions = append(conditions, `x.window_title LIKE ? ESCAPE '\' AND `+titleSQL)
		args = append(args, likePattern(query.WindowTitle))
		args = append(args, titleArgs...)
	}
	if query.TriggerKind != "" {
		conditions = append(conditions, "o.capture_id IN (SELECT id FROM capture WHERE trigger_kind = ?)")
		args = append(args, query.TriggerKind)
	}
	if len(phrases) > 0 {
		// 每个短语都要命中这条感知数据里某个**可见的**块（并集时任意一个短语命中即可）。
		// 文字识别与辅助功能两份内容都算：一个短语在哪一份里命中都可以。
		matching := `(SELECT cb.content_id FROM content_block cb JOIN block b ON b.id = cb.block_id
		              WHERE b.id IN (SELECT rowid FROM block_fts WHERE block_fts MATCH ?) AND ` + blockSQL + `)`
		perPhrase := make([]string, len(phrases))
		for i, phrase := range phrases {
			perPhrase[i] = "(o.text_content_id IN " + matching + " OR o.ax_content_id IN " + matching + ")"
			expression := matchExpression([][]string{phrase}, MatchAll)
			args = append(args, expression)
			args = append(args, blockArgs...)
			args = append(args, expression)
			args = append(args, blockArgs...)
		}
		joiner := " AND "
		if query.Match == MatchAny {
			joiner = " OR "
		}
		conditions = append(conditions, "("+strings.Join(perPhrase, joiner)+")")
	}
	return conditions, args
}

// LatestObservationTime 是访问主体能看到的、符合查询条件的最新一条感知数据的时间；没有时为 nil。
// 结果与 SearchObservations(query, Limit 1) 第一条的 LastSeen 相同（同一组条件；合并后的一组的末次出现时间就是组里最大的
// wall_time，按末次出现时间排第一的组含有全部行里最大的 wall_time），但不做合并检索：沿 observation_wall_time 索引
// 从新到旧找第一条符合条件的行。没有授权的主体同样得到 domain.ErrAccessDenied。
func (s *Store) LatestObservationTime(ctx context.Context, principal domain.Principal, query ObservationQuery) (*time.Time, error) {
	var phrases [][]string
	if keywords := strings.TrimSpace(query.Keywords); keywords != "" {
		phrases = textrules.QueryPhrases(keywords)
		if len(phrases) == 0 {
			return nil, nil
		}
	}
	var latest *time.Time
	err := s.read(ctx, func(tx *sql.Tx) error {
		vis, err := visibilityFor(tx, principal, domain.ScopeObservation)
		if err != nil {
			return err
		}
		conditions, args := observationConditions(vis, query, phrases)
		where := ""
		if len(conditions) > 0 {
			where = "WHERE " + strings.Join(conditions, " AND ")
		}
		var wallTime float64
		err = tx.QueryRow(`SELECT o.wall_time FROM observation o JOIN context x ON x.id = o.context_id `+where+
			` ORDER BY o.wall_time DESC LIMIT 1`, args...).Scan(&wallTime)
		if errors.Is(err, sql.ErrNoRows) {
			return nil
		}
		if err != nil {
			return err
		}
		t := fromUnix(wallTime)
		latest = &t
		return nil
	})
	if err != nil {
		return nil, err
	}
	return latest, nil
}

// Observation 读取一条感知数据。只返回访问主体有权看到的内容块与字段；
// 不存在、或没有任何可见内容时返回 nil（两种情况对调用方不可区分，不变式 22）。
// 短标识（唯一前缀）与完整标识等价。对应 AmaiDatabase+Observations.swift 的 observation(id:as:)。
func (s *Store) Observation(ctx context.Context, principal domain.Principal, id string) (*ObservationDetail, error) {
	var detail *ObservationDetail
	err := s.read(ctx, func(tx *sql.Tx) error {
		vis, err := visibilityFor(tx, principal, domain.ScopeObservation)
		if err != nil {
			return err
		}
		full, ok, err := resolveObservationID(tx, id)
		if err != nil || !ok {
			return err
		}
		var (
			d                                    ObservationDetail
			wallTime                             float64
			displayID, windowID                  sql.NullInt64
			x, y, w, h                           sql.NullFloat64
			textContent, axContent               sql.NullInt64
			focusRole, rawRef                    sql.NullString
			focusOrdinal                         sql.NullInt64
			app, bundle, title                   sql.NullString
			appLevel, titleLevel, redactionCount sql.NullInt64
			appTopics, titleTopics               sql.NullInt64
			truncated, axTruncated               sql.NullBool
		)
		err = tx.QueryRow(
			`SELECT o.id, o.capture_id, o.device_id, o.wall_time, o.scope, o.display_id, o.window_id, o.x, o.y, o.w, o.h,
			        o.z_order, o.layer, o.visible_fraction, o.is_focused, o.text_content_id, o.ocr_state,
			        o.ax_content_id, o.ax_state, o.ax_focus_role, o.ax_focus_ordinal, o.raw_ref, o.redaction_version,
			        c.trigger_kind, c.idle_seconds, c.key_idle_seconds,
			        x.app_name, x.bundle_id, x.window_title, x.app_level, x.title_level, x.app_topics, x.title_topics,
			        t.redaction_count, t.truncated, a.truncated
			 FROM observation o
			 JOIN capture c ON c.id = o.capture_id
			 JOIN context x ON x.id = o.context_id
			 LEFT JOIN content t ON t.id = o.text_content_id
			 LEFT JOIN content a ON a.id = o.ax_content_id
			 WHERE o.id = ?`, full,
		).Scan(
			&d.ID, &d.CaptureID, &d.DeviceID, &wallTime, &d.Scope, &displayID, &windowID, &x, &y, &w, &h,
			&d.ZOrder, &d.Layer, &d.VisibleFraction, &d.IsFocused, &textContent, &d.OCRState,
			&axContent, &d.AXState, &focusRole, &focusOrdinal, &rawRef, &d.RedactionVersion,
			&d.TriggerKind, &d.IdleSeconds, &d.KeyIdleSeconds,
			&app, &bundle, &title, &appLevel, &titleLevel, &appTopics, &titleTopics,
			&redactionCount, &truncated, &axTruncated,
		)
		if errors.Is(err, sql.ErrNoRows) {
			return nil
		}
		if err != nil {
			return err
		}
		var all, allAX []ObservationBlock
		if textContent.Valid {
			if all, err = blocksOf(tx, textContent.Int64); err != nil {
				return err
			}
		}
		if axContent.Valid {
			if allAX, err = blocksOf(tx, axContent.Int64); err != nil {
				return err
			}
		}
		visible, visibleAX := filterBlocks(all, vis), filterBlocks(allAX, vis)
		appVisible := vis.allows(appLevel, appTopics)
		titleVisible := title.Valid && vis.allows(titleLevel, titleTopics)
		if len(visible) == 0 && len(visibleAX) == 0 && !appVisible && !titleVisible {
			return nil
		}
		for _, b := range visible {
			d.Disclosure.Include(b.PrivacyLevel)
		}
		for _, b := range visibleAX {
			d.Disclosure.Include(b.PrivacyLevel)
		}
		if x.Valid && y.Valid && w.Valid && h.Valid {
			d.Frame = &Rect{X: x.Float64, Y: y.Float64, Width: w.Float64, Height: h.Float64}
		}
		if appVisible {
			if app.Valid || bundle.Valid {
				d.Disclosure.Include(levelPointer(appLevel))
			}
			d.AppName, d.BundleID = stringPointer(app), stringPointer(bundle)
			d.AppPrivacyLevel = levelPointer(appLevel)
		}
		if titleVisible {
			d.Disclosure.Include(levelPointer(titleLevel))
			d.WindowTitle = stringPointer(title)
			d.TitlePrivacyLevel = levelPointer(titleLevel)
		}
		d.WallTime = fromUnix(wallTime)
		d.AXFocus = focusOf(focusRole, focusOrdinal, allAX, vis)
		d.DisplayID, d.WindowID = uint32Pointer(displayID), uint32Pointer(windowID)
		d.Blocks, d.AXBlocks = visible, visibleAX
		d.AXTruncated = axTruncated.Bool
		d.Truncated = truncated.Bool
		d.IsPartial = len(visible) < len(all) || len(visibleAX) < len(allAX) || !appVisible || (title.Valid && !titleVisible)
		// 脱敏了几处是整份内容的统计：只给用户本人。别的主体可能看不到其中任何一块，不该知道这屏上有几处凭据。
		// 原始缓冲的引用同样只给用户本人（不变式 24）。
		if principal.IsOwner() {
			d.RedactionCount = int(redactionCount.Int64)
			d.RawRef = stringPointer(rawRef)
		}
		detail = &d
		return nil
	})
	if err != nil {
		return nil, err
	}
	return detail, nil
}

func filterBlocks(blocks []ObservationBlock, vis visibility) []ObservationBlock {
	var out []ObservationBlock
	for _, b := range blocks {
		if vis.allowsBlock(b) {
			out = append(out, b)
		}
	}
	return out
}

// focusOf：焦点元素的角色本身不含内容，随整条感知数据给出；它的内容块只在访问主体可见时给出标识。
func focusOf(role sql.NullString, ordinal sql.NullInt64, blocks []ObservationBlock, vis visibility) *ObservationFocus {
	if !role.Valid {
		return nil
	}
	if !ordinal.Valid {
		return &ObservationFocus{Role: role.String, IsEmpty: true}
	}
	i := ordinal.Int64
	if i < 0 || i >= int64(len(blocks)) || !vis.allowsBlock(blocks[i]) {
		return &ObservationFocus{Role: role.String}
	}
	id := blocks[i].ID
	return &ObservationFocus{Role: role.String, BlockID: &id}
}

// blocksOf 返回一份内容的**全部**内容块，按阅读顺序。调用方负责按访问主体过滤：这个函数不导出。
func blocksOf(q querier, contentID int64) ([]ObservationBlock, error) {
	rows, err := q.Query(
		`SELECT b.id, b.kind, b.text, b.x, b.y, b.w, b.h, b.confidence, b.privacy_level, b.privacy_basis, b.topics, b.role
		 FROM content_block cb JOIN block b ON b.id = cb.block_id
		 WHERE cb.content_id = ? ORDER BY cb.ordinal`, contentID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []ObservationBlock
	for rows.Next() {
		var b ObservationBlock
		var x, y, w, h, confidence, level, topics sql.NullInt64
		var basis, role sql.NullString
		if err := rows.Scan(&b.ID, &b.Kind, &b.Text, &x, &y, &w, &h, &confidence, &level, &basis, &topics, &role); err != nil {
			return nil, err
		}
		b.Box = unpackBox(x, y, w, h)
		if confidence.Valid {
			c := float32(confidence.Int64) / 100
			b.Confidence = &c
		}
		b.PrivacyLevel, b.Topics = levelPointer(level), topicsPointer(topics)
		if basis.Valid {
			if parsed, ok := domain.ParsePrivacyBasis(basis.String); ok {
				b.PrivacyBasis = &parsed
			}
		}
		b.Role = stringPointer(role)
		out = append(out, b)
	}
	return out, rows.Err()
}

// unpackBox 还原保存的坐标；缺少任何一项时没有位置。
func unpackBox(x, y, w, h sql.NullInt64) *Box {
	if !x.Valid || !y.Valid || !w.Valid || !h.Valid {
		return nil
	}
	return &Box{
		X: float64(x.Int64) / coordinateScale, Y: float64(y.Int64) / coordinateScale,
		Width: float64(w.Int64) / coordinateScale, Height: float64(h.Int64) / coordinateScale,
	}
}

func levelPointer(v sql.NullInt64) *domain.PrivacyLevel {
	if !v.Valid {
		return nil
	}
	level, ok := domain.LevelFromInt(v.Int64)
	if !ok {
		return nil
	}
	return &level
}

func stringPointer(v sql.NullString) *string {
	if !v.Valid {
		return nil
	}
	return &v.String
}

func uint32Pointer(v sql.NullInt64) *uint32 {
	if !v.Valid {
		return nil
	}
	u := uint32(v.Int64)
	return &u
}

// MARK: 查询构造

// FullTextExpression 返回关键词对应的全文检索表达式；没有可检索的词时 ok 为 false。
func FullTextExpression(keywords string, match MatchMode) (expression string, ok bool) {
	phrases := textrules.QueryPhrases(keywords)
	if len(phrases) == 0 {
		return "", false
	}
	return matchExpression(phrases, match), true
}

// matchExpression 是 FTS5 的 MATCH 表达式：每个短语用引号括起来（短语内的词必须相邻），短语之间 AND 或 OR。
// 单个汉字的查询用前缀匹配：索引里汉字是两字一组的，单字只能命中以它开头的那一组。
// 引号等 FTS 语法字符都在引号里面，不会被当成查询语法。
func matchExpression(phrases [][]string, match MatchMode) string {
	parts := make([]string, len(phrases))
	for i, phrase := range phrases {
		escaped := make([]string, len(phrase))
		for j, term := range phrase {
			escaped[j] = strings.ReplaceAll(term, `"`, `""`)
		}
		quoted := `"` + strings.Join(escaped, " ") + `"`
		if len(phrase) == 1 && uniseg.GraphemeClusterCount(phrase[0]) == 1 && allAtLeast(phrase[0], 0x2E80) {
			quoted += "*"
		}
		parts[i] = quoted
	}
	if match == MatchAny {
		return strings.Join(parts, " OR ")
	}
	return strings.Join(parts, " AND ")
}

// matchesTerms 是 matchExpression 的内存版本：terms 是 indexTerms 的结果。
func matchesTerms(terms string, phrases [][]string, match MatchMode) bool {
	terms = " " + terms + " "
	for _, phrase := range phrases {
		wanted := " " + strings.Join(phrase, " ")
		if len(phrase) != 1 || uniseg.GraphemeClusterCount(phrase[0]) != 1 || !allAtLeast(phrase[0], 0x2E80) {
			wanted += " "
		}
		found := strings.Contains(terms, wanted)
		if found && match == MatchAny {
			return true
		}
		if !found && match != MatchAny {
			return false
		}
	}
	return match != MatchAny
}

func allAtLeast(s string, floor rune) bool {
	for _, r := range s {
		if r < floor {
			return false
		}
	}
	return true
}

// joinedPhrase 把相邻的 bigram 还原成原来的那段字（"酒店" "店预" "预订" → "酒店预订"），用来在原文里定位摘录。
func joinedPhrase(phrase []string) string {
	if len(phrase) == 0 {
		return ""
	}
	var b strings.Builder
	b.WriteString(phrase[0])
	for _, term := range phrase[1:] {
		clusters := graphemes(term)
		if len(clusters) > 0 {
			b.WriteString(clusters[len(clusters)-1])
		}
	}
	return b.String()
}

func likePattern(text string) string {
	escaped := strings.NewReplacer(`\`, `\\`, `%`, `\%`, `_`, `\_`).Replace(text)
	return "%" + escaped + "%"
}

func graphemes(s string) []string {
	var out []string
	state := -1
	for len(s) > 0 {
		var cluster string
		cluster, s, _, state = uniseg.FirstGraphemeClusterInString(s, state)
		out = append(out, cluster)
	}
	return out
}

var caseFolder = cases.Fold()

// foldForSearch 是摘录定位用的折叠：不区分大小写、不区分全角半角（对应 Swift 的 [.caseInsensitive, .widthInsensitive]）。
func foldForSearch(s string) string { return caseFolder.String(width.Fold.String(s)) }

func anyLineContains(lines, needles []string) bool {
	folded := make([]string, len(needles))
	for i, n := range needles {
		folded[i] = foldForSearch(n)
	}
	for _, line := range lines {
		f := foldForSearch(line)
		for _, n := range folded {
			if n != "" && strings.Contains(f, n) {
				return true
			}
		}
	}
	return false
}

// findFolded 在 clusters（一段文字的字形簇）里找 needle，返回命中处的字形簇下标；没有命中时返回 -1。
func findFolded(clusters []string, needle string) int {
	n := foldForSearch(needle)
	if n == "" {
		return -1
	}
	var folded strings.Builder
	// starts[i] 是第 i 个字形簇在折叠后的文字里的起始字节位置。
	starts := make([]int, len(clusters))
	for i, c := range clusters {
		starts[i] = folded.Len()
		folded.WriteString(foldForSearch(c))
	}
	at := strings.Index(folded.String(), n)
	if at < 0 {
		return -1
	}
	// 命中位置所在的字形簇：最后一个起始位置不大于 at 的。
	index := 0
	for i, start := range starts {
		if start > at {
			break
		}
		index = i
	}
	return index
}

// excerpt 由**可见的**内容块拼出摘录：命中的那一块居中，前后各带相邻的块，总长有上限（按字形簇计）。
// 没有命中位置时取开头。对应 AmaiDatabase+Observations.swift 的 excerpt。
func excerpt(lines, needles []string, limit int) string {
	if len(lines) == 0 {
		return ""
	}
	center := 0
search:
	for _, needle := range needles {
		for i, line := range lines {
			if anyLineContains([]string{line}, []string{needle}) {
				center = i
				break search
			}
		}
	}
	count := uniseg.GraphemeClusterCount
	lower, upper := center, center
	length := count(lines[center])
	last := len(lines) - 1
	for length < limit && (lower > 0 || upper < last) {
		if upper < last {
			upper++
			length += count(lines[upper]) + 3
		}
		if length < limit && lower > 0 && len(needles) > 0 {
			lower--
			length += count(lines[lower]) + 3
		}
		if len(needles) == 0 && upper == last {
			break
		}
	}
	result := strings.Join(lines[lower:upper+1], " ⏎ ")
	clusters := graphemes(result)
	if len(clusters) > limit {
		// 命中的块本身很长：以命中位置为中心截取。
		at := -1
		for _, needle := range needles {
			if at = findFolded(clusters, needle); at >= 0 {
				break
			}
		}
		if at >= 0 {
			start := max(0, at-limit/2)
			end := min(len(clusters), start+limit)
			out := strings.Join(clusters[start:end], "")
			if start > 0 {
				out = "…" + out
			}
			if end < len(clusters) {
				out += "…"
			}
			return out
		}
		return strings.Join(clusters[:limit], "") + "…"
	}
	if lower > 0 {
		result = "…" + result
	}
	if upper < last {
		result += "…"
	}
	return result
}
