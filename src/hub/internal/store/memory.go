package store

import (
	"context"
	"database/sql"
	"errors"
	"sort"
	"strings"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 长期记忆：创建、修改、撤下、删除、确认、重排、合并、读取与检索（不变式 34、37–39、41、43）。
// 对应 AmaiDatabase+Memories.swift。
//
// 每个写方法把自己的查重与写入放在同一个写事务里：Swift 里上层的 MemoryWriter "先查重再写入"靠进程内串行，
// 这里不依赖调用方串行。

const memoryColumns = `seq, id, category, section, text, attributes, source_days, position, status, merged_into, origin,
	confirmed_at, user_edited_at, privacy_level, privacy_basis, created_at, updated_at`

// memorySelect 是带表别名 m 的同一组列。
const memorySelect = `m.seq, m.id, m.category, m.section, m.text, m.attributes, m.source_days, m.position, m.status, m.merged_into,
	m.origin, m.confirmed_at, m.user_edited_at, m.privacy_level, m.privacy_basis, m.created_at, m.updated_at`

type memoryRow struct {
	seq                   int64
	id, category          string
	section               sql.NullString
	text                  string
	attributes            string
	sourceDays            string
	position              int
	status                string
	mergedInto            sql.NullString
	origin                string
	confirmedAt, editedAt sql.NullFloat64
	level                 sql.NullInt64
	basis                 sql.NullString
	createdAt, updatedAt  float64
}

func scanMemory(row rowScanner) (memoryRow, error) {
	var m memoryRow
	err := row.Scan(&m.seq, &m.id, &m.category, &m.section, &m.text, &m.attributes, &m.sourceDays, &m.position, &m.status,
		&m.mergedInto, &m.origin, &m.confirmedAt, &m.editedAt, &m.level, &m.basis, &m.createdAt, &m.updatedAt)
	return m, err
}

func scanMemoryRows(rows *sql.Rows) (memoryRow, error) { return scanMemory(rows) }

func parseMemoryStatus(s string) MemoryStatus {
	switch st := MemoryStatus(s); st {
	case MemoryActive, MemoryRetired, MemoryMerged:
		return st
	default:
		return MemoryActive
	}
}

func (m memoryRow) record() MemoryRecord {
	return MemoryRecord{
		ID: m.id, Category: m.category, Section: stringPointer(m.section), Text: m.text,
		Attributes: decodeStringMap(m.attributes), SourceDays: decodeStrings(m.sourceDays), Position: m.position,
		Status: parseMemoryStatus(m.status), MergedInto: stringPointer(m.mergedInto), Origin: m.origin,
		ConfirmedAt: nullTime(m.confirmedAt), UserEditedAt: nullTime(m.editedAt), PrivacyLevel: levelPointer(m.level),
		PrivacyBasis: basisPointer(m.basis), CreatedAt: fromUnix(m.createdAt), UpdatedAt: fromUnix(m.updatedAt),
	}
}

// protectionReason：为什么这条记忆受用户修改保护；不受保护时为空。
func (m memoryRow) protectionReason() string {
	switch {
	case m.origin == "user":
		return "was created by the user"
	case m.editedAt.Valid:
		return "was edited by the user"
	case m.confirmedAt.Valid:
		return "was confirmed by the user"
	default:
		return ""
	}
}

// MARK: 创建

// CreateMemory 创建一条长期记忆，连同它的来源关联，在一个事务里完成。返回稳定标识（m- 加 8 位十六进制）。
//
// 同一分区里已经有一条文字完全相同（逐字节）的有效记忆时不新建：返回已有的标识，并把新的来源关联与来源日期并入（不变式 37）。
// 查重与写入在同一个写事务里。其余的写入校验（必须有来源、条目上限等）属于上层的写入校验。
func (s *Store) CreateMemory(
	ctx context.Context, memory MemoryWrite, links []LinkWrite, author domain.WriteAuthor, now time.Time,
) (MemoryCreation, error) {
	if err := validateMemoryAuthor(author); err != nil {
		return MemoryCreation{}, err
	}
	if err := validateDerivedPrivacy(memory.Privacy, author); err != nil {
		return MemoryCreation{}, err
	}
	if !isMemoryCategory(memory.Category) {
		return MemoryCreation{}, domain.InvalidWrite("unknown memory category")
	}
	if err := validateMemoryText(memory.Text); err != nil {
		return MemoryCreation{}, err
	}
	if err := validateSection(memory.Section); err != nil {
		return MemoryCreation{}, err
	}
	attributes, err := encodeStringMap(memory.Attributes)
	if err != nil {
		return MemoryCreation{}, err
	}
	sourceDays, err := encodeStrings(memory.SourceDays)
	if err != nil {
		return MemoryCreation{}, err
	}
	terms := memoryTerms(memory.Text, memory.Section)
	timestamp := toUnix(now)

	var creation MemoryCreation
	err = s.write(ctx, func(tx *sql.Tx) error {
		var existingID, existingDays string
		err := tx.QueryRow(
			"SELECT id, source_days FROM memory WHERE category = ? AND status = 'active' AND text = ? ORDER BY seq LIMIT 1",
			memory.Category, memory.Text,
		).Scan(&existingID, &existingDays)
		if err == nil {
			oldDays := decodeStrings(existingDays)
			days := unionStrings(oldDays, memory.SourceDays)
			if !sameStrings(days, oldDays) {
				encoded, err := encodeStrings(days)
				if err != nil {
					return err
				}
				if _, err := tx.Exec("UPDATE memory SET source_days = ? WHERE id = ?", encoded, existingID); err != nil {
					return err
				}
			}
			// 文字没有变，等级只可能因为新的关键证据而升高。
			added, err := insertLinks(tx, links, MemoryRef(existingID), author, timestamp)
			if err != nil {
				return err
			}
			if added > 0 {
				if err := refreshPrivacy(tx, MemoryRef(existingID)); err != nil {
					return err
				}
			}
			creation = MemoryCreation{ID: existingID, AlreadyExisted: true}
			return nil
		}
		if !errors.Is(err, sql.ErrNoRows) {
			return err
		}
		id, err := newIdentifier(tx, "m-", "memory")
		if err != nil {
			return err
		}
		position, err := nextMemoryPosition(tx, memory.Category, memory.Section)
		if err != nil {
			return err
		}
		res, err := tx.Exec(
			`INSERT INTO memory (
			     id, category, section, text, attributes, source_days, position, status, origin, created_at, updated_at
			 ) VALUES (?, ?, ?, ?, ?, ?, ?, 'active', ?, ?, ?)`,
			id, memory.Category, nullString(memory.Section), memory.Text, attributes, sourceDays, position,
			author.StorageValue(), timestamp, timestamp)
		if err != nil {
			return err
		}
		seq, err := res.LastInsertId()
		if err != nil {
			return err
		}
		if _, err := tx.Exec("INSERT INTO memory_fts (rowid, terms) VALUES (?, ?)", seq, terms); err != nil {
			return err
		}
		if err := s.fail("memory.after-insert"); err != nil {
			return err
		}
		ref := MemoryRef(id)
		if _, err := insertLinks(tx, links, ref, author, timestamp); err != nil {
			return err
		}
		if err := applyInitialPrivacy(tx, memory.Privacy, ref); err != nil {
			return err
		}
		creation = MemoryCreation{ID: id}
		return nil
	})
	if err != nil {
		return MemoryCreation{}, err
	}
	return creation, nil
}

// MARK: 修改

// UpdateMemory 修改一条记忆的文字、小节或结构化字段，并可同时补充来源关联。修改前的版本写入 memory_revision（不变式 39）。
//
// **用户修改保护**：由用户创建、修改或确认过的记忆，非用户的写入不能改写——返回 domain.ErrUserProtected，
// 原因可以原样回给模型。只补充来源关联（不带任何内容修改）不受此限。
// 把文字改成与同分区另一条有效记忆完全相同时拒绝（应当合并）。返回内容是否有变化。
func (s *Store) UpdateMemory(
	ctx context.Context, id string, change MemoryChange, links []LinkWrite, author domain.WriteAuthor, now time.Time,
) (bool, error) {
	if err := validateMemoryAuthor(author); err != nil {
		return false, err
	}
	if err := validateDeclaredFloor(change.Floor); err != nil {
		return false, err
	}
	if change.Text != nil {
		if err := validateMemoryText(*change.Text); err != nil {
			return false, err
		}
	}
	if change.MoveSection {
		if err := validateSection(change.Section); err != nil {
			return false, err
		}
	}
	timestamp := toUnix(now)
	isUser := author.IsUser()

	contentChanged := false
	err := s.write(ctx, func(tx *sql.Tx) error {
		row, err := writableMemory(tx, id)
		if err != nil {
			return err
		}
		text := row.text
		if change.Text != nil {
			text = *change.Text
		}
		oldSection := stringPointer(row.section)
		section := oldSection
		if change.MoveSection {
			section = change.Section
		}
		attributes := row.attributes
		attributesChanged := false
		if change.Attributes != nil {
			// 按解码后的值比较：同样的内容不因 JSON 的写法不同而算作变化。
			attributesChanged = !sameStringMap(change.Attributes, decodeStringMap(row.attributes))
			if attributesChanged {
				attributes, err = encodeStringMap(change.Attributes)
				if err != nil {
					return err
				}
			}
		}
		textChanged := text != row.text
		sectionChanged := !identicalPtr(section, oldSection)
		contentChanged = textChanged || sectionChanged || attributesChanged

		if contentChanged {
			if reason := row.protectionReason(); !isUser && reason != "" {
				return domain.UserProtected(id, "memory "+id+" "+reason+" and cannot be rewritten")
			}
			if textChanged && row.status == string(MemoryActive) {
				var duplicate string
				err := tx.QueryRow(
					"SELECT id FROM memory WHERE category = ? AND status = 'active' AND text = ? AND id != ? LIMIT 1",
					row.category, text, id,
				).Scan(&duplicate)
				if err == nil {
					return domain.InvalidWrite("memory " + duplicate + " in the same category already has exactly this text; merge the two instead")
				}
				if !errors.Is(err, sql.ErrNoRows) {
					return err
				}
			}
			if err := insertMemoryRevision(tx, row, author, timestamp); err != nil {
				return err
			}
			position := row.position
			if sectionChanged {
				position, err = nextMemoryPosition(tx, row.category, section)
				if err != nil {
					return err
				}
			}
			if _, err := tx.Exec(
				"UPDATE memory SET text = ?, section = ?, attributes = ?, position = ?, updated_at = ? WHERE id = ?",
				text, nullString(section), attributes, position, timestamp, id,
			); err != nil {
				return err
			}
			if isUser {
				if _, err := tx.Exec("UPDATE memory SET user_edited_at = ? WHERE id = ?", timestamp, id); err != nil {
					return err
				}
			}
			if textChanged || sectionChanged {
				if _, err := tx.Exec("DELETE FROM memory_fts WHERE rowid = ?", row.seq); err != nil {
					return err
				}
				if _, err := tx.Exec("INSERT INTO memory_fts (rowid, terms) VALUES (?, ?)", row.seq, memoryTerms(text, section)); err != nil {
					return err
				}
			}
			if err := s.fail("memory.after-update"); err != nil {
				return err
			}
		}
		added, err := insertLinks(tx, links, MemoryRef(id), author, timestamp)
		if err != nil {
			return err
		}
		if contentChanged && !isUser {
			_, err = applyRewritePrivacy(tx, InheritedPrivacy(change.Floor), MemoryRef(id))
			return err
		}
		if added > 0 || contentChanged {
			return refreshPrivacy(tx, MemoryRef(id))
		}
		return nil
	})
	if err != nil {
		return false, err
	}
	return contentChanged, nil
}

// RetireMemory 撤下一条记忆：status = retired，行与历史保留。已经撤下的返回 false。受用户修改保护的不能由非用户撤下。
func (s *Store) RetireMemory(ctx context.Context, id string, author domain.WriteAuthor, now time.Time) (bool, error) {
	if err := validateMemoryAuthor(author); err != nil {
		return false, err
	}
	timestamp := toUnix(now)
	retired := false
	err := s.write(ctx, func(tx *sql.Tx) error {
		retired = false
		row, err := writableMemory(tx, id)
		if err != nil {
			return err
		}
		if row.status == string(MemoryRetired) {
			return nil
		}
		if reason := row.protectionReason(); !author.IsUser() && reason != "" {
			return domain.UserProtected(id, "memory "+id+" "+reason+" and cannot be retired")
		}
		if err := insertMemoryRevision(tx, row, author, timestamp); err != nil {
			return err
		}
		if err := s.fail("memory.retire-after-revision"); err != nil {
			return err
		}
		if _, err := tx.Exec("UPDATE memory SET status = 'retired', updated_at = ? WHERE id = ?", timestamp, id); err != nil {
			return err
		}
		if author.IsUser() {
			if _, err := tx.Exec("UPDATE memory SET user_edited_at = ? WHERE id = ?", timestamp, id); err != nil {
				return err
			}
		}
		retired = true
		return nil
	})
	if err != nil {
		return false, err
	}
	return retired, nil
}

// DeleteMemory 删除一条记忆：行、历史版本、全文索引、它发出的关联，以及此前合并进它的那些行（它们是它的旧版本）。
// 受用户修改保护的不能由非用户删除。不存在时返回 false。
func (s *Store) DeleteMemory(ctx context.Context, id string, author domain.WriteAuthor) (bool, error) {
	if err := validateMemoryAuthor(author); err != nil {
		return false, err
	}
	deleted := false
	err := s.write(ctx, func(tx *sql.Tx) error {
		deleted = false
		row, err := scanMemory(tx.QueryRow("SELECT "+memoryColumns+" FROM memory WHERE id = ?", id))
		if errors.Is(err, sql.ErrNoRows) {
			return nil
		}
		if err != nil {
			return err
		}
		if reason := row.protectionReason(); !author.IsUser() && reason != "" {
			return domain.UserProtected(id, "memory "+id+" "+reason+" and cannot be deleted")
		}
		if _, err := deleteMemoryRows(tx, id); err != nil {
			return err
		}
		if err := s.fail("memory.before-delete-commit"); err != nil {
			return err
		}
		deleted = true
		return nil
	})
	if err != nil {
		return false, err
	}
	if deleted {
		if err := s.scrubDerivedContent(ctx, "memory_fts"); err != nil {
			return true, err
		}
	}
	return deleted, nil
}

// ConfirmMemory 是用户确认一条记忆（confirmed_at）。确认过的记忆受用户修改保护。只有用户本人能确认，所以没有写入者参数。
func (s *Store) ConfirmMemory(ctx context.Context, id string, now time.Time) error {
	return s.write(ctx, func(tx *sql.Tx) error {
		if _, err := writableMemory(tx, id); err != nil {
			return err
		}
		_, err := tx.Exec("UPDATE memory SET confirmed_at = ? WHERE id = ?", toUnix(now), id)
		return err
	})
}

// ReorderMemories 调整一个小节内的顺序：orderedIDs 按新的先后排在最前，没有列出的保持原有的相对顺序排在后面。
// 顺序不是内容：不留历史版本，也不受用户修改保护。
func (s *Store) ReorderMemories(ctx context.Context, category string, section *string, orderedIDs []string, author domain.WriteAuthor) error {
	if err := validateMemoryAuthor(author); err != nil {
		return err
	}
	listed := make(map[string]bool, len(orderedIDs))
	for _, id := range orderedIDs {
		if listed[id] {
			return domain.InvalidWrite("duplicate memory id in the new order")
		}
		listed[id] = true
	}
	return s.write(ctx, func(tx *sql.Tx) error {
		current, err := queryStrings(tx, "SELECT id FROM memory WHERE category = ? AND section IS ? ORDER BY position, seq", category, nullString(section))
		if err != nil {
			return err
		}
		inSection := make(map[string]bool, len(current))
		for _, id := range current {
			inSection[id] = true
		}
		for _, id := range orderedIDs {
			if !inSection[id] {
				return domain.InvalidWrite("memory " + id + " is not in this section")
			}
		}
		order := append([]string{}, orderedIDs...)
		for _, id := range current {
			if !listed[id] {
				order = append(order, id)
			}
		}
		for position, id := range order {
			if _, err := tx.Exec("UPDATE memory SET position = ? WHERE id = ?", position, id); err != nil {
				return err
			}
			if position == 0 {
				if err := s.fail("memory.reorder-after-first"); err != nil {
					return err
				}
			}
		}
		return nil
	})
}

// MARK: 合并

// MergeMemories 合并记忆：保留 keeping，其余置为 merged 并指向它；它们的来源关联（去重）与来源日期并入保留的那条。
//
// 任何一方受用户修改保护时，非用户发起的合并被拒绝（domain.ErrUserProtected）；用户发起的不受限，
// 并且保留的那条从此算作用户修改过。合并不改保留的那条的文字：需要改写时另行调用 UpdateMemory。
func (s *Store) MergeMemories(ctx context.Context, keeping string, merging []string, author domain.WriteAuthor, now time.Time) error {
	if err := validateMemoryAuthor(author); err != nil {
		return err
	}
	distinct := make(map[string]bool, len(merging))
	for _, id := range merging {
		distinct[id] = true
	}
	if len(merging) == 0 || len(distinct) != len(merging) || distinct[keeping] {
		return domain.InvalidWrite("merge needs one memory to keep and a distinct, non-empty list of others")
	}
	timestamp := toUnix(now)
	return s.write(ctx, func(tx *sql.Tx) error {
		kept, err := writableMemory(tx, keeping)
		if err != nil {
			return err
		}
		if kept.status != string(MemoryActive) {
			return domain.InvalidWrite("memory " + keeping + " is not active and cannot absorb other memories")
		}
		others := make([]memoryRow, 0, len(merging))
		for _, id := range merging {
			row, err := writableMemory(tx, id)
			if err != nil {
				return err
			}
			others = append(others, row)
		}
		if !author.IsUser() {
			for _, row := range append([]memoryRow{kept}, others...) {
				if reason := row.protectionReason(); reason != "" {
					return domain.UserProtected(row.id, "memory "+row.id+" "+reason+" and cannot be merged")
				}
			}
		}
		days := decodeStrings(kept.sourceDays)
		for i, row := range others {
			id := row.id
			if err := insertMemoryRevision(tx, row, author, timestamp); err != nil {
				return err
			}
			// 保留的那条已经有的终点：只在需要时把角色升为关键证据；没有的整行改到它名下（保留写入者与时间）。
			statements := []struct {
				sql  string
				args []any
			}{
				{`UPDATE link SET role = 'key'
				  WHERE from_kind = 'memory' AND from_id = ?1 AND role != 'key' AND EXISTS (
				      SELECT 1 FROM link o WHERE o.from_kind = 'memory' AND o.from_id = ?2
				        AND o.to_kind = link.to_kind AND o.to_id = link.to_id AND o.role = 'key')`, []any{keeping, id}},
				// 范围的判断是对原来那条的文字做的，换了起点就不再成立；末尾的 refreshPrivacy 按保留的那条的文字重新判断。
				{`UPDATE link SET from_id = ?1, located = 0
				  WHERE from_kind = 'memory' AND from_id = ?2 AND NOT EXISTS (
				      SELECT 1 FROM link k WHERE k.from_kind = 'memory' AND k.from_id = ?1
				        AND k.to_kind = link.to_kind AND k.to_id = link.to_id)`, []any{keeping, id}},
				{"DELETE FROM link WHERE from_kind = 'memory' AND from_id = ?", []any{id}},
				// 与人物的关联同样并到保留的那条上；保留的那条已经有同一个人的行（包括用户解除过的）时以它为准。
				{`INSERT OR IGNORE INTO person_memory (person_id, memory_id, state, created_by, created_at)
				  SELECT person_id, ?1, state, created_by, created_at FROM person_memory WHERE memory_id = ?2`, []any{keeping, id}},
				{"DELETE FROM person_memory WHERE memory_id = ?", []any{id}},
				// 以被并入的那条为依据的人物档案，改为以保留的那条为依据。
				{`INSERT OR IGNORE INTO person_source (person_id, to_kind, to_id, state, created_by, created_at)
				  SELECT person_id, 'memory', ?1, state, created_by, created_at FROM person_source
				  WHERE to_kind = 'memory' AND to_id = ?2`, []any{keeping, id}},
				{"DELETE FROM person_source WHERE to_kind = 'memory' AND to_id = ?", []any{id}},
				{"UPDATE memory SET status = 'merged', merged_into = ?, updated_at = ? WHERE id = ?", []any{keeping, timestamp, id}},
				// 此前合并进它的行直接指向最终保留的那条：按旧标识查找只需要一步。
				{"UPDATE memory SET merged_into = ? WHERE merged_into = ?", []any{keeping, id}},
			}
			for _, st := range statements {
				if _, err := tx.Exec(st.sql, st.args...); err != nil {
					return err
				}
			}
			if i == 0 {
				if err := s.fail("memory.merge-after-first"); err != nil {
					return err
				}
			}
			days = unionStrings(days, decodeStrings(row.sourceDays))
		}
		encodedDays, err := encodeStrings(days)
		if err != nil {
			return err
		}
		if _, err := tx.Exec("UPDATE memory SET source_days = ?, updated_at = ? WHERE id = ?", encodedDays, timestamp, keeping); err != nil {
			return err
		}
		if author.IsUser() {
			if _, err := tx.Exec("UPDATE memory SET user_edited_at = ? WHERE id = ?", timestamp, keeping); err != nil {
				return err
			}
		}
		// 并入的关键证据可能让等级升高。
		return refreshPrivacy(tx, MemoryRef(keeping))
	})
}

// MARK: 读取

// Memory 读取一条记忆。传入被合并掉的旧标识时返回保留的那条（返回的 ID 与传入的不同，即是它的去向）。
// 不存在、或访问主体看不到它时返回 nil（不变式 22）；下游 Agent 在它所在的分区没有授权、云端引擎没有引擎授权时
// 返回 domain.ErrAccessDenied。
func (s *Store) Memory(ctx context.Context, principal domain.Principal, id string) (*MemoryRecord, error) {
	var record *MemoryRecord
	err := s.read(ctx, func(tx *sql.Tx) error {
		row, ok, err := memoryRowResolving(tx, id)
		if err != nil || !ok {
			return err
		}
		vis, err := visibilityFor(tx, principal, domain.ScopeMemory(row.category))
		if err != nil {
			return err
		}
		if !vis.allows(row.level, sql.NullInt64{}) {
			return nil
		}
		r := row.record()
		record = &r
		return nil
	})
	if err != nil {
		return nil, err
	}
	return record, nil
}

// SearchMemories 按分区、小节、状态、关键词检索记忆；默认只返回有效（active）的。
//
// 带关键词时按相关度排序（memory_fts 的 BM25），否则按 query.Order（默认是分区、小节与小节内的顺序）。
// 下游 Agent 跨多个分区时只得到有授权的分区，一个都没有授权时返回 domain.ErrAccessDenied，并且只读得到已分类、不超过上限的记忆。
// Amai 自己的引擎读得到 L4 之外的全部（包括未分类的）；L4 只有用户本人可见。
func (s *Store) SearchMemories(ctx context.Context, principal domain.Principal, query MemoryQuery) ([]MemoryRecord, error) {
	categories := query.Categories
	if len(categories) == 0 {
		categories = memoryCategories
	}
	statuses := map[string]bool{}
	for _, status := range query.Statuses {
		statuses[string(status)] = true
	}
	searchable := query.Limit > 0 && len(statuses) > 0
	expression, hasExpression := "", false
	if keywords := strings.TrimSpace(query.Keywords); keywords != "" {
		expression, hasExpression = FullTextExpression(keywords, query.Match)
		// 关键词全是停用词或符号：没有可检索的词，返回空，而不是退化成不带关键词的查询。
		if !hasExpression {
			searchable = false
		}
	}
	var out []MemoryRecord
	err := s.read(ctx, func(tx *sql.Tx) error {
		// 先判定授权：没有授权的主体得到的是明确的拒绝，即使这次查询本来就不会有结果。
		visibilities, err := memoryVisibilities(tx, principal, categories, true)
		if err != nil || !searchable {
			return err
		}
		var perCategory []string
		var args []any
		for _, category := range categories {
			vis, ok := visibilities[category]
			if !ok {
				continue
			}
			levelSQL, levelArgs := vis.condition("m.privacy_level", noTopics)
			perCategory = append(perCategory, "(m.category = ? AND "+levelSQL+")")
			args = append(args, category)
			args = append(args, levelArgs...)
		}
		conditions := []string{"(" + strings.Join(perCategory, " OR ") + ")"}
		statusValues := sortedKeys(statuses)
		conditions = append(conditions, "m.status IN ("+placeholders(len(statusValues))+")")
		args = append(args, anySlice(statusValues)...)
		if query.Section != nil {
			conditions = append(conditions, "m.section = ?")
			args = append(args, *query.Section)
		}
		var sqlText string
		if hasExpression {
			conditions = append(conditions, "memory_fts MATCH ?")
			args = append(args, expression)
			sqlText = `SELECT ` + memorySelect + ` FROM memory_fts JOIN memory m ON m.seq = memory_fts.rowid
			           WHERE ` + strings.Join(conditions, " AND ") + `
			           ORDER BY memory_fts.rank, m.seq LIMIT ? OFFSET ?`
		} else {
			order := "m.category, m.section IS NOT NULL, m.section, m.position, m.seq"
			if query.Order == MemoryOrderRecentlyUpdated {
				order = "m.updated_at DESC, m.seq DESC"
			}
			sqlText = `SELECT ` + memorySelect + ` FROM memory m WHERE ` + strings.Join(conditions, " AND ") + `
			           ORDER BY ` + order + ` LIMIT ? OFFSET ?`
		}
		args = append(args, query.Limit, max(0, query.Offset))
		rows, err := queryRows(tx, scanMemoryRows, sqlText, args...)
		if err != nil {
			return err
		}
		for _, row := range rows {
			out = append(out, row.record())
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	return out, nil
}

// MemoryRevisions 返回一条记忆的历史版本，从旧到新。历史里可能有用户已经改掉的内容，只有用户本人可读（不变式 26）。
func (s *Store) MemoryRevisions(ctx context.Context, principal domain.Principal, id string) ([]MemoryRevision, error) {
	if err := requireOwner(principal, "memory_revision"); err != nil {
		return nil, err
	}
	var out []MemoryRevision
	err := s.read(ctx, func(tx *sql.Tx) error {
		var err error
		out, err = queryRows(tx, func(rows *sql.Rows) (MemoryRevision, error) {
			var r MemoryRevision
			var attributes, status string
			var section sql.NullString
			var changedAt float64
			err := rows.Scan(&r.MemoryID, &r.Text, &attributes, &section, &status, &r.ChangedBy, &changedAt)
			r.Attributes = decodeStringMap(attributes)
			r.Section = stringPointer(section)
			r.Status = parseMemoryStatus(status)
			r.ChangedAt = fromUnix(changedAt)
			return r, err
		}, "SELECT memory_id, text, attributes, section, status, changed_by, changed_at FROM memory_revision WHERE memory_id = ? ORDER BY id", id)
		return err
	})
	if err != nil {
		return nil, err
	}
	return out, nil
}

// MARK: 内部

func validateMemoryText(text string) error {
	if strings.TrimSpace(text) == "" {
		return domain.InvalidWrite("memory text is empty")
	}
	return rejectNUL(text, "text")
}

func validateSection(section *string) error {
	if section != nil && *section == "" {
		return domain.InvalidWrite("section is an empty string; pass nil for no section")
	}
	return rejectNULPtr(section, "section")
}

// memoryTerms 是写进 memory_fts 的检索词：文字与小节名各自分词。
func memoryTerms(text string, section *string) string {
	if section == nil {
		return indexTerms(text)
	}
	return indexTerms(text, *section)
}

func nextMemoryPosition(tx *sql.Tx, category string, section *string) (int, error) {
	var position int
	err := tx.QueryRow(
		"SELECT COALESCE(MAX(position), -1) + 1 FROM memory WHERE category = ? AND section IS ?", category, nullString(section),
	).Scan(&position)
	return position, err
}

// writableMemory：要修改的记忆必须存在，且没有被合并掉（说明里给出去向，调用方可以改为操作保留的那条）。
func writableMemory(q querier, id string) (memoryRow, error) {
	row, err := scanMemory(q.QueryRow("SELECT "+memoryColumns+" FROM memory WHERE id = ?", id))
	if errors.Is(err, sql.ErrNoRows) {
		return row, domain.NotFound("memory", id)
	}
	if err != nil {
		return row, err
	}
	if row.mergedInto.Valid {
		return row, domain.InvalidWrite("memory " + id + " was merged into " + row.mergedInto.String)
	}
	return row, nil
}

// memoryRowResolving 按标识取一条记忆；被合并掉的换成保留的那条。
func memoryRowResolving(q querier, id string) (memoryRow, bool, error) {
	row, err := scanMemory(q.QueryRow("SELECT "+memoryColumns+" FROM memory WHERE id = ?", id))
	if errors.Is(err, sql.ErrNoRows) {
		return row, false, nil
	}
	if err != nil {
		return row, false, err
	}
	// 合并时已经把链压平，正常只需要一步；上限只是防止数据异常时绕圈。
	for hops := 0; row.mergedInto.Valid && hops < 8; hops++ {
		next, err := scanMemory(q.QueryRow("SELECT "+memoryColumns+" FROM memory WHERE id = ?", row.mergedInto.String))
		if errors.Is(err, sql.ErrNoRows) {
			return row, false, nil
		}
		if err != nil {
			return row, false, err
		}
		row = next
	}
	return row, true, nil
}

func insertMemoryRevision(tx *sql.Tx, row memoryRow, author domain.WriteAuthor, timestamp float64) error {
	_, err := tx.Exec(
		`INSERT INTO memory_revision (memory_id, text, attributes, section, status, changed_by, changed_at)
		 VALUES (?, ?, ?, ?, ?, ?, ?)`,
		row.id, row.text, row.attributes, row.section, row.status, author.StorageValue(), timestamp)
	return err
}

// MARK: 记忆管理界面与导出需要的查询（对应 AmaiDatabase+MemoryManagement.swift）。全部只读，只给用户本人。

// BlockEvidenceOf 返回一个内容块与它最近出现的那条感知数据。块不存在时返回 nil。只给用户本人。
func (s *Store) BlockEvidenceOf(ctx context.Context, principal domain.Principal, id int64) (*BlockEvidence, error) {
	if err := requireOwner(principal, "block_evidence"); err != nil {
		return nil, err
	}
	var out *BlockEvidence
	err := s.read(ctx, func(tx *sql.Tx) error {
		evidence := BlockEvidence{}
		var level sql.NullInt64
		err := tx.QueryRow("SELECT id, text, privacy_level FROM block WHERE id = ?", id).Scan(&evidence.BlockID, &evidence.Text, &level)
		if errors.Is(err, sql.ErrNoRows) {
			return nil
		}
		if err != nil {
			return err
		}
		evidence.PrivacyLevel = levelPointer(level)
		var observationID string
		var wallTime float64
		var appName, title sql.NullString
		err = tx.QueryRow(
			`SELECT o.id, o.wall_time, x.app_name, x.window_title
			 FROM content_block cb
			 JOIN observation o ON o.text_content_id = cb.content_id OR o.ax_content_id = cb.content_id
			 JOIN context x ON x.id = o.context_id
			 WHERE cb.block_id = ?
			 ORDER BY o.wall_time DESC LIMIT 1`, id,
		).Scan(&observationID, &wallTime, &appName, &title)
		switch {
		case errors.Is(err, sql.ErrNoRows):
		case err != nil:
			return err
		default:
			at := fromUnix(wallTime)
			evidence.ObservationID, evidence.WallTime = &observationID, &at
			evidence.AppName, evidence.WindowTitle = stringPointer(appName), stringPointer(title)
		}
		out = &evidence
		return nil
	})
	if err != nil {
		return nil, err
	}
	return out, nil
}

// MergedMemories 返回此前被合并进 id 的那些记忆（status = merged）。删除 id 时它们会一并删除，界面在确认前列出数量。只给用户本人。
func (s *Store) MergedMemories(ctx context.Context, principal domain.Principal, id string) ([]MemoryRecord, error) {
	if err := requireOwner(principal, "memory_merged"); err != nil {
		return nil, err
	}
	var out []MemoryRecord
	err := s.read(ctx, func(tx *sql.Tx) error {
		rows, err := queryRows(tx, scanMemoryRows, "SELECT "+memoryColumns+" FROM memory WHERE merged_into = ? ORDER BY seq", id)
		if err != nil {
			return err
		}
		for _, row := range rows {
			out = append(out, row.record())
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	return out, nil
}

// AllEvidenceLinks 返回全部来源关联，按起点分组（关键证据在前）。只有标识、角色与状态，不含证据的内容。
// 只给用户本人（用于导出）。
func (s *Store) AllEvidenceLinks(ctx context.Context, principal domain.Principal) (map[DerivedRef][]EvidenceLink, error) {
	if err := requireOwner(principal, "link"); err != nil {
		return nil, err
	}
	result := map[DerivedRef][]EvidenceLink{}
	err := s.read(ctx, func(tx *sql.Tx) error {
		rows, err := queryRows(tx, func(rows *sql.Rows) (linkRow, error) {
			var r linkRow
			err := rows.Scan(&r.fromKind, &r.fromID, &r.toKind, &r.toID, &r.role, &r.state, &r.createdBy, &r.createdAt)
			return r, err
		},
			`SELECT from_kind, from_id, to_kind, to_id, role, state, created_by, created_at FROM link
			 ORDER BY from_kind, from_id, role = 'key' DESC, created_at, to_kind, to_id`)
		if err != nil {
			return err
		}
		for _, row := range rows {
			var source DerivedRef
			switch row.fromKind {
			case "memory":
				source = MemoryRef(row.fromID)
			case "activity":
				source = ActivityRef(row.fromID)
			default:
				continue
			}
			link, ok := row.evidenceLink()
			if !ok {
				continue
			}
			result[source] = append(result[source], link)
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	return result, nil
}

// sortMemoriesByRecency：最近有变化的在前，时间相同的按标识倒序（Swift 的 (updatedAt, id) > (updatedAt, id)）。
func sortMemoriesByRecency(records []MemoryRecord) {
	sort.SliceStable(records, func(i, j int) bool {
		if !records[i].UpdatedAt.Equal(records[j].UpdatedAt) {
			return records[i].UpdatedAt.After(records[j].UpdatedAt)
		}
		return records[i].ID > records[j].ID
	})
}
