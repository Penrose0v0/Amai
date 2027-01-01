package store

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"
)

// 这个文件里的读取只返回数量、时间、标识或布尔值，不返回任何内容，所以不带访问主体
// （调度不读内容；读内容的是之后那次运行，它带着自己的主体）。

// MARK: 短标识（对应 AmaiDatabase+ShortIds.swift）

// ShortObservationIDLength 是短标识的最短长度。
const ShortObservationIDLength = 8

// ShortObservationIDs 返回一组感知数据的短标识：完整标识 → 在整张表里唯一的最短前缀（至少 8 个字符）。
// 表里没有的标识原样返回。给模型看的地方都写短标识；读取时短标识与完整标识等价。
func (s *Store) ShortObservationIDs(ctx context.Context, ids []string) (map[string]string, error) {
	out := make(map[string]string, len(ids))
	err := s.read(ctx, func(tx *sql.Tx) error {
		for _, id := range ids {
			if _, done := out[id]; done {
				continue
			}
			short, err := shortObservationID(tx, id)
			if err != nil {
				return err
			}
			out[id] = short
		}
		return nil
	})
	return out, err
}

// shortObservationID 与前后相邻的标识（按字节序）比较，取刚好能区分开的前缀长度。两次主键索引查询。
func shortObservationID(q querier, id string) (string, error) {
	const minimum = ShortObservationIDLength
	if len(id) <= minimum || !isASCII(id) {
		return id, nil
	}
	var exists bool
	if err := q.QueryRow("SELECT EXISTS(SELECT 1 FROM observation WHERE id = ?)", id).Scan(&exists); err != nil {
		return "", err
	}
	if !exists {
		return id, nil
	}
	shared := 0
	for _, query := range []string{
		"SELECT id FROM observation WHERE id < ? ORDER BY id DESC LIMIT 1",
		"SELECT id FROM observation WHERE id > ? ORDER BY id LIMIT 1",
	} {
		var neighbor string
		err := q.QueryRow(query, id).Scan(&neighbor)
		if errors.Is(err, sql.ErrNoRows) {
			continue
		}
		if err != nil {
			return "", err
		}
		shared = max(shared, commonPrefixLength(id, neighbor))
	}
	length := max(minimum, shared+1)
	// 省不下几个字符时写完整标识：短标识是为 36 个字符的 UUID 准备的。
	if length > len(id)-minimum {
		return id, nil
	}
	return id[:length], nil
}

// resolveObservationID 把调用方给出的感知数据标识解析成完整标识：完整标识原样；唯一的前缀（不少于 8 个字符）换成它的完整标识。
// 前缀对应多条或一条都没有时 ok 为 false。UUID 以大写保存，小写的写法也认。
//
// 不看访问权限：解析之后的读取照常按访问主体判定，解析不到与读不到对调用方是同一个结果。
func resolveObservationID(q querier, raw string) (id string, ok bool, err error) {
	var exists bool
	if err := q.QueryRow("SELECT EXISTS(SELECT 1 FROM observation WHERE id = ?)", raw).Scan(&exists); err != nil {
		return "", false, err
	}
	if exists {
		return raw, true, nil
	}
	if len(raw) < ShortObservationIDLength || len(raw) >= 64 || !isASCII(raw) {
		return "", false, nil
	}
	candidates := []string{raw}
	if upper := strings.ToUpper(raw); upper != raw {
		candidates = append(candidates, upper)
	}
	for _, candidate := range candidates {
		// 前缀范围：[prefix, prefix + U+10FFFF)。标识只含 ASCII，范围查询走主键索引。
		ids, err := queryStringsQ(q, "SELECT id FROM observation WHERE id >= ? AND id < ? ORDER BY id LIMIT 2", candidate, candidate+"\U0010FFFF")
		if err != nil {
			return "", false, err
		}
		if len(ids) == 1 {
			return ids[0], true, nil
		}
		if len(ids) > 1 {
			return "", false, nil
		}
	}
	return "", false, nil
}

func queryStringsQ(q querier, query string, args ...any) ([]string, error) {
	rows, err := q.Query(query, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []string
	for rows.Next() {
		var v string
		if err := rows.Scan(&v); err != nil {
			return nil, err
		}
		out = append(out, v)
	}
	return out, rows.Err()
}

func isASCII(s string) bool {
	for i := 0; i < len(s); i++ {
		if s[i] >= 0x80 {
			return false
		}
	}
	return true
}

func commonPrefixLength(a, b string) int {
	n := min(len(a), len(b))
	for i := 0; i < n; i++ {
		if a[i] != b[i] {
			return i
		}
	}
	return n
}

// MARK: 游标（对应 AmaiDatabase+Lifecycle.swift 的 cursor / setCursor）

// Cursor 返回一个游标的位置；没有写过时为 nil。
func (s *Store) Cursor(ctx context.Context, name string) (*time.Time, error) {
	return s.readTime(ctx, "SELECT position FROM cursor WHERE name = ?", name)
}

// SetCursor 写下一个游标的位置。
func (s *Store) SetCursor(ctx context.Context, name string, position, now time.Time) error {
	return s.write(ctx, func(tx *sql.Tx) error {
		_, err := tx.Exec(
			`INSERT INTO cursor (name, position, updated_at) VALUES (?, ?, ?)
			 ON CONFLICT(name) DO UPDATE SET position = excluded.position, updated_at = excluded.updated_at`,
			name, toUnix(position), toUnix(now),
		)
		return err
	})
}

// readTime 读一个可空的时间值（MIN / MAX 在没有行时是 NULL）。
func (s *Store) readTime(ctx context.Context, query string, args ...any) (*time.Time, error) {
	var out *time.Time
	err := s.read(ctx, func(tx *sql.Tx) error {
		var v sql.NullFloat64
		err := tx.QueryRow(query, args...).Scan(&v)
		if errors.Is(err, sql.ErrNoRows) {
			return nil
		}
		out = nullTime(v)
		return err
	})
	return out, err
}

// MARK: 调度的只读量（对应 AmaiDatabase+GenerationSchedule.swift）

// FirstCaptureTime 返回不早于 t 的第一次采集的时间（含隐私跳过与空闲的采集：它们也是这段时间的记录）；没有为 nil。
func (s *Store) FirstCaptureTime(ctx context.Context, atOrAfter time.Time) (*time.Time, error) {
	return s.readTime(ctx, "SELECT MIN(wall_time) FROM capture WHERE wall_time >= ?", toUnix(atOrAfter))
}

// HasRecordedContent 报告 [from, to) 里有没有真正采到内容的采集：没有被暂停或隐私策略跳过，并且至少留下了一条感知数据。
// 记忆生成用它判断一段时间值不值得调用模型。
func (s *Store) HasRecordedContent(ctx context.Context, from, to time.Time) (bool, error) {
	var ok bool
	err := s.read(ctx, func(tx *sql.Tx) error {
		return tx.QueryRow(
			`SELECT EXISTS(
			     SELECT 1 FROM capture c
			     WHERE c.wall_time >= ? AND c.wall_time < ? AND c.skip_reason IS NULL
			       AND EXISTS(SELECT 1 FROM observation o WHERE o.capture_id = c.id)
			 )`, toUnix(from), toUnix(to),
		).Scan(&ok)
	})
	return ok, err
}

// ContentLimitTime 返回 [from, to) 里第 limit+1 份不同的内容第一次出现的时刻；不超过 limit 份时为 nil。
// 一条感知数据识别出的文字与辅助功能读到的各算一份。记忆生成用它决定一批到哪里为止。
func (s *Store) ContentLimitTime(ctx context.Context, from, to time.Time, limit int) (*time.Time, error) {
	return s.readTime(ctx,
		`WITH seen AS (
		     SELECT wall_time, text_content_id, ax_content_id FROM observation WHERE wall_time >= ? AND wall_time < ?
		 )
		 SELECT MIN(first) FROM (
		     SELECT MIN(wall_time) AS first FROM (
		         SELECT text_content_id AS content, wall_time FROM seen WHERE text_content_id IS NOT NULL
		         UNION ALL
		         SELECT ax_content_id, wall_time FROM seen WHERE ax_content_id IS NOT NULL
		     ) GROUP BY content ORDER BY first LIMIT 1 OFFSET ?
		 )`, toUnix(from), toUnix(to), limit)
}

// EarliestPendingDeferredRecognition 返回最早一条还在等事后识别的感知数据的时间；没有为 nil。
// 那之后的感知数据还缺文字：记忆生成不应越过它，否则补上的文字永远不会被处理。
func (s *Store) EarliestPendingDeferredRecognition(ctx context.Context) (*time.Time, error) {
	return s.readTime(ctx, "SELECT MIN(wall_time) FROM deferred_ocr")
}

// LatestCaptureTime 返回某一路供数最后写到的时间（capture.origin）；没有写过时为 nil。
func (s *Store) LatestCaptureTime(ctx context.Context, origin string) (*time.Time, error) {
	return s.readTime(ctx, "SELECT MAX(wall_time) FROM capture WHERE origin = ?", origin)
}

// IsErased 报告一台设备在某个时刻的数据是否已被删除（落在对它生效的墓碑里）。
func (s *Store) IsErased(ctx context.Context, deviceID string, t time.Time) (bool, error) {
	var hit bool
	err := s.read(ctx, func(tx *sql.Tx) error {
		var err error
		hit, err = inTombstone(tx, deviceID, toUnix(t))
		return err
	})
	return hit, err
}

// DeferredRecognitionCounts 返回等待事后识别的条数：全部，以及需要真正识别的（其余指向同一张画面的更早一条）。
func (s *Store) DeferredRecognitionCounts(ctx context.Context) (observations, recognitions int, err error) {
	err = s.read(ctx, func(tx *sql.Tx) error {
		return tx.QueryRow(
			"SELECT (SELECT COUNT(*) FROM deferred_ocr), (SELECT COUNT(*) FROM deferred_ocr WHERE same_as IS NULL)",
		).Scan(&observations, &recognitions)
	})
	return observations, recognitions, err
}

// MARK: 记忆的"真相"标记（对应 AmaiDatabase+MemoryTruth.swift）

// MemoryTruthCursor 是"数据库是记忆的真相"的标记，值是切换时刻。标记存在数据库自己里：数据库被换掉、恢复备份时跟着数据走。
const MemoryTruthCursor = "memory.truth.database"

// MemoryTruthSwitchedAt 返回切换的时刻；nil 表示还没有切换。
func (s *Store) MemoryTruthSwitchedAt(ctx context.Context) (*time.Time, error) {
	return s.Cursor(ctx, MemoryTruthCursor)
}

// MarkMemoryTruthDatabase 记下"数据库成为真相"。
func (s *Store) MarkMemoryTruthDatabase(ctx context.Context, at time.Time) error {
	return s.SetCursor(ctx, MemoryTruthCursor, at, s.now())
}

// MarkMemoryTruthDatabaseIfUnset 在全新安装时写下标记；已经有标记时不改动它的时刻。
func (s *Store) MarkMemoryTruthDatabaseIfUnset(ctx context.Context, at time.Time) error {
	return s.write(ctx, func(tx *sql.Tx) error {
		_, err := tx.Exec(
			"INSERT INTO cursor (name, position, updated_at) VALUES (?, ?, ?) ON CONFLICT(name) DO NOTHING",
			MemoryTruthCursor, toUnix(at), toUnix(at),
		)
		return err
	})
}

// ClearMemoryTruthDatabase 清掉标记。返回之前是否处于切换后的状态。
func (s *Store) ClearMemoryTruthDatabase(ctx context.Context) (bool, error) {
	var was bool
	err := s.write(ctx, func(tx *sql.Tx) error {
		res, err := tx.Exec("DELETE FROM cursor WHERE name = ?", MemoryTruthCursor)
		if err != nil {
			return err
		}
		n, err := res.RowsAffected()
		was = n > 0
		return err
	})
	return was, err
}

// fullTextIndexBytes 是内容块全文索引（block_fts 的影子表）占的字节数：与 SUM(pgsize) FROM dbstat WHERE name LIKE 'block_fts%'
// 相同的表集合（名字从 sqlite_master 按同一个 LIKE 取），但逐个用 name = ? 问 dbstat，只读这几棵树。没有 dbstat 时 ok 为 false。
func fullTextIndexBytes(tx *sql.Tx) (int64, bool) {
	rows, err := tx.Query("SELECT name FROM sqlite_master WHERE name LIKE 'block_fts%'")
	if err != nil {
		return 0, false
	}
	var names []string
	for rows.Next() {
		var name string
		if err := rows.Scan(&name); err != nil {
			rows.Close()
			return 0, false
		}
		names = append(names, name)
	}
	if errors.Join(rows.Err(), rows.Close()) != nil {
		return 0, false
	}
	var total int64
	found := false
	for _, name := range names {
		var size sql.NullInt64
		if err := tx.QueryRow("SELECT SUM(pgsize) FROM dbstat WHERE name = ?", name).Scan(&size); err != nil {
			return 0, false
		}
		if size.Valid {
			total += size.Int64
			found = true
		}
	}
	return total, found
}

// MARK: 统计（对应 AmaiDatabase+Lifecycle.swift 的 statistics）

// Statistics 返回容量统计。只有数量与字节数。
//
// 结果与逐项计数相同（query_perf_test.go 的 statisticsReference 是改写之前的查询，测试核对两者一致），但：
//   - block 表只扫一遍：总数、字节数、辅助功能块的数与字节数、各等级与未分类的数在同一次扫描里算；字节数用 octet_length
//     （UTF-8 库里与 LENGTH(CAST(text AS BLOB)) 相同，但不用把文字转成 BLOB）；
//   - 全文索引的大小按 sqlite_master 里的表名逐个问 dbstat（dbstat 认 name = ?，只读这几棵树的页面）；
//     之前的 name LIKE 'block_fts%' 让 dbstat 读遍整个数据库的每一页。
func (s *Store) Statistics(ctx context.Context) (Statistics, error) {
	var stats Statistics
	err := s.read(ctx, func(tx *sql.Tx) error {
		counts := []struct {
			into  *int
			query string
		}{
			{&stats.Captures, "SELECT COUNT(*) FROM capture"},
			{&stats.SkippedCaptures, "SELECT COUNT(*) FROM capture WHERE skip_reason IS NOT NULL"},
			{&stats.Observations, "SELECT COUNT(*) FROM observation"},
			{&stats.ObservationsWithText, "SELECT COUNT(*) FROM observation WHERE text_content_id IS NOT NULL"},
			{&stats.ObservationsWithAX, "SELECT COUNT(*) FROM observation WHERE ax_content_id IS NOT NULL"},
			{&stats.Contexts, "SELECT COUNT(*) FROM context"},
			{&stats.Contents, "SELECT COUNT(*) FROM content"},
			{&stats.AXContents, "SELECT COUNT(*) FROM content WHERE kind = 'ax'"},
			{&stats.BlockReferences, "SELECT COUNT(*) FROM content_block"},
			{&stats.AXBlockReferences, "SELECT COUNT(*) FROM content_block cb JOIN content c ON c.id = cb.content_id WHERE c.kind = 'ax'"},
			{&stats.DeferredObservations, "SELECT COUNT(*) FROM deferred_ocr"},
			{&stats.DeferredRecognitions, "SELECT COUNT(*) FROM deferred_ocr WHERE same_as IS NULL"},
		}
		for _, c := range counts {
			if err := tx.QueryRow(c.query).Scan(c.into); err != nil {
				return err
			}
		}
		levels := make([]any, 0, len(stats.BlocksByLevel))
		levelColumns := ""
		for level := range stats.BlocksByLevel {
			levels = append(levels, &stats.BlocksByLevel[level])
			levelColumns += fmt.Sprintf(", COALESCE(SUM(privacy_level = %d), 0)", level)
		}
		into := append([]any{&stats.Blocks, &stats.BlockBytes, &stats.AXBlocks, &stats.AXBlockBytes, &stats.UnclassifiedBlocks}, levels...)
		if err := tx.QueryRow(`SELECT COUNT(*), COALESCE(SUM(octet_length(text)), 0),
			        COALESCE(SUM(kind = 'ax_node'), 0), COALESCE(SUM(CASE WHEN kind = 'ax_node' THEN octet_length(text) END), 0),
			        COALESCE(SUM(privacy_level IS NULL), 0)` + levelColumns + `
			 FROM block`).Scan(into...); err != nil {
			return err
		}
		var first, last sql.NullFloat64
		if err := tx.QueryRow("SELECT MIN(wall_time), MAX(wall_time) FROM capture").Scan(&first, &last); err != nil {
			return err
		}
		stats.Earliest, stats.Latest = nullTime(first), nullTime(last)
		// dbstat 不是所有 SQLite 构建都带；取不到就留空。
		if index, ok := fullTextIndexBytes(tx); ok {
			stats.IndexBytes = &index
		}
		return nil
	})
	if err != nil {
		return Statistics{}, err
	}
	base := filepath.Join(s.dir, DatabaseFileName)
	for _, suffix := range []string{"", "-wal"} {
		if info, err := os.Stat(base + suffix); err == nil {
			stats.FileBytes += info.Size()
		}
	}
	return stats, nil
}
