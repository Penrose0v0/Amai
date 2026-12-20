package store

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"sort"
	"strings"

	"github.com/Penrose0v0/Amai/src/hub/internal/textrules"
)

// 全文索引是可重建数据：四张 FTS 表建在分好词的检索词上（textrules.IndexTerms），不保存原文，
// 不是任何信息的唯一来源。接管 Swift 时代的数据库时整体重建一次（§7.4）；之后怀疑索引与数据不一致时也可以重建。

// RebuildFullTextIndexes 用 textrules.IndexTerms 重建四张全文索引表。一个事务：失败时索引与之前相同。
func (s *Store) RebuildFullTextIndexes(ctx context.Context) error {
	return s.write(ctx, func(tx *sql.Tx) error {
		if err := rebuildFullTextIndexes(tx); err != nil {
			return err
		}
		return s.fail("fts.before-commit")
	})
}

func rebuildFullTextIndexes(tx *sql.Tx) error {
	for _, table := range fullTextTables {
		if _, err := tx.Exec("INSERT INTO " + table + " (" + table + ") VALUES ('delete-all')"); err != nil {
			return err
		}
	}
	// 内容块：rowid 即 block.id，检索词来自块的文字（对应 PreparedObservation.prepare）。
	if err := reindex(tx, "block_fts", "SELECT id, text, NULL FROM block WHERE id > ? ORDER BY id LIMIT ?"); err != nil {
		return err
	}
	// 活动：rowid 即 activity.seq，标题与摘要各自分词（两字一组不跨过段与段的边界）。对应 AmaiDatabase+Activities.swift。
	if err := reindex(tx, "activity_fts", "SELECT seq, title, summary FROM activity WHERE seq > ? ORDER BY seq LIMIT ?"); err != nil {
		return err
	}
	// 记忆：rowid 即 memory.seq，文字与小节名。对应 AmaiDatabase+Memories.swift。
	if err := reindex(tx, "memory_fts", "SELECT seq, text, section FROM memory WHERE seq > ? ORDER BY seq LIMIT ?"); err != nil {
		return err
	}
	return reindexPeople(tx)
}

// indexTerms 把若干段文字各自分词后接在一起。
func indexTerms(texts ...string) string {
	var terms []string
	for _, t := range texts {
		terms = append(terms, textrules.IndexTerms(t)...)
	}
	return strings.Join(terms, " ")
}

// reindex 分页读出 (rowid, 文字, 可空的第二段文字) 并写入索引。先读完一页再写：同一个连接上不交错读写。
func reindex(tx *sql.Tx, table, query string) error {
	const page = 1000
	type item struct {
		id    int64
		first string
		rest  sql.NullString
	}
	var after int64
	for {
		rows, err := tx.Query(query, after, page)
		if err != nil {
			return err
		}
		var items []item
		for rows.Next() {
			var it item
			if err := rows.Scan(&it.id, &it.first, &it.rest); err != nil {
				rows.Close()
				return err
			}
			items = append(items, it)
		}
		if err := errors.Join(rows.Err(), rows.Close()); err != nil {
			return err
		}
		if len(items) == 0 {
			return nil
		}
		for _, it := range items {
			texts := []string{it.first}
			if it.rest.Valid {
				texts = append(texts, it.rest.String)
			}
			if _, err := tx.Exec("INSERT INTO "+table+" (rowid, terms) VALUES (?, ?)", it.id, indexTerms(texts...)); err != nil {
				return err
			}
			after = it.id
		}
	}
}

// reindexPeople：每份有效档案一行，rowid 即 person.seq；检索词来自它自己与并入它的旧档案的名称、别名、属性的值。
// 被并入的档案不单独索引。对应 AmaiDatabase+People.swift 的 reindexPerson。
func reindexPeople(tx *sql.Tx) error {
	type person struct {
		id  string
		seq int64
	}
	rows, err := tx.Query("SELECT id, seq FROM person WHERE status = 'active' ORDER BY seq")
	if err != nil {
		return err
	}
	var people []person
	for rows.Next() {
		var p person
		if err := rows.Scan(&p.id, &p.seq); err != nil {
			rows.Close()
			return err
		}
		people = append(people, p)
	}
	if err := errors.Join(rows.Err(), rows.Close()); err != nil {
		return err
	}
	for _, p := range people {
		family, err := tx.Query(
			"SELECT display_name, aliases, attributes FROM person WHERE id = ? OR merged_into = ? ORDER BY (id = ?) DESC, seq", p.id, p.id, p.id)
		if err != nil {
			return err
		}
		var texts []string
		for family.Next() {
			var name, aliases, attributes string
			if err := family.Scan(&name, &aliases, &attributes); err != nil {
				family.Close()
				return err
			}
			texts = append(texts, name)
			// 解不出来的 JSON 按空处理（与 Swift 的 decodeJSON(default:) 相同）。
			var aliasList []string
			if json.Unmarshal([]byte(aliases), &aliasList) == nil {
				texts = append(texts, aliasList...)
			}
			var attributeMap map[string]string
			if json.Unmarshal([]byte(attributes), &attributeMap) == nil {
				keys := make([]string, 0, len(attributeMap))
				for k := range attributeMap {
					keys = append(keys, k)
				}
				sort.Strings(keys)
				for _, k := range keys {
					texts = append(texts, attributeMap[k])
				}
			}
		}
		if err := errors.Join(family.Err(), family.Close()); err != nil {
			return err
		}
		if _, err := tx.Exec("INSERT INTO person_fts (rowid, terms) VALUES (?, ?)", p.seq, indexTerms(texts...)); err != nil {
			return err
		}
	}
	return nil
}
