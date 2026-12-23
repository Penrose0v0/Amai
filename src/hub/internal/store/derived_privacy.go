package store

import (
	"context"
	"database/sql"
	"errors"
	"sort"
	"strconv"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 派生数据的隐私等级：继承、下限、只升不降、传播（不变式 12–17）。对应 AmaiDatabase+DerivedPrivacy.swift。

// levelMix 是若干内容的等级合在一起的结果：已有等级的内容里最高的那个。对应 LevelMix。
//
// **未分类的内容不参与**：感知内容刚入库时都没有 L0–L3 的等级，引用它不应让派生数据也变成未分类并一直粘住。
// 派生数据的等级来自写入它的模型给出的分类（存为下限），再与它的关键证据里已有的等级取高——
// 所以证据之后被调高（包括被本地检测或用户标成 L4）时，派生数据跟着变高；证据没有等级时，以模型给的为准。
// 什么依据都没有（模型没给、证据也都没有等级）才是未分类。
type levelMix struct {
	highest sql.NullInt64
}

func mixOfFloor(floor PrivacyFloor) levelMix { return levelMix{highest: levelArg(floor.Level)} }

// add 并入一段内容的等级；NULL（未分类）不改变结果。
func (m *levelMix) add(level sql.NullInt64) {
	if !level.Valid {
		return
	}
	if !m.highest.Valid || level.Int64 > m.highest.Int64 {
		m.highest = level
	}
}

func (m *levelMix) addMix(other levelMix) { m.add(other.highest) }

// isEmpty：什么都没有并入：没有模型给的等级，也没有任何带等级的有效关键证据。
func (m levelMix) isEmpty() bool { return !m.highest.Valid }

// levelRank 是一个已保存的等级的高低；未分类排在最低——任何明确的等级都可以替换它。
func levelRank(level sql.NullInt64) float64 {
	if !level.Valid {
		return -1
	}
	return float64(level.Int64)
}

// MARK: 用户设定等级

// SetActivityPrivacy 是用户手动设定一条活动的等级（L0–L4）。之后不再随来源变化；引用它的记忆随之重新计算。
// 这是唯一能把等级调低、或直接设成 L4 的入口：模型的写入只能声明 L0–L3，而且只升不降。
//
// 用户的设定取代此前记下的下限（模型过去声明的等级、已失效证据的等级，不变式 17）：否则用户调低之后，
// 下一次 Agent 改写哪怕声明的等级不高于用户设的，也会被旧的下限顶回调低之前的等级。
func (s *Store) SetActivityPrivacy(ctx context.Context, id string, level domain.PrivacyLevel) error {
	if !level.Valid() {
		return domain.InvalidWrite("privacy level out of range")
	}
	id = canonicalOrRaw(id)
	return s.write(ctx, func(tx *sql.Tx) error {
		res, err := tx.Exec(
			`UPDATE activity SET privacy_level = ?, privacy_basis = 'user', privacy_floor = NULL, privacy_floor_unclassified = 0
			 WHERE id = ?`, int(level), id)
		if err != nil {
			return err
		}
		if n, _ := res.RowsAffected(); n == 0 {
			return domain.NotFound("activity", id)
		}
		if err := s.fail("activity-privacy.before-propagate"); err != nil {
			return err
		}
		_, err = propagatePrivacy(tx, []privacyChange{{kind: changedActivity, id: id}})
		return err
	})
}

// SetMemoryPrivacy 是用户手动设定一条记忆的等级（L0–L4）。之后不再随来源变化；此前记下的下限同样被取代。
func (s *Store) SetMemoryPrivacy(ctx context.Context, id string, level domain.PrivacyLevel) error {
	if !level.Valid() {
		return domain.InvalidWrite("privacy level out of range")
	}
	return s.write(ctx, func(tx *sql.Tx) error {
		res, err := tx.Exec(
			`UPDATE memory SET privacy_level = ?, privacy_basis = 'user', privacy_floor = NULL, privacy_floor_unclassified = 0
			 WHERE id = ?`, int(level), id)
		if err != nil {
			return err
		}
		if n, _ := res.RowsAffected(); n == 0 {
			return domain.NotFound("memory", id)
		}
		return nil
	})
}

// SetNotePrivacy 是用户手动设定一条笔记的等级。
func (s *Store) SetNotePrivacy(ctx context.Context, id string, level domain.PrivacyLevel) error {
	if !level.Valid() {
		return domain.InvalidWrite("privacy level out of range")
	}
	return s.write(ctx, func(tx *sql.Tx) error {
		res, err := tx.Exec("UPDATE note SET privacy_level = ?, privacy_basis = 'user' WHERE id = ?", int(level), id)
		if err != nil {
			return err
		}
		if n, _ := res.RowsAffected(); n == 0 {
			return domain.NotFound("note", id)
		}
		return nil
	})
}

// MARK: 传播

// RecalculateInheritedPrivacy 把所有"继承"得到的等级重新算一遍（先全部活动，再全部记忆）。
// 用于成批改动感知数据的等级之后（PrivacyWriteOptions.SkipPropagation）：逐块传播要为每个内容块各查一次，
// 这里只按派生数据的条数计。返回等级发生变化的条数。
func (s *Store) RecalculateInheritedPrivacy(ctx context.Context) (int, error) {
	changed := 0
	err := s.write(ctx, func(tx *sql.Tx) error {
		changed = 0
		for _, kind := range []string{"activity", "memory"} {
			ids, err := queryStrings(tx, "SELECT id FROM "+kind+" WHERE privacy_basis = 'inherited' ORDER BY seq")
			if err != nil {
				return err
			}
			for _, id := range ids {
				did, err := recalculatePrivacy(tx, DerivedRef{kind: kind, id: id})
				if err != nil {
					return err
				}
				if did {
					changed++
				}
			}
		}
		return nil
	})
	if err != nil {
		return 0, err
	}
	if changed > 0 {
		s.log.Info("privacy recalculated for derived rows", "count", changed)
	}
	return changed, nil
}

// propagatePrivacy：来源的等级变化之后，沿来源关联反向找到所有受影响的、等级为"继承"的派生数据并重新计算，
// 先活动、再记忆，逐层传播。用户设定的与规则给定的等级不动。返回等级发生变化的派生数据条数。
// 在调用方的写事务里执行（不变式 12）。对应 propagatePrivacy(from:in:)。
func propagatePrivacy(tx *sql.Tx, changes []privacyChange) (int, error) {
	activities := map[string]bool{}
	memories := map[string]bool{}
	collect := func(sources []DerivedRef) {
		for _, source := range sources {
			if source.IsActivity() {
				activities[source.id] = true
			} else {
				memories[source.id] = true
			}
		}
	}
	// 一个内容块的等级既影响直接引用它的派生数据，也影响引用了"含有它的感知数据"的派生数据。
	collectBlock := func(id int64) error {
		direct, err := keySources(tx, "block", "l.to_id = ?", strconv.FormatInt(id, 10))
		if err != nil {
			return err
		}
		collect(direct)
		containing, err := keySources(tx, "observation",
			`l.to_id IN (SELECT o.id FROM content_block cb JOIN observation o ON o.text_content_id = cb.content_id
			             WHERE cb.block_id = ?
			             UNION
			             SELECT o.id FROM content_block cb JOIN observation o ON o.ax_content_id = cb.content_id
			             WHERE cb.block_id = ?)`, id, id)
		if err != nil {
			return err
		}
		collect(containing)
		return nil
	}
	collectContext := func(observationID string) error {
		sources, err := keySources(tx, "observation",
			"l.to_id IN (SELECT id FROM observation WHERE context_id = (SELECT context_id FROM observation WHERE id = ?))", observationID)
		if err != nil {
			return err
		}
		collect(sources)
		return nil
	}
	for _, change := range changes {
		switch change.kind {
		case changedBlock:
			if err := collectBlock(change.blockID); err != nil {
				return 0, err
			}
		case changedObservationContext:
			if err := collectContext(change.id); err != nil {
				return 0, err
			}
		case changedObservation:
			if err := collectContext(change.id); err != nil {
				return 0, err
			}
			blockIDs, err := queryInt64s(tx,
				`SELECT cb.block_id FROM observation o
				 JOIN content_block cb ON cb.content_id IN (o.text_content_id, o.ax_content_id)
				 WHERE o.id = ?`, change.id)
			if err != nil {
				return 0, err
			}
			for _, id := range blockIDs {
				if err := collectBlock(id); err != nil {
					return 0, err
				}
			}
		case changedActivity:
			sources, err := keySources(tx, "activity", "l.to_id = ?", canonicalOrRaw(change.id))
			if err != nil {
				return 0, err
			}
			collect(sources)
		}
	}
	changed := 0
	// 先活动：活动的等级变了，引用它的记忆才需要重新计算。
	for _, id := range sortedKeys(activities) {
		if err := gatherEvidenceTopics(tx, ActivityRef(id)); err != nil {
			return 0, err
		}
		did, err := recalculatePrivacy(tx, ActivityRef(id))
		if err != nil {
			return 0, err
		}
		if !did {
			continue
		}
		changed++
		sources, err := keySources(tx, "activity", "l.to_id = ?", id)
		if err != nil {
			return 0, err
		}
		collect(sources)
	}
	for _, id := range sortedKeys(memories) {
		did, err := recalculatePrivacy(tx, MemoryRef(id))
		if err != nil {
			return 0, err
		}
		if did {
			changed++
		}
	}
	return changed, nil
}

func sortedKeys(set map[string]bool) []string {
	keys := make([]string, 0, len(set))
	for k := range set {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	return keys
}

func scanDerivedRef(rows *sql.Rows) (DerivedRef, error) {
	var ref DerivedRef
	err := rows.Scan(&ref.kind, &ref.id)
	if ref.kind != "activity" {
		// 与 Swift 相同：不是活动的一律按记忆。
		ref.kind = "memory"
	}
	return ref, err
}

// keySources 返回以有效的关键证据引用了某类终点的派生数据。condition 是代码里写死的条件。
func keySources(q querier, kind, condition string, args ...any) ([]DerivedRef, error) {
	return queryRows(q, scanDerivedRef,
		`SELECT DISTINCT l.from_kind, l.from_id FROM link l
		 WHERE l.to_kind = ? AND l.role = 'key' AND l.state = 'valid' AND `+condition,
		append([]any{kind}, args...)...)
}

// MARK: 计算

// recalculatePrivacy 重新计算一条派生数据的等级：下限（写入方给的等级）与有效关键证据里已有等级的最高者（不变式 13）；
// 两者都没有时是未分类。没有等级的证据不参与。只对"继承"的行生效。返回等级是否变了。
func recalculatePrivacy(tx *sql.Tx, ref DerivedRef) (bool, error) {
	row, ok, err := privacyRowOf(tx, ref)
	if err != nil || !ok || !row.basis.Valid || row.basis.String != string(domain.BasisInherited) {
		return false, err
	}
	mix := row.floor
	evidence, err := evidenceMix(tx, ref)
	if err != nil {
		return false, err
	}
	mix.addMix(evidence)
	// 等级已作废、还没有重新分类：下限只是重新分类之后的底线，不作为等级交付。L4 照旧有效——
	// 未分类的内容引擎可以处理，L4 的不行。
	if row.stale && mix.highest.Int64 != int64(domain.CloudProhibited) {
		mix.highest = sql.NullInt64{}
	}
	if sameNullInt(mix.highest, row.level) {
		return false, nil
	}
	_, err = tx.Exec("UPDATE "+ref.kind+" SET privacy_level = ? WHERE id = ?", mix.highest, ref.id)
	return err == nil, err
}

// refreshPrivacy 在证据或内容改变之后重新计算（整条引用的范围随之重新判断）；等级变了的是活动时，继续传播到引用它的记忆。
func refreshPrivacy(tx *sql.Tx, ref DerivedRef) error {
	if err := reviewEvidenceScope(tx, ref, false); err != nil {
		return err
	}
	changed, err := recalculatePrivacy(tx, ref)
	if err != nil || !changed {
		return err
	}
	if ref.IsActivity() {
		_, err = propagatePrivacy(tx, []privacyChange{{kind: changedActivity, id: ref.id}})
	}
	return err
}

type linkEnd struct {
	kind string
	id   string
}

// keyEvidence 是一条有效的关键证据。located：整条引用的范围可以缩小（evidence_scope.go）。
type keyEvidence struct {
	linkEnd
	located bool
}

func scanLinkEnd(rows *sql.Rows) (linkEnd, error) {
	var e linkEnd
	err := rows.Scan(&e.kind, &e.id)
	return e, err
}

// evidenceMix：一条派生数据全部有效关键证据里已有等级的最高者。
func evidenceMix(tx *sql.Tx, ref DerivedRef) (levelMix, error) {
	var mix levelMix
	targets, err := queryRows(tx, func(rows *sql.Rows) (keyEvidence, error) {
		var e keyEvidence
		err := rows.Scan(&e.kind, &e.id, &e.located)
		return e, err
	}, "SELECT to_kind, to_id, located FROM link WHERE from_kind = ? AND from_id = ? AND role = 'key' AND state = 'valid'", ref.kind, ref.id)
	if err != nil {
		return mix, err
	}
	var terms scopeTerms
	for _, target := range targets {
		// 标为有效的关联找不到终点（不应出现）：与没有等级的证据一样，不参与。
		found, ok, err := linkMix(tx, ref, target.kind, target.id, target.located, &terms)
		if err != nil {
			return mix, err
		}
		if ok {
			mix.addMix(found)
		}
	}
	return mix, nil
}

// targetMix 是一个证据的等级。内容块取它自己的；感知数据取它的内容块与上下文字段（应用、窗口标题）里已有等级的最高者——
// 其中任何一处被标成 L4，整条感知数据就是 L4；活动取它自己的。没有等级的部分不参与；终点不存在时 ok 为 false。
func targetMix(q querier, kind, id string) (mix levelMix, ok bool, err error) {
	switch kind {
	case "activity":
		var level sql.NullInt64
		err = q.QueryRow("SELECT privacy_level FROM activity WHERE id = ?", id).Scan(&level)
		if errors.Is(err, sql.ErrNoRows) {
			return mix, false, nil
		}
		mix.add(level)
		return mix, err == nil, err
	case "block":
		blockID, valid := parseSwiftInt64(id)
		if !valid {
			return mix, false, nil
		}
		var level sql.NullInt64
		err = q.QueryRow("SELECT privacy_level FROM block WHERE id = ?", blockID).Scan(&level)
		if errors.Is(err, sql.ErrNoRows) {
			return mix, false, nil
		}
		mix.add(level)
		return mix, err == nil, err
	case "observation":
		var textContent, axContent, appLevel, titleLevel sql.NullInt64
		var appName, bundleID, title sql.NullString
		err = q.QueryRow(
			`SELECT o.text_content_id, o.ax_content_id, x.app_name, x.bundle_id, x.window_title, x.app_level, x.title_level
			 FROM observation o JOIN context x ON x.id = o.context_id WHERE o.id = ?`, id,
		).Scan(&textContent, &axContent, &appName, &bundleID, &title, &appLevel, &titleLevel)
		if errors.Is(err, sql.ErrNoRows) {
			return mix, false, nil
		}
		if err != nil {
			return mix, false, err
		}
		// "用了哪个应用"与窗口标题也是内容；没有这个字段时不参与。
		if appName.Valid || bundleID.Valid {
			mix.add(appLevel)
		}
		if title.Valid {
			mix.add(titleLevel)
		}
		// 文字识别与辅助功能两份内容都算：整条引用的感知数据，等级取其中全部内容块的最高者。
		for _, contentID := range []sql.NullInt64{textContent, axContent} {
			if !contentID.Valid {
				continue
			}
			var highest sql.NullInt64
			if err := q.QueryRow(
				`SELECT MAX(b.privacy_level) FROM content_block cb JOIN block b ON b.id = cb.block_id WHERE cb.content_id = ?`,
				contentID.Int64,
			).Scan(&highest); err != nil {
				return mix, false, err
			}
			mix.add(highest)
		}
		return mix, true, nil
	default:
		return mix, false, nil
	}
}

// MARK: 写入时的等级

type privacyRow struct {
	level sql.NullInt64
	basis sql.NullString
	floor levelMix
	// stale：等级已作废，等待重新分类（privacy_floor_unclassified）。见 level_migration.go。
	stale bool
}

func privacyRowOf(q querier, ref DerivedRef) (privacyRow, bool, error) {
	var row privacyRow
	err := q.QueryRow("SELECT privacy_level, privacy_basis, privacy_floor, privacy_floor_unclassified FROM "+ref.kind+" WHERE id = ?", ref.id).
		Scan(&row.level, &row.basis, &row.floor.highest, &row.stale)
	if errors.Is(err, sql.ErrNoRows) {
		return row, false, nil
	}
	return row, err == nil, err
}

func storeFloor(tx *sql.Tx, floor levelMix, ref DerivedRef) error {
	_, err := tx.Exec("UPDATE "+ref.kind+" SET privacy_floor = ? WHERE id = ?", floor.highest, ref.id)
	return err
}

// validateDerivedPrivacy：谁可以用哪种方式给出等级（不变式 14）。
//   - Agent（模型）只能用 InheritedPrivacy 声明它的分类：这样存储层才能保证它的改写只升不降、不低于关键证据。
//   - 声明的等级只能是 L0–L3。L4 回答的是"能不能发给云端模型"，只来自本地检测与用户手动设定，不由写入方声明。
//   - user 这个依据只有用户本人能用。
func validateDerivedPrivacy(privacy DerivedPrivacy, author domain.WriteAuthor) error {
	if privacy.fixed == nil {
		return validateDeclaredFloor(privacy.floor)
	}
	verdict := *privacy.fixed
	if classifyAuthor(author) == authorIsAgent {
		return domain.InvalidWrite("an agent cannot fix a privacy level; pass the model's classification as an inherited floor")
	}
	if err := validPrivacyWrite(verdict.Level, verdict.Basis); err != nil {
		return err
	}
	if verdict.Basis == domain.BasisInherited {
		return domain.InvalidWrite("an inherited privacy level is computed by the store; pass an inherited floor")
	}
	if verdict.Basis.IsUser() && !author.IsUser() {
		return domain.InvalidWrite("only the user can set a privacy level with basis 'user'")
	}
	if verdict.Level != nil && *verdict.Level == domain.CloudProhibited && !author.IsUser() && !verdict.Basis.IsCloudCheck() {
		return domain.InvalidWrite("L4 comes only from the local cloud-prohibition check or from the user")
	}
	return nil
}

// validateDeclaredFloor：写入方声明的等级（模型的 L0–L3 分类）。
func validateDeclaredFloor(floor PrivacyFloor) error {
	if floor.Level != nil && !floor.Level.IsSemantic() {
		return domain.InvalidWrite("a declared privacy level must be L0–L3; L4 comes only from the local cloud-prohibition check or from the user")
	}
	return nil
}

// applyInitialPrivacy：新建的行：写入给定的等级，或把写入方声明的等级记为下限、再与已经写入的关键证据取高。来源关联要先写好。
func applyInitialPrivacy(tx *sql.Tx, privacy DerivedPrivacy, ref DerivedRef) error {
	if privacy.fixed != nil {
		_, err := tx.Exec("UPDATE "+ref.kind+" SET privacy_level = ?, privacy_basis = ? WHERE id = ?",
			levelArg(privacy.fixed.Level), privacy.fixed.Basis.StorageValue(), ref.id)
		return err
	}
	if _, err := tx.Exec(
		`UPDATE `+ref.kind+` SET privacy_level = NULL, privacy_basis = 'inherited',
		     privacy_floor = ?, privacy_floor_unclassified = 0 WHERE id = ?`,
		levelArg(privacy.floor.Level), ref.id,
	); err != nil {
		return err
	}
	if err := reviewEvidenceScope(tx, ref, true); err != nil {
		return err
	}
	_, err := recalculatePrivacy(tx, ref)
	return err
}

// applyRewritePrivacy：非用户的写入改写了一条已有的派生数据之后调用（来源关联要先写好）。等级只升不降，调低只能由用户来做（不变式 15）：
//   - 继承的行：这次声明的等级并入下限（取高），再重新计算；
//   - 明确给定等级的行（用户设定的、规则给的初值）：这次声明的等级或关键证据高于现有等级时抬高并转为继承——
//     原来的等级是给旧内容定的，不能替模型判为更敏感的新内容担保；不高于时保持不动。
//     没有等级的行排在最低，任何明确的等级都可以替换它；
//   - 调用方给的是规则初值（FixedPrivacy）时：只替换规则给的初值，不动用户设定的与继承得到的，也不冲掉本地检测给的 L4。
//
// 返回等级是否变了。
func applyRewritePrivacy(tx *sql.Tx, privacy DerivedPrivacy, ref DerivedRef) (bool, error) {
	if err := reviewEvidenceScope(tx, ref, false); err != nil {
		return false, err
	}
	row, ok, err := privacyRowOf(tx, ref)
	if err != nil || !ok {
		return false, err
	}
	inherited := row.basis.Valid && row.basis.String == string(domain.BasisInherited)
	if privacy.fixed != nil {
		verdict := *privacy.fixed
		// 继承的行仍然由继承决定（这次写入可能带来了新的关键证据）；用户设定的不动。
		if inherited {
			return recalculatePrivacy(tx, ref)
		}
		if row.basis.Valid && row.basis.String == string(domain.BasisUser) {
			return false, nil
		}
		// 本地检测给的 L4 只能由本地检测自己（规则升级后重新检查）或用户撤掉，别的规则给的初值冲不掉它。
		if row.level.Valid && row.level.Int64 == int64(domain.CloudProhibited) && !verdict.Basis.IsCloudCheck() {
			return false, nil
		}
		newLevel := levelArg(verdict.Level)
		if _, err := tx.Exec("UPDATE "+ref.kind+" SET privacy_level = ?, privacy_basis = ? WHERE id = ?",
			newLevel, verdict.Basis.StorageValue(), ref.id); err != nil {
			return false, err
		}
		return !sameNullInt(newLevel, row.level), nil
	}
	newFloor := row.floor
	newFloor.addMix(mixOfFloor(privacy.floor))
	floorChanged := !sameNullInt(newFloor.highest, row.floor.highest)
	if inherited {
		if floorChanged {
			if err := storeFloor(tx, newFloor, ref); err != nil {
				return false, err
			}
		}
		// 这次声明的等级来自现在的全文：作废的等级到此为止，从下限与证据重新算起。
		if row.stale && privacy.floor.Level != nil {
			if _, err := tx.Exec("UPDATE "+ref.kind+" SET privacy_floor_unclassified = 0 WHERE id = ?", ref.id); err != nil {
				return false, err
			}
		}
		changed, err := recalculatePrivacy(tx, ref)
		if err != nil || !changed || !row.level.Valid || row.level.Int64 == int64(domain.CloudProhibited) {
			return changed, err
		}
		// 改写之后范围缩小的证据可能不再包含原来那几行：等级只升不降，原来的等级并进下限。
		after, _, err := privacyRowOf(tx, ref)
		if err != nil || levelRank(after.level) >= levelRank(row.level) {
			return true, err
		}
		newFloor.add(row.level)
		if err := storeFloor(tx, newFloor, ref); err != nil {
			return false, err
		}
		if _, err := recalculatePrivacy(tx, ref); err != nil {
			return false, err
		}
		return false, nil
	}
	mix := newFloor
	evidence, err := evidenceMix(tx, ref)
	if err != nil {
		return false, err
	}
	mix.addMix(evidence)
	if mix.isEmpty() || levelRank(mix.highest) <= levelRank(row.level) {
		if floorChanged {
			if err := storeFloor(tx, newFloor, ref); err != nil {
				return false, err
			}
		}
		return false, nil
	}
	// 旧内容的等级并进下限：之后证据的等级被调低时，这一行也不会低于它原来的等级。
	if row.basis.Valid {
		newFloor.add(row.level)
	}
	if err := storeFloor(tx, newFloor, ref); err != nil {
		return false, err
	}
	if _, err := tx.Exec("UPDATE "+ref.kind+" SET privacy_basis = 'inherited' WHERE id = ?", ref.id); err != nil {
		return false, err
	}
	if _, err := recalculatePrivacy(tx, ref); err != nil {
		return false, err
	}
	return true, nil
}

// foldIntoFloor 把失去的证据的等级并进下限：来源被删除或过期之后，派生数据的等级保持失效前的值，不因来源消失而降低
// （包括 L4：证据没了，由它派生的内容仍然不能发给云端）。失去的证据没有等级时没有可并入的东西（不变式 16）。
func foldIntoFloor(tx *sql.Tx, lost levelMix, ref DerivedRef) error {
	if lost.isEmpty() {
		return nil
	}
	row, ok, err := privacyRowOf(tx, ref)
	if err != nil || !ok {
		return err
	}
	floor := row.floor
	floor.addMix(lost)
	if sameNullInt(floor.highest, row.floor.highest) {
		return nil
	}
	return storeFloor(tx, floor, ref)
}
