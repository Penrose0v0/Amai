package store

import (
	"database/sql"
	_ "embed"
	"errors"
	"fmt"
	"log/slog"
	"strings"

	"github.com/rivo/uniseg"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 第六条迁移的数据部分（ADR-0024 决定二、三）：
//
//  1. 清除只看过开头 300 个字符的模型定级（分段定级之前写下的），留给按需分类重新定级；
//  2. 为已有的内容块建立"同一信息"的对应关系，重算生效等级；
//  3. 依据里有被清除的等级的派生数据，等级作废、等待重新分类；原来的等级留作底线。
//
// 不变式：任何一条数据的等级只会不变、升高、或变成未分类（不向下游开放），不会变成更低的等级；
// 原来未分类的内容块仍然未分类，唯一的例外是 L4（同一句话在别处已被判定为绝不外发）。
// 用户设定的等级与 L4 原样保留。不调用模型，也不把内容写进日志。

//go:embed migrations/0006_same_information_levels.sql
var sameInformationLevelsSQL string

// modelRated：由模型定级、且不是沿用用户设定的等级。沿用用户设定的不受截断影响。
func modelRated(level, basis string) string {
	return "(" + level + " BETWEEN 0 AND 3 AND " + basis + " LIKE 'auto:llm:%' AND " + basis + " <> '" +
		domain.BasisModel(reuseOfUserChoice).StorageValue() + "')"
}

// wasTruncated：旧版分类器只看到了这段文字的开头。
func wasTruncated(text string) bool {
	return len(text) > maxRatedCharacters &&
		uniseg.GraphemeClusterCount(strings.NewReplacer("\r", " ", "\n", " ").Replace(text)) > maxRatedCharacters
}

const (
	levelMigrationBatch = 5000
	// levelMigrationCacheKiB 是迁移期间写连接的页缓存。缺省的 2 MB 装不下反复改写的内容块与索引页，时间大半花在换页上。
	levelMigrationCacheKiB = 32 << 10
)

func applySameInformationLevels(tx *sql.Tx, _ float64, log *slog.Logger, progress func(MigrationProgress)) error {
	var cache int64
	if err := tx.QueryRow("PRAGMA cache_size").Scan(&cache); err != nil {
		return err
	}
	if _, err := tx.Exec(fmt.Sprintf("PRAGMA cache_size = -%d", levelMigrationCacheKiB)); err != nil {
		return err
	}
	// 事务已经因为取消而回滚时这一句会失败，但那时连接也随之关闭。
	defer func() { _, _ = tx.Exec(fmt.Sprintf("PRAGMA cache_size = %d", cache)) }()
	for _, st := range splitSchema(sameInformationLevelsSQL) {
		if _, err := tx.Exec(st.sql); err != nil {
			return fmt.Errorf("same-information-levels statement %q: %w", firstLine(st.sql), err)
		}
	}
	m := &levelMigration{tx: tx, progress: progress}
	if err := tx.QueryRow("SELECT COUNT(*) FROM block").Scan(&m.total); err != nil {
		return err
	}
	// through：这一步做完时的百分比，按日常库的实测耗时分配。只供界面显示。
	for _, step := range []struct {
		run     func() error
		through int
	}{
		{m.prepare, 3}, {m.linkBlocks, 75}, {m.clearContexts, 76}, {m.settleBlocks, 95}, {m.clearDerived, 98},
		{m.clearNotes, 98}, {m.clearPersons, 99}, {m.finish, 99},
	} {
		m.through = step.through
		if err := step.run(); err != nil {
			return err
		}
		m.percent = step.through
		m.report(1, 1)
	}
	if m.blocks > 0 {
		// 只有数量。
		log.Info("privacy levels migrated", "blocks", m.blocks, "blocks_cleared", m.cleared, "fields_cleared", m.fields,
			"blocks_changed", m.changed, "derived_reopened", m.derived, "notes_reopened", m.notes, "people_reopened", m.people)
	}
	return nil
}

type levelMigration struct {
	tx *sql.Tx
	// 只用于日志的数量。
	blocks, cleared, fields, changed, derived, notes, people int
	// total 是内容块的总数。percent、through 是当前这一步开始与做完时的百分比。
	total, percent, through int
	progress                func(MigrationProgress)
	// persons：迁移之前每份继承等级的人物档案的等级。
	persons map[string]sql.NullInt64
}

// report 报告当前这一步做了 done / of。
func (m *levelMigration) report(done, of int) {
	if m.total > 0 {
		m.progress(MigrationProgress{Name: "same-information-levels", Percent: m.percent + (m.through-m.percent)*min(done, of)/max(of, 1)})
	}
}

func (m *levelMigration) exec(statements ...string) error {
	for _, st := range statements {
		if _, err := m.tx.Exec(st); err != nil {
			return fmt.Errorf("same-information-levels %q: %w", firstLine(st), err)
		}
	}
	return nil
}

func (m *levelMigration) prepare() error {
	ids, err := queryStrings(m.tx, "SELECT id FROM person WHERE privacy_basis = 'inherited'")
	if err != nil {
		return err
	}
	m.persons = make(map[string]sql.NullInt64, len(ids))
	for _, id := range ids {
		if m.persons[id], err = storedPersonLevel(m.tx, id); err != nil {
			return err
		}
	}
	return m.exec(
		"CREATE TEMP TABLE cleared_block (id INTEGER PRIMARY KEY)",
		"CREATE TEMP TABLE cleared_context (id INTEGER PRIMARY KEY)",
		"CREATE TEMP TABLE level_before (id INTEGER PRIMARY KEY, level INTEGER NOT NULL)",
		"INSERT INTO level_before SELECT id, privacy_level FROM block WHERE privacy_level IS NOT NULL",
		"UPDATE block SET own_level = privacy_level, own_basis = privacy_basis WHERE privacy_level IS NOT NULL OR privacy_basis IS NOT NULL",
	)
}

func (m *levelMigration) finish() error {
	return m.exec("DROP TABLE temp.cleared_block", "DROP TABLE temp.cleared_context", "DROP TABLE temp.level_before", "DROP TABLE temp.cleared_observation")
}

// clearContexts 清除截断过的应用与窗口标题的定级。
func (m *levelMigration) clearContexts() error {
	type row struct {
		id               int64
		app, title       string
		appSet, titleSet bool
	}
	rows, err := queryRows(m.tx, func(rows *sql.Rows) (row, error) {
		var r row
		err := rows.Scan(&r.id, &r.app, &r.title, &r.appSet, &r.titleSet)
		return r, err
	}, `SELECT id, COALESCE(app_name, '') || ' (' || COALESCE(bundle_id, '') || ')' AS app, COALESCE(window_title, '') AS title,
	           COALESCE(`+modelRated("app_level", "app_basis")+`, 0), COALESCE(`+modelRated("title_level", "title_basis")+`, 0)
	    FROM context WHERE LENGTH(app) > ?1 OR LENGTH(title) > ?1`, maxRatedCharacters)
	if err != nil {
		return err
	}
	for _, r := range rows {
		for _, field := range []struct {
			name, text string
			rated      bool
		}{{"app", r.app, r.appSet}, {"title", r.title, r.titleSet}} {
			if !field.rated || !wasTruncated(field.text) {
				continue
			}
			m.fields++
			if _, err := m.tx.Exec("UPDATE context SET "+field.name+"_level = NULL, "+field.name+"_basis = NULL WHERE id = ?", r.id); err != nil {
				return err
			}
			if _, err := m.tx.Exec("INSERT OR IGNORE INTO cleared_context VALUES (?)", r.id); err != nil {
				return err
			}
		}
	}
	return nil
}

// linkBlocks 逐个窗口处理内容块：清除截断过的定级，算出 text_key，建立对应关系（同一窗口里的同一句话，以及同一条感知数据的
// 两份内容）。规则与写入时相同（linkSameText、linkContents），只是在内存里归好组，每个块只写一次：
// 一百万个内容块的库要在应用等待 Hub 就绪的时间里完成。
func (m *levelMigration) linkBlocks() error {
	var err error
	prepare := func(query string) *sql.Stmt {
		st, prepareErr := m.tx.Prepare(query)
		err = errors.Join(err, prepareErr)
		return st
	}
	readBlocks := prepare("SELECT id, text, x, y, w, h, COALESCE(" + modelRated("own_level", "own_basis") + ", 0) FROM block WHERE context_id = ? ORDER BY id")
	readPairs := prepare(`SELECT DISTINCT text_content_id, ax_content_id FROM observation
		WHERE context_id = ? AND text_content_id IS NOT NULL AND ax_content_id IS NOT NULL`)
	readContent := prepare("SELECT block_id FROM content_block WHERE content_id = ? ORDER BY ordinal")
	setKeys := prepare("UPDATE block SET text_key = ?, same_group = ? WHERE id = ?")
	addPart := prepare("INSERT OR IGNORE INTO block_part (part_id, whole_id, mutual) VALUES (?, ?, ?)")
	addCleared := prepare("INSERT INTO cleared_block VALUES (?)")
	if err != nil {
		return err
	}
	defer func() {
		for _, st := range []*sql.Stmt{readBlocks, readPairs, readContent, setKeys, addPart, addCleared} {
			_ = st.Close()
		}
	}()

	contexts, err := queryInt64s(m.tx, "SELECT id FROM context ORDER BY id")
	if err != nil {
		return err
	}
	for _, contextID := range contexts {
		blocks := map[int64]matchBlock{}
		var ids []int64
		// parent 是并查集；组的编号是组里最小的 id。
		parent := map[int64]int64{}
		find := func(id int64) int64 {
			for parent[id] != id {
				id = parent[id]
			}
			return id
		}
		join := func(a, b int64) {
			a, b = find(a), find(b)
			parent[max(a, b)] = min(a, b)
		}
		sameText := map[int64]int64{}
		keys := map[int64]sql.NullInt64{}
		if err := eachStatementRow(readBlocks, func(rows *sql.Rows) error {
			var id int64
			var text string
			var x, y, w, h sql.NullInt64
			var model bool
			if err := rows.Scan(&id, &text, &x, &y, &w, &h, &model); err != nil {
				return err
			}
			block := newMatchBlock(id, text, unpackBox(x, y, w, h))
			blocks[id], parent[id] = block, id
			ids = append(ids, id)
			if key, ok := block.form.textKey(); ok {
				keys[id] = sql.NullInt64{Int64: key, Valid: true}
				if other, seen := sameText[key]; seen {
					join(id, other)
				} else {
					sameText[key] = id
				}
			}
			if model && wasTruncated(text) {
				m.cleared++
				_, err := addCleared.Exec(id)
				return err
			}
			return nil
		}, contextID); err != nil {
			return err
		}
		m.blocks += len(ids)
		m.report(m.blocks, m.total)

		contents := map[int64][]matchBlock{}
		load := func(contentID int64) ([]matchBlock, error) {
			if cached, ok := contents[contentID]; ok {
				return cached, nil
			}
			var out []matchBlock
			err := eachStatementRow(readContent, func(rows *sql.Rows) error {
				var id int64
				err := rows.Scan(&id)
				if block, ok := blocks[id]; ok {
					out = append(out, block)
				}
				return err
			}, contentID)
			contents[contentID] = out
			return out, err
		}
		var pairs [][2]int64
		if err := eachStatementRow(readPairs, func(rows *sql.Rows) error {
			var p [2]int64
			err := rows.Scan(&p[0], &p[1])
			pairs = append(pairs, p)
			return err
		}, contextID); err != nil {
			return err
		}
		parts := map[[2]int64]bool{}
		for _, p := range pairs {
			lines, err := load(p[0])
			if err != nil {
				return err
			}
			nodes, err := load(p[1])
			if err != nil {
				return err
			}
			for _, r := range relationsBetween(lines, nodes) {
				if r.same {
					join(r.part, r.whole)
				} else if key := [2]int64{r.part, r.whole}; !parts[key] {
					parts[key] = true
					if _, err := addPart.Exec(r.part, r.whole, r.mutual); err != nil {
						return err
					}
				}
			}
		}
		size := map[int64]int{}
		for _, id := range ids {
			size[find(id)]++
		}
		for _, id := range ids {
			var group sql.NullInt64
			if root := find(id); size[root] > 1 {
				group = sql.NullInt64{Int64: root, Valid: true}
			}
			if !keys[id].Valid && !group.Valid {
				continue
			}
			if _, err := setKeys.Exec(keys[id], group, id); err != nil {
				return err
			}
		}
	}
	return m.exec("UPDATE block SET own_level = NULL, own_basis = NULL WHERE id IN (SELECT id FROM cleared_block)",
		"CREATE INDEX block_text_key ON block(context_id, text_key) WHERE text_key IS NOT NULL",
		"CREATE INDEX block_same_group ON block(same_group) WHERE same_group IS NOT NULL")
}

func eachStatementRow(st *sql.Stmt, scan func(*sql.Rows) error, args ...any) error {
	rows, err := st.Query(args...)
	if err != nil {
		return err
	}
	for rows.Next() {
		if err := scan(rows); err != nil {
			rows.Close()
			return err
		}
	}
	return errors.Join(rows.Err(), rows.Close())
}

// settleBlocks 重算生效等级。用户的设定作用于同一信息的全部表示，但升级不能替用户调低已有的等级：
// 因此会变低的块从那一组里分出来，保持它自己的等级（被清除的则是未分类）。
func (m *levelMigration) settleBlocks() error {
	ids, err := queryInt64s(m.tx, `SELECT id FROM block WHERE id IN (SELECT id FROM cleared_block)
		OR ((own_level IS NOT NULL OR own_basis IS NOT NULL)
		    AND (same_group IS NOT NULL OR id IN (SELECT part_id FROM block_part) OR id IN (SELECT whole_id FROM block_part)))`)
	if err != nil {
		return err
	}
	if err := m.refresh(ids); err != nil {
		return err
	}
	type member struct {
		id    int64
		group sql.NullInt64
	}
	lowered, err := queryRows(m.tx, func(rows *sql.Rows) (member, error) {
		var r member
		err := rows.Scan(&r.id, &r.group)
		return r, err
	}, "SELECT b.id, b.same_group FROM block b JOIN level_before o ON o.id = b.id WHERE b.privacy_level < o.level ORDER BY b.id")
	if err != nil || len(lowered) == 0 {
		return err
	}
	var split []int64
	groups := map[int64][]int64{}
	for _, r := range lowered {
		split = append(split, r.id)
		if r.group.Valid {
			groups[r.group.Int64] = append(groups[r.group.Int64], r.id)
		}
	}
	for group, members := range groups {
		for _, id := range members {
			if _, err := m.tx.Exec("UPDATE block SET same_group = NULL WHERE id = ?", id); err != nil {
				return err
			}
		}
		// 组的编号是其中某个块的 id：留下的与分出来的各用自己成员的 id，不会撞上。
		if _, err := m.tx.Exec("UPDATE block SET same_group = (SELECT MIN(id) FROM block WHERE same_group = ?1) WHERE same_group = ?1", group); err != nil {
			return err
		}
		if len(members) > 1 {
			for _, id := range members {
				if _, err := m.tx.Exec("UPDATE block SET same_group = ? WHERE id = ?", members[0], id); err != nil {
					return err
				}
			}
		}
	}
	return m.refresh(split)
}

func (m *levelMigration) refresh(ids []int64) error {
	for start := 0; start < len(ids); start += levelMigrationBatch {
		changes, err := refreshBlockLevels(m.tx, ids[start:min(start+levelMigrationBatch, len(ids))])
		if err != nil {
			return err
		}
		m.changed += len(changes)
		m.report(start+levelMigrationBatch, len(ids))
	}
	return nil
}

// clearDerived 让依据了失效定级的活动与记忆等待重新分类，其余的按新的等级重算。
//
// 失效：有效的关键证据里有被清除的等级；自己的文字超过上限（按需分类同样只看过开头）；关键证据已经删除或到期
// （当时并进下限的等级是不是截断得来的，已经无从核对）；记忆还包括引用了等级作废的活动的。
func (m *levelMigration) clearDerived() error {
	// CROSS JOIN 固定连接的顺序：被清除的块很少，而查询计划没有临时表的统计，会反过来先扫描上千万行 content_block。
	if err := m.exec(`CREATE TEMP TABLE cleared_observation AS
		SELECT o.id AS id FROM observation o WHERE o.context_id IN (SELECT id FROM cleared_context)
		UNION SELECT o.id FROM cleared_block c CROSS JOIN content_block cb ON cb.block_id = c.id CROSS JOIN observation o ON o.text_content_id = cb.content_id
		UNION SELECT o.id FROM cleared_block c CROSS JOIN content_block cb ON cb.block_id = c.id CROSS JOIN observation o ON o.ax_content_id = cb.content_id`,
		"CREATE UNIQUE INDEX temp.cleared_observation_id ON cleared_observation(id)"); err != nil {
		return err
	}
	for _, kind := range []struct{ name, text string }{{"activity", "title || '：' || summary"}, {"memory", "text"}} {
		type row struct {
			id    string
			text  string
			stale bool
		}
		rows, err := queryRows(m.tx, func(rows *sql.Rows) (row, error) {
			var r row
			err := rows.Scan(&r.id, &r.text, &r.stale)
			return r, err
		}, `SELECT d.id, `+kind.text+`, EXISTS (
		        SELECT 1 FROM link l WHERE l.from_kind = ?1 AND l.from_id = d.id AND l.role = 'key' AND (
		            l.state <> 'valid'
		            OR (l.to_kind = 'block' AND CAST(l.to_id AS INTEGER) IN (SELECT id FROM cleared_block))
		            OR (l.to_kind = 'observation' AND l.to_id IN (SELECT id FROM cleared_observation))
		            OR (l.to_kind = 'activity' AND l.to_id IN (SELECT id FROM activity WHERE privacy_floor_unclassified = 1))))
		    FROM `+kind.name+` d WHERE d.privacy_basis = 'inherited' AND d.privacy_level IS NOT NULL ORDER BY d.seq`, kind.name)
		if err != nil {
			return err
		}
		for _, r := range rows {
			if !r.stale && !wasTruncated(r.text) {
				continue
			}
			m.derived++
			// 原来的等级成为底线：重新分类之后只会不变或更高。
			if _, err := m.tx.Exec(`UPDATE `+kind.name+` SET privacy_floor_unclassified = 1,
				privacy_floor = CASE WHEN privacy_level <= 3 THEN MAX(privacy_level, COALESCE(privacy_floor, 0)) ELSE privacy_floor END
				WHERE id = ?`, r.id); err != nil {
				return err
			}
		}
		// 活动先于记忆：记忆的等级取决于它引用的活动。
		for _, r := range rows {
			if _, err := recalculatePrivacy(m.tx, DerivedRef{kind: kind.name, id: r.id}); err != nil {
				return err
			}
		}
	}
	return nil
}

func (m *levelMigration) clearNotes() error {
	type row struct {
		id   string
		body []byte
	}
	rows, err := queryRows(m.tx, func(rows *sql.Rows) (row, error) {
		var r row
		err := rows.Scan(&r.id, &r.body)
		return r, err
	}, "SELECT id, body FROM note WHERE "+modelRated("privacy_level", "privacy_basis"))
	if err != nil {
		return err
	}
	for _, r := range rows {
		if !wasTruncated(string(r.body)) {
			continue
		}
		m.notes++
		if _, err := m.tx.Exec("UPDATE note SET privacy_level = NULL, privacy_basis = NULL WHERE id = ?", r.id); err != nil {
			return err
		}
	}
	return nil
}

// clearPersons：人物档案没有单独的分类入口，它在依据重新定级之前不开放（person.privacy_stale，见 effectivePersonLevel）。
func (m *levelMigration) clearPersons() error {
	for id, before := range m.persons {
		var stale bool
		if err := m.tx.QueryRow(`SELECT EXISTS (SELECT 1 FROM person_source s WHERE s.person_id = ? AND s.state = 'valid' AND (
			    (s.to_kind = 'block' AND CAST(s.to_id AS INTEGER) IN (SELECT id FROM cleared_block))
			    OR (s.to_kind = 'observation' AND s.to_id IN (SELECT id FROM cleared_observation))
			    OR (s.to_kind = 'activity' AND s.to_id IN (SELECT id FROM activity WHERE privacy_floor_unclassified = 1))
			    OR (s.to_kind = 'memory' AND s.to_id IN (SELECT id FROM memory WHERE privacy_floor_unclassified = 1))))`, id).Scan(&stale); err != nil {
			return err
		}
		if stale {
			m.people++
			if _, err := m.tx.Exec("UPDATE person SET privacy_stale = 1 WHERE id = ?", id); err != nil {
				return err
			}
		}
		after, err := storedPersonLevel(m.tx, id)
		if err != nil {
			return err
		}
		// 底线同样是原来的等级（L4 由来源决定，来源的 L4 不受这次清除影响）。
		if before.Valid && levelRank(after) < levelRank(before) && before.Int64 < int64(domain.CloudProhibited) {
			if err := foldIntoPersonFloor(m.tx, levelMix{highest: before}, id); err != nil {
				return err
			}
		}
	}
	for id := range m.persons {
		if err := recalculatePersonPrivacy(m.tx, id); err != nil {
			return err
		}
	}
	return nil
}

// storedPersonLevel 按读取时的规则算出一份档案的等级。
func storedPersonLevel(tx *sql.Tx, id string) (sql.NullInt64, error) {
	row, err := scanPerson(tx.QueryRow("SELECT "+personColumns+" FROM person WHERE id = ?", id))
	if errors.Is(err, sql.ErrNoRows) {
		return sql.NullInt64{}, nil
	}
	if err != nil {
		return sql.NullInt64{}, err
	}
	family, err := personFamilyRows(tx, id)
	if err != nil {
		return sql.NullInt64{}, err
	}
	return effectivePersonLevel(tx, row, family)
}
