package store

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 访问过滤集中在这个文件里：同一条规则的 SQL 版（condition）与内存版（allows）放在一起，并有交叉测试。
// 对应 AmaiDatabase+Access.swift。

type visibilityKind int

const (
	// visibleEverything：用户本人，全部。
	visibleEverything visibilityKind = iota + 1
	// visibleEngine：Amai 自己的引擎（本机或云端），L4 之外的全部，包括尚未做 L0–L3 分类的内容。
	visibleEngine
	// visibleDownstream：下游 Agent，已分类、且等级不超过 ceiling 的内容。
	visibleDownstream
)

// visibility 是一个主体在某个范围内能看到什么。由授权表算出，再变成查询条件。零值什么都看不到。
type visibility struct {
	kind    visibilityKind
	ceiling int64
	// closed：活动与屏幕历史里，各等级的内容涉及了就读不到的类别（topics.go）。按分区授权的范围是零值。
	closed [int(domain.MaxDelegated) + 1]domain.Topics
}

// condition 是加在 WHERE 里的条件；column 是等级列，topics 是类别列（按分区授权的读取用 noTopics）。
func (v visibility) condition(column, topics string) (string, []any) {
	switch v.kind {
	case visibleEverything:
		return "1", nil
	case visibleEngine:
		return fmt.Sprintf("(%s IS NULL OR %s <= %d)", column, column, int(domain.MaxEngineReadable)), nil
	case visibleDownstream:
		return fmt.Sprintf("(%s IS NOT NULL AND %s <= ? AND %s)", column, column, v.topicCondition(column, topics)), []any{v.ceiling}
	default:
		return "0", nil
	}
}

// allows 是同一条规则的内存版本，用于已经取出来的行（上下文字段、内容块）。
func (v visibility) allows(level, topics sql.NullInt64) bool {
	switch v.kind {
	case visibleEverything:
		return true
	case visibleEngine:
		return !level.Valid || level.Int64 <= int64(domain.MaxEngineReadable)
	case visibleDownstream:
		return level.Valid && level.Int64 >= 0 && level.Int64 <= v.ceiling && effectiveTopics(level, topics)&v.closedAt(level) == 0
	default:
		return false
	}
}

// allowsLevel 用于按分区授权的内容（没有类别）。用在受类别限制的范围里时按没有判定处理。
func (v visibility) allowsLevel(level *domain.PrivacyLevel) bool {
	return v.allows(levelArg(level), sql.NullInt64{})
}

func (v visibility) allowsBlock(b ObservationBlock) bool {
	return v.allows(levelArg(b.PrivacyLevel), topicsArg(b.Topics))
}

type querier interface {
	QueryRow(query string, args ...any) *sql.Row
	Query(query string, args ...any) (*sql.Rows, error)
}

type grantRow struct {
	maxLevel           int64
	sensitiveConfirmed bool
	allowsImages       bool
}

// ceiling 在读取时再算一遍：即使授权表里的值被改大了，没有额外授权的下游 Agent 也不会超过 L1，任何情况下都不超过 L2。
func (g grantRow) ceiling() int64 {
	if g.sensitiveConfirmed {
		return min(g.maxLevel, int64(domain.MaxDelegated))
	}
	return min(g.maxLevel, int64(domain.DefaultExternalCeiling))
}

func fetchGrant(q querier, principal domain.Principal, scope domain.AccessScope) (*grantRow, error) {
	var g grantRow
	err := q.QueryRow(
		"SELECT max_level, sensitive_confirmed, allows_images FROM access_grant WHERE principal = ? AND scope = ?",
		principal.Identifier(), scope.StorageValue(),
	).Scan(&g.maxLevel, &g.sensitiveConfirmed, &g.allowsImages)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return &g, nil
}

// visibilityFor 是访问规则（ADR-0015，不变式 19–21）：
//   - 用户本人：全部可读；
//   - Amai 自己的引擎：L4 之外的全部，包括尚未分类的内容。本机的不需要授权记录（内容不离开设备）；
//     云端的必须有用户选择它作为引擎时写下的授权记录；
//   - 下游 Agent（外部 Agent 与内置助手）：必须有对应范围的授权记录；只读得到已分类的内容，
//     上限默认不超过 L1，记录了额外授权时不超过 L2。活动与屏幕历史还要内容涉及的每个类别都已开放（topics.go）。
//
// 没有授权时返回 domain.ErrAccessDenied，而不是一个什么都看不到的结果。没有给出主体（零值）同样被拒绝。
func visibilityFor(q querier, principal domain.Principal, scope domain.AccessScope) (visibility, error) {
	switch principal.Kind() {
	case domain.PrincipalOwner:
		return visibility{kind: visibleEverything}, nil
	case domain.PrincipalOnDevice:
		return visibility{kind: visibleEngine}, nil
	case domain.PrincipalCloudEngine:
		grant, err := fetchGrant(q, principal, domain.ScopeEngine)
		if err != nil {
			return visibility{}, err
		}
		if grant == nil {
			return visibility{}, domain.AccessDenied(principal, domain.ScopeEngine.StorageValue())
		}
		return visibility{kind: visibleEngine}, nil
	case domain.PrincipalExternal, domain.PrincipalAssistant:
		grant, err := fetchGrant(q, principal, scope)
		if err != nil {
			return visibility{}, err
		}
		if grant == nil {
			return visibility{}, domain.AccessDenied(principal, scope.StorageValue())
		}
		vis := visibility{kind: visibleDownstream, ceiling: grant.ceiling()}
		if scope == domain.ScopeActivity || scope == domain.ScopeObservation {
			if vis.closed, err = closedTopics(q, principal); err != nil {
				return visibility{}, err
			}
		}
		return vis, nil
	default:
		return visibility{}, domain.AccessDenied(principal, scope.StorageValue())
	}
}

// visibilityIfGranted 同 visibilityFor，但没有授权时返回 ok = false 而不是错误。
func visibilityIfGranted(q querier, principal domain.Principal, scope domain.AccessScope) (v visibility, ok bool, err error) {
	v, err = visibilityFor(q, principal, scope)
	if errors.Is(err, domain.ErrAccessDenied) {
		return visibility{}, false, nil
	}
	return v, err == nil, err
}

// requireOwner：历史版本、运行记录、删除预览、全量导出只给用户本人（不变式 26）。
func requireOwner(principal domain.Principal, scope string) error {
	if !principal.IsOwner() {
		return domain.AccessDenied(principal, scope)
	}
	return nil
}

// HasAccess 报告这个主体有没有某个范围的授权（不看等级）。
// 下游 API 用它决定要不要为这次请求做按需分类：没有授权的请求反正会被拒绝。
func (s *Store) HasAccess(ctx context.Context, principal domain.Principal, scope domain.AccessScope) (bool, error) {
	var ok bool
	err := s.read(ctx, func(tx *sql.Tx) error {
		var err error
		_, ok, err = visibilityIfGranted(tx, principal, scope)
		return err
	})
	return ok, err
}

// AuthorizeCloudEngine 记录用户选择一个云端模型作为 Amai 的记忆生成引擎：之后它可以处理 L4 之外的全部内容。
// allowsImages：是否允许把图像发给它，默认应当关闭。
func (s *Store) AuthorizeCloudEngine(ctx context.Context, name string, allowsImages bool, now time.Time) error {
	return s.write(ctx, func(tx *sql.Tx) error {
		return writeGrant(tx, domain.CloudEngine(name), domain.ScopeEngine, domain.MaxEngineReadable, false, allowsImages, now)
	})
}

// RevokeCloudEngine 撤销云端引擎的授权。
func (s *Store) RevokeCloudEngine(ctx context.Context, name string) error {
	return s.RemoveGrant(ctx, domain.CloudEngine(name), domain.ScopeEngine)
}

// IsCloudEngineAuthorized 报告用户是否已授权这个云端模型作为 Amai 的引擎处理数据。
func (s *Store) IsCloudEngineAuthorized(ctx context.Context, name string) (bool, error) {
	var ok bool
	err := s.read(ctx, func(tx *sql.Tx) error {
		grant, err := fetchGrant(tx, domain.CloudEngine(name), domain.ScopeEngine)
		ok = grant != nil
		return err
	})
	return ok, err
}

// GrantOptions 是下游授权的两项额外授权，默认都关闭。
type GrantOptions struct {
	// SensitiveConfirmed：授予 L2 时必须为 true（"L2 的外发需要额外授权"）。
	SensitiveConfirmed bool
	// AllowsImages：图像外发。
	AllowsImages bool
}

// SetGrant 给一个**下游 Agent**（外部 Agent 或内置助手）设置某个范围的授权（不变式 27）。
// 用户本人与本机引擎不需要授权；云端引擎用 AuthorizeCloudEngine。
func (s *Store) SetGrant(
	ctx context.Context, principal domain.Principal, scope domain.AccessScope, maxLevel domain.PrivacyLevel, opts GrantOptions, now time.Time,
) error {
	if !principal.IsDownstream() {
		return domain.InvalidGrant("grants are for downstream agents; " + principal.Identifier() + " does not take one")
	}
	if scope == domain.ScopeEngine {
		return domain.InvalidGrant("the engine scope is reserved for Amai's own cloud engine")
	}
	if scope.StorageValue() == "" {
		return domain.InvalidGrant("unknown scope")
	}
	if !maxLevel.Valid() || maxLevel > domain.MaxDelegated {
		return domain.InvalidGrant(fmt.Sprintf("level %d is never open to downstream agents", int(maxLevel)))
	}
	if maxLevel > domain.DefaultExternalCeiling && !opts.SensitiveConfirmed {
		return domain.InvalidGrant(fmt.Sprintf("granting level %d to a downstream agent needs explicit confirmation", int(maxLevel)))
	}
	return s.write(ctx, func(tx *sql.Tx) error {
		return writeGrant(tx, principal, scope, maxLevel, opts.SensitiveConfirmed, opts.AllowsImages, now)
	})
}

func writeGrant(
	tx *sql.Tx, principal domain.Principal, scope domain.AccessScope, maxLevel domain.PrivacyLevel,
	sensitiveConfirmed, allowsImages bool, now time.Time,
) error {
	_, err := tx.Exec(
		`INSERT INTO access_grant (principal, scope, max_level, sensitive_confirmed, allows_images, updated_at)
		 VALUES (?, ?, ?, ?, ?, ?)
		 ON CONFLICT(principal, scope) DO UPDATE SET
		     max_level = excluded.max_level, sensitive_confirmed = excluded.sensitive_confirmed,
		     allows_images = excluded.allows_images, updated_at = excluded.updated_at`,
		principal.Identifier(), scope.StorageValue(), int(maxLevel), sensitiveConfirmed, allowsImages, toUnix(now),
	)
	return err
}

// RemoveGrant 撤销一条授权。
func (s *Store) RemoveGrant(ctx context.Context, principal domain.Principal, scope domain.AccessScope) error {
	return s.write(ctx, func(tx *sql.Tx) error {
		_, err := tx.Exec("DELETE FROM access_grant WHERE principal = ? AND scope = ?", principal.Identifier(), scope.StorageValue())
		return err
	})
}

// Grants 返回授权表的全部行，按主体与范围。只有标识、等级与布尔值。
func (s *Store) Grants(ctx context.Context) ([]AccessGrant, error) {
	var out []AccessGrant
	err := s.read(ctx, func(tx *sql.Tx) error {
		rows, err := tx.Query("SELECT principal, scope, max_level, sensitive_confirmed, allows_images FROM access_grant ORDER BY principal, scope")
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var g AccessGrant
			var level int64
			if err := rows.Scan(&g.Principal, &g.Scope, &level, &g.SensitiveConfirmed, &g.AllowsImages); err != nil {
				return err
			}
			// 等级不在 L0–L4 之内的行不返回（与 Swift 相同）。
			maxLevel, ok := domain.LevelFromInt(level)
			if !ok {
				continue
			}
			g.MaxLevel = maxLevel
			out = append(out, g)
		}
		return rows.Err()
	})
	return out, err
}

// SyncAssistantGrants 让授权表里助手（主体 assistant）的授权与设置一致：设置里没有的范围撤销，其余按上限写入。
// L2 记为已确认：界面在保存 L2 之前单独确认过。图像不授权。在一个事务里完成，不会出现"撤销了一半"的中间状态。
// 对应 AssistantAccess.swift 的 syncAssistantGrants。
func (s *Store) SyncAssistantGrants(ctx context.Context, access domain.AssistantAccess, now time.Time) error {
	return s.write(ctx, func(tx *sql.Tx) error {
		if err := s.replaceAssistantGrants(tx, access, now); err != nil {
			return err
		}
		_, err := markAssistantAccessSet(tx)
		return err
	})
}

// InitAssistantGrants 写入助手授权的初始值：只在从来没有设定过时生效，返回是否写入。
//
// 授权以 Hub 为准（ADR-0026）：几台设备上的 App 都读 Hub 的授权，只在用户修改时写。初始值来自 Hub 本机的 App
// （新安装的缺省，或 v0.3.x 的配置）。设定过之后，哪怕用户撤销了全部授权，迟来的初始值也不能再放宽。
func (s *Store) InitAssistantGrants(ctx context.Context, access domain.AssistantAccess, now time.Time) (bool, error) {
	var applied bool
	err := s.write(ctx, func(tx *sql.Tx) error {
		first, err := markAssistantAccessSet(tx)
		if err != nil || !first {
			return err
		}
		// v0.4.0 及更早没有这个标记：授权表里已经有助手的授权，就是设定过。
		existing, err := queryStrings(tx, "SELECT scope FROM access_grant WHERE principal = ?", domain.Assistant().Identifier())
		if err != nil || len(existing) > 0 {
			return err
		}
		applied = true
		return s.replaceAssistantGrants(tx, access, now)
	})
	return applied && err == nil, err
}

// markAssistantAccessSet 记下助手的授权已经设定过，返回这一次是不是第一次。不推进设置的版本号：它不是用户改的设置，
// 不应让别处正在进行的修改因为版本不符而失败。
func markAssistantAccessSet(tx *sql.Tx) (bool, error) {
	snap, err := readSettings(tx)
	if err != nil || snap.Settings.AssistantAccessSet {
		return false, err
	}
	snap.Settings.AssistantAccessSet = true
	document, err := json.Marshal(snap.Settings)
	if err != nil {
		return false, err
	}
	_, err = tx.Exec("UPDATE host_settings SET document = ? WHERE id = 1", string(document))
	return err == nil, err
}

func (s *Store) replaceAssistantGrants(tx *sql.Tx, access domain.AssistantAccess, now time.Time) error {
	principal := domain.Assistant().Identifier()
	ceilings := access.Ceilings()
	existing, err := queryStrings(tx, "SELECT scope FROM access_grant WHERE principal = ?", principal)
	if err != nil {
		return err
	}
	wanted := make(map[string]bool, len(ceilings))
	for scope := range ceilings {
		wanted[scope.StorageValue()] = true
	}
	for _, scope := range existing {
		if wanted[scope] {
			continue
		}
		if _, err := tx.Exec("DELETE FROM access_grant WHERE principal = ? AND scope = ?", principal, scope); err != nil {
			return err
		}
	}
	if err := s.fail("assistant-grants.after-revoke"); err != nil {
		return err
	}
	for scope, level := range ceilings {
		if _, err := tx.Exec(
			`INSERT INTO access_grant (principal, scope, max_level, sensitive_confirmed, allows_images, updated_at)
			 VALUES (?, ?, ?, ?, 0, ?)
			 ON CONFLICT(principal, scope) DO UPDATE SET
			     max_level = excluded.max_level, sensitive_confirmed = excluded.sensitive_confirmed,
			     allows_images = 0, updated_at = excluded.updated_at
			 WHERE max_level != excluded.max_level OR sensitive_confirmed != excluded.sensitive_confirmed OR allows_images != 0`,
			principal, scope.StorageValue(), int(level), level > domain.DefaultExternalCeiling, toUnix(now),
		); err != nil {
			return err
		}
	}
	return nil
}
