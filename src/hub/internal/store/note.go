package store

import (
	"context"
	"database/sql"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 笔记是用户手写的自由内容（旧 Markdown 记忆里系统区块之外的全部内容、daily 里写在时间线之外的内容）。
// 只有用户本人与导入可以写（不变式 42）；正文逐字节保存，存储层不做任何规范化、裁剪或换行转换。
// 笔记不是派生数据：没有来源关联，等级不继承、不传播。没有等级的笔记 Amai 自己的引擎读得到，下游 Agent 读不到。
// 对应 AmaiDatabase+Notes.swift。

// CreateNote 新建一条笔记，排在所在范围的末尾。返回稳定标识（n- 加 8 位十六进制）。
// privacy 为 nil 时笔记没有等级，下游 Agent 读不到；导入时按规则给初值，用户新建时可以直接给出自己选的等级。
// L4（不发给云端模型）只有用户本人能给。
func (s *Store) CreateNote(
	ctx context.Context, scope NoteScope, body string, privacy *domain.PrivacyVerdict, author NoteAuthor, now time.Time,
) (string, error) {
	if !author.valid() {
		return "", domain.InvalidWrite("notes can only be written by the user or an import")
	}
	if err := validateNoteScope(scope); err != nil {
		return "", err
	}
	if IsDigestOrigin(string(author)) && !scope.day {
		return "", domain.InvalidWrite("a day digest belongs to a day, not to a memory category")
	}
	var verdict storedVerdict
	if privacy != nil {
		if err := validPrivacyWrite(privacy.Level, privacy.Basis); err != nil {
			return "", err
		}
		if privacy.Basis.IsUser() && author != NoteAuthorUser {
			return "", domain.InvalidWrite("only the user can set a privacy level with basis 'user'")
		}
		if privacy.Level != nil && *privacy.Level == domain.CloudProhibited && author != NoteAuthorUser && !privacy.Basis.IsCloudCheck() {
			return "", domain.InvalidWrite("L4 comes only from the local cloud-prohibition check or from the user")
		}
		verdict = verdictColumns(privacy)
	}
	timestamp := toUnix(now)
	var id string
	err := s.write(ctx, func(tx *sql.Tx) error {
		var err error
		id, err = newIdentifier(tx, "n-", "note")
		if err != nil {
			return err
		}
		var position int
		if err := tx.QueryRow("SELECT COALESCE(MAX(position), -1) + 1 FROM note WHERE scope = ?", scope.StorageValue()).Scan(&position); err != nil {
			return err
		}
		// 正文按字节保存（BLOB）：SQLite 不会改动它。
		_, err = tx.Exec(
			`INSERT INTO note (id, scope, body, position, origin, privacy_level, privacy_basis, created_at, updated_at)
			 VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)`,
			id, scope.StorageValue(), []byte(body), position, string(author), verdict.level, verdict.basis, timestamp, timestamp)
		return err
	})
	if err != nil {
		return "", err
	}
	return id, nil
}

// UpdateNote 替换一条笔记的正文。笔记不留历史版本：旧的正文被覆盖。
func (s *Store) UpdateNote(ctx context.Context, id, body string, author NoteAuthor, now time.Time) error {
	if !author.valid() {
		return domain.InvalidWrite("notes can only be written by the user or an import")
	}
	return s.write(ctx, func(tx *sql.Tx) error {
		res, err := tx.Exec("UPDATE note SET body = ?1, updated_at = ?2, topics = CASE WHEN body = ?1 THEN topics END WHERE id = ?3", []byte(body), toUnix(now), id)
		if err != nil {
			return err
		}
		if n, _ := res.RowsAffected(); n == 0 {
			return domain.NotFound("note", id)
		}
		return nil
	})
}

// DeleteNote 删除一条笔记。不存在时返回 false。
func (s *Store) DeleteNote(ctx context.Context, id string, author NoteAuthor) (bool, error) {
	if !author.valid() {
		return false, domain.InvalidWrite("notes can only be written by the user or an import")
	}
	deleted := false
	err := s.write(ctx, func(tx *sql.Tx) error {
		res, err := tx.Exec("DELETE FROM note WHERE id = ?", id)
		if err != nil {
			return err
		}
		n, _ := res.RowsAffected()
		deleted = n > 0
		return nil
	})
	if err != nil {
		return false, err
	}
	if deleted {
		// 笔记不进全文索引：只需要让被删的正文不再留在 WAL 里。
		if err := s.scrubDerivedContent(ctx); err != nil {
			return true, err
		}
	}
	return deleted, nil
}

const noteColumns = "id, scope, body, position, origin, privacy_level, privacy_basis, topics, created_at, updated_at"

func scanNote(rows *sql.Rows) (*NoteRecord, error) {
	var n NoteRecord
	var scope string
	var body []byte
	var level, topics sql.NullInt64
	var basis sql.NullString
	var createdAt, updatedAt float64
	if err := rows.Scan(&n.ID, &scope, &body, &n.Position, &n.Origin, &level, &basis, &topics, &createdAt, &updatedAt); err != nil {
		return nil, err
	}
	parsed, ok := ParseNoteScope(scope)
	if !ok {
		// 认不出范围的行不返回（与 Swift 相同）。
		return nil, nil
	}
	n.Scope, n.Body = parsed, string(body)
	n.PrivacyLevel, n.PrivacyBasis = levelPointer(level), basisPointer(basis)
	n.Topics = topicsPointer(topics)
	n.CreatedAt, n.UpdatedAt = fromUnix(createdAt), fromUnix(updatedAt)
	return &n, nil
}

func collectNotes(q querier, query string, args ...any) ([]NoteRecord, error) {
	rows, err := queryRows(q, scanNote, query, args...)
	if err != nil {
		return nil, err
	}
	var out []NoteRecord
	for _, n := range rows {
		if n != nil {
			out = append(out, *n)
		}
	}
	return out, nil
}

// Notes 返回一个范围里的笔记，按顺序。访问范围与所在位置相同：分区的笔记按该分区的授权，某一天的笔记按活动记录的授权。
// 下游 Agent 没有对应授权（或云端引擎没有引擎授权）时返回 domain.ErrAccessDenied；
// 没有等级的笔记对下游 Agent 不可见；L4 只有用户本人可见。
func (s *Store) Notes(ctx context.Context, principal domain.Principal, scope NoteScope) ([]NoteRecord, error) {
	var out []NoteRecord
	err := s.read(ctx, func(tx *sql.Tx) error {
		vis, err := visibilityFor(tx, principal, scope.accessScope())
		if err != nil {
			return err
		}
		// 分区的笔记不看类别：那里 vis 没有类别限制。每天的笔记按整条判断，不按句拆开。
		levelSQL, levelArgs := vis.condition("privacy_level", "topics")
		out, err = collectNotes(tx, "SELECT "+noteColumns+" FROM note WHERE scope = ? AND "+levelSQL+" ORDER BY position, id",
			append([]any{scope.StorageValue()}, levelArgs...)...)
		return err
	})
	if err != nil {
		return nil, err
	}
	return out, nil
}

// AllNotes 返回全部范围的笔记（各分区与每一天），按范围、顺序。只给用户本人（用于导出，不变式 26）。
// 对应 AmaiDatabase+MemoryManagement.swift 的 allNotes。
func (s *Store) AllNotes(ctx context.Context, principal domain.Principal) ([]NoteRecord, error) {
	if err := requireOwner(principal, "note"); err != nil {
		return nil, err
	}
	var out []NoteRecord
	err := s.read(ctx, func(tx *sql.Tx) error {
		var err error
		out, err = collectNotes(tx, "SELECT "+noteColumns+" FROM note ORDER BY scope, position, id")
		return err
	})
	if err != nil {
		return nil, err
	}
	return out, nil
}

func validateNoteScope(scope NoteScope) error {
	if scope.day {
		if !isDay(scope.name) {
			return domain.InvalidWrite("note day is not yyyy-MM-dd")
		}
		return nil
	}
	if !isMemoryCategory(scope.name) {
		return domain.InvalidWrite("unknown memory category")
	}
	return nil
}
