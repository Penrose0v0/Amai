package store

import (
	"context"
	"database/sql"
	"errors"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 来源关联：方向、终点存在性、coverage 可升 key 不可降、三态（不变式 25、40）。对应 AmaiDatabase+Links.swift。

// AddLinks 给一条活动或记忆补充来源关联。任何写入者都可以（包括给受用户修改保护的记忆补充来源的 Agent）。
// 不校验写入者能否读到终点：引用一个它读不到的证据只会让这条派生数据的等级升高（例如变成 L4），不会泄露内容。
//
// 写入时校验方向与终点：方向不允许时返回 domain.ErrInvalidWrite，终点不存在时返回 domain.ErrLinkTargetMissing
// 并指出是哪一个——Agent 因此无法引用已被删除的内容。一批关联在一个事务里，有一条不合法就都不写。
// 同一对起点与终点只有一行：重复写入不产生新行，coverage 可以升为 key，反过来不会降。
// 返回新增或升级的关联数；起点的等级是继承的时，随之重新计算并继续传播。
func (s *Store) AddLinks(ctx context.Context, source DerivedRef, links []LinkWrite, author domain.WriteAuthor, now time.Time) (int, error) {
	if err := validateAuthor(author); err != nil {
		return 0, err
	}
	if len(links) == 0 {
		return 0, nil
	}
	changed := 0
	err := s.write(ctx, func(tx *sql.Tx) error {
		source, err := writableSource(tx, source)
		if err != nil {
			return err
		}
		changed, err = insertLinks(tx, links, source, author, toUnix(now))
		if err != nil {
			return err
		}
		if err := s.fail("links.after-insert"); err != nil {
			return err
		}
		if changed > 0 {
			return refreshPrivacy(tx, source)
		}
		return nil
	})
	if err != nil {
		return 0, err
	}
	return changed, nil
}

// writableSource：关联的起点必须存在；被合并掉的记忆不能再作为起点（说明里给出去向）。
func writableSource(tx *sql.Tx, source DerivedRef) (DerivedRef, error) {
	if source.IsActivity() {
		id, ok := canonicalActivityID(source.id)
		if ok {
			var err error
			ok, err = existsRow(tx, "SELECT 1 FROM activity WHERE id = ?", id)
			if err != nil {
				return DerivedRef{}, err
			}
		}
		if !ok {
			return DerivedRef{}, domain.NotFound("activity", source.id)
		}
		return ActivityRef(id), nil
	}
	if !source.IsMemory() {
		return DerivedRef{}, domain.InvalidWrite("link source is neither a memory nor an activity")
	}
	if _, err := writableMemory(tx, source.id); err != nil {
		return DerivedRef{}, err
	}
	return source, nil
}

// insertLinks 写入一批关联。调用方保证起点存在。返回新增、升级或恢复有效的关联数。
func insertLinks(tx *sql.Tx, links []LinkWrite, source DerivedRef, author domain.WriteAuthor, now float64) (int, error) {
	changed := 0
	for _, link := range links {
		role := link.Role
		if role == "" {
			role = LinkKey
		}
		if _, ok := parseLinkRole(string(role)); !ok {
			return 0, domain.InvalidWrite("unknown link role")
		}
		target, err := existingTarget(tx, link.Target, source)
		if err != nil {
			return 0, err
		}
		const match = "from_kind = ? AND from_id = ? AND to_kind = ? AND to_id = ?"
		key := []any{source.kind, source.id, target.kind, target.StorageID()}
		var oldRole, oldState string
		err = tx.QueryRow("SELECT role, state FROM link WHERE "+match, key...).Scan(&oldRole, &oldState)
		switch {
		case errors.Is(err, sql.ErrNoRows):
			if _, err := tx.Exec(
				`INSERT INTO link (from_kind, from_id, to_kind, to_id, role, state, created_by, created_at)
				 VALUES (?, ?, ?, ?, ?, 'valid', ?, ?)`,
				append(key, string(role), author.StorageValue(), now)...,
			); err != nil {
				return 0, err
			}
		case err != nil:
			return 0, err
		default:
			upgrade := role == LinkKey && oldRole != string(LinkKey)
			// 终点存在而关联标着失效：只会出现在一条活动被删除后又以同一个标识写回来时。
			revive := oldState != string(LinkValid)
			if !upgrade && !revive {
				continue
			}
			if _, err := tx.Exec(
				"UPDATE link SET state = 'valid', role = CASE WHEN ? THEN 'key' ELSE role END WHERE "+match,
				append([]any{upgrade}, key...)...,
			); err != nil {
				return 0, err
			}
		}
		changed++
	}
	return changed, nil
}

// existingTarget 校验方向与终点是否存在；返回规范化后的终点。
func existingTarget(tx *sql.Tx, target EvidenceTarget, source DerivedRef) (EvidenceTarget, error) {
	switch target.kind {
	case "activity":
		if source.IsActivity() {
			return target, domain.InvalidWrite(
				"an activity cannot cite another activity; allowed links are memory → activity, memory → observation / block, activity → observation / block")
		}
		id, ok := canonicalActivityID(target.id)
		if ok {
			var err error
			ok, err = existsRow(tx, "SELECT 1 FROM activity WHERE id = ?", id)
			if err != nil {
				return target, err
			}
		}
		if !ok {
			return target, domain.LinkTargetMissing(target.kind, target.id)
		}
		return ActivityTarget(id), nil
	case "observation":
		ok, err := existsRow(tx, "SELECT 1 FROM observation WHERE id = ?", target.id)
		if err != nil {
			return target, err
		}
		if !ok {
			return target, domain.LinkTargetMissing(target.kind, target.id)
		}
		return target, nil
	case "block":
		ok, err := existsRow(tx, "SELECT 1 FROM block WHERE id = ?", target.block)
		if err != nil {
			return target, err
		}
		if !ok {
			return target, domain.LinkTargetMissing(target.kind, target.StorageID())
		}
		return target, nil
	default:
		return target, domain.InvalidWrite("unknown link target kind")
	}
}

// MARK: 查询

type linkRow struct {
	fromKind, fromID string
	toKind, toID     string
	role, state      string
	createdBy        string
	createdAt        float64
	// level、topics、category：反向查询时起点的等级、类别与分区（活动没有分区）。
	level    sql.NullInt64
	topics   sql.NullInt64
	parts    sql.NullString
	category sql.NullString
}

func (r linkRow) evidenceLink() (EvidenceLink, bool) {
	target, ok := ParseEvidenceTarget(r.toKind, r.toID)
	if !ok {
		return EvidenceLink{}, false
	}
	role, ok := parseLinkRole(r.role)
	if !ok {
		return EvidenceLink{}, false
	}
	state, ok := parseLinkState(r.state)
	if !ok {
		return EvidenceLink{}, false
	}
	return EvidenceLink{Target: target, Role: role, State: state, CreatedBy: r.createdBy, CreatedAt: fromUnix(r.createdAt)}, true
}

// Evidence 返回一条记忆或活动的证据。
//
// 按访问主体过滤：这个主体看不到的活动、感知数据、内容块不返回（感知数据的判定与 Observation 相同：
// 至少有一个可见的内容块或字段）。对 Amai 自己的引擎（本机或云端）来说，看不到的只有 L4；
// 对下游 Agent 来说，还包括没有授权的范围、超过上限的、未分类的。
//
// 终点已被删除或过期的关联、以及没有返回的条数（HiddenCount）只给用户本人与 Amai 自己的引擎，不给下游 Agent（不变式 25）。
//
// 起点不存在、或这个主体看不到它时返回 nil（不变式 22）；没有授权（下游 Agent 在起点所在的范围、云端引擎的引擎授权）时
// 返回 domain.ErrAccessDenied。传入被合并掉的记忆时，返回保留的那条的证据。
func (s *Store) Evidence(ctx context.Context, principal domain.Principal, source DerivedRef) (*EvidenceList, error) {
	var list *EvidenceList
	err := s.read(ctx, func(tx *sql.Tx) error {
		source, ok, err := visibleSource(tx, source, principal)
		if err != nil || !ok {
			return err
		}
		rows, err := queryRows(tx, func(rows *sql.Rows) (linkRow, error) {
			var r linkRow
			err := rows.Scan(&r.toKind, &r.toID, &r.role, &r.state, &r.createdBy, &r.createdAt)
			return r, err
		},
			`SELECT to_kind, to_id, role, state, created_by, created_at FROM link
			 WHERE from_kind = ? AND from_id = ?
			 ORDER BY role = 'key' DESC, created_at, to_kind, to_id`, source.kind, source.id)
		if err != nil {
			return err
		}
		visible, all, err := visibleTargets(tx, source, principal)
		if err != nil {
			return err
		}
		links := []EvidenceLink{}
		for _, row := range rows {
			link, ok := row.evidenceLink()
			if !ok {
				continue
			}
			// 失效的关联没有可以核对等级的终点，不交给下游 Agent。
			allowed := !principal.IsDownstream()
			if link.State == LinkValid {
				allowed = all || visible[link.Target]
			}
			if allowed {
				links = append(links, link)
			}
		}
		list = &EvidenceList{Links: links}
		if !principal.IsDownstream() {
			hidden := len(rows) - len(links)
			list.HiddenCount = &hidden
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	return list, nil
}

// References 是反向查询：某条感知数据、内容块或活动被哪些活动与记忆引用。
//
// 只返回这个主体看得到的活动与记忆：引擎看得到 L4 之外的全部；下游 Agent 的活动按活动记录的授权、
// 记忆按各自分区的授权，且只有已分类的。查询一条感知数据时，指向它的某个内容块的关联也算。
// 失效的关联不返回给下游 Agent。
// 下游 Agent 在活动记录与所有记忆分区都没有授权、或云端引擎没有引擎授权时，返回 domain.ErrAccessDenied。
func (s *Store) References(ctx context.Context, principal domain.Principal, target EvidenceTarget) ([]DerivedReference, error) {
	var out []DerivedReference
	err := s.read(ctx, func(tx *sql.Tx) error {
		toActivity := target.kind == "activity"
		if toActivity {
			target = ActivityTarget(canonicalOrRaw(target.id))
		}
		// 活动只会被记忆引用。
		var activityVisibility visibility
		hasActivityAccess := false
		if !toActivity {
			var err error
			activityVisibility, hasActivityAccess, err = visibilityIfGranted(tx, principal, domain.ScopeActivity)
			if err != nil {
				return err
			}
		}
		memoryVisibility, err := memoryVisibilities(tx, principal, memoryCategories, false)
		if err != nil {
			return err
		}
		if !hasActivityAccess && len(memoryVisibility) == 0 {
			// 一个能看的范围都没有：明确拒绝，而不是返回空结果。再判定一次，让错误里的范围与这类主体缺的授权一致
			// （下游 Agent 缺的是这个范围的授权，云端引擎缺的是引擎授权）。
			scope := domain.ScopeActivity
			if toActivity {
				scope = domain.ScopeMemory(memoryCategories[0])
			}
			if _, err := visibilityFor(tx, principal, scope); err != nil {
				return err
			}
			return domain.AccessDenied(principal, scope.StorageValue())
		}
		condition := "(l.to_kind = ? AND l.to_id = ?)"
		args := []any{target.kind, target.StorageID()}
		if target.kind == "observation" {
			condition += ` OR (l.to_kind = 'block' AND l.to_id IN (
			    SELECT CAST(cb.block_id AS TEXT) FROM observation o
			    JOIN content_block cb ON cb.content_id IN (o.text_content_id, o.ax_content_id)
			    WHERE o.id = ?))`
			args = append(args, target.id)
		}
		rows, err := queryRows(tx, func(rows *sql.Rows) (linkRow, error) {
			var r linkRow
			err := rows.Scan(&r.fromKind, &r.fromID, &r.toKind, &r.toID, &r.role, &r.state, &r.level, &r.topics, &r.parts, &r.category)
			return r, err
		},
			`SELECT l.from_kind, l.from_id, l.to_kind, l.to_id, l.role, l.state, a.privacy_level AS level, a.topics AS topics, a.topic_parts AS parts, NULL AS category
			 FROM link l JOIN activity a ON a.id = l.from_id WHERE l.from_kind = 'activity' AND (`+condition+`)
			 UNION ALL
			 SELECT l.from_kind, l.from_id, l.to_kind, l.to_id, l.role, l.state, m.privacy_level, NULL, NULL, m.category
			 FROM link l JOIN memory m ON m.id = l.from_id WHERE l.from_kind = 'memory' AND (`+condition+`)
			 ORDER BY 1, 2, 3, 4`, append(append([]any{}, args...), args...)...)
		if err != nil {
			return err
		}
		for _, row := range rows {
			link, ok := row.evidenceLink()
			if !ok {
				continue
			}
			if link.State != LinkValid && principal.IsDownstream() {
				continue
			}
			if row.category.Valid {
				vis, granted := memoryVisibility[row.category.String]
				if !granted || !vis.allows(row.level, sql.NullInt64{}) {
					continue
				}
				out = append(out, DerivedReference{Source: MemoryRef(row.fromID), Target: link.Target, Role: link.Role, State: link.State})
				continue
			}
			if whole, some := activityVisibility.allowsActivity(row.level, row.topics, row.parts); !hasActivityAccess || (!whole && some == nil) {
				continue
			}
			out = append(out, DerivedReference{Source: ActivityRef(row.fromID), Target: link.Target, Role: link.Role, State: link.State})
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	return out, nil
}

// MARK: 可见范围

// memoryVisibilities：一个主体在若干记忆分区里各能看到什么。下游 Agent 没有授权的分区不在结果里；
// 一个都没有、且 orFail 为真时返回 domain.ErrAccessDenied（下游 Agent 报第一个分区，云端引擎报引擎授权）。
func memoryVisibilities(q querier, principal domain.Principal, categories []string, orFail bool) (map[string]visibility, error) {
	result := make(map[string]visibility, len(categories))
	for _, category := range categories {
		vis, ok, err := visibilityIfGranted(q, principal, domain.ScopeMemory(category))
		if err != nil {
			return nil, err
		}
		if ok {
			result[category] = vis
		}
	}
	if len(result) == 0 && orFail && len(categories) > 0 {
		// 再判定一次：返回的就是这类主体在访问规则里应得的那个拒绝。
		scope := domain.ScopeMemory(categories[0])
		if _, err := visibilityFor(q, principal, scope); err != nil {
			return nil, err
		}
		return nil, domain.AccessDenied(principal, scope.StorageValue())
	}
	return result, nil
}

// visibleSource：起点对这个主体是否可见；可见时返回规范化后的起点（被合并掉的记忆换成保留的那条）。
func visibleSource(q querier, source DerivedRef, principal domain.Principal) (DerivedRef, bool, error) {
	if source.IsActivity() {
		vis, err := visibilityFor(q, principal, domain.ScopeActivity)
		if err != nil {
			return DerivedRef{}, false, err
		}
		id, ok := canonicalActivityID(source.id)
		if !ok {
			return DerivedRef{}, false, nil
		}
		var level, topics sql.NullInt64
		var parts sql.NullString
		err = q.QueryRow("SELECT privacy_level, topics, topic_parts FROM activity WHERE id = ?", id).Scan(&level, &topics, &parts)
		if errors.Is(err, sql.ErrNoRows) {
			return DerivedRef{}, false, nil
		}
		if err != nil {
			return DerivedRef{}, false, err
		}
		if whole, some := vis.allowsActivity(level, topics, parts); !whole && some == nil {
			return DerivedRef{}, false, nil
		}
		return ActivityRef(id), true, nil
	}
	row, ok, err := memoryRowResolving(q, source.id)
	if err != nil || !ok {
		return DerivedRef{}, false, err
	}
	vis, err := visibilityFor(q, principal, domain.ScopeMemory(row.category))
	if err != nil {
		return DerivedRef{}, false, err
	}
	if !vis.allows(row.level, sql.NullInt64{}) {
		return DerivedRef{}, false, nil
	}
	return MemoryRef(row.id), true, nil
}

// visibleTargets：一个起点的有效关联里，这个主体看得到的终点。用户本人 all 为 true（全部可见）。
func visibleTargets(q querier, source DerivedRef, principal domain.Principal) (visible map[EvidenceTarget]bool, all bool, err error) {
	if principal.IsOwner() {
		return nil, true, nil
	}
	visible = map[EvidenceTarget]bool{}
	from := []any{source.kind, source.id}
	if vis, ok, err := visibilityIfGranted(q, principal, domain.ScopeActivity); err != nil {
		return nil, false, err
	} else if ok {
		levelSQL, levelArgs := vis.activityCondition("a.")
		ids, err := queryStringsQ(q,
			`SELECT l.to_id FROM link l JOIN activity a ON a.id = l.to_id
			 WHERE l.from_kind = ? AND l.from_id = ? AND l.to_kind = 'activity' AND l.state = 'valid' AND `+levelSQL,
			append(append([]any{}, from...), levelArgs...)...)
		if err != nil {
			return nil, false, err
		}
		for _, id := range ids {
			visible[ActivityTarget(id)] = true
		}
	}
	if vis, ok, err := visibilityIfGranted(q, principal, domain.ScopeObservation); err != nil {
		return nil, false, err
	} else if ok {
		blockSQL, blockArgs := vis.condition("b.privacy_level", "b.topics")
		appSQL, appArgs := vis.condition("x.app_level", "x.app_topics")
		titleSQL, titleArgs := vis.condition("x.title_level", "x.title_topics")
		blockIDs, err := queryRows(q, func(rows *sql.Rows) (int64, error) {
			var id int64
			err := rows.Scan(&id)
			return id, err
		},
			`SELECT b.id FROM link l JOIN block b ON b.id = CAST(l.to_id AS INTEGER)
			 WHERE l.from_kind = ? AND l.from_id = ? AND l.to_kind = 'block' AND l.state = 'valid' AND `+blockSQL,
			append(append([]any{}, from...), blockArgs...)...)
		if err != nil {
			return nil, false, err
		}
		for _, id := range blockIDs {
			visible[BlockTarget(id)] = true
		}
		// 与感知数据的读取同一条规则：至少有一个可见的内容块，或"用了哪个应用"可见，或标题可见。
		args := append([]any{}, from...)
		args = append(args, blockArgs...)
		args = append(args, appArgs...)
		args = append(args, titleArgs...)
		observationIDs, err := queryStringsQ(q,
			`SELECT o.id FROM link l JOIN observation o ON o.id = l.to_id JOIN context x ON x.id = o.context_id
			 WHERE l.from_kind = ? AND l.from_id = ? AND l.to_kind = 'observation' AND l.state = 'valid'
			   AND (EXISTS (SELECT 1 FROM content_block cb JOIN block b ON b.id = cb.block_id
			                WHERE cb.content_id IN (o.text_content_id, o.ax_content_id) AND `+blockSQL+`)
			        OR `+appSQL+` OR (x.window_title IS NOT NULL AND `+titleSQL+`))`, args...)
		if err != nil {
			return nil, false, err
		}
		for _, id := range observationIDs {
			visible[ObservationTarget(id)] = true
		}
	}
	return visible, false, nil
}
