package store

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"log/slog"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 个人记忆的检索索引（来自 Swift 的 `index/assistant-recall.sqlite`：Sources/AmaiMemory/MemoryIndexDatabase.swift、
// MemoryIndex.swift 里数据库来源用到的部分）。
//
// 它是**可重建的缓存**，与主数据库分开存放在独立的文件里：删掉重建不影响主库，打不开或结构对不上时直接删除重建。
// 里面有记忆与活动的正文、分词与向量——包括为按需分类准备的、访问主体本来读不到的未分类候选，
// 而且没有任何标记区分两者。所以这里的读取不带访问主体、也不做过滤：
// **调用方拿到命中之后必须按标识回主数据库、以访问主体重新读取，索引里的文字不得交给模型或下游。**
// internal/retrieval 对外的检索结果因此不带正文。
//
// 与主数据库同一标准的删除保证（缺陷 Q4 的修复）：每个连接开启 secure_delete；用户删除之后
// RemoveRecordsNotIn + ScrubDeletedContent 把被删内容从文件里清掉（重建全文索引、截断 WAL），清不掉时报错。

// 检索索引在数据目录的 index/ 里：每个访问主体（对外 MCP 的客户端）一份，在 PrincipalRecallDirectory 里
// （docs/project-structure-plan.md §5：索引里的记录由主体的授权决定，共用一个文件会互相覆盖）。
// RecallIndexFileName 是 0.5.0 及之前内置助手的那一份：Hub 启动时删掉（internal/app/recall.go）。
// 恢复备份、回滚接管时这些文件连同目录一起丢弃。
const (
	RecallIndexFileName      = "assistant-recall.sqlite"
	PrincipalRecallDirectory = "recall"
)

// recallIndexSchemaVersion 记在 PRAGMA user_version 里。结构变化时加一：旧文件直接删除重建
// （对应 GRDB 的 eraseDatabaseOnSchemaChange；索引是派生物，不需要兼容旧库）。
const recallIndexSchemaVersion = 1

const recallIndexSchema = `
CREATE TABLE chunk (
	id INTEGER PRIMARY KEY AUTOINCREMENT,
	file TEXT NOT NULL,
	heading TEXT NOT NULL,
	position INTEGER NOT NULL,
	content TEXT NOT NULL,
	day REAL,
	terms TEXT NOT NULL,
	hash TEXT NOT NULL,
	ref TEXT
);
CREATE INDEX chunk_on_file ON chunk(file);
CREATE INDEX chunk_on_hash ON chunk(hash);
CREATE INDEX chunk_ref ON chunk(ref);
CREATE VIRTUAL TABLE chunk_fts USING fts5(terms, tokenize='unicode61', content='chunk', content_rowid='id');
CREATE TRIGGER chunk_fts_ai AFTER INSERT ON chunk BEGIN
	INSERT INTO chunk_fts(rowid, terms) VALUES (new.id, new.terms);
END;
CREATE TRIGGER chunk_fts_ad AFTER DELETE ON chunk BEGIN
	INSERT INTO chunk_fts(chunk_fts, rowid, terms) VALUES ('delete', old.id, old.terms);
END;
CREATE TRIGGER chunk_fts_au AFTER UPDATE ON chunk BEGIN
	INSERT INTO chunk_fts(chunk_fts, rowid, terms) VALUES ('delete', old.id, old.terms);
	INSERT INTO chunk_fts(rowid, terms) VALUES (new.id, new.terms);
END;
CREATE TABLE embedding (
	model TEXT NOT NULL,
	hash TEXT NOT NULL,
	vector BLOB NOT NULL,
	PRIMARY KEY (model, hash)
);
`

// RecallIndexOptions 是打开检索索引的选项。零值可用。
type RecallIndexOptions struct {
	// Logger 为 nil 时用 slog.Default()。日志里只有数量与错误类别。
	Logger *slog.Logger
	// BusyTimeout 是每个连接的忙等超时；为 0 时取 5 秒。
	BusyTimeout time.Duration
	// ReadConnections 是读连接池的大小；为 0 时取 4。
	ReadConnections int
}

// RecallIndex 是打开的检索索引。并发安全：写操作经唯一的写连接串行，读操作走读连接池。
type RecallIndex struct {
	path        string
	writeDB     *sql.DB
	readDB      *sql.DB
	log         *slog.Logger
	busyTimeout time.Duration
	// mu 让"核对代际 + 写入"与"代际加一 + 删除"互斥（Swift 里由 MemoryIndex 这个 actor 保证）。
	mu sync.Mutex
	// removalGeneration：每做一次删除清理（RemoveRecordsNotIn）加一。
	removalGeneration int
	// sleep 只供测试替换：截断 WAL 被读者挡住时的等待。
	sleep func(ctx context.Context, d time.Duration) error
}

// RecallRecord 是一条来自主数据库的记录（长期记忆、活动），作为一个块进入索引。对应 MemoryIndex.IndexedRecord。
// Terms 与 Hash 由调用方算好（internal/retrieval）：这里只负责存取。
type RecallRecord struct {
	// Ref 是记录的标识，检索结果原样带回，调用方据此回主数据库读取。
	Ref string
	// File 是分区对应的路径（`work.md`、`daily/2026-11-28.md`）：分区与日期范围的过滤按它进行。
	File    string
	Heading string
	Content string
	// Day 是活动所在的日期（当天 00:00）；长期记忆为 nil。
	Day *time.Time
	// Terms 是空格分隔的检索词，全文索引建在它上面。
	Terms string
	// Hash 是这个块的内容哈希，也是向量缓存的键：内容没变就不重算。
	Hash string
}

// RecallSyncResult 对应 MemoryIndex.RefreshResult。
type RecallSyncResult struct {
	Indexed   int
	Removed   int
	Unchanged int
}

// RecallFilter 限定检索的范围。零值不限。
type RecallFilter struct {
	// Restricted 为 true 时只在 Files 与 FilePrefixes 给出的文件里找；两者都为空时没有结果。
	Restricted bool
	// Files：路径完全相同的文件。
	Files []string
	// FilePrefixes：路径以它开头的文件（`daily/`）。
	FilePrefixes []string
	// DayFrom、DayTo 都不为 nil 时只要有日期、且日期在 [DayFrom, DayTo] 之内的块。
	DayFrom *time.Time
	DayTo   *time.Time
}

// RecallChunk 是索引里的一个块。Content 与 Heading 是缓存里的文字，不得交给模型或下游（见文件开头）。
type RecallChunk struct {
	ID      int64
	File    string
	Heading string
	Content string
	Day     *time.Time
	Terms   string
	// Ref 为空表示没有（这个索引里的块都有）。
	Ref string
}

// RecallKeywordHit 是全文检索的一条命中。Rank 是 FTS5 的 bm25()：越小（越负）越相关。
type RecallKeywordHit struct {
	Chunk RecallChunk
	Rank  float64
}

// RecallPendingEmbedding 是还没有向量的一个块。
type RecallPendingEmbedding struct {
	Hash    string
	Heading string
	Content string
}

// RecallEmbedding 是一个向量：小端 float32 的原始字节（与 Swift 的 MemoryIndex.encode 相同）。
type RecallEmbedding struct {
	Hash   string
	Vector []byte
}

// OpenRecallIndex 打开（必要时创建）path 处的检索索引。打不开、结构版本对不上或完整性检查不通过时视为索引损坏：
// 删除后重建（索引只是派生数据）。对应 MemoryIndexDatabase.init(path:)。
func OpenRecallIndex(ctx context.Context, path string, opts RecallIndexOptions) (*RecallIndex, error) {
	abs, err := filepath.Abs(path)
	if err != nil {
		return nil, domain.Unusable("path", err)
	}
	if err := os.MkdirAll(filepath.Dir(abs), 0o700); err != nil {
		return nil, domain.Unusable("directory", err)
	}
	x, err := openRecallIndex(ctx, abs, opts)
	if err == nil {
		return x, nil
	}
	logger := opts.Logger
	if logger == nil {
		logger = slog.Default()
	}
	logger.Warn("recall index unusable, rebuilding from scratch", "error_type", fmt.Sprintf("%T", err))
	if err := RemoveRecallIndexFiles(abs); err != nil {
		return nil, domain.Unusable("recall-index-reset", err)
	}
	x, err = openRecallIndex(ctx, abs, opts)
	if err != nil {
		return nil, domain.Unusable("recall-index-open", err)
	}
	return x, nil
}

// RemoveRecallIndexFiles 删除索引文件及其 -wal、-shm。索引打不开、没法清理其中的内容时用它（索引可重建）。
// 对应 AppModel.scrubRecallIndex 的兜底分支。
func RemoveRecallIndexFiles(path string) error {
	var errs []error
	for _, suffix := range []string{"", "-wal", "-shm"} {
		if err := os.Remove(path + suffix); err != nil && !errors.Is(err, os.ErrNotExist) {
			errs = append(errs, err)
		}
	}
	return errors.Join(errs...)
}

func openRecallIndex(ctx context.Context, abs string, opts RecallIndexOptions) (_ *RecallIndex, err error) {
	x := &RecallIndex{path: abs, log: opts.Logger, busyTimeout: opts.BusyTimeout, sleep: sleepContext}
	if x.log == nil {
		x.log = slog.Default()
	}
	if x.busyTimeout <= 0 {
		x.busyTimeout = 5 * time.Second
	}
	readers := opts.ReadConnections
	if readers <= 0 {
		readers = 4
	}
	defer func() {
		if err != nil {
			_ = x.Close()
		}
	}()
	// 与主数据库相同的连接设置（dataSourceName）：WAL、secure_delete——删除的内容在页面里清零，而不是只标记为空闲。
	x.writeDB, err = sql.Open("sqlite", dataSourceName(abs, x.busyTimeout, false))
	if err != nil {
		return nil, err
	}
	x.writeDB.SetMaxOpenConns(1)
	x.writeDB.SetConnMaxLifetime(0)
	var mode string
	if err := x.writeDB.QueryRowContext(ctx, "PRAGMA journal_mode").Scan(&mode); err != nil {
		return nil, err
	}
	var secureDelete, version, tables int
	if err := x.writeDB.QueryRowContext(ctx, "PRAGMA secure_delete").Scan(&secureDelete); err != nil {
		return nil, err
	}
	if mode != "wal" || secureDelete != 1 {
		return nil, errors.New("store: recall index pragmas not in effect")
	}
	if err := x.writeDB.QueryRowContext(ctx, "PRAGMA user_version").Scan(&version); err != nil {
		return nil, err
	}
	if err := x.writeDB.QueryRowContext(ctx, "SELECT COUNT(*) FROM sqlite_master").Scan(&tables); err != nil {
		return nil, err
	}
	switch {
	case version == 0 && tables == 0:
		tx, err := x.writeDB.BeginTx(ctx, nil)
		if err != nil {
			return nil, err
		}
		if _, err := tx.Exec(recallIndexSchema); err != nil {
			_ = tx.Rollback()
			return nil, err
		}
		if _, err := tx.Exec("PRAGMA user_version = " + strconv.Itoa(recallIndexSchemaVersion)); err != nil {
			_ = tx.Rollback()
			return nil, err
		}
		if err := tx.Commit(); err != nil {
			return nil, err
		}
	case version != recallIndexSchemaVersion:
		return nil, errors.New("store: recall index schema version mismatch")
	default:
		// 文件头完好、数据页损坏的索引在这里被发现（IndexCorruptionTests.damagedPages）。
		rows, err := x.writeDB.QueryContext(ctx, "PRAGMA quick_check")
		if err != nil {
			return nil, err
		}
		var lines []string
		for rows.Next() {
			var line string
			if err := rows.Scan(&line); err != nil {
				_ = rows.Close()
				return nil, err
			}
			lines = append(lines, line)
		}
		if err := errors.Join(rows.Err(), rows.Close()); err != nil {
			return nil, err
		}
		if len(lines) != 1 || lines[0] != "ok" {
			return nil, errors.New("store: recall index failed its integrity check")
		}
	}
	x.readDB, err = sql.Open("sqlite", dataSourceName(abs, x.busyTimeout, true))
	if err != nil {
		return nil, err
	}
	x.readDB.SetMaxOpenConns(readers)
	x.readDB.SetMaxIdleConns(readers)
	if err := x.readDB.PingContext(ctx); err != nil {
		return nil, err
	}
	return x, nil
}

// Close 关闭全部连接。
func (x *RecallIndex) Close() error {
	var errs []error
	if x.readDB != nil {
		errs = append(errs, x.readDB.Close())
	}
	if x.writeDB != nil {
		errs = append(errs, x.writeDB.Close())
	}
	return errors.Join(errs...)
}

// Path 返回索引文件的路径。
func (x *RecallIndex) Path() string { return x.path }

func (x *RecallIndex) write(ctx context.Context, fn func(tx *sql.Tx) error) error {
	tx, err := x.writeDB.BeginTx(ctx, nil)
	if err != nil {
		return fmt.Errorf("store: recall index begin write: %w", err)
	}
	if err := fn(tx); err != nil {
		_ = tx.Rollback()
		return err
	}
	if err := tx.Commit(); err != nil {
		return fmt.Errorf("store: recall index commit: %w", err)
	}
	return nil
}

func (x *RecallIndex) read(ctx context.Context, fn func(tx *sql.Tx) error) error {
	tx, err := x.readDB.BeginTx(ctx, &sql.TxOptions{ReadOnly: true})
	if err != nil {
		return fmt.Errorf("store: recall index begin read: %w", err)
	}
	defer func() { _ = tx.Rollback() }()
	return fn(tx)
}

// MARK: 同步

// RemovalGeneration 返回删除清理的次数。读主数据库之前取它，写入时交回（SyncRecords 的 readAt）。
func (x *RecallIndex) RemovalGeneration() int {
	x.mu.Lock()
	defer x.mu.Unlock()
	return x.removalGeneration
}

// SyncRecords 让索引里的块与 records 一致：内容没变的保留（向量按内容哈希复用），变了的重建，不在其中的删除。
// 对应 MemoryIndex.syncRecords(_:readAt:)。
//
// records 是在代际 readAt 时从主数据库读出的：之后发生过删除清理的话什么都不写，applied 为 false，由调用方重新读取。
// 否则一次与删除并发的同步会把刚清掉的内容按旧的读取结果写回索引。
func (x *RecallIndex) SyncRecords(ctx context.Context, records []RecallRecord, readAt int) (result RecallSyncResult, applied bool, err error) {
	x.mu.Lock()
	defer x.mu.Unlock()
	if readAt != x.removalGeneration {
		return RecallSyncResult{}, false, nil
	}
	// 同一个标识出现多次时以最后一条为准（Swift 用字典收集）。
	wanted := make(map[string]int, len(records))
	for i, record := range records {
		wanted[record.Ref] = i
	}
	err = x.write(ctx, func(tx *sql.Tx) error {
		result = RecallSyncResult{}
		known := map[string]string{}
		rows, err := tx.Query("SELECT ref, hash FROM chunk WHERE ref IS NOT NULL")
		if err != nil {
			return err
		}
		for rows.Next() {
			var ref, hash string
			if err := rows.Scan(&ref, &hash); err != nil {
				_ = rows.Close()
				return err
			}
			known[ref] = hash
		}
		if err := errors.Join(rows.Err(), rows.Close()); err != nil {
			return err
		}
		for ref, hash := range known {
			i, keep := wanted[ref]
			if keep && records[i].Hash == hash {
				continue
			}
			if _, err := tx.Exec("DELETE FROM chunk WHERE ref = ?", ref); err != nil {
				return err
			}
			if !keep {
				result.Removed++
			}
		}
		for i, record := range records {
			if wanted[record.Ref] != i {
				continue
			}
			if hash, ok := known[record.Ref]; ok && hash == record.Hash {
				result.Unchanged++
				continue
			}
			var day any
			if record.Day != nil {
				day = toUnix(*record.Day)
			}
			if _, err := tx.Exec(
				"INSERT INTO chunk (file, heading, position, content, day, terms, hash, ref) VALUES (?, ?, 0, ?, ?, ?, ?, ?)",
				record.File, record.Heading, record.Content, day, record.Terms, record.Hash, record.Ref,
			); err != nil {
				return err
			}
			result.Indexed++
		}
		if result.Indexed > 0 || result.Removed > 0 {
			// 内容变了或被删除的块，其向量不再被引用。向量是正文的派生物，不留到下一次补算向量时才清理。
			if _, err := tx.Exec("DELETE FROM embedding WHERE hash NOT IN (SELECT hash FROM chunk)"); err != nil {
				return err
			}
		}
		return nil
	})
	if err != nil {
		return RecallSyncResult{}, false, err
	}
	return result, true, nil
}

// MARK: 删除后的清理

// RemoveRecordsNotIn 删掉索引里主数据库已经没有的记录（existing 是仍然存在的记录的标识），连同不再被引用的向量。
// 返回删掉的块数。对应 MemoryIndex.removeRecords(notIn:)。
//
// 只删不加：新增与改动仍由 SyncRecords 处理。在读出 existing 之后才写入主数据库、又已经同步进来的记录
// 会被这里误删，下一次同步补回（索引只是缓存）。
func (x *RecallIndex) RemoveRecordsNotIn(ctx context.Context, existing map[string]bool) (int, error) {
	x.mu.Lock()
	defer x.mu.Unlock()
	x.removalGeneration++
	removed := 0
	err := x.write(ctx, func(tx *sql.Tx) error {
		removed = 0
		rows, err := tx.Query("SELECT ref FROM chunk WHERE ref IS NOT NULL")
		if err != nil {
			return err
		}
		var gone []string
		for rows.Next() {
			var ref string
			if err := rows.Scan(&ref); err != nil {
				_ = rows.Close()
				return err
			}
			if !existing[ref] {
				gone = append(gone, ref)
			}
		}
		if err := errors.Join(rows.Err(), rows.Close()); err != nil {
			return err
		}
		for _, ref := range gone {
			if _, err := tx.Exec("DELETE FROM chunk WHERE ref = ?", ref); err != nil {
				return err
			}
		}
		// 没有删掉块时也清一遍：此前由同步删掉的块，向量可能还留着。
		if _, err := tx.Exec("DELETE FROM embedding WHERE hash NOT IN (SELECT hash FROM chunk)"); err != nil {
			return err
		}
		removed = len(gone)
		return nil
	})
	if err != nil {
		return 0, err
	}
	return removed, nil
}

// ScrubDeletedContent：被删除的内容在索引文件里还可能留有痕迹——全文索引的旧段（删除只打了标记）和 WAL 文件。
// 重建全文索引并截断 WAL；截不断时返回 domain.ErrResidueNotCleared（与主数据库的时间段删除同一标准）。
// 对应 MemoryIndex.scrubDeletedContent。
//
// 全文索引整个重建而不是 'optimize'：逐条删除、每次都 optimize 时，FTS5 会把删除标记连同被删的词留在合并后的段里
// （RecallIndexScrubTests.repeatedSingleDeletionsLeaveNoIndexTerms）。Swift 用 FTS5 的 'rebuild'；这里与主数据库的
// rebuildFullTextIndexes 一样用 'delete-all' 加按 chunk 表重新索引——结果相同（只取决于现有的块），
// 而且不依赖表是否带外部内容（无内容的 FTS5 表对 'rebuild' 直接报错）。耗时随索引大小增长，只在用户删除与启动时做。
// Swift 还重建 section_fts（Markdown 来源的节）；Hub 的索引只有主数据库来源，没有那张表。
//
// compactFile：另外重写整个文件（VACUUM），清掉旧版本留在空闲页里的内容。耗时随索引大小增长，只在启动时的清理里用。
func (x *RecallIndex) ScrubDeletedContent(ctx context.Context, compactFile bool) error {
	if err := x.write(ctx, func(tx *sql.Tx) error {
		if _, err := tx.Exec("INSERT INTO chunk_fts (chunk_fts) VALUES ('delete-all')"); err != nil {
			return err
		}
		_, err := tx.Exec("INSERT INTO chunk_fts (rowid, terms) SELECT id, terms FROM chunk ORDER BY id")
		return err
	}); err != nil {
		return err
	}
	conn, err := x.writeDB.Conn(ctx)
	if err != nil {
		return err
	}
	defer conn.Close()
	if compactFile {
		var free int
		if err := conn.QueryRowContext(ctx, "PRAGMA freelist_count").Scan(&free); err != nil {
			return err
		}
		if free > 0 {
			if _, err := conn.ExecContext(ctx, "VACUUM"); err != nil {
				return err
			}
		}
	}
	// 重试的节奏由下面的循环掌握：检查点期间关掉连接自己的忙等。
	if _, err := conn.ExecContext(ctx, "PRAGMA busy_timeout = 0"); err != nil {
		return err
	}
	defer func() {
		_, _ = conn.ExecContext(context.WithoutCancel(ctx), "PRAGMA busy_timeout = "+strconv.FormatInt(x.busyTimeout.Milliseconds(), 10))
	}()
	// 有别的连接正在读（补算向量的一次读取、一次检索）时截断不报错，而是什么都不截断：必须看返回值，并在读事务结束后重试。
	for attempt := 0; attempt < 10; attempt++ {
		var busy, logFrames, checkpointed int
		err := conn.QueryRowContext(ctx, "PRAGMA wal_checkpoint(TRUNCATE)").Scan(&busy, &logFrames, &checkpointed)
		if err == nil && busy == 0 {
			return nil
		}
		if err != nil && !isBusy(err) {
			return err
		}
		if err := x.sleep(ctx, time.Duration(100*(attempt+1))*time.Millisecond); err != nil {
			return err
		}
	}
	// 没能截断：被删内容的旧页还在 -wal 文件里。不能把这当成清理完成。
	x.log.Error("recall index wal truncate after removing deleted records did not complete: readers kept the log busy")
	return domain.ResidueNotCleared()
}

// MARK: 检索

func (f RecallFilter) sql() (string, []any) {
	var filters []string
	var args []any
	if f.Restricted {
		var parts []string
		for _, file := range f.Files {
			parts = append(parts, "c.file = ?")
			args = append(args, file)
		}
		for _, prefix := range f.FilePrefixes {
			parts = append(parts, `c.file LIKE ? ESCAPE '\'`)
			args = append(args, likePrefix(prefix))
		}
		if len(parts) == 0 {
			filters = append(filters, "(0)")
		} else {
			filters = append(filters, "("+strings.Join(parts, " OR ")+")")
		}
	}
	if f.DayFrom != nil && f.DayTo != nil {
		filters = append(filters, "c.day IS NOT NULL AND c.day >= ? AND c.day <= ?")
		args = append(args, toUnix(*f.DayFrom), toUnix(*f.DayTo))
	}
	if len(filters) == 0 {
		return "", nil
	}
	return " AND " + strings.Join(filters, " AND "), args
}

func likePrefix(prefix string) string {
	return strings.NewReplacer(`\`, `\\`, `%`, `\%`, `_`, `\_`).Replace(prefix) + "%"
}

const recallChunkColumns = "c.id, c.file, c.heading, c.content, c.day, c.terms, c.ref"

func scanRecallChunk(scan func(dest ...any) error, extra ...any) (RecallChunk, error) {
	var chunk RecallChunk
	var day sql.NullFloat64
	var ref sql.NullString
	dest := append([]any{&chunk.ID, &chunk.File, &chunk.Heading, &chunk.Content, &day, &chunk.Terms, &ref}, extra...)
	if err := scan(dest...); err != nil {
		return RecallChunk{}, err
	}
	if day.Valid {
		t := fromUnix(day.Float64)
		chunk.Day = &t
	}
	chunk.Ref = ref.String
	return chunk, nil
}

// KeywordHits 是全文检索：match 是 FTS5 的查询表达式（各检索词之间"或"），按 bm25 排序取前 limit 条。
// 对应 MemoryIndex.keywordCandidates 的查询部分。
func (x *RecallIndex) KeywordHits(ctx context.Context, match string, filter RecallFilter, limit int) ([]RecallKeywordHit, error) {
	extra, args := filter.sql()
	var hits []RecallKeywordHit
	err := x.read(ctx, func(tx *sql.Tx) error {
		query := "SELECT " + recallChunkColumns + ", bm25(chunk_fts) AS rank FROM chunk_fts JOIN chunk c ON c.id = chunk_fts.rowid" +
			" WHERE chunk_fts MATCH ?" + extra + " ORDER BY rank LIMIT ?"
		rows, err := tx.Query(query, append(append([]any{match}, args...), limit)...)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var rank float64
			chunk, err := scanRecallChunk(rows.Scan, &rank)
			if err != nil {
				return err
			}
			hits = append(hits, RecallKeywordHit{Chunk: chunk, Rank: rank})
		}
		return rows.Err()
	})
	return hits, err
}

// EachVector 把（过滤后的）全部块在 model 下的向量逐个交给 visit，按块的 id 从小到大。vector 只在回调期间有效。
// 对应 MemoryIndex.vectorCandidates 的扫描部分。
func (x *RecallIndex) EachVector(ctx context.Context, model string, filter RecallFilter, visit func(chunkID int64, vector []byte)) error {
	extra, args := filter.sql()
	return x.read(ctx, func(tx *sql.Tx) error {
		rows, err := tx.Query(
			"SELECT c.id, e.vector FROM chunk c JOIN embedding e ON e.hash = c.hash AND e.model = ? WHERE 1"+extra+" ORDER BY c.id",
			append([]any{model}, args...)...,
		)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var id int64
			var vector sql.RawBytes
			if err := rows.Scan(&id, &vector); err != nil {
				return err
			}
			visit(id, vector)
		}
		return rows.Err()
	})
}

// Chunks 按 id 读出块（顺序不定）。
func (x *RecallIndex) Chunks(ctx context.Context, ids []int64) ([]RecallChunk, error) {
	if len(ids) == 0 {
		return nil, nil
	}
	list := make([]string, len(ids))
	for i, id := range ids {
		list[i] = strconv.FormatInt(id, 10)
	}
	var chunks []RecallChunk
	err := x.read(ctx, func(tx *sql.Tx) error {
		rows, err := tx.Query("SELECT " + recallChunkColumns + " FROM chunk c WHERE c.id IN (" + strings.Join(list, ",") + ")")
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			chunk, err := scanRecallChunk(rows.Scan)
			if err != nil {
				return err
			}
			chunks = append(chunks, chunk)
		}
		return rows.Err()
	})
	return chunks, err
}

// MARK: 向量

// PruneEmbeddings 清掉不再对应任何块的向量（内容改了、删了），以及别的模型的向量（换过模型）：索引不会无限增长。
func (x *RecallIndex) PruneEmbeddings(ctx context.Context, model string) error {
	return x.write(ctx, func(tx *sql.Tx) error {
		_, err := tx.Exec("DELETE FROM embedding WHERE model != ? OR hash NOT IN (SELECT hash FROM chunk)", model)
		return err
	})
}

// PendingEmbeddings 返回在 model 下还没有向量的块，每个内容哈希一条，最多 limit 条。
func (x *RecallIndex) PendingEmbeddings(ctx context.Context, model string, limit int) ([]RecallPendingEmbedding, error) {
	var pending []RecallPendingEmbedding
	err := x.read(ctx, func(tx *sql.Tx) error {
		rows, err := tx.Query(`
			SELECT c.hash, c.heading, c.content FROM chunk c
			WHERE NOT EXISTS (SELECT 1 FROM embedding e WHERE e.model = ? AND e.hash = c.hash)
			GROUP BY c.hash LIMIT ?`, model, limit)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var item RecallPendingEmbedding
			if err := rows.Scan(&item.Hash, &item.Heading, &item.Content); err != nil {
				return err
			}
			pending = append(pending, item)
		}
		return rows.Err()
	})
	return pending, err
}

// StoreEmbeddings 写入向量。算向量期间块可能已被删除（用户删除了数据）：不再有块引用的向量不写进来。
func (x *RecallIndex) StoreEmbeddings(ctx context.Context, model string, embeddings []RecallEmbedding) error {
	return x.write(ctx, func(tx *sql.Tx) error {
		for _, item := range embeddings {
			if _, err := tx.Exec(
				"INSERT OR REPLACE INTO embedding (model, hash, vector) SELECT ?, ?, ? WHERE EXISTS (SELECT 1 FROM chunk WHERE hash = ?)",
				model, item.Hash, item.Vector, item.Hash,
			); err != nil {
				return err
			}
		}
		return nil
	})
}

// EmbeddingStatus 返回不同内容的块数，以及其中在 model 下已有向量的个数。对应 MemoryIndex.embeddingStatus。
func (x *RecallIndex) EmbeddingStatus(ctx context.Context, model string) (chunks, embedded int, err error) {
	err = x.read(ctx, func(tx *sql.Tx) error {
		if err := tx.QueryRow("SELECT COUNT(DISTINCT hash) FROM chunk").Scan(&chunks); err != nil {
			return err
		}
		return tx.QueryRow(
			"SELECT COUNT(*) FROM embedding e WHERE e.model = ? AND e.hash IN (SELECT hash FROM chunk)", model,
		).Scan(&embedded)
	})
	return chunks, embedded, err
}

// HoldsRecord 报告这条记录在索引里的内容哈希是不是 hash。
func (x *RecallIndex) HoldsRecord(ctx context.Context, ref, hash string) (bool, error) {
	var held bool
	err := x.read(ctx, func(tx *sql.Tx) error {
		return tx.QueryRow("SELECT EXISTS (SELECT 1 FROM chunk WHERE ref = ? AND hash = ?)", ref, hash).Scan(&held)
	})
	return held, err
}

// Refs 返回索引里全部记录的标识（不含内容）。
func (x *RecallIndex) Refs(ctx context.Context) ([]string, error) {
	var refs []string
	err := x.read(ctx, func(tx *sql.Tx) error {
		rows, err := tx.Query("SELECT ref FROM chunk WHERE ref IS NOT NULL ORDER BY id")
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var ref string
			if err := rows.Scan(&ref); err != nil {
				return err
			}
			refs = append(refs, ref)
		}
		return rows.Err()
	})
	return refs, err
}

// Counts 返回块数、向量数与文件里的空闲页数（诊断与测试用，不含内容）。
func (x *RecallIndex) Counts(ctx context.Context) (chunks, embeddings, freePages int, err error) {
	err = x.read(ctx, func(tx *sql.Tx) error {
		if err := tx.QueryRow("SELECT COUNT(*) FROM chunk").Scan(&chunks); err != nil {
			return err
		}
		if err := tx.QueryRow("SELECT COUNT(*) FROM embedding").Scan(&embeddings); err != nil {
			return err
		}
		return tx.QueryRow("PRAGMA freelist_count").Scan(&freePages)
	})
	return chunks, embeddings, freePages, err
}
