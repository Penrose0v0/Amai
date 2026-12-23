package store

import (
	"database/sql"
	"errors"
	"slices"
	"strings"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 内容块的生效等级（ADR-0024 决定二）。
//
// 每个块有自己的等级（own_level：模型、本地检测或用户给的），以及由它与对应的块算出的生效等级（privacy_level）。
// 全部读取只看生效等级；全部写入改自己的等级，再由 refreshBlockLevels 重算。规则：
//
//   - 整体对应的块归成一组（same_group），一组只有一个等级：组里最高的那个；
//   - 一部分的等级传给整段；整段不超过分类器一个条目的上限时（mutual）也反过来传；
//   - 部分关系只传一步，而且传的是对方自己的等级：经过一行传来的等级不再往下传，两段话不会因为共有一行而互相抬高；
//   - 自己这一组没有等级时，整段（mutual）的等级可以代替——不必再分类；一部分的等级不行（其余的部分还没有看过），
//     只有 L4 例外：含有 L4 的整段不能发给云端模型；
//   - 用户设定的等级作用于整组，压过其余来源；本地检测给单个块的 L4 仍然有效；
//   - 升级之前就在、当时没有等级的块（level_history）不随同一信息得到等级，L4 除外：历史里有相同的文字，不是把旧内容
//     开放出去的理由。读到时它自己重新定级，有了自己的等级之后与其他块一样取整组最高的。
//
// 涉及的类别（own_topics、topics）跟着同样的对应关系走：一组取并集；整段（mutual）的类别覆盖它的每一部分；一部分的类别并进整段，
// 但只有一部分判定过时整段仍是未判定；升级之前的块只认自己得到的判定。类别没有用户设定，只增不减。

// levelUnit 是一组整体对应的内容块（没有对应的块时只有它自己）。
type levelUnit struct {
	members []levelMember
	// level、basis 是这一组自己的等级，不含部分关系传来的。
	level sql.NullInt64
	basis sql.NullString
	// topics 是这一组自己的类别（各份表示的并集）。
	topics sql.NullInt64
	// userSet：组里有用户设定的等级。
	userSet bool
	// linked：parts、wholes、longer 已经读过（neighbours）。
	linked                bool
	parts, wholes, longer []*levelUnit
}

type levelMember struct {
	id         int64
	own, level sql.NullInt64
	ownBasis   sql.NullString
	basis      sql.NullString
	// ownTopics、topics：自己得到的与生效的类别。
	ownTopics, topics sql.NullInt64
}

func (m levelMember) userSet() bool { return m.ownBasis.String == string(domain.BasisUser) }

func higherLevel(a, b sql.NullInt64) bool { return a.Valid && (!b.Valid || a.Int64 > b.Int64) }

// levelGraph 在一次重算里缓存读过的组。
type levelGraph struct {
	tx    *sql.Tx
	units map[int64]*levelUnit
	// unratedThrough 见 unratedThrough()。
	unratedThrough int64
}

// unratedThrough 是升级时已有的内容块的最大标识：不大于它、又没有自己的等级的块保持未分类。
func unratedThrough(q querier) (int64, error) {
	var id int64
	err := q.QueryRow("SELECT unrated_through FROM level_history").Scan(&id)
	return id, err
}

// staysUnrated：这个块不随同一信息得到等级。
func (g *levelGraph) staysUnrated(m levelMember) bool {
	return m.id <= g.unratedThrough && !m.own.Valid && !m.userSet()
}

// unitOf 返回一个内容块所在的组；块不存在时返回 nil。
func (g *levelGraph) unitOf(id int64) (*levelUnit, error) {
	if unit, ok := g.units[id]; ok {
		return unit, nil
	}
	var group sql.NullInt64
	err := g.tx.QueryRow("SELECT same_group FROM block WHERE id = ?", id).Scan(&group)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	where, key := "id = ?", id
	if group.Valid {
		where, key = "same_group = ?", group.Int64
	}
	members, err := queryRows(g.tx, func(rows *sql.Rows) (levelMember, error) {
		var m levelMember
		err := rows.Scan(&m.id, &m.own, &m.ownBasis, &m.level, &m.basis, &m.ownTopics, &m.topics)
		return m, err
	}, "SELECT id, own_level, own_basis, privacy_level, privacy_basis, own_topics, topics FROM block WHERE "+where+" ORDER BY id", key)
	if err != nil {
		return nil, err
	}
	unit := &levelUnit{members: members}
	undecided := false
	for _, m := range members {
		unit.topics = unionTopics(unit.topics, m.ownTopics)
		if m.userSet() && !unit.userSet {
			unit.userSet = true
			unit.level, unit.basis = sql.NullInt64{}, sql.NullString{}
		}
		if unit.userSet && !m.userSet() {
			continue
		}
		undecided = undecided || (m.userSet() && !m.own.Valid)
		if higherLevel(m.own, unit.level) || (!unit.level.Valid && !unit.basis.Valid) {
			unit.level, unit.basis = m.own, m.ownBasis
		}
	}
	// 用户把其中一个设成"判断不了"：整组不开放。
	if undecided {
		unit.level = sql.NullInt64{}
	}
	for _, m := range members {
		g.units[m.id] = unit
	}
	return unit, nil
}

// neighbours 读出与这一组有部分关系的组：parts 是它的一部分，wholes 是不超过上限、包含它的整段，longer 是更长的整段。
func (g *levelGraph) neighbours(unit *levelUnit) error {
	if unit.linked {
		return nil
	}
	type relation struct {
		id            int64
		whole, mutual bool
	}
	// 同一组可以既是可双向传的整段、又是更长的整段（组里的文字长短略有不同）：两种都记下，结果与读到的先后无关。
	add := func(into *[]*levelUnit, other *levelUnit) {
		if other != unit && !slices.Contains(*into, other) {
			*into = append(*into, other)
		}
	}
	for _, m := range unit.members {
		relations, err := queryRows(g.tx, func(rows *sql.Rows) (relation, error) {
			var r relation
			err := rows.Scan(&r.id, &r.whole, &r.mutual)
			return r, err
		}, `SELECT part_id, 0, mutual FROM block_part WHERE whole_id = ?1
		    UNION ALL SELECT whole_id, 1, mutual FROM block_part WHERE part_id = ?1`, m.id)
		if err != nil {
			return err
		}
		for _, r := range relations {
			found, err := g.unitOf(r.id)
			if err != nil {
				return err
			}
			switch {
			case found == nil:
			case !r.whole:
				add(&unit.parts, found)
			case r.mutual:
				add(&unit.wholes, found)
			default:
				add(&unit.longer, found)
			}
		}
	}
	unit.linked = true
	return nil
}

// refreshBlockLevels 重算这些内容块所在的组、以及与它们有部分关系的组的生效等级，返回等级或类别变了的块。
// 自己的等级写好之后、在同一个事务里调用；返回值交给 propagatePrivacy。
func refreshBlockLevels(tx *sql.Tx, ids []int64) ([]privacyChange, error) {
	through, err := unratedThrough(tx)
	if err != nil {
		return nil, err
	}
	g := &levelGraph{tx: tx, units: map[int64]*levelUnit{}, unratedThrough: through}
	var affected []*levelUnit
	queued := map[*levelUnit]bool{}
	enqueue := func(units ...*levelUnit) {
		for _, unit := range units {
			if unit != nil && !queued[unit] {
				queued[unit] = true
				affected = append(affected, unit)
			}
		}
	}
	for _, id := range ids {
		unit, err := g.unitOf(id)
		if err != nil {
			return nil, err
		}
		enqueue(unit)
	}
	for _, unit := range affected[:len(affected):len(affected)] {
		if err := g.neighbours(unit); err != nil {
			return nil, err
		}
		enqueue(unit.parts...)
		enqueue(unit.wholes...)
		enqueue(unit.longer...)
	}
	var changes []privacyChange
	var updates []any
	for _, unit := range affected {
		level, basis, topics := unit.level, unit.basis, unit.topics
		if err := g.neighbours(unit); err != nil {
			return nil, err
		}
		for _, whole := range unit.wholes {
			topics = unionTopics(topics, whole.topics)
		}
		if topics.Valid {
			for _, part := range unit.parts {
				topics = unionTopics(topics, part.topics)
			}
		}
		if !unit.userSet {
			for _, whole := range unit.wholes {
				if higherLevel(whole.level, level) {
					level, basis = whole.level, whole.basis
				}
			}
			for _, part := range unit.parts {
				if higherLevel(part.level, level) && (level.Valid || part.level.Int64 == int64(domain.CloudProhibited)) {
					level, basis = part.level, part.basis
				}
			}
		}
		for _, m := range unit.members {
			newLevel, newBasis := level, basis
			switch {
			case g.staysUnrated(m) && !(level.Valid && level.Int64 == int64(domain.CloudProhibited)):
				newLevel, newBasis = sql.NullInt64{}, sql.NullString{}
			case unit.userSet && m.userSet():
				newLevel, newBasis = m.own, m.ownBasis
			case unit.userSet && m.own.Valid && m.own.Int64 == int64(domain.CloudProhibited):
				newLevel, newBasis = m.own, m.ownBasis
			case !unit.userSet && sameNullInt(m.own, level):
				newBasis = m.ownBasis
			}
			newTopics := topics
			if m.id <= g.unratedThrough && !m.ownTopics.Valid {
				newTopics = sql.NullInt64{}
			}
			sameTopics := sameNullInt(newTopics, m.topics)
			if sameNullInt(newLevel, m.level) && newBasis == m.basis && sameTopics {
				continue
			}
			updates = append(updates, m.id, newLevel, newBasis, newTopics)
			if !sameNullInt(newLevel, m.level) || !sameTopics {
				changes = append(changes, privacyChange{kind: changedBlock, blockID: m.id})
			}
		}
	}
	return changes, writeEffectiveLevels(tx, updates)
}

// writeEffectiveLevels 写回生效等级，values 是连续的（id，等级，依据，类别）。一条语句写一批：
// SQLite 为每条语句单独记一次要改的页，逐行写在数据库迁移时占去大半时间。
func writeEffectiveLevels(tx *sql.Tx, values []any) error {
	const columns, batch = 4, 250 * 4
	for start := 0; start < len(values); start += batch {
		chunk := values[start:min(start+batch, len(values))]
		rows := strings.TrimSuffix(strings.Repeat("(?, ?, ?, ?), ", len(chunk)/columns), ", ")
		if _, err := tx.Exec("UPDATE block SET privacy_level = v.column2, privacy_basis = v.column3, topics = v.column4 FROM (VALUES "+rows+
			") AS v WHERE block.id = v.column1", chunk...); err != nil {
			return err
		}
	}
	return nil
}

// groupMembers 把这些内容块扩展到它们所在的整组。用户设定等级时用：设定作用于同一信息的全部表示。
func groupMembers(q *sql.Tx, ids []int64) ([]int64, error) {
	var out []int64
	seen := map[int64]bool{}
	for _, id := range ids {
		members, err := queryInt64s(q,
			"SELECT id FROM block WHERE id = ? UNION SELECT id FROM block WHERE same_group = (SELECT same_group FROM block WHERE id = ?)", id, id)
		if err != nil {
			return nil, err
		}
		for _, member := range members {
			if !seen[member] {
				seen[member] = true
				out = append(out, member)
			}
		}
	}
	return out, nil
}

// keepLevelsBeforeDelete：一个内容块删除之前，与它对应的块把此刻的生效等级记为自己的——
// 同一信息的等级不因其中一份表示到期或被删而降低。用户设定的同样保留。
func keepLevelsBeforeDelete(tx *sql.Tx, id int64) error {
	const related = `id IN (SELECT id FROM block WHERE same_group = (SELECT same_group FROM block WHERE id = ?1)
		              UNION SELECT whole_id FROM block_part WHERE part_id = ?1
		              UNION SELECT part_id FROM block_part WHERE whole_id = ?1 AND mutual = 1) AND id <> ?1`
	if _, err := tx.Exec("UPDATE block SET own_topics = topics WHERE topics IS NOT NULL AND own_topics IS NOT topics AND "+related, id); err != nil {
		return err
	}
	_, err := tx.Exec(
		`UPDATE block SET own_level = privacy_level, own_basis = privacy_basis
		 WHERE `+related+`
		   AND ((privacy_basis = 'user' AND own_basis IS NOT 'user')
		        OR (privacy_level IS NOT NULL AND (own_level IS NULL OR own_level < privacy_level)))`, id)
	return err
}

// MARK: 建立对应关系

// joinSame 把两个内容块归为同一组。
func joinSame(tx *sql.Tx, a, b int64) error {
	var groupA, groupB sql.NullInt64
	if err := tx.QueryRow("SELECT (SELECT same_group FROM block WHERE id = ?), (SELECT same_group FROM block WHERE id = ?)", a, b).
		Scan(&groupA, &groupB); err != nil {
		return err
	}
	var err error
	switch {
	case groupA.Valid && groupB.Valid:
		if groupA.Int64 == groupB.Int64 {
			return nil
		}
		_, err = tx.Exec("UPDATE block SET same_group = ? WHERE same_group = ?",
			min(groupA.Int64, groupB.Int64), max(groupA.Int64, groupB.Int64))
	case groupA.Valid:
		_, err = tx.Exec("UPDATE block SET same_group = ? WHERE id = ?", groupA.Int64, b)
	case groupB.Valid:
		_, err = tx.Exec("UPDATE block SET same_group = ? WHERE id = ?", groupB.Int64, a)
	default:
		_, err = tx.Exec("UPDATE block SET same_group = ? WHERE id IN (?, ?)", min(a, b), a, b)
	}
	return err
}

// linkSameText 把一个新的内容块与同一窗口里文字相同（位置不同）的块归为一组。返回要重算等级的块：
// 两边都没有等级时没有什么可算的。取最近写入的那一个来看：它的生效等级就是整组的；它是升级之前留下的未分类的块时看不出
// 整组有没有等级，照样重算。
func linkSameText(tx *sql.Tx, contextID, id, key int64, level sql.NullInt64) ([]int64, error) {
	var other int64
	var otherLevel, otherTopics sql.NullInt64
	var otherBasis sql.NullString
	var history bool
	err := tx.QueryRow(`SELECT id, privacy_level, privacy_basis, topics, id <= (SELECT unrated_through FROM level_history) FROM block
		WHERE context_id = ? AND text_key = ? AND id <> ? ORDER BY id DESC LIMIT 1`, contextID, key, id).
		Scan(&other, &otherLevel, &otherBasis, &otherTopics, &history)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	if err := joinSame(tx, id, other); err != nil {
		return nil, err
	}
	// otherBasis：用户设成"判断不了"时等级是空的，同样要传给新的块。
	if level.Valid || otherLevel.Valid || otherBasis.Valid || otherTopics.Valid || history {
		return []int64{id}, nil
	}
	return nil, nil
}

// linkContents 比较同一条感知数据的两份内容（文字识别与辅助功能），记下对应关系。返回要重算等级的块。
func linkContents(tx *sql.Tx, textContentID, axContentID int64) ([]int64, error) {
	through, err := unratedThrough(tx)
	if err != nil {
		return nil, err
	}
	levels := map[int64]bool{}
	load := func(contentID int64) ([]matchBlock, error) {
		blocks, err := blocksOf(tx, contentID)
		if err != nil {
			return nil, err
		}
		out := make([]matchBlock, len(blocks))
		for i, b := range blocks {
			out[i] = newMatchBlock(b.ID, b.Text, b.Box)
			levels[b.ID] = b.PrivacyLevel != nil || b.PrivacyBasis != nil || b.Topics != nil || b.ID <= through
		}
		return out, nil
	}
	lines, err := load(textContentID)
	if err != nil {
		return nil, err
	}
	nodes, err := load(axContentID)
	if err != nil {
		return nil, err
	}
	var touched []int64
	for _, r := range relationsBetween(lines, nodes) {
		if r.same {
			if err := joinSame(tx, r.part, r.whole); err != nil {
				return nil, err
			}
		} else if _, err := tx.Exec("INSERT OR IGNORE INTO block_part (part_id, whole_id, mutual) VALUES (?, ?, ?)", r.part, r.whole, r.mutual); err != nil {
			return nil, err
		}
		if levels[r.part] || levels[r.whole] {
			touched = append(touched, r.part, r.whole)
		}
	}
	return touched, nil
}

// linkObservation 在写入一条感知数据之前（或事后识别补上文字时）建立它两份内容的对应关系。
// 同样的两份内容以前一起出现过时已经比较过，不再重复。
func linkObservation(tx *sql.Tx, text, ax sql.NullInt64) ([]int64, error) {
	if !text.Valid || !ax.Valid {
		return nil, nil
	}
	var seen bool
	if err := tx.QueryRow("SELECT EXISTS(SELECT 1 FROM observation WHERE text_content_id = ? AND ax_content_id = ?)", text.Int64, ax.Int64).
		Scan(&seen); err != nil || seen {
		return nil, err
	}
	return linkContents(tx, text.Int64, ax.Int64)
}

// settleBlockLevels 重算这些内容块的生效等级，并把变化传播给由它们派生的数据。
func (s *Store) settleBlockLevels(tx *sql.Tx, ids []int64) error {
	if len(ids) == 0 {
		return nil
	}
	changes, err := refreshBlockLevels(tx, ids)
	if err != nil {
		return err
	}
	return s.derived.propagatePrivacy(tx, changes)
}
