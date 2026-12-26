package store

import (
	"context"
	"database/sql"
	"errors"
	"strings"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/textrules"
)

// 活动记录：写入、用户修改保护、与墓碑重叠不写、读取与检索（不变式 35、36、44）。对应 AmaiDatabase+Activities.swift。

const activityColumns = `seq, id, day, start_time, end_time, title, summary, category, apps, confidence, origin, status,
	user_edited_at, privacy_level, privacy_basis, topics, topic_parts, created_at, updated_at`

type activityRow struct {
	seq                      int64
	id, day                  string
	start, end               float64
	title, summary, category string
	apps                     string
	confidence               sql.NullFloat64
	origin, status           string
	userEditedAt             sql.NullFloat64
	level                    sql.NullInt64
	basis                    sql.NullString
	topics                   sql.NullInt64
	parts                    sql.NullString
	createdAt, updatedAt     float64
	// trimmed：按类别去掉过句子（visibleActivity）。
	trimmed bool
}

func scanActivity(row rowScanner) (activityRow, error) {
	var a activityRow
	err := row.Scan(&a.seq, &a.id, &a.day, &a.start, &a.end, &a.title, &a.summary, &a.category, &a.apps, &a.confidence,
		&a.origin, &a.status, &a.userEditedAt, &a.level, &a.basis, &a.topics, &a.parts, &a.createdAt, &a.updatedAt)
	return a, err
}

func scanActivityRows(rows *sql.Rows) (activityRow, error) { return scanActivity(rows) }

func (a activityRow) record() ActivityRecord {
	status := ActivityStatus(a.status)
	if status != ActivityOpen && status != ActivityClosed {
		status = ActivityClosed
	}
	return ActivityRecord{
		ID: a.id, Day: a.day, Start: fromUnix(a.start), End: fromUnix(a.end), Title: a.title, Summary: a.summary,
		Category: a.category, Apps: decodeStrings(a.apps), Confidence: floatPointer(a.confidence), Origin: a.origin,
		Status: status, UserEditedAt: nullTime(a.userEditedAt), PrivacyLevel: levelPointer(a.level),
		PrivacyBasis: basisPointer(a.basis), CreatedAt: fromUnix(a.createdAt), UpdatedAt: fromUnix(a.updatedAt),
		Topics: topicsPointer(a.topics), TopicsByUser: a.topics.Int64&topicsByUser != 0, Partial: a.trimmed,
	}
}

// UpsertActivity 按标识新建或更新一条活动，连同它的来源关联，在一个事务里完成：关联里有一条不合法时什么都不写。
//
//   - 没有给标识、或给的标识还不存在：新建。导入旧片段时传入原 UUID。
//   - 已存在：更新时间范围、标题、摘要等，标识不变（status = open 的记录由后续运行这样延续）。
//   - **用户修改保护**：活动由用户创建或修改过时，非用户的写入只能延长时间范围、补充来源关联；
//     标题、摘要、分类等保持用户的版本，返回 ActivityUserEditKept 与原因（不变式 35）。
//   - **墓碑**：非用户的写入，时间范围与用户删除过的时间段有重叠时不写入，返回 ActivityTombstoned——
//     被删除的信息不能由后续任务或回填重新生成。用户自己的写入不受此限（不变式 36）。
//   - **等级**：见 DerivedPrivacy。模型声明的等级只能是 L0–L3；非用户的更新只会让等级升高；用户自己的更新不改变等级。
//
// 查找已有的行与写入在同一个写事务里。
func (s *Store) UpsertActivity(
	ctx context.Context, activity ActivityWrite, links []LinkWrite, author domain.WriteAuthor, now time.Time,
) (ActivityWriteOutcome, error) {
	if err := validateAuthor(author); err != nil {
		return ActivityWriteOutcome{}, err
	}
	if err := validateDerivedPrivacy(activity.Privacy, author); err != nil {
		return ActivityWriteOutcome{}, err
	}
	var id string
	if activity.ID != nil {
		canonical, ok := canonicalActivityID(*activity.ID)
		if !ok {
			return ActivityWriteOutcome{}, domain.InvalidWrite("activity id is not a UUID")
		}
		id = canonical
	} else {
		generated, err := newUUID()
		if err != nil {
			return ActivityWriteOutcome{}, err
		}
		id = generated
	}
	if !isDay(activity.Day) {
		return ActivityWriteOutcome{}, domain.InvalidWrite("activity day is not yyyy-MM-dd")
	}
	newStart, newEnd := toUnix(activity.Start), toUnix(activity.End)
	if newEnd < newStart {
		return ActivityWriteOutcome{}, domain.InvalidWrite("activity ends before it starts")
	}
	if activity.Category == "" {
		return ActivityWriteOutcome{}, domain.InvalidWrite("activity category is empty")
	}
	if err := rejectNUL(activity.Title, "title"); err != nil {
		return ActivityWriteOutcome{}, err
	}
	if err := rejectNUL(activity.Summary, "summary"); err != nil {
		return ActivityWriteOutcome{}, err
	}
	status := activity.Status
	if status == "" {
		status = ActivityClosed
	}
	if status != ActivityOpen && status != ActivityClosed {
		return ActivityWriteOutcome{}, domain.InvalidWrite("unknown activity status")
	}
	// 检索词与 JSON 在事务外算好，写锁只用来写。
	apps, err := encodeStrings(activity.Apps)
	if err != nil {
		return ActivityWriteOutcome{}, err
	}
	terms := indexTerms(activity.Title, activity.Summary)
	ref := ActivityRef(id)
	timestamp := toUnix(now)
	isUser := author.IsUser()

	var outcome ActivityWriteOutcome
	err = s.write(ctx, func(tx *sql.Tx) error {
		existing, err := scanActivity(tx.QueryRow("SELECT "+activityColumns+" FROM activity WHERE id = ?", id))
		if errors.Is(err, sql.ErrNoRows) {
			if !isUser {
				overlaps, err := overlapsTombstone(tx, author, newStart, newEnd)
				if err != nil {
					return err
				}
				if overlaps {
					outcome = ActivityWriteOutcome{Kind: ActivityTombstoned}
					return nil
				}
			}
			res, err := tx.Exec(
				`INSERT INTO activity (
				     id, day, start_time, end_time, title, summary, category, apps, confidence, origin, status,
				     created_at, updated_at
				 ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
				id, activity.Day, newStart, newEnd, activity.Title, activity.Summary, activity.Category, apps,
				nullFloat(activity.Confidence), author.StorageValue(), string(status), timestamp, timestamp)
			if err != nil {
				return err
			}
			seq, err := res.LastInsertId()
			if err != nil {
				return err
			}
			if _, err := tx.Exec("INSERT INTO activity_fts (rowid, terms) VALUES (?, ?)", seq, terms); err != nil {
				return err
			}
			if err := s.fail("activity.after-insert"); err != nil {
				return err
			}
			if _, err := insertLinks(tx, links, ref, author, timestamp); err != nil {
				return err
			}
			if err := applyInitialPrivacy(tx, activity.Privacy, ref); err != nil {
				return err
			}
			outcome = ActivityWriteOutcome{Kind: ActivityCreated, ID: id}
			return nil
		}
		if err != nil {
			return err
		}

		protected := !isUser && (existing.origin == "user" || existing.userEditedAt.Valid)
		// 受保护时时间范围只能延长，不能缩短。
		start, end := newStart, newEnd
		if protected {
			start, end = min(existing.start, newStart), max(existing.end, newEnd)
		}
		if !isUser {
			overlaps, err := overlapsTombstone(tx, author, start, end)
			if err != nil {
				return err
			}
			if overlaps {
				outcome = ActivityWriteOutcome{Kind: ActivityTombstoned}
				return nil
			}
		}
		rangeChanged := start != existing.start || end != existing.end
		// 逐字节比较（不变式 38）。
		sameText := existing.title == activity.Title && existing.summary == activity.Summary && existing.category == activity.Category

		if protected {
			if rangeChanged {
				if _, err := tx.Exec("UPDATE activity SET start_time = ?, end_time = ? WHERE id = ?", start, end, id); err != nil {
					return err
				}
			}
			added, err := insertLinks(tx, links, ref, author, timestamp)
			if err != nil {
				return err
			}
			// 内容没有变，等级只可能因为新的关键证据而升高。
			if added > 0 {
				if err := refreshPrivacy(tx, ref); err != nil {
					return err
				}
			}
			if rangeChanged || added > 0 {
				if _, err := tx.Exec("UPDATE activity SET updated_at = ? WHERE id = ?", timestamp, id); err != nil {
					return err
				}
			}
			switch {
			case !sameText:
				outcome = ActivityWriteOutcome{
					Kind: ActivityUserEditKept, ID: id,
					Reason: "activity " + id + " was edited by the user: its title, summary and category were kept; only the time range and evidence links can be extended",
				}
			case rangeChanged || added > 0:
				outcome = ActivityWriteOutcome{Kind: ActivityUpdated, ID: id}
			default:
				outcome = ActivityWriteOutcome{Kind: ActivityUnchanged, ID: id}
			}
			return nil
		}

		sameConfidence := existing.confidence.Valid == (activity.Confidence != nil) &&
			(activity.Confidence == nil || existing.confidence.Float64 == *activity.Confidence)
		// 应用清单按解码后的值比较：同样的内容不因两种实现的 JSON 写法不同而算作变化。
		sameRest := existing.day == activity.Day && sameStrings(decodeStrings(existing.apps), decodeStrings(apps)) &&
			sameConfidence && existing.status == string(status)
		fieldsChanged := rangeChanged || !sameText || !sameRest
		if fieldsChanged {
			if _, err := tx.Exec(
				`UPDATE activity SET day = ?, start_time = ?, end_time = ?, title = ?, summary = ?, category = ?,
				     apps = ?, confidence = ?, status = ? WHERE id = ?`,
				activity.Day, start, end, activity.Title, activity.Summary, activity.Category, apps,
				nullFloat(activity.Confidence), string(status), id,
			); err != nil {
				return err
			}
		}
		if existing.title != activity.Title || existing.summary != activity.Summary {
			if err := resetActivityTopics(tx, id, isUser); err != nil {
				return err
			}
		}
		if !sameText {
			if _, err := tx.Exec("DELETE FROM activity_fts WHERE rowid = ?", existing.seq); err != nil {
				return err
			}
			if _, err := tx.Exec("INSERT INTO activity_fts (rowid, terms) VALUES (?, ?)", existing.seq, terms); err != nil {
				return err
			}
		}
		if err := s.fail("activity.after-update"); err != nil {
			return err
		}
		added, err := insertLinks(tx, links, ref, author, timestamp)
		if err != nil {
			return err
		}
		levelChanged := false
		if isUser {
			if fieldsChanged {
				if _, err := tx.Exec("UPDATE activity SET user_edited_at = ? WHERE id = ?", timestamp, id); err != nil {
					return err
				}
			}
			if added > 0 || !sameText {
				if err := refreshPrivacy(tx, ref); err != nil {
					return err
				}
			}
		} else {
			levelChanged, err = applyRewritePrivacy(tx, activity.Privacy, ref)
			if err != nil {
				return err
			}
			if levelChanged {
				if _, err := propagatePrivacy(tx, []privacyChange{{kind: changedActivity, id: id}}); err != nil {
					return err
				}
			}
		}
		if !fieldsChanged && added == 0 && !levelChanged {
			outcome = ActivityWriteOutcome{Kind: ActivityUnchanged, ID: id}
			return nil
		}
		if _, err := tx.Exec("UPDATE activity SET updated_at = ? WHERE id = ?", timestamp, id); err != nil {
			return err
		}
		outcome = ActivityWriteOutcome{Kind: ActivityUpdated, ID: id}
		return nil
	})
	if err != nil {
		return ActivityWriteOutcome{}, err
	}
	return outcome, nil
}

// DeleteActivity 删除一条活动：行、全文索引与它发出的关联；指向它的关联（来自记忆）置为 source_deleted。
// 引用它的记忆保留，等级保持不变。受用户修改保护的活动不能由非用户删除。不存在时返回 false。
func (s *Store) DeleteActivity(ctx context.Context, id string, author domain.WriteAuthor) (bool, error) {
	if err := validateAuthor(author); err != nil {
		return false, err
	}
	id, ok := canonicalActivityID(id)
	if !ok {
		return false, nil
	}
	deleted := false
	err := s.write(ctx, func(tx *sql.Tx) error {
		deleted = false
		var origin string
		var userEditedAt sql.NullFloat64
		err := tx.QueryRow("SELECT origin, user_edited_at FROM activity WHERE id = ?", id).Scan(&origin, &userEditedAt)
		if errors.Is(err, sql.ErrNoRows) {
			return nil
		}
		if err != nil {
			return err
		}
		if !author.IsUser() {
			if origin == "user" {
				return domain.UserProtected(id, "activity "+id+" was created by the user and cannot be deleted")
			}
			if userEditedAt.Valid {
				return domain.UserProtected(id, "activity "+id+" was edited by the user and cannot be deleted")
			}
		}
		loss := newSourceLoss(tx, sourceDeleted)
		if err := deleteActivityRow(tx, id, loss); err != nil {
			return err
		}
		if err := s.fail("activity.before-delete-commit"); err != nil {
			return err
		}
		deleted = true
		return nil
	})
	if err != nil {
		return false, err
	}
	if deleted {
		if err := s.scrubDerivedContent(ctx, "activity_fts"); err != nil {
			return true, err
		}
	}
	return deleted, nil
}

// MARK: 读取

// Activity 读取一条活动。不存在、或访问主体看不到它时返回 nil（两种情况对调用方不可区分，不变式 22）；
// 下游 Agent 没有活动记录的授权、云端引擎没有引擎授权时返回 domain.ErrAccessDenied。
func (s *Store) Activity(ctx context.Context, principal domain.Principal, id string) (*ActivityRecord, error) {
	var record *ActivityRecord
	err := s.read(ctx, func(tx *sql.Tx) error {
		vis, err := visibilityFor(tx, principal, domain.ScopeActivity)
		if err != nil {
			return err
		}
		id, ok := canonicalActivityID(id)
		if !ok {
			return nil
		}
		levelSQL, levelArgs := vis.activityCondition("")
		row, err := scanActivity(tx.QueryRow(
			"SELECT "+activityColumns+" FROM activity WHERE id = ? AND "+levelSQL, append([]any{id}, levelArgs...)...))
		if errors.Is(err, sql.ErrNoRows) {
			return nil
		}
		if err != nil {
			return err
		}
		if row, ok = vis.visibleActivity(row); ok {
			r := row.record()
			record = &r
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	return record, nil
}

// SearchActivities 按时间范围、日期、分类、关键词的任意组合检索活动。结果从新到旧。
// 只返回访问主体有权看到的活动：Amai 自己的引擎读得到 L4 之外的全部（包括未分类的）；
// 下游 Agent 只读得到已分类、不超过授权上限的；L4 只有用户本人可见。
func (s *Store) SearchActivities(ctx context.Context, principal domain.Principal, query ActivityQuery) ([]ActivityRecord, error) {
	// 与 Swift 的顺序相同：Limit 不为正时在判定授权之前返回。
	if query.Limit <= 0 {
		return nil, nil
	}
	expression, hasExpression := "", false
	searchable := true
	if keywords := strings.TrimSpace(query.Keywords); keywords != "" {
		// 关键词全是停用词或符号：没有可检索的词，返回空，而不是退化成不带关键词的查询。
		expression, hasExpression = FullTextExpression(keywords, query.Match)
		searchable = hasExpression
	}
	var out []ActivityRecord
	err := s.read(ctx, func(tx *sql.Tx) error {
		vis, err := visibilityFor(tx, principal, domain.ScopeActivity)
		if err != nil || !searchable {
			return err
		}
		levelSQL, args := vis.activityCondition("a.")
		conditions := []string{levelSQL}
		if query.From != nil {
			conditions = append(conditions, "a.end_time >= ?")
			args = append(args, toUnix(*query.From))
		}
		if query.To != nil {
			conditions = append(conditions, "a.start_time <= ?")
			args = append(args, toUnix(*query.To))
		}
		if query.Day != nil {
			conditions = append(conditions, "a.day = ?")
			args = append(args, *query.Day)
		}
		if len(query.Categories) > 0 {
			conditions = append(conditions, "a.category IN ("+placeholders(len(query.Categories))+")")
			args = append(args, anySlice(query.Categories)...)
		}
		if hasExpression {
			conditions = append(conditions, "a.seq IN (SELECT rowid FROM activity_fts WHERE activity_fts MATCH ?)")
			args = append(args, expression)
		}
		// 有关键词时，去掉读不到的句子之后要重新核对命中（隐藏的句子不能让一条活动出现在结果里），所以在这里取条数。
		recheck := hasExpression && vis.limitsTopics()
		limit, offset := query.Limit, max(0, query.Offset)
		if recheck {
			limit, offset = -1, 0
		}
		args = append(args, limit, offset)
		rows, err := queryRows(tx, scanActivityRows,
			`SELECT a.seq, a.id, a.day, a.start_time, a.end_time, a.title, a.summary, a.category, a.apps, a.confidence, a.origin,
			        a.status, a.user_edited_at, a.privacy_level, a.privacy_basis, a.topics, a.topic_parts, a.created_at, a.updated_at
			 FROM activity a WHERE `+strings.Join(conditions, " AND ")+`
			 ORDER BY a.start_time DESC, a.seq DESC LIMIT ? OFFSET ?`, args...)
		if err != nil {
			return err
		}
		for _, row := range rows {
			row, ok := vis.visibleActivity(row)
			if ok && (!row.trimmed || !recheck || matchesTerms(indexTerms(row.title, row.summary), textrules.QueryPhrases(query.Keywords), query.Match)) {
				out = append(out, row.record())
			}
		}
		if recheck {
			start := min(max(0, query.Offset), len(out))
			out = out[start:min(start+query.Limit, len(out))]
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	return out, nil
}
