package store

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 人物档案的合并（ADR-0016，不变式 50）。对应 AmaiDatabase+PersonMerge.swift（removePeopleSchema 不移植）。
//
//   - **只有用户能合并**。Agent 只能提出建议（ProposePersonMerge），由用户在界面上确认或否决。
//   - **合并可以撤销**：被并入的档案连同它名下的关联与来源原样留着，只是状态变成 merged；
//     撤销把状态改回来，两份档案各自回到合并前的样子。合并之后新建立的关联留在保留的那份上。
//   - **否决与撤销会被记住**：之后不能再对这两份档案提出合并建议。

// personMergeSnapshot 是撤销时要还原的东西（person_merge.snapshot 的 JSON）。
type personMergeSnapshot struct {
	// Reparented：合并之前就已经并入"被并入的那份"的旧档案：合并时改为直接指向保留的那份，撤销时指回去。
	Reparented []string `json:"reparented"`
}

const personMergeColumns = "id, kept_id, merged_id, status, proposed_by, reason, created_at, resolved_at"

func scanPersonMerge(row rowScanner) (PersonMergeRecord, error) {
	var r PersonMergeRecord
	var status string
	var reason sql.NullString
	var createdAt float64
	var resolvedAt sql.NullFloat64
	err := row.Scan(&r.ID, &r.KeptID, &r.MergedID, &status, &r.ProposedBy, &reason, &createdAt, &resolvedAt)
	r.Status = parsePersonMergeStatus(status)
	r.Reason = stringPointer(reason)
	r.CreatedAt, r.ResolvedAt = fromUnix(createdAt), nullTime(resolvedAt)
	return r, err
}

func requiredPersonMerge(q querier, id int64) (PersonMergeRecord, error) {
	record, err := scanPersonMerge(q.QueryRow("SELECT "+personMergeColumns+" FROM person_merge WHERE id = ?", id))
	if errors.Is(err, sql.ErrNoRows) {
		return record, domain.NotFound("person_merge", strconv.FormatInt(id, 10))
	}
	return record, err
}

const personPairSQL = "((kept_id = ? AND merged_id = ?) OR (kept_id = ? AND merged_id = ?))"

// MARK: 建议

// ProposePersonMerge 提出把 merging 并入 keeping。不改动任何档案。同一对档案已有待确认的建议时返回它。
//
// 用户否决过这一对、或撤销过这一对的合并时拒绝（domain.ErrUserProtected）：用户已经判断他们是不同的人。
// 查重与写入在同一个写事务里。
func (s *Store) ProposePersonMerge(
	ctx context.Context, keeping, merging string, reason *string, author domain.WriteAuthor, now time.Time,
) (PersonMergeRecord, error) {
	if err := validateMemoryAuthor(author); err != nil {
		return PersonMergeRecord{}, err
	}
	var storedReason any
	if reason != nil {
		trimmed := strings.TrimSpace(*reason)
		if err := rejectNUL(trimmed, "reason"); err != nil {
			return PersonMergeRecord{}, err
		}
		if trimmed != "" {
			storedReason = trimmed
		}
	}
	var record PersonMergeRecord
	err := s.write(ctx, func(tx *sql.Tx) error {
		keptRow, err := writablePerson(tx, keeping)
		if err != nil {
			return err
		}
		mergedRow, err := writablePerson(tx, merging)
		if err != nil {
			return err
		}
		kept, merged := keptRow.id, mergedRow.id
		if kept == merged {
			return domain.InvalidWrite("a person cannot be merged into itself")
		}
		pair := []any{kept, merged, merged, kept}
		distinct, err := existsRow(tx, "SELECT 1 FROM person_merge WHERE "+personPairSQL+" AND status IN ('rejected', 'undone')", pair...)
		if err != nil {
			return err
		}
		if distinct {
			return domain.UserProtected(kept,
				"the user decided that persons "+kept+" and "+merged+" are different people; do not propose merging them again")
		}
		existing, err := scanPersonMerge(tx.QueryRow(
			"SELECT "+personMergeColumns+" FROM person_merge WHERE "+personPairSQL+" AND status = 'proposed' ORDER BY id LIMIT 1", pair...))
		if err == nil {
			record = existing
			return nil
		}
		if !errors.Is(err, sql.ErrNoRows) {
			return err
		}
		res, err := tx.Exec(
			`INSERT INTO person_merge (kept_id, merged_id, status, proposed_by, reason, created_at)
			 VALUES (?, ?, 'proposed', ?, ?, ?)`, kept, merged, author.StorageValue(), storedReason, toUnix(now))
		if err != nil {
			return err
		}
		id, err := res.LastInsertId()
		if err != nil {
			return err
		}
		record, err = requiredPersonMerge(tx, id)
		return err
	})
	if err != nil {
		return PersonMergeRecord{}, err
	}
	return record, nil
}

// RejectPersonMerge 是用户否决一条待确认的建议：这两份档案是不同的人。
func (s *Store) RejectPersonMerge(ctx context.Context, id int64, now time.Time) error {
	return s.write(ctx, func(tx *sql.Tx) error {
		res, err := tx.Exec("UPDATE person_merge SET status = 'rejected', resolved_at = ? WHERE id = ? AND status = 'proposed'", toUnix(now), id)
		if err != nil {
			return err
		}
		if n, _ := res.RowsAffected(); n == 0 {
			return domain.NotFound("person_merge", strconv.FormatInt(id, 10))
		}
		return nil
	})
}

// MARK: 合并与撤销

// MergePeople 把 merging 并入 keeping。只有用户能做（界面上确认一条建议，或自己选两份档案合并）。
//
// 保留的那份名称不变；被并入的那份的名称、别名成为它的别名，它没有的属性补上，关联的记忆与来源并在一起显示。
// 被并入的那份等级更高时，保留的那份抬到同样的等级。proposal 是被确认的那条建议；为 nil 时新记一条。
func (s *Store) MergePeople(
	ctx context.Context, keeping, merging string, author domain.WriteAuthor, proposal *int64, now time.Time,
) (PersonMergeRecord, error) {
	if !author.IsUser() {
		return PersonMergeRecord{}, domain.InvalidWrite("only the user can merge people; propose the merge instead")
	}
	timestamp := toUnix(now)
	var record PersonMergeRecord
	err := s.write(ctx, func(tx *sql.Tx) error {
		keptRow, err := writablePerson(tx, keeping)
		if err != nil {
			return err
		}
		mergedRow, err := writablePerson(tx, merging)
		if err != nil {
			return err
		}
		kept, merged := keptRow.id, mergedRow.id
		if kept == merged {
			return domain.InvalidWrite("a person cannot be merged into itself")
		}
		// 合并之前算好被并入那份此刻的等级（之后它不再是独立的档案）。
		mergedFamily, err := personFamilyRows(tx, merged)
		if err != nil {
			return err
		}
		mergedLevel, err := effectivePersonLevel(tx, mergedRow, mergedFamily)
		if err != nil {
			return err
		}
		snapshot := personMergeSnapshot{Reparented: []string{}}
		reparented, err := queryStrings(tx, "SELECT id FROM person WHERE merged_into = ? ORDER BY seq", merged)
		if err != nil {
			return err
		}
		snapshot.Reparented = append(snapshot.Reparented, reparented...)
		// 先让旧档案直接指向最终保留的那份，再改被并入的这一份：读取时只需要一层。
		if _, err := tx.Exec("UPDATE person SET merged_into = ? WHERE merged_into = ?", kept, merged); err != nil {
			return err
		}
		if _, err := tx.Exec("UPDATE person SET status = 'merged', merged_into = ?, updated_at = ? WHERE id = ?", kept, timestamp, merged); err != nil {
			return err
		}
		if err := s.fail("person.merge-after-status"); err != nil {
			return err
		}
		if _, err := tx.Exec("UPDATE person SET updated_at = ? WHERE id = ?", timestamp, kept); err != nil {
			return err
		}
		// 保留的那份等级是继承的：读取时已经把旧档案的下限、等级与来源并进来。
		// 是用户（或规则）给定的：旧档案此刻的等级更高时抬到同样的等级——它的名称与别名现在显示在这份档案上。
		if !keptRow.inherited() && levelRank(mergedLevel) > levelRank(keptRow.level) {
			if _, err := tx.Exec("UPDATE person SET privacy_level = ?, privacy_basis = COALESCE(privacy_basis, ?) WHERE id = ?",
				mergedLevel, mergedRow.basis, kept); err != nil {
				return err
			}
		}
		if err := reindexPerson(tx, kept); err != nil {
			return err
		}
		encoded, err := encodeJSON(snapshot)
		if err != nil {
			return err
		}
		var recordID int64
		confirmed := false
		if proposal != nil {
			confirmed, err = existsRow(tx, "SELECT 1 FROM person_merge WHERE id = ? AND status = 'proposed'", *proposal)
			if err != nil {
				return err
			}
		}
		if confirmed {
			if _, err := tx.Exec(
				"UPDATE person_merge SET kept_id = ?, merged_id = ?, status = 'merged', snapshot = ?, resolved_at = ? WHERE id = ?",
				kept, merged, encoded, timestamp, *proposal,
			); err != nil {
				return err
			}
			recordID = *proposal
		} else {
			res, err := tx.Exec(
				`INSERT INTO person_merge (kept_id, merged_id, status, proposed_by, snapshot, created_at, resolved_at)
				 VALUES (?, ?, 'merged', 'user', ?, ?, ?)`, kept, merged, encoded, timestamp, timestamp)
			if err != nil {
				return err
			}
			recordID, err = res.LastInsertId()
			if err != nil {
				return err
			}
		}
		// 这一对之间其余待确认的建议已经没有意义。
		if _, err := tx.Exec(
			"DELETE FROM person_merge WHERE status = 'proposed' AND id != ? AND "+personPairSQL, recordID, kept, merged, merged, kept,
		); err != nil {
			return err
		}
		record, err = requiredPersonMerge(tx, recordID)
		return err
	})
	if err != nil {
		return PersonMergeRecord{}, err
	}
	return record, nil
}

// UndoPersonMerge 撤销一次合并：被并入的那份恢复成独立的档案，连同它原有的名称、别名、属性、关联与来源。
// 合并之后新建立的关联与对保留那份的修改留在保留的那份上。只有用户能做。
func (s *Store) UndoPersonMerge(ctx context.Context, id int64, now time.Time) error {
	timestamp := toUnix(now)
	return s.write(ctx, func(tx *sql.Tx) error {
		var status, merged string
		var snapshotText sql.NullString
		err := tx.QueryRow("SELECT status, merged_id, snapshot FROM person_merge WHERE id = ?", id).Scan(&status, &merged, &snapshotText)
		if errors.Is(err, sql.ErrNoRows) || (err == nil && status != string(PersonMergeMerged)) {
			return domain.NotFound("person_merge", strconv.FormatInt(id, 10))
		}
		if err != nil {
			return err
		}
		var destination sql.NullString
		err = tx.QueryRow("SELECT merged_into FROM person WHERE id = ?", merged).Scan(&destination)
		if errors.Is(err, sql.ErrNoRows) || (err == nil && !destination.Valid) {
			return domain.InvalidWrite("person " + merged + " is no longer merged")
		}
		if err != nil {
			return err
		}
		var snapshot personMergeSnapshot
		if snapshotText.Valid {
			// 解不出来的快照按空处理（与 Swift 相同）。
			if json.Unmarshal([]byte(snapshotText.String), &snapshot) != nil {
				snapshot = personMergeSnapshot{}
			}
		}
		if _, err := tx.Exec("UPDATE person SET status = 'active', merged_into = NULL, updated_at = ? WHERE id = ?", timestamp, merged); err != nil {
			return err
		}
		if err := s.fail("person.undo-after-status"); err != nil {
			return err
		}
		// 合并之前就属于它的旧档案跟着回去（仍然处于被并入状态的那些）。
		for _, old := range snapshot.Reparented {
			if _, err := tx.Exec(
				"UPDATE person SET merged_into = ? WHERE id = ? AND status = 'merged' AND merged_into = ?", merged, old, destination.String,
			); err != nil {
				return err
			}
		}
		if _, err := tx.Exec("UPDATE person SET updated_at = ? WHERE id = ?", timestamp, destination.String); err != nil {
			return err
		}
		if _, err := tx.Exec("UPDATE person_merge SET status = 'undone', resolved_at = ? WHERE id = ?", timestamp, id); err != nil {
			return err
		}
		if err := reindexPerson(tx, destination.String); err != nil {
			return err
		}
		return reindexPerson(tx, merged)
	})
}

// MARK: 读取

// PersonMerges 返回合并建议与合并记录，新的在前。里面有 Agent 写的理由，只有用户本人可读。
// statuses 为空时没有结果（Swift 的默认值是只看待确认的）；involving 非 nil 时只看涉及这份档案的。
func (s *Store) PersonMerges(
	ctx context.Context, principal domain.Principal, statuses []PersonMergeStatus, involving *string,
) ([]PersonMergeRecord, error) {
	if err := requireOwner(principal, "person_merge"); err != nil {
		return nil, err
	}
	distinct := map[string]bool{}
	for _, status := range statuses {
		distinct[string(status)] = true
	}
	if len(distinct) == 0 {
		return nil, nil
	}
	values := make([]string, 0, len(distinct))
	for value := range distinct {
		values = append(values, value)
	}
	sort.Strings(values)
	var out []PersonMergeRecord
	err := s.read(ctx, func(tx *sql.Tx) error {
		conditions := []string{"status IN (" + placeholders(len(values)) + ")"}
		args := anySlice(values)
		if involving != nil {
			id := canonicalOrRaw(*involving)
			conditions = append(conditions, "(kept_id = ? OR merged_id = ?)")
			args = append(args, id, id)
		}
		var err error
		out, err = queryRows(tx, func(rows *sql.Rows) (PersonMergeRecord, error) { return scanPersonMerge(rows) },
			"SELECT "+personMergeColumns+" FROM person_merge WHERE "+strings.Join(conditions, " AND ")+" ORDER BY id DESC", args...)
		return err
	})
	if err != nil {
		return nil, err
	}
	return out, nil
}

// ProfilesMergedInto 返回此前并入这份档案的旧档案，各自合并之前**自己的**名称、别名与属性
// （Person 会把旧标识换成保留的那份，读不到这些）。按并入的先后。只有用户本人可读；档案不存在时为空。
func (s *Store) ProfilesMergedInto(ctx context.Context, principal domain.Principal, id string) ([]PersonRecord, error) {
	if err := requireOwner(principal, "person_merge"); err != nil {
		return nil, err
	}
	out := []PersonRecord{}
	err := s.read(ctx, func(tx *sql.Tx) error {
		kept, ok, err := personRowResolving(tx, id)
		if err != nil || !ok {
			return err
		}
		family, err := personFamilyRows(tx, kept.id)
		if err != nil {
			return err
		}
		for _, member := range family {
			if member.id == kept.id {
				continue
			}
			// 这里的等级是保存的那一列，不是读取时算出的有效等级（与 Swift 相同）。
			out = append(out, personRecordOf(member, CleanPersonAliases(decodeStrings(member.aliases), member.displayName),
				decodeStringMap(member.attributes), []string{}, member.level, PersonMerged))
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	return out, nil
}

// PeopleMarkedDistinct 报告这两份档案之间是否有过被用户否决的建议或被撤销的合并（用户认为是不同的人）。
// 不含内容，写入方可以查。
func (s *Store) PeopleMarkedDistinct(ctx context.Context, a, b string) (bool, error) {
	first, second := canonicalOrRaw(a), canonicalOrRaw(b)
	var distinct bool
	err := s.read(ctx, func(tx *sql.Tx) error {
		var err error
		distinct, err = existsRow(tx,
			"SELECT 1 FROM person_merge WHERE status IN ('rejected', 'undone') AND "+personPairSQL, first, second, second, first)
		return err
	})
	return distinct, err
}
