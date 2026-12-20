package memorygen

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"net/url"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/overview"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// OverviewSource 是按访问主体取一段时间的感知概览的接口，*store.Store 满足它。
// 对应 AmaiDatabase.perceptionOverview(from:to:budget:as:)。生产代码一律直接调用 Store.PerceptionOverview；
// 这个接口只留给测试替身 testOverviewSource 与它的核对测试。
type OverviewSource interface {
	PerceptionOverview(
		ctx context.Context, principal domain.Principal, from, to time.Time, budget overview.Budget,
	) (overview.Overview, error)
}

// testOverviewSource 是测试用的概览取数：等存储层的 PerceptionOverview 合入后换掉。
//
// 它对同一个数据库文件另开一个只读连接，照 Swift 的取数（Sources/AmaiStore/AmaiDatabase+Overview.swift:27-357）
// 用同样的 SQL 读出一段时间的采集，按访问主体过滤后填成 overview.Source，再交给 overview.Assemble / overview.Build。
// 可见性规则照 internal/store/access.go 的 visibilityFor（用户本人：全部；Amai 的引擎：NULL 或 ≤ L3，
// 云端引擎要有引擎授权；下游 Agent：有感知数据的授权、已分类且不超过上限）。
//
// 与 Swift 取数不一样的地方（它是测试替身）：
//   - 标注（草稿、标签）对这段时间里全部主面与后台面的感知数据取，由 overview.Assemble 只用到存在的那些
//     （Swift 只查对这个主体存在的采集；结果相同，只是多读了几行）。
//   - 短标识经 Store.ShortObservationIDs 取，不在取数的同一个读事务里（Swift 的 ObservationLabelCache 在同一次读取里）。
//   - 不写日志、不出 OverviewDiagnostics。
//   - 驱动不同（modernc.org/sqlite 对 GRDB）：REAL 列读成 float64、INTEGER 读成 int64，没有发现取值上的差别，但没有逐位对照过。
type testOverviewSource struct {
	store *store.Store
	db    *sql.DB
}

// newTestOverviewSource 给一个打开的临时数据库建概览取数替身；连接在测试结束时关闭。
// 驱动由 store 包注册（这个包不导入数据库驱动）。
func newTestOverviewSource(t testing.TB, s *store.Store) OverviewSource {
	t.Helper()
	path, err := filepath.Abs(filepath.Join(s.Directory(), store.DatabaseFileName))
	if err != nil {
		t.Fatalf("overview test source: %v", err)
	}
	location := url.URL{Scheme: "file", Path: path}
	db, err := sql.Open("sqlite", location.String()+"?_pragma=busy_timeout(5000)&_pragma=query_only(ON)")
	if err != nil {
		t.Fatalf("overview test source: open: %v", err)
	}
	t.Cleanup(func() { _ = db.Close() })
	return &testOverviewSource{store: s, db: db}
}

// testVisibility 对应 Swift 的 Visibility / Go 存储层的 visibility（不导出，这里照抄规则）。
type testVisibility struct {
	// 0 用户本人；1 Amai 自己的引擎；2 下游 Agent。
	kind    int
	ceiling int64
}

func (v testVisibility) allows(level sql.NullInt64) bool {
	switch v.kind {
	case 0:
		return true
	case 1:
		return !level.Valid || level.Int64 <= int64(domain.MaxEngineReadable)
	default:
		return level.Valid && level.Int64 <= v.ceiling
	}
}

// condition 是加在 WHERE 里的条件（与 store.visibility.condition 相同）。
func (v testVisibility) condition(column string) (string, []any) {
	switch v.kind {
	case 0:
		return "1", nil
	case 1:
		return fmt.Sprintf("(%s IS NULL OR %s <= %d)", column, column, int(domain.MaxEngineReadable)), nil
	default:
		return fmt.Sprintf("(%s IS NOT NULL AND %s <= ?)", column, column), []any{v.ceiling}
	}
}

func testVisibilityFor(tx *sql.Tx, principal domain.Principal) (testVisibility, error) {
	grant := func(scope domain.AccessScope) (maxLevel int64, sensitive, found bool, err error) {
		err = tx.QueryRow(
			"SELECT max_level, sensitive_confirmed FROM access_grant WHERE principal = ? AND scope = ?",
			principal.Identifier(), scope.StorageValue(),
		).Scan(&maxLevel, &sensitive)
		if errors.Is(err, sql.ErrNoRows) {
			return 0, false, false, nil
		}
		return maxLevel, sensitive, err == nil, err
	}
	switch principal.Kind() {
	case domain.PrincipalOwner:
		return testVisibility{kind: 0}, nil
	case domain.PrincipalOnDevice:
		return testVisibility{kind: 1}, nil
	case domain.PrincipalCloudEngine:
		_, _, found, err := grant(domain.ScopeEngine)
		if err != nil {
			return testVisibility{}, err
		}
		if !found {
			return testVisibility{}, domain.AccessDenied(principal, domain.ScopeEngine.StorageValue())
		}
		return testVisibility{kind: 1}, nil
	case domain.PrincipalExternal, domain.PrincipalAssistant:
		maxLevel, sensitive, found, err := grant(domain.ScopeObservation)
		if err != nil {
			return testVisibility{}, err
		}
		if !found {
			return testVisibility{}, domain.AccessDenied(principal, domain.ScopeObservation.StorageValue())
		}
		ceiling := int64(domain.DefaultExternalCeiling)
		if sensitive {
			ceiling = int64(domain.MaxDelegated)
		}
		return testVisibility{kind: 2, ceiling: min(maxLevel, ceiling)}, nil
	default:
		return testVisibility{}, domain.AccessDenied(principal, domain.ScopeObservation.StorageValue())
	}
}

func testUnixSeconds(t time.Time) float64 {
	return float64(t.Unix()) + float64(t.Nanosecond())/1e9
}

func testJSONIDs(ids map[int64]bool) string {
	sorted := make([]int64, 0, len(ids))
	for id := range ids {
		sorted = append(sorted, id)
	}
	// 升序（Swift 的 contextIds.sorted()）；顺序只影响 json_each 的遍历，不影响结果。
	for i := 1; i < len(sorted); i++ {
		for j := i; j > 0 && sorted[j] < sorted[j-1]; j-- {
			sorted[j], sorted[j-1] = sorted[j-1], sorted[j]
		}
	}
	parts := make([]string, len(sorted))
	for i, id := range sorted {
		parts[i] = strconv.FormatInt(id, 10)
	}
	return "[" + strings.Join(parts, ",") + "]"
}

func testStringPointer(v sql.NullString) *string {
	if !v.Valid {
		return nil
	}
	return &v.String
}

// PerceptionOverview 实现 OverviewSource。
func (o *testOverviewSource) PerceptionOverview(
	ctx context.Context, principal domain.Principal, from, to time.Time, budget overview.Budget,
) (overview.Overview, error) {
	parameters := overview.DefaultParameters()
	// 整个计算在一次读取里：时间线与最后取回的摘录文字来自同一个快照。
	tx, err := o.db.BeginTx(ctx, &sql.TxOptions{ReadOnly: true})
	if err != nil {
		return overview.Overview{}, err
	}
	defer func() { _ = tx.Rollback() }()
	visibility, err := testVisibilityFor(tx, principal)
	if err != nil {
		return overview.Overview{}, err
	}
	source, err := o.source(tx, from, to, visibility, parameters)
	if err != nil {
		return overview.Overview{}, err
	}
	timeline := overview.Assemble(source, budget, parameters)
	labels := map[string]string{}
	label := func(id string) string {
		if known, ok := labels[id]; ok {
			return known
		}
		short := id
		if found, err := o.store.ShortObservationIDs(ctx, []string{id}); err == nil {
			if value, ok := found[id]; ok {
				short = value
			}
		}
		labels[id] = short
		return short
	}
	condition, conditionArguments := visibility.condition("privacy_level")
	texts := func(blockIDs []int64) (map[int64]string, error) {
		found := map[int64]string{}
		if len(blockIDs) == 0 {
			return found, nil
		}
		encoded, err := json.Marshal(blockIDs)
		if err != nil {
			return nil, err
		}
		// 这些块在读取时已经按权限筛过；这里再带一次条件，不依赖前面的步骤没有出错。
		rows, err := tx.QueryContext(ctx,
			"SELECT id, text FROM block WHERE id IN (SELECT value FROM json_each(?)) AND "+condition,
			append([]any{string(encoded)}, conditionArguments...)...)
		if err != nil {
			return nil, err
		}
		defer rows.Close()
		for rows.Next() {
			var id int64
			var text string
			if err := rows.Scan(&id, &text); err != nil {
				return nil, err
			}
			found[id] = text
		}
		return found, rows.Err()
	}
	return overview.Build(
		timeline, testUnixSeconds(from), testUnixSeconds(to), budget, principal.Kind() != domain.PrincipalOwner, parameters, label, texts,
	)
}

// source 读出时间范围内的采集，填成 overview.Source（AmaiDatabase+Overview.swift:87-357 的几条查询）。
func (o *testOverviewSource) source(
	tx *sql.Tx, from, to time.Time, visibility testVisibility, parameters overview.Parameters,
) (*overview.Source, error) {
	source := &overview.Source{UnclassifiedVisible: visibility.allows(sql.NullInt64{})}
	if !from.Before(to) {
		return source, nil
	}

	// 1. 采集与它的面：有焦点的优先，窗口先于显示器，只有应用信息的排最后。
	contextIDs := map[int64]bool{}
	contentIDs := map[int64]bool{}
	var observationIDs []string
	rows, err := tx.Query(`
		SELECT c.id, c.wall_time, c.idle_seconds, c.skip_reason, o.id, o.context_id, o.text_content_id,
		       o.scope, o.is_focused
		FROM capture c LEFT JOIN observation o ON o.capture_id = c.id
		WHERE c.wall_time >= ? AND c.wall_time < ?
		ORDER BY c.wall_time, c.id, o.is_focused DESC,
		         CASE o.scope WHEN 'window' THEN 0 WHEN 'display' THEN 1 ELSE 2 END, o.id`,
		testUnixSeconds(from), testUnixSeconds(to))
	if err != nil {
		return nil, err
	}
	previous, first := "", true
	for rows.Next() {
		var captureID string
		var wallTime float64
		var idle sql.NullFloat64
		var skip, observation, scope sql.NullString
		var contextID, contentID sql.NullInt64
		var focused sql.NullBool
		if err := rows.Scan(&captureID, &wallTime, &idle, &skip, &observation, &contextID, &contentID, &scope, &focused); err != nil {
			rows.Close()
			return nil, err
		}
		surface := func() overview.SourceSurface {
			item := overview.SourceSurface{Observation: observation.String}
			if contextID.Valid {
				id := contextID.Int64
				item.Context = &id
				contextIDs[id] = true
			}
			if contentID.Valid {
				id := contentID.Int64
				item.Content = &id
				contentIDs[id] = true
			}
			observationIDs = append(observationIDs, observation.String)
			return item
		}
		if !first && captureID == previous {
			// 同一次采集里没有焦点、有文字的窗口面。
			if parameters.BackgroundShare > 0 && scope.Valid && scope.String == "window" && focused.Valid && !focused.Bool &&
				observation.Valid && contextID.Valid && contentID.Valid {
				current := &source.Captures[len(source.Captures)-1]
				current.Background = append(current.Background, surface())
			}
			continue
		}
		previous, first = captureID, false
		capture := overview.SourceCapture{Time: wallTime, SkipReason: testStringPointer(skip)}
		if idle.Valid {
			seconds := idle.Float64
			capture.IdleSeconds = &seconds
		}
		if observation.Valid {
			primary := surface()
			capture.Primary = &primary
		}
		source.Captures = append(source.Captures, capture)
	}
	if err := rows.Err(); err != nil {
		rows.Close()
		return nil, err
	}
	rows.Close()

	// 2. 窗口元数据。看不到的字段在这里置空。
	if len(contextIDs) > 0 {
		rows, err := tx.Query(`
			SELECT id, app_name, bundle_id, window_title, app_level, title_level FROM context
			WHERE id IN (SELECT value FROM json_each(?)) ORDER BY id`, testJSONIDs(contextIDs))
		if err != nil {
			return nil, err
		}
		for rows.Next() {
			var id int64
			var app, bundle, title sql.NullString
			var appLevel, titleLevel sql.NullInt64
			if err := rows.Scan(&id, &app, &bundle, &title, &appLevel, &titleLevel); err != nil {
				rows.Close()
				return nil, err
			}
			row := overview.SourceContext{ID: id, AppVisible: visibility.allows(appLevel), TitleVisible: title.Valid && visibility.allows(titleLevel)}
			if row.AppVisible {
				row.AppName, row.BundleID = testStringPointer(app), testStringPointer(bundle)
			}
			if row.TitleVisible {
				row.WindowTitle = testStringPointer(title)
			}
			source.Contexts = append(source.Contexts, row)
		}
		if err := rows.Err(); err != nil {
			rows.Close()
			return nil, err
		}
		rows.Close()
	}

	// 3. 可见的内容块；4. 每份内容由哪些块组成。看不到的块不取出来。
	if len(contentIDs) > 0 {
		contentList := testJSONIDs(contentIDs)
		condition, conditionArguments := visibility.condition("b.privacy_level")
		rows, err := tx.Query(`
			SELECT b.id, b.text FROM block b
			WHERE b.id IN (SELECT cb.block_id FROM content_block cb
			               WHERE cb.content_id IN (SELECT value FROM json_each(?)))
			  AND `+condition+`
			ORDER BY b.id`, append([]any{contentList}, conditionArguments...)...)
		if err != nil {
			return nil, err
		}
		for rows.Next() {
			var block overview.SourceBlock
			if err := rows.Scan(&block.ID, &block.Text); err != nil {
				rows.Close()
				return nil, err
			}
			source.Blocks = append(source.Blocks, block)
		}
		if err := rows.Err(); err != nil {
			rows.Close()
			return nil, err
		}
		rows.Close()

		rows, err = tx.Query(`
			SELECT content_id, block_id FROM content_block
			WHERE content_id IN (SELECT value FROM json_each(?)) ORDER BY content_id, ordinal`, contentList)
		if err != nil {
			return nil, err
		}
		for rows.Next() {
			var contentID, blockID int64
			if err := rows.Scan(&contentID, &blockID); err != nil {
				rows.Close()
				return nil, err
			}
			if count := len(source.Contents); count == 0 || source.Contents[count-1].ID != contentID {
				source.Contents = append(source.Contents, overview.SourceContent{ID: contentID})
			}
			last := &source.Contents[len(source.Contents)-1]
			last.Blocks = append(last.Blocks, blockID)
		}
		if err := rows.Err(); err != nil {
			rows.Close()
			return nil, err
		}
		rows.Close()
	}

	// 标注用的辅助功能内容：每一对不同的（辅助功能内容，文字内容）一项。
	if len(observationIDs) == 0 {
		return source, nil
	}
	encoded, err := json.Marshal(observationIDs)
	if err != nil {
		return nil, err
	}
	type pair struct {
		ax      int64
		text    int64
		hasText bool
	}
	type annotated struct {
		id   string
		pair pair
	}
	var found []annotated
	rows, err = tx.Query(`
		SELECT id, text_content_id, ax_content_id FROM observation
		WHERE ax_content_id IS NOT NULL AND id IN (SELECT value FROM json_each(?)) ORDER BY id`, string(encoded))
	if err != nil {
		return nil, err
	}
	for rows.Next() {
		var item annotated
		var text sql.NullInt64
		if err := rows.Scan(&item.id, &text, &item.pair.ax); err != nil {
			rows.Close()
			return nil, err
		}
		item.pair.text, item.pair.hasText = text.Int64, text.Valid
		found = append(found, item)
	}
	if err := rows.Err(); err != nil {
		rows.Close()
		return nil, err
	}
	rows.Close()
	index := map[pair]int{}
	for _, item := range found {
		position, ok := index[item.pair]
		if !ok {
			entry := overview.SourceAnnotation{}
			if entry.Ax, err = testElementBlocks(tx, item.pair.ax, visibility); err != nil {
				return nil, err
			}
			if item.pair.hasText {
				if entry.Text, err = testElementBlocks(tx, item.pair.text, visibility); err != nil {
					return nil, err
				}
			}
			position = len(source.Annotations)
			index[item.pair] = position
			source.Annotations = append(source.Annotations, entry)
		}
		source.Annotations[position].Observations = append(source.Annotations[position].Observations, item.id)
	}
	return source, nil
}

// testElementBlocks 是一份内容里这个主体可见的块，按 ordinal 排序。位置在库里以万分之一为单位存成整数，
// 读出来再除回去（与存储层的 blocksOf 相同）；四个值有一个为 NULL 就没有位置。
func testElementBlocks(tx *sql.Tx, contentID int64, visibility testVisibility) ([]overview.ElementBlock, error) {
	rows, err := tx.Query(`
		SELECT b.id, b.text, b.x, b.y, b.w, b.h, b.privacy_level, b.role
		FROM content_block cb JOIN block b ON b.id = cb.block_id
		WHERE cb.content_id = ? ORDER BY cb.ordinal`, contentID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []overview.ElementBlock{}
	for rows.Next() {
		var block overview.ElementBlock
		var x, y, w, h, level sql.NullInt64
		var role sql.NullString
		if err := rows.Scan(&block.ID, &block.Text, &x, &y, &w, &h, &level, &role); err != nil {
			return nil, err
		}
		if !visibility.allows(level) {
			continue
		}
		if x.Valid && y.Valid && w.Valid && h.Valid {
			block.Box = &overview.Box{
				X: float64(x.Int64) / 10_000, Y: float64(y.Int64) / 10_000,
				Width: float64(w.Int64) / 10_000, Height: float64(h.Int64) / 10_000,
			}
		}
		block.Role = testStringPointer(role)
		out = append(out, block)
	}
	return out, rows.Err()
}
