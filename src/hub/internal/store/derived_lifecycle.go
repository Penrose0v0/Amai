package store

import (
	"context"
	"database/sql"
	"errors"
	"sort"
	"strconv"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 派生数据的生命周期：来源失效、用户删除时的连带清理、过期时保留、删除后的全文索引清理、统计（不变式 45–47）。
// 对应 AmaiDatabase+DerivedLifecycle.swift，以及 AmaiDatabase+Lifecycle.swift 的 eraseCaptures 里属于派生数据的部分。

// derivedData 是 hooks.go 的 derivedHooks 的实现：把派生数据的逻辑接进感知数据一侧的事务。
type derivedData struct {
	s *Store
}

func (d derivedData) propagatePrivacy(tx *sql.Tx, changes []privacyChange) error {
	if len(changes) == 0 {
		return nil
	}
	if err := d.s.fail("derived.before-propagate"); err != nil {
		return err
	}
	_, err := propagatePrivacy(tx, changes)
	return err
}

func (d derivedData) beginSourceLoss(tx *sql.Tx, state sourceLossState) sourceLoss {
	loss := newSourceLoss(tx, state)
	loss.s = d.s
	return loss
}

// sourceLossRecord 是一次删除或过期里，哪些派生数据失去了来源。对应 SourceLoss。
//
// 感知数据、内容块或活动被删除之前，先经过这里：指向它们的有效关联改成失效状态，
// 并把失去的关键证据的等级并进起点的下限——派生数据的等级保持失效前的值，不因来源消失而降低（不变式 16）。
// 没有等级的证据本来就不参与派生数据的等级，失去它不改变任何东西。
type sourceLossRecord struct {
	s  *Store
	tx *sql.Tx
	// state：用户主动删除是 source_deleted，保留期限到期是 source_expired。
	state sourceLossState
	// affected：有关联被改了状态的活动与记忆。
	affected map[DerivedRef]bool
	// links：被改了状态的关联数。
	links int
	// affectedPeople：有来源证据被改了状态的人物档案。
	affectedPeople map[string]bool
}

func newSourceLoss(tx *sql.Tx, state sourceLossState) *sourceLossRecord {
	return &sourceLossRecord{tx: tx, state: state, affected: map[DerivedRef]bool{}, affectedPeople: map[string]bool{}}
}

func (l *sourceLossRecord) fail(name string) error {
	if l.s == nil {
		return nil
	}
	return l.s.fail(name)
}

// invalidateLinks 必须在删除这批终点**之前**调用（之后就算不出它们的等级了）。
// where 是对 link 的列写的条件（person_source 的列名与 link 相同，条件原样可用）。
func (l *sourceLossRecord) invalidateLinks(toKind, where string, args ...any) error {
	tx := l.tx
	queryArgs := append([]any{toKind}, args...)
	// 人物档案的来源证据。失去的来源的等级并进档案的下限：档案的等级保持失效前的值，不因来源消失而降低。
	lostSources, err := queryRows(tx, scanLinkEnd,
		"SELECT person_id, to_id FROM person_source WHERE to_kind = ? AND state = 'valid' AND "+where, queryArgs...)
	if err != nil {
		return err
	}
	if len(lostSources) > 0 {
		for _, source := range lostSources {
			personID, targetID := source.kind, source.id
			lost, ok, err := targetMix(tx, toKind, targetID)
			if err != nil {
				return err
			}
			if ok {
				if err := foldIntoPersonFloor(tx, lost, personID); err != nil {
					return err
				}
			}
			l.affectedPeople[personID] = true
		}
		if _, err := tx.Exec(
			"UPDATE person_source SET state = ? WHERE to_kind = ? AND state = 'valid' AND "+where,
			append([]any{string(l.state)}, queryArgs...)...,
		); err != nil {
			return err
		}
	}
	type lostLink struct {
		fromKind, fromID, toID, role string
		located                      bool
	}
	rows, err := queryRows(tx, func(rows *sql.Rows) (lostLink, error) {
		var r lostLink
		err := rows.Scan(&r.fromKind, &r.fromID, &r.toID, &r.role, &r.located)
		return r, err
	}, "SELECT from_kind, from_id, to_id, role, located FROM link WHERE to_kind = ? AND state = 'valid' AND "+where, queryArgs...)
	if err != nil {
		return err
	}
	if len(rows) == 0 {
		return nil
	}
	levels := map[string]levelMix{}
	for _, row := range rows {
		source := MemoryRef(row.fromID)
		if row.fromKind == "activity" {
			source = ActivityRef(row.fromID)
		}
		l.affected[source] = true
		if row.role != string(LinkKey) {
			continue
		}
		lost, known := levels[row.toID]
		if row.located {
			// 范围缩小过的证据：并进下限的也只是那几行的等级。
			var terms scopeTerms
			if lost, _, err = linkMix(tx, source, toKind, row.toID, true, &terms); err != nil {
				return err
			}
		} else if !known {
			// 找不到终点（不应出现）时没有可并入的等级。
			found, _, err := targetMix(tx, toKind, row.toID)
			if err != nil {
				return err
			}
			lost = found
			levels[row.toID] = lost
		}
		if err := foldIntoFloor(tx, lost, source); err != nil {
			return err
		}
	}
	res, err := tx.Exec(
		"UPDATE link SET state = ? WHERE to_kind = ? AND state = 'valid' AND "+where,
		append([]any{string(l.state)}, queryArgs...)...)
	if err != nil {
		return err
	}
	n, _ := res.RowsAffected()
	l.links += int(n)
	return nil
}

// finishUserErase：感知数据删完之后（用户删除与墓碑重放）——
// 时间范围完全落在被删时间段里的活动记录一并删除，不管它有没有证据关联：用户删的是"这段时间"，
// 而规则生成的、只有覆盖范围关联的、证据早已过期的活动都没有会失效的关键证据，按证据清理轮不到它们——
// 标题与摘要却原样留着，同时新的活动又被墓碑挡在这段时间之外。只是部分重叠的活动不在此列，仍按证据判断。
// 然后清理失去全部关键证据的派生数据（迭代到不动点，不变式 46）。对应 eraseCaptures 的后半段。
//
// 只删一台设备的数据时（device 不为空），时间段本身不属于这台设备：里面的活动可能来自别的设备。
// 只删证据（不论角色）全部来自这次删除的活动；没有证据关联、证据已过期或还有别的来源的都保留。
func (l *sourceLossRecord) finishUserErase(device string, start, end float64, preview *ErasePreview) (DerivedErasure, error) {
	tx := l.tx
	var found ErasePreview
	ids, err := queryStrings(tx, "SELECT id FROM activity WHERE start_time >= ? AND end_time <= ? ORDER BY seq", start, end)
	if err != nil {
		return DerivedErasure{}, err
	}
	for _, id := range ids {
		if device != allDevices {
			if !l.affected[ActivityRef(id)] {
				continue
			}
			supported, err := existsRow(tx,
				"SELECT 1 FROM link WHERE from_kind = 'activity' AND from_id = ? AND state <> ?", id, string(sourceDeleted))
			if err != nil {
				return DerivedErasure{}, err
			}
			if supported {
				continue
			}
		}
		item, ok, err := previewItem(tx, ActivityRef(id))
		if err != nil {
			return DerivedErasure{}, err
		}
		if ok {
			found.DeletedActivities = append(found.DeletedActivities, item)
		}
		if err := deleteActivityRow(tx, id, l); err != nil {
			return DerivedErasure{}, err
		}
	}
	if err := l.fail("erase.after-activities-in-range"); err != nil {
		return DerivedErasure{}, err
	}
	if err := removeUnsupportedDerivedData(tx, l, &found); err != nil {
		return DerivedErasure{}, err
	}
	if err := l.fail("erase.after-derived"); err != nil {
		return DerivedErasure{}, err
	}
	result := DerivedErasure{
		Links:              l.links,
		DeletedActivities:  len(found.DeletedActivities),
		DeletedMemories:    len(found.DeletedMemories),
		RetainedActivities: len(found.RetainedActivities),
		RetainedMemories:   len(found.RetainedMemories),
		DeletedPeople:      len(found.DeletedPeople),
	}
	if preview != nil {
		preview.DeletedActivities, preview.DeletedMemories = found.DeletedActivities, found.DeletedMemories
		preview.RetainedActivities, preview.RetainedMemories = found.RetainedActivities, found.RetainedMemories
		preview.DeletedPeople = found.DeletedPeople
		return result, nil
	}
	// 被删的派生内容的检索词不留在索引里：有派生数据被删时在同一个事务里重建对应的索引
	// （预览会整个回滚，不必做）。之后 Erase 再压实并截断 WAL。
	var tables []string
	if result.DeletedActivities > 0 {
		tables = append(tables, "activity_fts")
	}
	if result.DeletedMemories > 0 {
		tables = append(tables, "memory_fts")
	}
	if result.DeletedPeople > 0 {
		tables = append(tables, "person_fts")
	}
	if err := rebuildDerivedIndexes(tx, tables...); err != nil {
		return DerivedErasure{}, err
	}
	return result, nil
}

// finishExpiry：过期不删除派生数据：受影响的都保留，只统计数量（不变式 46）。对应 derivedErasure(afterExpiry:)。
func (l *sourceLossRecord) finishExpiry() (DerivedErasure, error) {
	result := DerivedErasure{Links: l.links}
	for source := range l.affected {
		if source.IsActivity() {
			result.RetainedActivities++
		} else {
			result.RetainedMemories++
		}
	}
	return result, nil
}

// MARK: 删除派生数据的行

// deleteActivityRow 删除一条活动：指向它的关联（来自记忆）改成失效状态并记入 loss，它发出的关联、全文索引与行一并删除。
func deleteActivityRow(tx *sql.Tx, id string, loss *sourceLossRecord) error {
	if err := loss.invalidateLinks("activity", "to_id = ?", id); err != nil {
		return err
	}
	if _, err := tx.Exec("DELETE FROM link WHERE from_kind = 'activity' AND from_id = ?", id); err != nil {
		return err
	}
	if _, err := tx.Exec("DELETE FROM activity_fts WHERE rowid = (SELECT seq FROM activity WHERE id = ?)", id); err != nil {
		return err
	}
	_, err := tx.Exec("DELETE FROM activity WHERE id = ?", id)
	return err
}

// deleteMemoryRows 删除一条记忆，连同此前合并进它的行（它们保存的是并入它之前的文字）、各自的历史版本、全文索引与发出的关联。
// 返回以这些记忆为依据的人物档案（它们因此失去了一个来源）。
func deleteMemoryRows(tx *sql.Tx, id string) (map[string]bool, error) {
	type member struct {
		id  string
		seq int64
	}
	family, err := queryRows(tx, func(rows *sql.Rows) (member, error) {
		var m member
		err := rows.Scan(&m.id, &m.seq)
		return m, err
	},
		`WITH RECURSIVE family(id) AS (
		     SELECT ? UNION SELECT m.id FROM memory m JOIN family f ON m.merged_into = f.id
		 )
		 SELECT m.id, m.seq FROM memory m JOIN family f ON f.id = m.id`, id)
	if err != nil || len(family) == 0 {
		return nil, err
	}
	ids := make([]string, len(family))
	for i, m := range family {
		ids[i] = m.id
		if _, err := tx.Exec("DELETE FROM link WHERE from_kind = 'memory' AND from_id = ?", m.id); err != nil {
			return nil, err
		}
		if _, err := tx.Exec("DELETE FROM memory_fts WHERE rowid = ?", m.seq); err != nil {
			return nil, err
		}
	}
	// 以这些记忆为依据的人物档案：等级并进下限、来源标成已删除（与人物的关联随行级联删除）。
	people, err := invalidatePersonMemorySources(tx, ids)
	if err != nil {
		return nil, err
	}
	// 一条语句删掉整组：merged_into 的外键在语句结束时检查。历史版本随行级联删除。
	if _, err := tx.Exec("DELETE FROM memory WHERE id IN ("+placeholders(len(ids))+")", anySlice(ids)...); err != nil {
		return nil, err
	}
	return people, nil
}

// MARK: 用户主动删除之后的清理

// removeUnsupportedDerivedData 清理依赖被删信息的派生内容：一条活动或记忆至少有一条关键证据、
// 且全部关键证据都已被用户删除（source_deleted）时，把它也删除。删除活动会让引用它的记忆再失去一条证据，所以迭代到不再有变化。
//
// 只检查这次删除波及到的派生数据：此前因为别的原因（例如单独删除了一条活动）已经没有有效证据的记忆，不在这里被顺带删除。
// 还有任何一条没被用户删除的关键证据的保留；没有任何关键证据的（用户手写的、只有来源日期的旧数据）不动。
// 被删除与被保留的条目记入 preview。
func removeUnsupportedDerivedData(tx *sql.Tx, loss *sourceLossRecord, preview *ErasePreview) error {
	deleted := map[DerivedRef]bool{}
	// 以被删掉的记忆为依据的人物档案：与失去证据的档案一起检查。
	candidates := map[string]bool{}
	remaining := func() []DerivedRef {
		var out []DerivedRef
		for source := range loss.affected {
			if !deleted[source] {
				out = append(out, source)
			}
		}
		// 活动在前：它被删除之后，引用它的记忆才会进入待检查的范围。
		sort.Slice(out, func(i, j int) bool {
			if out[i].kind != out[j].kind {
				return out[i].kind == "activity"
			}
			return out[i].id < out[j].id
		})
		return out
	}
	for changed := true; changed; {
		changed = false
		for _, source := range remaining() {
			var total, gone int
			if err := tx.QueryRow(
				`SELECT COUNT(*) AS total, COALESCE(SUM(state = 'source_deleted'), 0) AS gone
				 FROM link WHERE from_kind = ? AND from_id = ? AND role = 'key'`, source.kind, source.id,
			).Scan(&total, &gone); err != nil {
				return err
			}
			if total == 0 || total != gone {
				continue
			}
			item, ok, err := previewItem(tx, source)
			if err != nil {
				return err
			}
			if source.IsActivity() {
				if ok {
					preview.DeletedActivities = append(preview.DeletedActivities, item)
				}
				if err := deleteActivityRow(tx, source.id, loss); err != nil {
					return err
				}
			} else {
				if ok {
					preview.DeletedMemories = append(preview.DeletedMemories, item)
				}
				people, err := deleteMemoryRows(tx, source.id)
				if err != nil {
					return err
				}
				for id := range people {
					candidates[id] = true
				}
			}
			deleted[source] = true
			changed = true
		}
	}
	for _, source := range remaining() {
		item, ok, err := previewItem(tx, source)
		if err != nil {
			return err
		}
		if !ok {
			continue
		}
		if source.IsActivity() {
			preview.RetainedActivities = append(preview.RetainedActivities, item)
		} else {
			preview.RetainedMemories = append(preview.RetainedMemories, item)
		}
	}
	// 记忆删完之后再看人物：只来自被删内容、名下也不再有记忆的档案一并删除。
	for id := range loss.affectedPeople {
		candidates[id] = true
	}
	removed, err := removeUnsupportedPeople(tx, candidates)
	preview.DeletedPeople = removed
	return err
}

func previewItem(q querier, source DerivedRef) (ErasePreviewItem, bool, error) {
	column := "text"
	if source.IsActivity() {
		column = "title"
	}
	var text string
	err := q.QueryRow("SELECT "+column+" FROM "+source.kind+" WHERE id = ?", source.id).Scan(&text)
	if errors.Is(err, sql.ErrNoRows) {
		return ErasePreviewItem{}, false, nil
	}
	return ErasePreviewItem{ID: source.id, Text: text}, err == nil, err
}

// MARK: 删除后的清理

// rebuildDerivedIndexes 重建派生数据的全文索引（activity_fts、memory_fts、person_fts 里给出的那些）：清空后按现有的行重新写入。
//
// 这几张是无内容（contentless）的 FTS5 表，FTS5 自带的 'rebuild' 命令对它们不可用（实测报错），
// 所以重建就是 'delete-all' 加按主数据重新索引。不用 'optimize'：逐条删除并每次只压实时，被删的词可能残留在索引段里。
func rebuildDerivedIndexes(tx *sql.Tx, tables ...string) error {
	for _, table := range tables {
		if _, err := tx.Exec("INSERT INTO " + table + " (" + table + ") VALUES ('delete-all')"); err != nil {
			return err
		}
		var err error
		switch table {
		case "activity_fts":
			err = reindex(tx, "activity_fts", "SELECT seq, title, summary FROM activity WHERE seq > ? ORDER BY seq LIMIT ?")
		case "memory_fts":
			err = reindex(tx, "memory_fts", "SELECT seq, text, section FROM memory WHERE seq > ? ORDER BY seq LIMIT ?")
		case "person_fts":
			err = reindexPeople(tx)
		default:
			err = errors.New("store: not a derived full-text index: " + table)
		}
		if err != nil {
			return err
		}
	}
	return nil
}

// scrubDerivedContent：删除活动、记忆、笔记或人物之后——重建受影响的全文索引并截断 WAL，让被删的内容不再留在文件里。
// 对应 scrubDerivedContent。与 Swift 相同，WAL 这一次截断不了（有读者占着）不算失败：下一次成功的检查点会清掉它；
// 时间段删除（Erase）才要求必须清干净（不变式 47）。
func (s *Store) scrubDerivedContent(ctx context.Context, tables ...string) error {
	if len(tables) > 0 {
		if err := s.write(ctx, func(tx *sql.Tx) error { return rebuildDerivedIndexes(tx, tables...) }); err != nil {
			return err
		}
	}
	conn, err := s.writeDB.Conn(ctx)
	if err != nil {
		return err
	}
	defer conn.Close()
	// 只试一次，不等读者：关掉这个连接的忙等，试完恢复。
	if _, err := conn.ExecContext(ctx, "PRAGMA busy_timeout = 0"); err != nil {
		return err
	}
	defer func() {
		_, _ = conn.ExecContext(context.WithoutCancel(ctx), "PRAGMA busy_timeout = "+strconv.FormatInt(s.busyTimeout.Milliseconds(), 10))
	}()
	var busy, logFrames, checkpointed int
	if err := conn.QueryRowContext(ctx, "PRAGMA wal_checkpoint(TRUNCATE)").Scan(&busy, &logFrames, &checkpointed); err != nil && !isBusy(err) {
		return err
	}
	return nil
}

// DerivedRecordIDs 返回主数据库里现有的全部记忆与活动的标识（不论状态，不含内容）。
// 派生的检索索引据此找出已被删除的记录。只有用户本人的清理流程使用。
func (s *Store) DerivedRecordIDs(ctx context.Context, principal domain.Principal) (memories, activities map[string]bool, err error) {
	if err := requireOwner(principal, "derived_record_ids"); err != nil {
		return nil, nil, err
	}
	memories, activities = map[string]bool{}, map[string]bool{}
	err = s.read(ctx, func(tx *sql.Tx) error {
		ids, err := queryStrings(tx, "SELECT id FROM memory")
		if err != nil {
			return err
		}
		for _, id := range ids {
			memories[id] = true
		}
		ids, err = queryStrings(tx, "SELECT id FROM activity")
		if err != nil {
			return err
		}
		for _, id := range ids {
			activities[id] = true
		}
		return nil
	})
	if err != nil {
		return nil, nil, err
	}
	return memories, activities, nil
}

// MARK: 统计

// DerivedStatistics 返回派生数据的数量统计。只有数量，不含任何内容。
func (s *Store) DerivedStatistics(ctx context.Context) (DerivedStatistics, error) {
	stats := DerivedStatistics{ActiveMemoriesByCategory: map[string]int{}}
	err := s.read(ctx, func(tx *sql.Tx) error {
		counts := []struct {
			into  *int
			query string
		}{
			{&stats.Activities, "SELECT COUNT(*) FROM activity"},
			{&stats.Memories, "SELECT COUNT(*) FROM memory"},
			{&stats.Notes, "SELECT COUNT(*) FROM note"},
			{&stats.UnclassifiedActivities, "SELECT COUNT(*) FROM activity WHERE privacy_level IS NULL"},
			{&stats.UnclassifiedMemories, "SELECT COUNT(*) FROM memory WHERE status = 'active' AND privacy_level IS NULL"},
			{&stats.People, "SELECT COUNT(*) FROM person WHERE status = 'active'"},
			{&stats.PersonLinks, "SELECT COUNT(*) FROM person_memory WHERE state = 'linked'"},
		}
		for _, c := range counts {
			if err := tx.QueryRow(c.query).Scan(c.into); err != nil {
				return err
			}
		}
		type group struct {
			key string
			n   int
		}
		scanGroup := func(rows *sql.Rows) (group, error) {
			var g group
			err := rows.Scan(&g.key, &g.n)
			return g, err
		}
		categories, err := queryRows(tx, scanGroup, "SELECT category, COUNT(*) AS n FROM memory WHERE status = 'active' GROUP BY category")
		if err != nil {
			return err
		}
		for _, g := range categories {
			stats.ActiveMemoriesByCategory[g.key] = g.n
		}
		states, err := queryRows(tx, scanGroup, "SELECT state, COUNT(*) AS n FROM link GROUP BY state")
		if err != nil {
			return err
		}
		for _, g := range states {
			stats.Links += g.n
			switch LinkState(g.key) {
			case LinkValid:
				stats.ValidLinks = g.n
			case LinkSourceDeleted:
				stats.SourceDeletedLinks = g.n
			case LinkSourceExpired:
				stats.SourceExpiredLinks = g.n
			}
		}
		return nil
	})
	return stats, err
}
