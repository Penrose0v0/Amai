package store

import (
	"context"
	"database/sql"
	"errors"
	"slices"
	"sort"
	"strings"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/textrules"
)

// 异步 L0–L3 隐私分类的存储部分：队列、批次读取、复用、按需分类的计量。
// 对应 AmaiDatabase+PrivacyClassification.swift 与 AmaiDatabase+OnDemandPrivacy.swift 里属于感知数据的部分
// （派生数据的按需分类——unclassifiedDerived / applyDerivedClassification——在派生数据一侧）。
//
// "还有什么没分类"不另存：它就是等级为 NULL、且不是用户设定的内容块与上下文字段，由数据本身推出。
// 这里只另存每个上下文的重试状态（privacy_class_retry），可以清空重建。
// L4（本地检测或用户设定）与用户手动设定的内容不进队列。

// contextPendingSQL：上下文"需要分类"的条件（x 是 context 的别名）。
const contextPendingSQL = `
	((x.app_level IS NULL AND (x.app_basis IS NULL OR x.app_basis != 'user') AND (x.app_name IS NOT NULL OR x.bundle_id IS NOT NULL))
	 OR (x.window_title IS NOT NULL AND x.title_level IS NULL AND (x.title_basis IS NULL OR x.title_basis != 'user'))
	 OR EXISTS (SELECT 1 FROM block b WHERE b.context_id = x.id AND b.privacy_level IS NULL
	            AND (b.privacy_basis IS NULL OR b.privacy_basis != 'user')))`

const blockPendingSQL = "b.privacy_level IS NULL AND (b.privacy_basis IS NULL OR b.privacy_basis != 'user')"

// reuseOfUserChoice：从用户设定的等级复用而来的分类，依据记为 auto:llm:reuse-user——它仍是自动分类（只升不降），但可以看出由来。
const reuseOfUserChoice = "reuse-user"

// PendingPrivacyContext 是一个等待分类的上下文（一组窗口元数据）。
type PendingPrivacyContext struct {
	ContextID int64
	// Attempts：失败过几次（没有失败过为 0）。
	Attempts int
}

// PrivacyClassificationBlock 是交给分类器的一个内容块。
type PrivacyClassificationBlock struct {
	ID int64
	// Kind：ocr_line | ax_node | vlm_paragraph
	Kind string
	Text string
	// Pending：需要分类；否则是同一上下文里已经有 L0–L3 等级的块，只作为上下文给模型看，不回写。
	Pending bool
	// Covers：这次请求范围里与它是同一信息、不单独分类的块（升级之前留下的未分类内容）。它们不随同一信息得到等级，
	// 所以这次的结果要一并写给它们。
	Covers []int64
}

// PrivacyClassificationWindow 是交给分类器的一个窗口：上下文元数据、需要分类的字段，以及按出现顺序排列的内容块。
// L4 的块一律不在这里（不给任何模型）。窗口标题是 L4 时 WindowTitle 为 nil。
type PrivacyClassificationWindow struct {
	ContextID int64
	// ObservationID：这个上下文最近的一条感知数据。回写应用与标题的等级时用它。
	ObservationID string
	AppName       *string
	BundleID      *string
	WindowTitle   *string
	NeedsApp      bool
	NeedsTitle    bool
	// ContentBelongsToApp：内容确实属于这个应用（有窗口级的感知数据）。
	ContentBelongsToApp bool
	Blocks              []PrivacyClassificationBlock
	// RemainingPending：这个上下文里还有多少需要分类的块没有放进这一批。
	RemainingPending int
}

// PendingBlockIDs 返回这一批里需要分类的块。
func (w PrivacyClassificationWindow) PendingBlockIDs() []int64 {
	var out []int64
	for _, b := range w.Blocks {
		if b.Pending {
			out = append(out, b.ID)
		}
	}
	return out
}

// PendingCount 返回需要分类的条目数（内容块 + 字段）。
func (w PrivacyClassificationWindow) PendingCount() int {
	n := len(w.PendingBlockIDs())
	if w.NeedsApp {
		n++
	}
	if w.NeedsTitle {
		n++
	}
	return n
}

// PrivacyBlockRestriction 选取待分类内容块的范围。零值是上下文里全部未分类的块。
type PrivacyBlockRestriction struct {
	kind         int
	observations []string
	blocks       []int64
	// topics 非零时，"待分类"指的是已有等级、还没有判定类别的内容（topics.go），而不是没有等级的。
	topics TopicNeed
}

// MissingTopics：同样的范围里，等级在 need 之内、还没有判定类别的内容。
func (r PrivacyBlockRestriction) MissingTopics(need TopicNeed) PrivacyBlockRestriction {
	r.topics = need
	return r
}

// pendingSQL 是内容块（b）与应用、标题（x）"待分类"的条件。
func (r PrivacyBlockRestriction) pendingSQL() (block, app, title string) {
	if r.topics.Any() {
		return r.topics.condition("b.privacy_level", "b.topics"),
			"(" + r.topics.condition("x.app_level", "x.app_topics") + " AND (x.app_name IS NOT NULL OR x.bundle_id IS NOT NULL))",
			"(x.window_title IS NOT NULL AND " + r.topics.condition("x.title_level", "x.title_topics") + ")"
	}
	return blockPendingSQL,
		"(x.app_level IS NULL AND (x.app_basis IS NULL OR x.app_basis != 'user') AND (x.app_name IS NOT NULL OR x.bundle_id IS NOT NULL))",
		"(x.window_title IS NOT NULL AND x.title_level IS NULL AND (x.title_basis IS NULL OR x.title_basis != 'user'))"
}

// RestrictToObservations：只取这些感知数据（的文字与辅助功能内容）里出现的块——下游检索命中的那几条。
func RestrictToObservations(ids []string) PrivacyBlockRestriction {
	return PrivacyBlockRestriction{kind: 1, observations: ids}
}

// RestrictToBlocks：只取这些内容块——记忆生成 Agent 在概览里实际看到的摘录。
func RestrictToBlocks(ids []int64) PrivacyBlockRestriction {
	return PrivacyBlockRestriction{kind: 2, blocks: ids}
}

func (r PrivacyBlockRestriction) blockCondition() (string, []any) {
	switch r.kind {
	case 1:
		if len(r.observations) == 0 {
			return "0", nil
		}
		// 块与感知数据属于同一个上下文。写成不相关的行值 IN：子查询只算一次。
		return `(b.id, b.context_id) IN (SELECT cb.block_id, o.context_id FROM observation o
		                                  JOIN content_block cb ON cb.content_id IN (o.text_content_id, o.ax_content_id)
		                                  WHERE o.id IN (` + placeholders(len(r.observations)) + `))`, anySlice(r.observations)
	case 2:
		if len(r.blocks) == 0 {
			return "0", nil
		}
		return "b.id IN (" + placeholders(len(r.blocks)) + ")", anySlice(r.blocks)
	default:
		return "1", nil
	}
}

// PendingPrivacyContexts 返回现在可以分类的上下文：有未分类的内容块或字段、且不在退避中。最近出现过的优先。只有标识与次数。
func (s *Store) PendingPrivacyContexts(ctx context.Context, now time.Time, limit int) ([]PendingPrivacyContext, error) {
	if limit <= 0 {
		return nil, nil
	}
	var out []PendingPrivacyContext
	err := s.read(ctx, func(tx *sql.Tx) error {
		rows, err := tx.Query(
			`SELECT x.id, COALESCE(r.attempts, 0) AS attempts
			 FROM context x LEFT JOIN privacy_class_retry r ON r.context_id = x.id
			 WHERE (r.context_id IS NULL OR r.retry_after <= ?)
			   AND EXISTS (SELECT 1 FROM observation o WHERE o.context_id = x.id)
			   AND `+contextPendingSQL+`
			 ORDER BY (SELECT MAX(o.wall_time) FROM observation o WHERE o.context_id = x.id) DESC, x.id DESC
			 LIMIT ?`, toUnix(now), limit)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var p PendingPrivacyContext
			if err := rows.Scan(&p.ContextID, &p.Attempts); err != nil {
				return err
			}
			out = append(out, p)
		}
		return rows.Err()
	})
	return out, err
}

// PrivacyClassificationWindow 读出一个上下文交给分类器的内容：最多 maxPendingBlocks 个待分类的块（按出现顺序），
// 加上最多 maxContextBlocks 个已有 L0–L3 等级的块作为上下文。同一信息的几种表示只取一个（distinctPendingBlocks）。L4 的块与 L4 的标题不返回。
// 上下文已不存在或已经没有要分类的东西时返回 nil。
//
// 返回的是未分类的原文，所以只给能读未分类内容的主体：用户本人与 Amai 自己的引擎（云端引擎须有授权记录）。
// 下游 Agent 一律被拒绝——它们读不到未分类的内容。
func (s *Store) PrivacyClassificationWindow(
	ctx context.Context, principal domain.Principal, contextID int64, maxPendingBlocks, maxContextBlocks int, restrict PrivacyBlockRestriction,
) (*PrivacyClassificationWindow, error) {
	var window *PrivacyClassificationWindow
	err := s.read(ctx, func(tx *sql.Tx) error {
		vis, err := visibilityFor(tx, principal, domain.ScopeObservation)
		if err != nil {
			return err
		}
		if vis.kind != visibleEverything && vis.kind != visibleEngine {
			return domain.AccessDenied(principal, "privacy_classification")
		}
		blockPending, appPending, titlePending := restrict.pendingSQL()
		var appName, bundleID, title, observationID sql.NullString
		var titleLevel sql.NullInt64
		var needsApp, needsTitle, inWindow bool
		err = tx.QueryRow(
			`SELECT x.app_name, x.bundle_id, x.window_title, x.title_level, `+appPending+`, `+titlePending+`,
			        (SELECT o.id FROM observation o WHERE o.context_id = x.id ORDER BY o.wall_time DESC LIMIT 1) AS observation_id,
			        EXISTS (SELECT 1 FROM observation o WHERE o.context_id = x.id AND o.scope = 'window') AS in_window
			 FROM context x WHERE x.id = ?`, contextID,
		).Scan(&appName, &bundleID, &title, &titleLevel, &needsApp, &needsTitle, &observationID, &inWindow)
		if errors.Is(err, sql.ErrNoRows) {
			return nil
		}
		if err != nil {
			return err
		}
		if !observationID.Valid {
			return nil
		}
		// 只取某些感知数据里出现过的块（检索命中、被读取的那几条），或指定的块（概览里给出的摘录）。
		scopeSQL, scopeArgs := restrict.blockCondition()
		pendingIDs, covers, err := distinctPendingBlocks(tx,
			"b.context_id = ? AND "+blockPending+" AND "+scopeSQL, append([]any{contextID}, scopeArgs...))
		if err != nil {
			return err
		}
		pendingTotal := len(pendingIDs)
		pendingIDs = pendingIDs[:min(pendingTotal, max(0, maxPendingBlocks))]
		var pending []PrivacyClassificationBlock
		if len(pendingIDs) > 0 {
			if pending, err = classificationBlocks(tx,
				"SELECT b.id, b.kind, b.text FROM block b WHERE b.id IN ("+placeholders(len(pendingIDs))+") ORDER BY b.id",
				true, anySlice(pendingIDs)...); err != nil {
				return err
			}
			for i := range pending {
				pending[i].Covers = covers[pending[i].ID]
			}
		}
		if !needsApp && !needsTitle && len(pending) == 0 {
			return nil
		}
		// 上下文块：离待分类的块最近的那些（id 相邻 ≈ 同一次提取里的相邻行）。只取已有 L0–L3 等级的：L4 不给模型。
		blocks := pending
		if maxContextBlocks > 0 {
			var anchor int64
			if len(pending) > 0 {
				anchor = pending[0].ID
			}
			contextBlocks, err := classificationBlocks(tx,
				`SELECT b.id, b.kind, b.text FROM block b
				 WHERE b.context_id = ? AND b.privacy_level BETWEEN 0 AND 3
				 ORDER BY ABS(b.id - ?) LIMIT ?`, false, contextID, anchor, maxContextBlocks+len(pending))
			if err != nil {
				return err
			}
			// 判定类别时，待判定的块自己也有等级，不重复列出。
			contextBlocks = slices.DeleteFunc(contextBlocks, func(b PrivacyClassificationBlock) bool { return slices.Contains(pendingIDs, b.ID) })
			contextBlocks = contextBlocks[:min(len(contextBlocks), maxContextBlocks)]
			blocks = append(blocks, contextBlocks...)
		}
		sort.SliceStable(blocks, func(i, j int) bool { return blocks[i].ID < blocks[j].ID })
		w := PrivacyClassificationWindow{
			ContextID: contextID, ObservationID: observationID.String,
			AppName: stringPointer(appName), BundleID: stringPointer(bundleID),
			NeedsApp: needsApp, NeedsTitle: needsTitle, ContentBelongsToApp: inWindow,
			Blocks: blocks, RemainingPending: max(0, pendingTotal-len(pending)),
		}
		// L4 的标题（本地检测或用户设定）不给模型。
		if !(titleLevel.Valid && titleLevel.Int64 == int64(domain.CloudProhibited)) {
			w.WindowTitle = stringPointer(title)
		}
		window = &w
		return nil
	})
	if err != nil {
		return nil, err
	}
	return window, nil
}

// distinctPendingBlocks 返回满足条件的待分类块，同一信息只取一个：整体对应的一组取第一个；整段也在其中时，
// 折行后的各行不再单独分类。没有取的那些随取的这个得到等级（refreshBlockLevels）；其中升级之前留下的不会，
// covers 按取的那个块列出它们。
func distinctPendingBlocks(tx *sql.Tx, condition string, args []any) (ids []int64, covers map[int64][]int64, err error) {
	type candidate struct {
		id    int64
		group sql.NullInt64
		// inWhole：有包含它、不超过分类器上限的整段。
		inWhole bool
		// history：升级之前留下的。
		history bool
	}
	found, err := queryRows(tx, func(rows *sql.Rows) (candidate, error) {
		var c candidate
		err := rows.Scan(&c.id, &c.group, &c.inWhole, &c.history)
		return c, err
	}, `SELECT b.id, b.same_group, EXISTS (SELECT 1 FROM block_part p WHERE p.part_id = b.id AND p.mutual = 1),
	           b.id <= (SELECT unrated_through FROM level_history)
	    FROM block b WHERE `+condition+` ORDER BY b.id`, args...)
	if err != nil {
		return nil, nil, err
	}
	selected := make(map[int64]bool, len(found))
	for _, c := range found {
		selected[c.id] = true
	}
	groups := map[int64]int64{}
	// insteadOf：没有取的块 → 代替它的块（那一个可能也没有取，再往下找）。
	insteadOf := map[int64]int64{}
	for _, c := range found {
		if first, ok := groups[c.group.Int64]; c.group.Valid && ok {
			insteadOf[c.id] = first
			continue
		}
		if c.inWhole {
			wholes, err := queryInt64s(tx, "SELECT whole_id FROM block_part WHERE part_id = ? AND mutual = 1", c.id)
			if err != nil {
				return nil, nil, err
			}
			if i := slices.IndexFunc(wholes, func(id int64) bool { return selected[id] }); i >= 0 {
				insteadOf[c.id] = wholes[i]
				continue
			}
		}
		if c.group.Valid {
			groups[c.group.Int64] = c.id
		}
		ids = append(ids, c.id)
	}
	covers = map[int64][]int64{}
	for _, c := range found {
		if !c.history {
			continue
		}
		id, skipped := insteadOf[c.id]
		// 整段比它的一部分长，代替的链不会成环；上限只防数据损坏。
		for range len(found) {
			next, more := insteadOf[id]
			if !skipped || !more {
				break
			}
			id = next
		}
		if skipped {
			covers[id] = append(covers[id], c.id)
		}
	}
	return ids, covers, nil
}

func classificationBlocks(q querier, query string, pending bool, args ...any) ([]PrivacyClassificationBlock, error) {
	rows, err := q.Query(query, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []PrivacyClassificationBlock
	for rows.Next() {
		b := PrivacyClassificationBlock{Pending: pending}
		if err := rows.Scan(&b.ID, &b.Kind, &b.Text); err != nil {
			return nil, err
		}
		out = append(out, b)
	}
	return out, rows.Err()
}

// RecordPrivacyClassificationFailure 记下一次失败：失败次数加一，retryAfter 给出的时间之前不再取出。
// errorKind 只是失败的种类（timeout、unparseable 等），不含内容。
func (s *Store) RecordPrivacyClassificationFailure(
	ctx context.Context, contextIDs []int64, errorKind, classifier string, retryAfter func(attempts int) time.Time, now time.Time,
) error {
	if len(contextIDs) == 0 {
		return nil
	}
	return s.write(ctx, func(tx *sql.Tx) error {
		for _, id := range contextIDs {
			// 上下文可能刚被用户删除：外键会拒绝写入，跳过即可。
			var exists bool
			if err := tx.QueryRow("SELECT EXISTS(SELECT 1 FROM context WHERE id = ?)", id).Scan(&exists); err != nil {
				return err
			}
			if !exists {
				continue
			}
			var attempts int
			if err := tx.QueryRow("SELECT attempts FROM privacy_class_retry WHERE context_id = ?", id).Scan(&attempts); err != nil && !isNoRows(err) {
				return err
			}
			attempts++
			if _, err := tx.Exec(
				`INSERT INTO privacy_class_retry (context_id, attempts, retry_after, last_error, classifier, updated_at)
				 VALUES (?, ?, ?, ?, ?, ?)
				 ON CONFLICT(context_id) DO UPDATE SET attempts = excluded.attempts, retry_after = excluded.retry_after,
				     last_error = excluded.last_error, classifier = excluded.classifier, updated_at = excluded.updated_at`,
				id, attempts, toUnix(retryAfter(attempts)), errorKind, classifier, toUnix(now),
			); err != nil {
				return err
			}
		}
		return nil
	})
}

// ClearPrivacyClassificationFailures：这些上下文这次分类完整成功，清掉它们的重试状态。
func (s *Store) ClearPrivacyClassificationFailures(ctx context.Context, contextIDs []int64) error {
	if len(contextIDs) == 0 {
		return nil
	}
	return s.write(ctx, func(tx *sql.Tx) error {
		for _, id := range contextIDs {
			if _, err := tx.Exec("DELETE FROM privacy_class_retry WHERE context_id = ?", id); err != nil {
				return err
			}
		}
		return nil
	})
}

// ResetPrivacyClassificationRetries 清掉重试状态。exceptClassifier 非空时只清掉不是这个分类器记下的
// （换了模型或提示词版本之后）；为空时全部清掉。
func (s *Store) ResetPrivacyClassificationRetries(ctx context.Context, exceptClassifier string) error {
	return s.write(ctx, func(tx *sql.Tx) error {
		if exceptClassifier == "" {
			_, err := tx.Exec("DELETE FROM privacy_class_retry")
			return err
		}
		_, err := tx.Exec("DELETE FROM privacy_class_retry WHERE classifier IS NOT ?", exceptClassifier)
		return err
	})
}

// ReusePrivacyClassifications 不调用模型、复用已有分类（不变式 18）。两种情形，都只填未分类、非用户设定的字段：
//
//  1. 同一上下文里的同一段文字：内容块按"上下文 + 文字 + 位置"去重，同一行文字换了位置是另一个块。
//     同一上下文里已有文字完全相同、等级是模型或用户给的 L0–L3 的块时，沿用其中最高的等级。
//     （不跨上下文复用：ADR-0015 "去重不共享权限"。）
//  2. 同一个应用：同一 bundle id 与应用名的其他上下文已有模型或用户给的应用等级时，沿用其中最高的。
//
// 升级之前留下的未分类内容不在此列（level_history）：历史里有相同的文字不是开放它的理由，它按需重新定级。
// 窗口标题不复用。返回填上等级的条目数。等级变化在同一个事务里传播到派生数据。
func (s *Store) ReusePrivacyClassifications(ctx context.Context, contextIDs []int64) (int, error) {
	if len(contextIDs) == 0 {
		return 0, nil
	}
	fallbackBasis := domain.BasisModel(reuseOfUserChoice).StorageValue()
	count := 0
	err := s.write(ctx, func(tx *sql.Tx) error {
		var touched []privacyChange
		var blocks []int64
		for _, contextID := range contextIDs {
			type reusable struct {
				id    int64
				level int64
				basis sql.NullString
			}
			rows, err := tx.Query(
				`SELECT b.id, MAX(s.privacy_level) AS level,
				        MAX(CASE WHEN s.privacy_basis LIKE 'auto:llm:%' THEN s.privacy_basis END) AS basis
				 FROM block b JOIN block s ON s.context_id = b.context_id AND s.text = b.text AND s.id != b.id
				 WHERE b.context_id = ? AND `+blockPendingSQL+` AND b.id > (SELECT unrated_through FROM level_history)
				   AND s.privacy_level BETWEEN 0 AND 3 AND (s.privacy_basis = 'user' OR s.privacy_basis LIKE 'auto:llm:%')
				 GROUP BY b.id`, contextID)
			if err != nil {
				return err
			}
			var found []reusable
			for rows.Next() {
				var r reusable
				if err := rows.Scan(&r.id, &r.level, &r.basis); err != nil {
					rows.Close()
					return err
				}
				found = append(found, r)
			}
			if err := errors.Join(rows.Err(), rows.Close()); err != nil {
				return err
			}
			for _, r := range found {
				basis := fallbackBasis
				if r.basis.Valid {
					basis = r.basis.String
				}
				res, err := tx.Exec("UPDATE block SET own_level = ?, own_basis = ? WHERE id = ? AND own_level IS NULL", r.level, basis, r.id)
				if err != nil {
					return err
				}
				if n, _ := res.RowsAffected(); n > 0 {
					blocks = append(blocks, r.id)
				}
			}
			var level sql.NullInt64
			var basis, observationID sql.NullString
			err = tx.QueryRow(
				`SELECT MAX(s.app_level) AS level, MAX(CASE WHEN s.app_basis LIKE 'auto:llm:%' THEN s.app_basis END) AS basis,
				        (SELECT o.id FROM observation o WHERE o.context_id = x.id LIMIT 1) AS observation_id
				 FROM context x JOIN context s ON s.id != x.id AND s.bundle_id IS x.bundle_id AND s.app_name IS x.app_name
				 WHERE x.id = ? AND x.app_level IS NULL AND (x.app_basis IS NULL OR x.app_basis != 'user')
				   AND s.app_level BETWEEN 0 AND 3 AND (s.app_basis = 'user' OR s.app_basis LIKE 'auto:llm:%')`, contextID,
			).Scan(&level, &basis, &observationID)
			if err != nil && !isNoRows(err) {
				return err
			}
			if err == nil && level.Valid {
				appBasis := fallbackBasis
				if basis.Valid {
					appBasis = basis.String
				}
				res, err := tx.Exec("UPDATE context SET app_level = ?, app_basis = ? WHERE id = ? AND app_level IS NULL", level.Int64, appBasis, contextID)
				if err != nil {
					return err
				}
				if n, _ := res.RowsAffected(); n > 0 && observationID.Valid {
					touched = append(touched, privacyChange{kind: changedObservationContext, id: observationID.String})
				}
			}
		}
		count = len(touched) + len(blocks)
		changes, err := refreshBlockLevels(tx, blocks)
		if err != nil {
			return err
		}
		return s.derived.propagatePrivacy(tx, append(changes, touched...))
	})
	if err != nil {
		return 0, err
	}
	return count, nil
}

// PrivacyClassificationStatus 是分类队列的概况（只有数量）。
type PrivacyClassificationStatus struct {
	// PendingContexts：有未分类内容的上下文数（含正在退避的）。
	PendingContexts int
	// PendingBlocks：未分类、且不是用户设定的内容块数（不含 L4）。
	PendingBlocks int
	// PendingFields：未分类的应用字段与窗口标题数。
	PendingFields int
	// BackingOff：失败过、正在退避等待重试的上下文数。
	BackingOff int
	// Parked：失败次数达到上限、按长间隔重试的上下文数。
	Parked int
	// ClassifiedBlocks：已有 L0–L3 等级的内容块数（不含 L4）。
	ClassifiedBlocks int
}

// PrivacyClassificationStatus 返回分类队列的概况。只有数量，可以给界面与日志。
func (s *Store) PrivacyClassificationStatus(ctx context.Context, now time.Time, maxAttempts int) (PrivacyClassificationStatus, error) {
	var st PrivacyClassificationStatus
	err := s.read(ctx, func(tx *sql.Tx) error {
		queries := []struct {
			into  *int
			query string
			args  []any
		}{
			{&st.PendingContexts, "SELECT COUNT(*) FROM context x WHERE " + contextPendingSQL, nil},
			{&st.PendingBlocks, "SELECT COUNT(*) FROM block b WHERE " + blockPendingSQL, nil},
			{&st.PendingFields, `SELECT (SELECT COUNT(*) FROM context WHERE app_level IS NULL AND (app_basis IS NULL OR app_basis != 'user')
			                                AND (app_name IS NOT NULL OR bundle_id IS NOT NULL))
			                          + (SELECT COUNT(*) FROM context WHERE window_title IS NOT NULL AND title_level IS NULL
			                                AND (title_basis IS NULL OR title_basis != 'user'))`, nil},
			{&st.BackingOff, "SELECT COUNT(*) FROM privacy_class_retry WHERE retry_after > ? AND attempts < ?", []any{toUnix(now), maxAttempts}},
			{&st.Parked, "SELECT COUNT(*) FROM privacy_class_retry WHERE attempts >= ?", []any{maxAttempts}},
			{&st.ClassifiedBlocks, "SELECT COUNT(*) FROM block WHERE privacy_level BETWEEN 0 AND 3", nil},
		}
		for _, q := range queries {
			if err := tx.QueryRow(q.query, q.args...).Scan(q.into); err != nil {
				return err
			}
		}
		return nil
	})
	return st, err
}

// MARK: 按需分类（对应 AmaiDatabase+OnDemandPrivacy.swift）

// UnclassifiedContextIDsForObservations 返回这些感知数据里还有未分类内容（块、应用、标题）的上下文。只有标识。
func (s *Store) UnclassifiedContextIDsForObservations(ctx context.Context, observationIDs []string) ([]int64, error) {
	if len(observationIDs) == 0 {
		return nil, nil
	}
	return s.unclassifiedContextIDs(ctx,
		"o.id IN ("+placeholders(len(observationIDs))+")", anySlice(observationIDs), RestrictToObservations(observationIDs))
}

// UnclassifiedContextIDsForBlocks 返回这些内容块所在、还有未分类内容（这些块本身，或上下文的应用、标题）的上下文。
func (s *Store) UnclassifiedContextIDsForBlocks(ctx context.Context, blockIDs []int64) ([]int64, error) {
	if len(blockIDs) == 0 {
		return nil, nil
	}
	return s.unclassifiedContextIDs(ctx,
		"o.context_id IN (SELECT context_id FROM block WHERE id IN ("+placeholders(len(blockIDs))+"))", anySlice(blockIDs), RestrictToBlocks(blockIDs))
}

// ContextIDsMissingTopics 返回这个范围里（RestrictToObservations 或 RestrictToBlocks，加 MissingTopics）还有内容没有判定类别的上下文。
func (s *Store) ContextIDsMissingTopics(ctx context.Context, restriction PrivacyBlockRestriction) ([]int64, error) {
	switch {
	case !restriction.topics.Any():
		return nil, nil
	case len(restriction.observations) > 0:
		return s.unclassifiedContextIDs(ctx, "o.id IN ("+placeholders(len(restriction.observations))+")", anySlice(restriction.observations), restriction)
	case len(restriction.blocks) > 0:
		return s.unclassifiedContextIDs(ctx, "o.context_id IN (SELECT context_id FROM block WHERE id IN ("+placeholders(len(restriction.blocks))+"))",
			anySlice(restriction.blocks), restriction)
	default:
		return nil, nil
	}
}

func (s *Store) unclassifiedContextIDs(ctx context.Context, observationFilter string, args []any, restriction PrivacyBlockRestriction) ([]int64, error) {
	blockScope, blockArgs := restriction.blockCondition()
	blockPending, appPending, titlePending := restriction.pendingSQL()
	var out []int64
	err := s.read(ctx, func(tx *sql.Tx) error {
		var err error
		out, err = queryInt64s(tx,
			`SELECT x.id FROM context x
			 WHERE x.id IN (SELECT o.context_id FROM observation o WHERE `+observationFilter+`)
			   AND (`+appPending+` OR `+titlePending+`
			        OR EXISTS (SELECT 1 FROM block b WHERE b.context_id = x.id AND `+blockPending+` AND `+blockScope+`))
			 ORDER BY x.id`, append(append([]any{}, args...), blockArgs...)...)
		return err
	})
	return out, err
}

// PendingBlocksMatching 返回这些感知数据里**命中关键词**、要先分类 reader 才可能读到的块的标识：还没有等级的，
// 以及有等级、但要先判定类别的（按用户本人的视角，只给按需分类用）。
//
// 下游检索要求关键词命中一个它看得见的块，所以检索前先把这些块分好，结果才能交付。任意一个短语命中即可。
// neighbors 另外带上同一份内容里与命中的块标识相差不超过这么多的块。最多 limit 个，按块的标识排序。
func (s *Store) PendingBlocksMatching(ctx context.Context, reader domain.Principal, keywords string, observationIDs []string, neighbors, limit int) ([]int64, error) {
	if len(observationIDs) == 0 || limit <= 0 {
		return nil, nil
	}
	phrases := textrules.QueryPhrases(keywords)
	if len(phrases) == 0 {
		return nil, nil
	}
	need, err := s.TopicNeed(ctx, reader, domain.ScopeObservation)
	if err != nil {
		return nil, err
	}
	pending := blockPendingSQL
	if need.Any() {
		pending = "(" + blockPendingSQL + " OR " + need.condition("b.privacy_level", "b.topics") + ")"
	}
	args := anySlice(observationIDs)
	args = append(args, matchExpression(phrases, MatchAny), max(0, neighbors), limit)
	var out []int64
	err = s.read(ctx, func(tx *sql.Tx) error {
		var err error
		out, err = queryInt64s(tx,
			`WITH candidate AS (
			     SELECT DISTINCT cb.content_id, b.id, b.privacy_level, b.privacy_basis, b.topics FROM observation o
			     JOIN content_block cb ON cb.content_id IN (o.text_content_id, o.ax_content_id)
			     JOIN block b ON b.id = cb.block_id AND b.context_id = o.context_id
			     WHERE o.id IN (`+placeholders(len(observationIDs))+`)
			 ), matched AS (
			     SELECT content_id, id FROM candidate WHERE id IN (SELECT rowid FROM block_fts WHERE block_fts MATCH ?)
			 )
			 SELECT DISTINCT b.id FROM candidate b
			 WHERE `+pending+`
			   AND EXISTS (SELECT 1 FROM matched m WHERE m.content_id = b.content_id AND ABS(m.id - b.id) <= ?)
			 ORDER BY b.id LIMIT ?`, args...)
		return err
	})
	return out, err
}

// PrivacyClassificationEvent 是一次按需分类的记录（只有数量与种类，不含内容）。
type PrivacyClassificationEvent struct {
	At      time.Time
	Trigger string
	// Principal、Classifier、Error 没有时为空。
	Principal  string
	Classifier string
	Contexts   int
	Requested  int
	Classified int
	// Joined：并发请求命中同一批数据时，等待已有分类、没有重复调用模型的上下文数。
	Joined int
	// Outcome：ok | partial | failed | unauthorized | unavailable
	Outcome             string
	Error               string
	LatencyMilliseconds int
	InputTokens         int
	OutputTokens        int
	// CachedInputTokens：命中缓存的输入 token（包含在 InputTokens 里）。
	CachedInputTokens int
}

// RecordPrivacyClassificationEvent 记下一次按需分类。
func (s *Store) RecordPrivacyClassificationEvent(ctx context.Context, e PrivacyClassificationEvent) error {
	switch e.Outcome {
	case "ok", "partial", "failed", "unauthorized", "unavailable":
	default:
		return domain.InvalidWrite("unknown classification outcome")
	}
	nullable := func(s string) any {
		if s == "" {
			return nil
		}
		return s
	}
	return s.write(ctx, func(tx *sql.Tx) error {
		_, err := tx.Exec(
			`INSERT INTO privacy_classification_event
			     (at, trigger, principal, classifier, contexts, requested, classified, joined, outcome, error, latency_ms, input_tokens, output_tokens,
			      cached_input_tokens)
			 VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
			toUnix(e.At), e.Trigger, nullable(e.Principal), nullable(e.Classifier), e.Contexts, e.Requested,
			e.Classified, e.Joined, e.Outcome, nullable(e.Error), e.LatencyMilliseconds,
			e.InputTokens, e.OutputTokens, e.CachedInputTokens,
		)
		return err
	})
}

// PrivacyClassificationStatsGroup 是一个触发来源在一段时间里的概况。
type PrivacyClassificationStatsGroup struct {
	Trigger           string
	Events            int
	Failed            int
	Partial           int
	Skipped           int
	Requested         int
	Classified        int
	Joined            int
	LatencyP50        int
	LatencyP95        int
	InputTokens       int
	OutputTokens      int
	CachedInputTokens int
}

// PrivacyClassificationStats 返回按需分类的概况，按触发来源分组；downstream: 之后的工具名合并成一组。
func (s *Store) PrivacyClassificationStats(ctx context.Context, since time.Time) ([]PrivacyClassificationStatsGroup, error) {
	groups := map[string]*PrivacyClassificationStatsGroup{}
	latencies := map[string][]int{}
	err := s.read(ctx, func(tx *sql.Tx) error {
		rows, err := tx.Query(
			`SELECT trigger, outcome, requested, classified, joined, input_tokens, output_tokens, cached_input_tokens, latency_ms
			 FROM privacy_classification_event WHERE at >= ? ORDER BY at`, toUnix(since))
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var trigger, outcome string
			var requested, classified, joined, input, output, cached, latency int
			if err := rows.Scan(&trigger, &outcome, &requested, &classified, &joined, &input, &output, &cached, &latency); err != nil {
				return err
			}
			key := trigger
			if strings.HasPrefix(trigger, "downstream:") {
				key = "downstream"
			}
			g := groups[key]
			if g == nil {
				g = &PrivacyClassificationStatsGroup{Trigger: key}
				groups[key] = g
			}
			g.Events++
			switch outcome {
			case "failed":
				g.Failed++
			case "partial":
				g.Partial++
			case "unauthorized", "unavailable":
				g.Skipped++
			}
			g.Requested += requested
			g.Classified += classified
			g.Joined += joined
			g.InputTokens += input
			g.OutputTokens += output
			g.CachedInputTokens += cached
			latencies[key] = append(latencies[key], latency)
		}
		return rows.Err()
	})
	if err != nil {
		return nil, err
	}
	out := make([]PrivacyClassificationStatsGroup, 0, len(groups))
	for key, g := range groups {
		values := latencies[key]
		sort.Ints(values)
		g.LatencyP50 = values[(len(values)-1)/2]
		g.LatencyP95 = values[min(len(values)-1, int(float64(len(values)-1)*0.95))]
		out = append(out, *g)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Trigger < out[j].Trigger })
	return out, nil
}
