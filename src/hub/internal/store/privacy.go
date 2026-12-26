package store

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"strings"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/textrules"
)

// 感知数据一侧的隐私等级（对应 AmaiDatabase+Lifecycle.swift 的"隐私等级"一节）。
// 派生数据的等级继承与传播不在这里：每个事务的末尾经 derived.propagatePrivacy 交给派生数据的逻辑（见 hooks.go）。

// ContextField 是窗口元数据里带等级的字段。
type ContextField string

const (
	// ContextApp："用了这个应用"。
	ContextApp ContextField = "app"
	// ContextTitle：窗口标题。
	ContextTitle ContextField = "title"
)

// PrivacyWriteOptions 是设置等级时的两个开关。零值即默认行为（与 Swift 的默认参数相同）。
type PrivacyWriteOptions struct {
	// OverrideUserChoice：非用户的写入默认跳过用户设定过的字段（不变式 10）；为 true 时不跳过。依据是 user 时本来就不跳过。
	OverrideUserChoice bool
	// SkipPropagation：不随即重新计算派生数据的等级。成批重新分类时用，结束后由调用方统一重算一次。
	SkipPropagation bool
}

// modelClassificationGuard：模型给出的等级（依据 auto:llm:…）只能是首次分类或升级（2026-11-27 确认，不变式 9）。
// 已经有等级、且不低于新等级的字段保持原样——这包括用户设定的、本地 L4 检测给出的，以及模型自己先前给出的更高等级。
// 降级只能由用户操作。模型的等级必须是 L0–L3，也不能把等级清空。返回附加在 UPDATE 后面的条件。
func modelClassificationGuard(level *domain.PrivacyLevel, basis domain.PrivacyBasis, column string) (string, error) {
	if !basis.IsModel() {
		return "", nil
	}
	if level == nil || !level.IsSemantic() {
		return "", domain.InvalidWrite("a model classification must be L0–L3")
	}
	return fmt.Sprintf("AND (%s IS NULL OR %s < %d)", column, column, int(*level)), nil
}

func validPrivacyWrite(level *domain.PrivacyLevel, basis domain.PrivacyBasis) error {
	if _, ok := domain.ParsePrivacyBasis(basis.StorageValue()); !ok {
		return domain.InvalidWrite("unknown privacy basis")
	}
	if level != nil && !level.Valid() {
		return domain.InvalidWrite("privacy level out of range")
	}
	return nil
}

func nullableLevel(level *domain.PrivacyLevel) any {
	if level == nil {
		return nil
	}
	return int(*level)
}

// SetBlockPrivacy 设置内容块的隐私等级。level 为 nil 表示"判断不了"（保持不可外发）。返回改动的块数。
// 用户设定的等级不会被之后的自动分类覆盖：非用户的写入默认跳过用户设定过的块。
// 注意：内容块按上下文去重，这里改的是"这个上下文里这个位置的这段文字"的所有出现。
// 改的是块自己的等级；同一信息的其他表示随之重算（block_levels.go）。用户的设定作用于同一信息的全部表示，改动的块数包括它们。
func (s *Store) SetBlockPrivacy(
	ctx context.Context, ids []int64, level *domain.PrivacyLevel, basis domain.PrivacyBasis, opts PrivacyWriteOptions,
) (int, error) {
	if len(ids) == 0 {
		return 0, nil
	}
	if err := validPrivacyWrite(level, basis); err != nil {
		return 0, err
	}
	guard, err := modelClassificationGuard(level, basis, "own_level")
	if err != nil {
		return 0, err
	}
	keepUser := ""
	if !opts.OverrideUserChoice && !basis.IsUser() {
		keepUser = "AND (privacy_basis IS NULL OR privacy_basis != 'user')"
	}
	changed := 0
	err = s.write(ctx, func(tx *sql.Tx) error {
		changed = 0
		ids := ids
		if basis.IsUser() {
			var err error
			if ids, err = groupMembers(tx, ids); err != nil {
				return err
			}
		}
		var touched []int64
		for _, id := range ids {
			res, err := tx.Exec(
				"UPDATE block SET own_level = ?, own_basis = ? WHERE id = ? "+keepUser+" "+guard,
				nullableLevel(level), basis.StorageValue(), id,
			)
			if err != nil {
				return err
			}
			if n, _ := res.RowsAffected(); n > 0 {
				changed += int(n)
				touched = append(touched, id)
			}
		}
		// 生效等级随即重算，包括与它们对应的块（ADR-0024：同一信息取最高等级）。
		changes, err := refreshBlockLevels(tx, touched)
		if err != nil {
			return err
		}
		if err := s.fail("privacy.before-propagate"); err != nil {
			return err
		}
		// 同一个事务里把变化传播给由这些内容块派生的活动与记忆：不留"证据已调高、派生数据还是旧等级"的窗口。
		if !opts.SkipPropagation {
			return s.derived.propagatePrivacy(tx, changes)
		}
		return nil
	})
	if err != nil {
		return 0, err
	}
	return changed, nil
}

// SetContextPrivacy 设置一条感知数据所在上下文的字段等级（"用了这个应用"、窗口标题）。返回是否改动。
func (s *Store) SetContextPrivacy(
	ctx context.Context, observationID string, field ContextField, level *domain.PrivacyLevel, basis domain.PrivacyBasis,
	opts PrivacyWriteOptions,
) (bool, error) {
	if field != ContextApp && field != ContextTitle {
		return false, domain.InvalidWrite("unknown context field")
	}
	if err := validPrivacyWrite(level, basis); err != nil {
		return false, err
	}
	column := string(field)
	guard, err := modelClassificationGuard(level, basis, column+"_level")
	if err != nil {
		return false, err
	}
	keepUser := ""
	if !opts.OverrideUserChoice && !basis.IsUser() {
		keepUser = "AND (" + column + "_basis IS NULL OR " + column + "_basis != 'user')"
	}
	observationID = canonicalID(observationID)
	changed := false
	err = s.write(ctx, func(tx *sql.Tx) error {
		res, err := tx.Exec(
			"UPDATE context SET "+column+"_level = ?, "+column+"_basis = ? "+
				"WHERE id = (SELECT context_id FROM observation WHERE id = ?) "+keepUser+" "+guard,
			nullableLevel(level), basis.StorageValue(), observationID,
		)
		if err != nil {
			return err
		}
		n, _ := res.RowsAffected()
		changed = n > 0
		if changed && !opts.SkipPropagation {
			return s.derived.propagatePrivacy(tx, []privacyChange{{kind: changedObservationContext, id: observationID}})
		}
		return nil
	})
	if err != nil {
		return false, err
	}
	return changed, nil
}

// SetObservationPrivacy 把一条感知数据的全部内容（各内容块、应用、标题）设为同一个等级。供用户整条调整时使用。
// 一个事务：不会留下"内容块已隐藏、应用与标题仍可见"的半成品。
func (s *Store) SetObservationPrivacy(
	ctx context.Context, id string, level *domain.PrivacyLevel, basis domain.PrivacyBasis, opts PrivacyWriteOptions,
) error {
	if err := validPrivacyWrite(level, basis); err != nil {
		return err
	}
	id = canonicalID(id)
	return s.write(ctx, func(tx *sql.Tx) error {
		blockIDs, err := queryInt64s(tx,
			`SELECT DISTINCT cb.block_id FROM observation o
			 JOIN content_block cb ON cb.content_id IN (o.text_content_id, o.ax_content_id) WHERE o.id = ?`, id)
		if err != nil {
			return err
		}
		if basis.IsUser() {
			if blockIDs, err = groupMembers(tx, blockIDs); err != nil {
				return err
			}
		}
		for _, blockID := range blockIDs {
			if _, err := tx.Exec("UPDATE block SET own_level = ?, own_basis = ? WHERE id = ?", nullableLevel(level), basis.StorageValue(), blockID); err != nil {
				return err
			}
		}
		// 同一窗口里、不在这条感知数据中的对应的块也可能变。
		changes, err := refreshBlockLevels(tx, blockIDs)
		if err != nil {
			return err
		}
		if err := s.fail("privacy.observation-after-blocks"); err != nil {
			return err
		}
		if _, err := tx.Exec(
			`UPDATE context SET app_level = ?, app_basis = ?,
			     title_level = CASE WHEN window_title IS NULL THEN title_level ELSE ? END,
			     title_basis = CASE WHEN window_title IS NULL THEN title_basis ELSE ? END
			 WHERE id = (SELECT context_id FROM observation WHERE id = ?)`,
			nullableLevel(level), basis.StorageValue(), nullableLevel(level), basis.StorageValue(), id,
		); err != nil {
			return err
		}
		if !opts.SkipPropagation {
			return s.derived.propagatePrivacy(tx, append(changes, privacyChange{kind: changedObservation, id: id}))
		}
		return nil
	})
}

// MARK: 本地 L4 检测的重检（不变式 11）

// blockForCloudCheck 是待重新做本地 L4 检测的内容块：**全部等级的原文**，所以不导出。
type blockForCloudCheck struct {
	id       int64
	text     string
	bundleID sql.NullString
}

// recheckScope 决定哪些内容要重新做本地 L4 检测：由 current 之外的版本检测的，以及没检测过的。
//
// 对文字的判定与当前相同、只是应用名单短一些的较早版本（textrules.EarlierRulesWithSameText）例外：由它们检测过的内容，只有所在的
// 应用是后来才加入名单的才重新检测。否则每次只增加几个应用的升级都要重算整个库；较早版本的 Node 继续上报时，每次启动还要再算一遍。
type recheckScope struct {
	current string
	earlier []earlierScope
}

// earlierScope 是一个较早的版本，与它的名单里缺的、并且在库里出现过的应用（bundle_id 的原样写法）。
type earlierScope struct {
	version string
	missing []any
}

func currentRecheckScope(q querier) (recheckScope, error) {
	scope := recheckScope{current: textrules.L4RulesVersion}
	earlier := textrules.EarlierRulesWithSameText()
	if len(earlier) == 0 {
		return scope, nil
	}
	rows, err := q.Query("SELECT DISTINCT bundle_id FROM context WHERE bundle_id IS NOT NULL")
	if err != nil {
		return scope, err
	}
	defer rows.Close()
	var apps []string
	for rows.Next() {
		var app string
		if err := rows.Scan(&app); err != nil {
			return scope, err
		}
		apps = append(apps, app)
	}
	if err := rows.Err(); err != nil {
		return scope, err
	}
	for _, rules := range earlier {
		e := earlierScope{version: rules.Version()}
		for _, app := range apps {
			if rules.Misses(app) {
				e.missing = append(e.missing, app)
			}
		}
		scope.earlier = append(scope.earlier, e)
	}
	return scope, nil
}

// condition 是"要重新检测"的 SQL 条件与参数；check 与 app 是检测版本与应用标识两列的名字。
func (r recheckScope) condition(check, app string) (string, []any) {
	versions := []any{r.current}
	var added strings.Builder
	var addedArgs []any
	for _, e := range r.earlier {
		versions = append(versions, e.version)
		if len(e.missing) > 0 {
			fmt.Fprintf(&added, " OR (%s = ? AND %s IN (%s))", check, app, placeholders(len(e.missing)))
			addedArgs = append(append(addedArgs, e.version), e.missing...)
		}
	}
	return fmt.Sprintf("(%s NOT IN (%s)%s)", check, placeholders(len(versions)), added.String()), append(versions, addedArgs...)
}

// blocksNeedingCloudCheck 返回 scope 里的内容块，按 id 递增分页。
func blocksNeedingCloudCheck(q querier, scope recheckScope, after int64, limit int) ([]blockForCloudCheck, error) {
	condition, args := scope.condition("b.cloud_check", "x.bundle_id")
	rows, err := q.Query(
		`SELECT b.id, b.text, x.bundle_id FROM block b JOIN context x ON x.id = b.context_id
		 WHERE b.id > ? AND `+condition+` ORDER BY b.id LIMIT ?`, append(append([]any{after}, args...), limit)...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []blockForCloudCheck
	for rows.Next() {
		var b blockForCloudCheck
		if err := rows.Scan(&b.id, &b.text, &b.bundleID); err != nil {
			return nil, err
		}
		out = append(out, b)
	}
	return out, rows.Err()
}

type contextForCloudCheck struct {
	id       int64
	bundleID sql.NullString
	title    sql.NullString
}

// contextsNeedingCloudCheck 返回 scope 里的窗口标题。同样是全部等级的原文，不导出。
func contextsNeedingCloudCheck(q querier, scope recheckScope, after int64, limit int) ([]contextForCloudCheck, error) {
	condition, args := scope.condition("cloud_check", "bundle_id")
	rows, err := q.Query("SELECT id, bundle_id, window_title FROM context WHERE id > ? AND "+condition+" ORDER BY id LIMIT ?",
		append(append([]any{after}, args...), limit)...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []contextForCloudCheck
	for rows.Next() {
		var c contextForCloudCheck
		if err := rows.Scan(&c.id, &c.bundleID, &c.title); err != nil {
			return nil, err
		}
		out = append(out, c)
	}
	return out, rows.Err()
}

// BlocksNeedingCloudCheckCount 返回还没有经过 version 这一版规则检测的内容块数。
func (s *Store) BlocksNeedingCloudCheckCount(ctx context.Context, version string) (int, error) {
	var n int
	err := s.read(ctx, func(tx *sql.Tx) error {
		return tx.QueryRow("SELECT COUNT(*) FROM block WHERE cloud_check != ?", version).Scan(&n)
	})
	return n, err
}

// ApplyCloudCheck 写回一批内容块的本地 L4 检测结果。返回等级发生变化的块数。
//   - 检出的（flagged）：设为 L4，除非用户手动设过等级（用户的选择不被覆盖）。
//   - 没检出的（cleared）：只有当它现在的 L4 是本地检测给的（包括"没检测过"）时才放开为未分类；模型与用户给的等级不动。
//
// 等级变化在同一个事务里传播到派生数据。
func (s *Store) ApplyCloudCheck(ctx context.Context, flagged, cleared []int64, version string) (int, error) {
	if len(flagged) == 0 && len(cleared) == 0 {
		return 0, nil
	}
	changed := 0
	err := s.write(ctx, func(tx *sql.Tx) error {
		var err error
		changed, err = s.applyCloudCheck(tx, flagged, cleared, version)
		return err
	})
	if err != nil {
		return 0, err
	}
	return changed, nil
}

func (s *Store) applyCloudCheck(tx *sql.Tx, flagged, cleared []int64, version string) (int, error) {
	l4 := int(domain.CloudProhibited)
	basis := domain.BasisCloudCheck(version).StorageValue()
	var touched []int64
	for _, id := range flagged {
		res, err := tx.Exec(
			`UPDATE block SET own_level = ?, own_basis = ?
			 WHERE id = ? AND (own_basis IS NULL OR own_basis != 'user') AND (own_level IS NULL OR own_level != ?)`,
			l4, basis, id, l4)
		if err != nil {
			return 0, err
		}
		if n, _ := res.RowsAffected(); n > 0 {
			touched = append(touched, id)
		}
		if _, err := tx.Exec("UPDATE block SET cloud_check = ? WHERE id = ?", version, id); err != nil {
			return 0, err
		}
	}
	if err := s.fail("cloud-check.after-flagged"); err != nil {
		return 0, err
	}
	for _, id := range cleared {
		res, err := tx.Exec(
			"UPDATE block SET own_level = NULL, own_basis = NULL WHERE id = ? AND own_level = ? AND own_basis LIKE 'auto:l4-%'",
			id, l4)
		if err != nil {
			return 0, err
		}
		if n, _ := res.RowsAffected(); n > 0 {
			touched = append(touched, id)
		}
		if _, err := tx.Exec("UPDATE block SET cloud_check = ? WHERE id = ?", version, id); err != nil {
			return 0, err
		}
	}
	if err := s.settleBlockLevels(tx, touched); err != nil {
		return 0, err
	}
	return len(touched), nil
}

// ApplyContextCloudCheck 写回一个窗口标题的本地 L4 检测结果，规则同 ApplyCloudCheck。
func (s *Store) ApplyContextCloudCheck(ctx context.Context, contextID int64, titleFlagged bool, version string) error {
	return s.write(ctx, func(tx *sql.Tx) error {
		return applyContextCloudCheck(tx, contextID, titleFlagged, version)
	})
}

func applyContextCloudCheck(tx *sql.Tx, contextID int64, titleFlagged bool, version string) error {
	l4 := int(domain.CloudProhibited)
	var err error
	if titleFlagged {
		_, err = tx.Exec(
			`UPDATE context SET title_level = ?, title_basis = ?
			 WHERE id = ? AND window_title IS NOT NULL AND (title_basis IS NULL OR title_basis != 'user')`,
			l4, domain.BasisCloudCheck(version).StorageValue(), contextID)
	} else {
		_, err = tx.Exec(
			"UPDATE context SET title_level = NULL, title_basis = NULL WHERE id = ? AND title_level = ? AND title_basis LIKE 'auto:l4-%'",
			contextID, l4)
	}
	if err != nil {
		return err
	}
	_, err = tx.Exec("UPDATE context SET cloud_check = ? WHERE id = ?", version, contextID)
	return err
}

// RecheckCloudProhibition 在本地 L4 检测的规则升级后，把由其他版本检测的、以及没检测过的内容用当前规则
// （textrules.L4RulesVersion）重新检测一遍；只增加了应用的升级只看那些应用里的内容（recheckScope）。
// 只改写本地检测给出的结论：用户手动设定的等级与模型给出的 L0–L3 分类不动。
// 返回处理的条数。分批进行，每批一个事务，可随 ctx 取消。启动时调用一次：规则收紧后，旧内容不应继续按旧结论对模型可见。
//
// 对应 AmaiBridge/ObservationBridge.swift 的 recheckCloudProhibition。检测在存储层里做：待检测的是全部等级的原文，不出这个包。
func (s *Store) RecheckCloudProhibition(ctx context.Context, batchSize int) (int, error) {
	if batchSize <= 0 {
		batchSize = 500
	}
	const version = textrules.L4RulesVersion
	var scope recheckScope
	if err := s.read(ctx, func(tx *sql.Tx) (err error) {
		scope, err = currentRecheckScope(tx)
		return err
	}); err != nil {
		return 0, err
	}
	processed := 0
	var last int64
	for {
		if err := ctx.Err(); err != nil {
			return processed, err
		}
		n := 0
		err := s.write(ctx, func(tx *sql.Tx) error {
			contexts, err := contextsNeedingCloudCheck(tx, scope, last, batchSize)
			if err != nil {
				return err
			}
			for _, c := range contexts {
				flagged := c.title.Valid && textrules.IsCloudProhibited(c.title.String, c.bundleID.String, s.l4Apps)
				if err := applyContextCloudCheck(tx, c.id, flagged, version); err != nil {
					return err
				}
				last = c.id
			}
			n = len(contexts)
			return nil
		})
		if err != nil {
			return processed, err
		}
		if n == 0 {
			break
		}
		processed += n
	}
	last = 0
	for {
		if err := ctx.Err(); err != nil {
			return processed, err
		}
		n := 0
		err := s.write(ctx, func(tx *sql.Tx) error {
			blocks, err := blocksNeedingCloudCheck(tx, scope, last, batchSize)
			if err != nil {
				return err
			}
			var flagged, cleared []int64
			for _, b := range blocks {
				if textrules.IsCloudProhibited(b.text, b.bundleID.String, s.l4Apps) {
					flagged = append(flagged, b.id)
				} else {
					cleared = append(cleared, b.id)
				}
				last = b.id
			}
			n = len(blocks)
			if n == 0 {
				return nil
			}
			_, err = s.applyCloudCheck(tx, flagged, cleared, version)
			return err
		})
		if err != nil {
			return processed, err
		}
		if n == 0 {
			return processed, nil
		}
		processed += n
	}
}

var errNoRows = sql.ErrNoRows

func isNoRows(err error) bool { return errors.Is(err, errNoRows) }
