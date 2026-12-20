package store

import (
	"context"
	"database/sql"
	"errors"
	"sort"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 派生数据（记忆、活动、笔记）的按需分类。对应 AmaiDatabase+OnDemandPrivacy.swift 的"派生数据的按需分类"一节。

// DerivedClassificationTarget 是需要按需分类的一条派生数据。可比较，可作 map 的键。
type DerivedClassificationTarget struct {
	kind string
	id   string
}

// ClassifyMemory、ClassifyActivity、ClassifyNote 构造分类的对象。
func ClassifyMemory(id string) DerivedClassificationTarget {
	return DerivedClassificationTarget{kind: "memory", id: id}
}

func ClassifyActivity(id string) DerivedClassificationTarget {
	return DerivedClassificationTarget{kind: "activity", id: id}
}

func ClassifyNote(id string) DerivedClassificationTarget {
	return DerivedClassificationTarget{kind: "note", id: id}
}

// Kind 返回 memory、activity 或 note。
func (t DerivedClassificationTarget) Kind() string { return t.kind }

// ID 返回标识。
func (t DerivedClassificationTarget) ID() string { return t.id }

// Key 是 "<种类>:<标识>"。
func (t DerivedClassificationTarget) Key() string { return t.kind + ":" + t.id }

// DerivedClassificationItem 是交给分类器的派生数据：正文与它所在的位置（分区 / 小节，或日期）。
type DerivedClassificationItem struct {
	Target DerivedClassificationTarget
	Text   string
	// Context：分组与上下文：同一组放进同一个"窗口"给模型看。
	Context string
}

const derivedPendingSQL = "privacy_level IS NULL AND (privacy_basis IS NULL OR privacy_basis != 'user')"

// UnclassifiedDerived 返回这些派生数据里还没有分类的（等级为空、不是用户设定的）。只给按需分类流程用。
//
// 返回的是未分类的原文，所以只给能读未分类内容的主体：用户本人与 Amai 自己的引擎（云端引擎须有授权记录）。
// 下游 Agent 一律被拒绝——它们读不到未分类的内容。（Swift 里这个接口是包内可见、不带访问主体的；
// 这里与感知数据一侧的 PrivacyClassificationWindow 用同一条规则。）
func (s *Store) UnclassifiedDerived(
	ctx context.Context, principal domain.Principal, targets []DerivedClassificationTarget,
) ([]DerivedClassificationItem, error) {
	var items []DerivedClassificationItem
	err := s.read(ctx, func(tx *sql.Tx) error {
		if principal.IsDownstream() {
			return domain.AccessDenied(principal, "privacy_classification")
		}
		vis, err := visibilityFor(tx, principal, domain.ScopeEngine)
		if err != nil {
			return err
		}
		if vis.kind != visibleEverything && vis.kind != visibleEngine {
			return domain.AccessDenied(principal, "privacy_classification")
		}
		for _, target := range targets {
			switch target.kind {
			case "memory":
				var text, category string
				var section sql.NullString
				err := tx.QueryRow("SELECT text, category, section FROM memory WHERE id = ? AND "+derivedPendingSQL, target.id).
					Scan(&text, &category, &section)
				if errors.Is(err, sql.ErrNoRows) {
					continue
				}
				if err != nil {
					return err
				}
				where := "memory · " + category
				if section.Valid {
					where += " / " + section.String
				}
				items = append(items, DerivedClassificationItem{Target: target, Text: text, Context: where})
			case "activity":
				var title, summary, day string
				err := tx.QueryRow("SELECT title, summary, day FROM activity WHERE id = ? AND "+derivedPendingSQL, target.id).
					Scan(&title, &summary, &day)
				if errors.Is(err, sql.ErrNoRows) {
					continue
				}
				if err != nil {
					return err
				}
				text := title
				if summary != "" {
					text = title + "：" + summary
				}
				items = append(items, DerivedClassificationItem{Target: target, Text: text, Context: "activity · " + day})
			case "note":
				var body []byte
				var scope string
				err := tx.QueryRow("SELECT body, scope FROM note WHERE id = ? AND "+derivedPendingSQL, target.id).Scan(&body, &scope)
				if errors.Is(err, sql.ErrNoRows) {
					continue
				}
				if err != nil {
					return err
				}
				items = append(items, DerivedClassificationItem{Target: target, Text: string(body), Context: "note · " + scope})
			}
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	return items, nil
}

// ApplyDerivedClassification 写回按需分类的结果。记忆与活动按模型声明的等级处理
// （继承的下限：只升不降、不低于关键证据、用户设定的不动）；笔记没有证据，只在仍未分类、且不是用户设定时写入，
// 依据是分类器（auto:llm:<分类器>）。L0–L3 之外的等级跳过。返回写入的条数。
func (s *Store) ApplyDerivedClassification(
	ctx context.Context, levels map[DerivedClassificationTarget]domain.PrivacyLevel, basis domain.PrivacyBasis,
) (int, error) {
	if len(levels) == 0 {
		return 0, nil
	}
	if _, ok := domain.ParsePrivacyBasis(basis.StorageValue()); !ok {
		return 0, domain.InvalidWrite("unknown privacy basis")
	}
	// 按固定的次序写：结果不依赖 map 的遍历顺序。
	targets := make([]DerivedClassificationTarget, 0, len(levels))
	for target := range levels {
		targets = append(targets, target)
	}
	sort.Slice(targets, func(i, j int) bool { return targets[i].Key() < targets[j].Key() })
	written := 0
	err := s.write(ctx, func(tx *sql.Tx) error {
		written = 0
		for i, target := range targets {
			if i == 1 {
				if err := s.fail("derived-classification.after-first"); err != nil {
					return err
				}
			}
			level := levels[target]
			if !level.IsSemantic() {
				continue
			}
			switch target.kind {
			case "memory", "activity":
				ref := DerivedRef{kind: target.kind, id: target.id}
				// 只处理仍未分类的行：已有等级的（用户、模型、规则）不由按需分类改动。
				var unclassified bool
				err := tx.QueryRow("SELECT "+derivedPendingSQL+" FROM "+ref.kind+" WHERE id = ?", target.id).Scan(&unclassified)
				if errors.Is(err, sql.ErrNoRows) || (err == nil && !unclassified) {
					continue
				}
				if err != nil {
					return err
				}
				if _, err := applyRewritePrivacy(tx, InheritedPrivacy(Floor(level)), ref); err != nil {
					return err
				}
				if ref.IsActivity() {
					if _, err := propagatePrivacy(tx, []privacyChange{{kind: changedActivity, id: target.id}}); err != nil {
						return err
					}
				}
				written++
			case "note":
				res, err := tx.Exec(
					"UPDATE note SET privacy_level = ?, privacy_basis = ? WHERE id = ? AND "+derivedPendingSQL,
					int(level), basis.StorageValue(), target.id)
				if err != nil {
					return err
				}
				n, _ := res.RowsAffected()
				written += int(n)
			}
		}
		return nil
	})
	if err != nil {
		return 0, err
	}
	return written, nil
}
