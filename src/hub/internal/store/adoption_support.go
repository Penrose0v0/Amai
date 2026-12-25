package store

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"math"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"sort"
	"strings"
	"sync"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/textrules"
)

// 接管 Swift 主数据库（docs/host-client-architecture.md §8.4）与回滚（§8.5）用到的存储层支持。编排在 internal/adopt；
// 这里只有必须直接读写数据库文件的部分：不经迁移地生成快照、逐表的指纹（行数与内容摘要，用来判断接管前后逐表等价）、
// 全文索引的探测查询、完整性检查，以及把接管时追加的迁移整体撤回（回到 Swift 的 v7 schema）。
// 都不把内容带出这个包：指纹是哈希，全文索引的探测只返回 rowid。

// openFile 打开一个数据库文件（不经 Open：不迁移、不重放墓碑日志）。
//
//   - immutable：按不会再变的文件只读打开（VACUUM INTO 生成的快照），不加锁、不在旁边建出 -wal / -shm；
//   - readOnly：普通的只读连接（停着的主数据库，可能带着没有检查点的 WAL）；
//   - 两者都为 false：读写连接，外键检查关闭（撤回迁移时要删表、删列）。
func openFile(file string, immutable, readOnly bool) (*sql.DB, error) {
	abs, err := filepath.Abs(file)
	if err != nil {
		return nil, domain.Unusable("path", err)
	}
	if _, err := os.Stat(abs); err != nil {
		return nil, domain.Unusable("open", err)
	}
	u := url.URL{Scheme: "file", Path: abs}
	var query string
	switch {
	case immutable:
		query = "?mode=ro&immutable=1&_pragma=query_only(ON)"
	case readOnly:
		query = "?mode=ro&_pragma=query_only(ON)&_pragma=busy_timeout(5000)"
	default:
		query = "?_pragma=busy_timeout(5000)&_pragma=journal_mode(WAL)&_pragma=foreign_keys(OFF)&_pragma=secure_delete(ON)&_txlock=immediate"
	}
	db, err := sql.Open("sqlite", u.String()+query)
	if err != nil {
		return nil, domain.Unusable("open", err)
	}
	db.SetMaxOpenConns(1)
	if err := db.Ping(); err != nil {
		_ = db.Close()
		return nil, domain.Unusable("open", err)
	}
	return db, nil
}

// SnapshotFile 把 src 处的数据库复制成一个事务一致的独立文件（VACUUM INTO）。不经 Open：不迁移、不改动 src
// （Swift 的数据库在接管之前必须原样保留）。目标已存在时拒绝。src 带着没有检查点的 WAL 时，快照包含 WAL 里的内容。
func SnapshotFile(ctx context.Context, src, dest string) error {
	if _, err := os.Lstat(dest); err == nil {
		return domain.InvalidWrite("snapshot target exists")
	} else if !errors.Is(err, os.ErrNotExist) {
		return err
	}
	abs, err := filepath.Abs(src)
	if err != nil {
		return domain.Unusable("path", err)
	}
	if _, err := os.Stat(abs); err != nil {
		return domain.Unusable("open", err)
	}
	// 只读打开（mode=ro）：源文件不会被写。不能加 query_only——它连写到另一个文件的 VACUUM INTO 也拒绝。
	u := url.URL{Scheme: "file", Path: abs}
	db, err := sql.Open("sqlite", u.String()+"?mode=ro&_pragma=busy_timeout(5000)")
	if err != nil {
		return domain.Unusable("open", err)
	}
	defer db.Close()
	db.SetMaxOpenConns(1)
	if _, err := db.ExecContext(ctx, "VACUUM INTO ?", dest); err != nil {
		_ = os.Remove(dest)
		return fmt.Errorf("store: snapshot: %w", err)
	}
	return nil
}

// CheckFile 对一个数据库文件做完整性检查与外键检查（只读）。返回发现的问题（只有表名与类别，没有内容）。
func CheckFile(ctx context.Context, file string, immutable bool) ([]string, error) {
	db, err := openFile(file, immutable, true)
	if err != nil {
		return nil, err
	}
	defer db.Close()
	var problems []string
	rows, err := db.QueryContext(ctx, "PRAGMA integrity_check")
	if err != nil {
		return nil, domain.Unusable("integrity", err)
	}
	for rows.Next() {
		var line string
		if err := rows.Scan(&line); err != nil {
			rows.Close()
			return nil, err
		}
		if line != "ok" {
			problems = append(problems, "integrity: "+line)
		}
	}
	if err := errors.Join(rows.Err(), rows.Close()); err != nil {
		return nil, err
	}
	rows, err = db.QueryContext(ctx, "PRAGMA foreign_key_check")
	if err != nil {
		return nil, domain.Unusable("foreign-keys", err)
	}
	counts := map[string]int{}
	for rows.Next() {
		var table, parent string
		var rowid sql.NullInt64
		var fk int
		if err := rows.Scan(&table, &rowid, &parent, &fk); err != nil {
			rows.Close()
			return nil, err
		}
		counts[table+" → "+parent]++
	}
	if err := errors.Join(rows.Err(), rows.Close()); err != nil {
		return nil, err
	}
	for _, key := range keysOf(counts) {
		problems = append(problems, fmt.Sprintf("foreign key: %s (%d rows)", key, counts[key]))
	}
	return problems, nil
}

// MARK: 基线 schema

// baselineColumn 是基线 schema 里一列的定义（PRAGMA table_info）。
type baselineColumn struct {
	Name    string
	Type    string
	NotNull bool
	Default sql.NullString
	PK      int
}

type baselineSchema struct {
	// tables：基线里的普通表（不含虚表与 FTS5 的影子表）→ 列。
	tables map[string][]baselineColumn
	// objects：基线里全部的 schema 对象（类型 + 名字），含虚表、影子表与自动索引。
	objects map[string]bool
}

var (
	baselineOnce sync.Once
	baseline     baselineSchema
	baselineErr  error
)

// loadBaseline 在一个内存数据库里执行基线 DDL，读出各表的列与全部对象。结果缓存。
func loadBaseline() (baselineSchema, error) {
	baselineOnce.Do(func() {
		db, err := sql.Open("sqlite", "file:baseline?mode=memory")
		if err != nil {
			baselineErr = err
			return
		}
		defer db.Close()
		db.SetMaxOpenConns(1)
		tx, err := db.Begin()
		if err != nil {
			baselineErr = err
			return
		}
		defer func() { _ = tx.Rollback() }()
		if err := applyBaseline(tx, 0); err != nil {
			baselineErr = err
			return
		}
		baseline, baselineErr = readSchema(tx)
	})
	return baseline, baselineErr
}

// schemaObjectKey 是 sqlite_master 里一个对象的键。
func schemaObjectKey(kind, name string) string { return kind + ":" + name }

// readSchema 读出一个数据库的普通表与列、全部对象。
func readSchema(q interface {
	Query(query string, args ...any) (*sql.Rows, error)
}) (baselineSchema, error) {
	out := baselineSchema{tables: map[string][]baselineColumn{}, objects: map[string]bool{}}
	rows, err := q.Query("SELECT type, name, COALESCE(sql, '') FROM sqlite_master")
	if err != nil {
		return out, err
	}
	var tables []string
	for rows.Next() {
		var kind, name, text string
		if err := rows.Scan(&kind, &name, &text); err != nil {
			rows.Close()
			return out, err
		}
		out.objects[schemaObjectKey(kind, name)] = true
		upper := strings.ToUpper(text)
		if kind == "table" && !strings.HasPrefix(upper, "CREATE VIRTUAL TABLE") && !isShadowTable(name) && name != "sqlite_sequence" {
			tables = append(tables, name)
		}
	}
	if err := errors.Join(rows.Err(), rows.Close()); err != nil {
		return out, err
	}
	for _, table := range tables {
		columns, err := tableColumns(q, table)
		if err != nil {
			return out, err
		}
		out.tables[table] = columns
	}
	return out, nil
}

// isShadowTable：FTS5 的影子表（<表>_data、_idx、_docsize、_config、_content）。
func isShadowTable(name string) bool {
	for _, table := range fullTextTables {
		if strings.HasPrefix(name, table+"_") {
			return true
		}
	}
	return false
}

func tableColumns(q interface {
	Query(query string, args ...any) (*sql.Rows, error)
}, table string) ([]baselineColumn, error) {
	rows, err := q.Query("SELECT name, type, \"notnull\", dflt_value, pk FROM pragma_table_info(?) ORDER BY cid", table)
	if err != nil {
		return nil, err
	}
	var columns []baselineColumn
	for rows.Next() {
		var c baselineColumn
		var notNull int
		if err := rows.Scan(&c.Name, &c.Type, &notNull, &c.Default, &c.PK); err != nil {
			rows.Close()
			return nil, err
		}
		c.NotNull = notNull != 0
		columns = append(columns, c)
	}
	return columns, errors.Join(rows.Err(), rows.Close())
}

// MARK: 逐表的指纹

// TableFingerprint 是一张表在基线列上的行数与内容摘要（SHA-256，按主键或 rowid 排序，每个值带类型标记）。
// 不含任何内容：只能用来判断两份数据是否逐行相同。
type TableFingerprint struct {
	Rows   int64  `json:"rows"`
	Digest string `json:"digest"`
}

// BaselineFingerprints 计算一个数据库文件里每一张基线表（v7 的普通表，加上 sqlite_sequence）在**基线的列**上的指纹。
// 接管时追加的列（capture.device_id 等）与追加的表不参与：接管前后基线数据逐表等价，指纹就相同。
// 全文索引不在内（它们是可重建的，用 FullTextMatches 比较检索结果）。
func BaselineFingerprints(ctx context.Context, file string, immutable bool) (map[string]TableFingerprint, error) {
	return fingerprints(ctx, file, immutable, nil)
}

// levelColumns 是各表里记录隐私等级的列。接管时的第六条迁移按规则改变它们（level_migration.go），所以不能要求逐行相同：
// 内容用 ContentFingerprints 比较，等级用 CompareLevels 核对。
var levelColumns = map[string][]string{
	"block":    {"privacy_level", "privacy_basis"},
	"context":  {"app_level", "app_basis", "title_level", "title_basis"},
	"activity": {"privacy_level", "privacy_floor", "privacy_floor_unclassified"},
	"memory":   {"privacy_level", "privacy_floor", "privacy_floor_unclassified"},
	"note":     {"privacy_level", "privacy_basis"},
	"person":   {"privacy_level", "privacy_floor"},
}

// ContentFingerprints 与 BaselineFingerprints 相同，但不含隐私等级的列；只返回有这种列的表。
func ContentFingerprints(ctx context.Context, file string, immutable bool) (map[string]TableFingerprint, error) {
	return fingerprints(ctx, file, immutable, levelColumns)
}

// CompareLevels 核对接管前（snapshot）后的隐私等级，返回不合规则的表与列：等级只能不变、升高或变成未分类；
// 用户设定的与 L4 不能变成别的；没有等级的内容块仍然没有等级，或变成 L4。
func CompareLevels(ctx context.Context, snapshot, adopted string) ([]string, error) {
	type fields struct{ table, key, level, basis string }
	before, err := openFile(snapshot, true, true)
	if err != nil {
		return nil, err
	}
	defer before.Close()
	after, err := openFile(adopted, false, true)
	if err != nil {
		return nil, err
	}
	defer after.Close()
	compare := func(f fields) (bool, error) {
		query := "SELECT " + f.key + ", " + f.level + ", " + f.basis + " FROM " + f.table + " ORDER BY " + f.key
		old, err := before.QueryContext(ctx, query)
		if err != nil {
			return false, err
		}
		defer old.Close()
		now, err := after.QueryContext(ctx, query)
		if err != nil {
			return false, err
		}
		defer now.Close()
		for old.Next() {
			if !now.Next() {
				return false, now.Err()
			}
			var oldKey, newKey any
			var oldLevel, newLevel sql.NullInt64
			var oldBasis, newBasis sql.NullString
			if err := errors.Join(old.Scan(&oldKey, &oldLevel, &oldBasis), now.Scan(&newKey, &newLevel, &newBasis)); err != nil {
				return false, err
			}
			user := oldBasis.String == string(domain.BasisUser)
			prohibited := oldLevel.Valid && oldLevel.Int64 == int64(domain.CloudProhibited)
			switch {
			case oldKey != newKey, user && (oldLevel != newLevel || oldBasis != newBasis), prohibited && newLevel != oldLevel,
				newLevel.Valid && levelRank(newLevel) < levelRank(oldLevel),
				f.table == "block" && !oldLevel.Valid && newLevel.Valid && newLevel.Int64 != int64(domain.CloudProhibited):
				return false, nil
			}
		}
		return !now.Next(), errors.Join(old.Err(), now.Err())
	}
	var problems []string
	for _, f := range []fields{
		{"block", "id", "privacy_level", "privacy_basis"}, {"context", "id", "app_level", "app_basis"}, {"context", "id", "title_level", "title_basis"},
		{"activity", "seq", "privacy_level", "privacy_basis"}, {"memory", "seq", "privacy_level", "privacy_basis"},
		{"note", "CAST(id AS TEXT)", "privacy_level", "privacy_basis"}, {"person", "seq", "privacy_level", "privacy_basis"},
	} {
		ok, err := compare(f)
		if err != nil {
			return nil, fmt.Errorf("store: compare %s.%s: %w", f.table, f.level, err)
		}
		if !ok {
			problems = append(problems, f.table+"."+f.level)
		}
	}
	return problems, nil
}

// fingerprints：skip 为 nil 时计算每一张基线表的全部列；否则只算 skip 里的表，去掉列出的列。
func fingerprints(ctx context.Context, file string, immutable bool, skip map[string][]string) (map[string]TableFingerprint, error) {
	base, err := loadBaseline()
	if err != nil {
		return nil, err
	}
	db, err := openFile(file, immutable, true)
	if err != nil {
		return nil, err
	}
	defer db.Close()
	conn, err := db.Conn(ctx)
	if err != nil {
		return nil, err
	}
	defer conn.Close()
	// 一个读事务：所有表看到同一个快照。
	tx, err := conn.BeginTx(ctx, &sql.TxOptions{ReadOnly: true})
	if err != nil {
		return nil, err
	}
	defer func() { _ = tx.Rollback() }()
	out := map[string]TableFingerprint{}
	for _, table := range keysOf(base.tables) {
		columns := base.tables[table]
		if skip != nil {
			if skip[table] == nil {
				continue
			}
			columns = slices.DeleteFunc(slices.Clone(columns), func(c baselineColumn) bool { return slices.Contains(skip[table], c.Name) })
		}
		fp, err := fingerprintTable(ctx, tx, table, columns)
		if err != nil {
			return nil, fmt.Errorf("store: fingerprint %s: %w", table, err)
		}
		out[table] = fp
	}
	if skip != nil {
		return out, nil
	}
	seq, err := fingerprintTable(ctx, tx, "sqlite_sequence", []baselineColumn{{Name: "name", PK: 1}, {Name: "seq"}})
	if err != nil {
		return nil, fmt.Errorf("store: fingerprint sqlite_sequence: %w", err)
	}
	out["sqlite_sequence"] = seq
	return out, nil
}

func quoteIdent(name string) string { return `"` + strings.ReplaceAll(name, `"`, `""`) + `"` }

func fingerprintTable(ctx context.Context, tx *sql.Tx, table string, columns []baselineColumn) (TableFingerprint, error) {
	names := make([]string, len(columns))
	var pk []baselineColumn
	for i, c := range columns {
		names[i] = quoteIdent(c.Name)
		if c.PK > 0 {
			pk = append(pk, c)
		}
	}
	slices.SortFunc(pk, func(a, b baselineColumn) int { return a.PK - b.PK })
	order := make([]string, 0, len(names))
	for _, c := range pk {
		order = append(order, quoteIdent(c.Name))
	}
	// 没有主键的表按全部列排序（与 rowid 无关：VACUUM 可能重排没有 INTEGER PRIMARY KEY 的表的 rowid）。
	if len(order) == 0 {
		order = names
	}
	query := "SELECT " + strings.Join(names, ", ") + " FROM " + quoteIdent(table) + " ORDER BY " + strings.Join(order, ", ")
	rows, err := tx.QueryContext(ctx, query)
	if err != nil {
		return TableFingerprint{}, err
	}
	defer rows.Close()
	hash := sha256.New()
	values := make([]any, len(columns))
	pointers := make([]any, len(columns))
	for i := range values {
		pointers[i] = &values[i]
	}
	var count int64
	var scratch [8]byte
	for rows.Next() {
		if err := rows.Scan(pointers...); err != nil {
			return TableFingerprint{}, err
		}
		count++
		for _, v := range values {
			switch x := v.(type) {
			case nil:
				hash.Write([]byte{0})
			case int64:
				hash.Write([]byte{1})
				binary.BigEndian.PutUint64(scratch[:], uint64(x))
				hash.Write(scratch[:])
			case float64:
				hash.Write([]byte{2})
				binary.BigEndian.PutUint64(scratch[:], math.Float64bits(x))
				hash.Write(scratch[:])
			case string:
				hash.Write([]byte{3})
				binary.BigEndian.PutUint64(scratch[:], uint64(len(x)))
				hash.Write(scratch[:])
				hash.Write([]byte(x))
			case []byte:
				hash.Write([]byte{4})
				binary.BigEndian.PutUint64(scratch[:], uint64(len(x)))
				hash.Write(scratch[:])
				hash.Write(x)
			case bool:
				hash.Write([]byte{1})
				var n uint64
				if x {
					n = 1
				}
				binary.BigEndian.PutUint64(scratch[:], n)
				hash.Write(scratch[:])
			default:
				return TableFingerprint{}, fmt.Errorf("unexpected column type %T", v)
			}
		}
		hash.Write([]byte{0xff})
	}
	if err := rows.Err(); err != nil {
		return TableFingerprint{}, err
	}
	return TableFingerprint{Rows: count, Digest: hex.EncodeToString(hash.Sum(nil))}, nil
}

// MARK: 全文索引的探测

// FullTextProbe 是一次全文检索的探测：哪张索引表、什么检索词，结果是命中的 rowid。
type FullTextProbe struct {
	Table      string `json:"table"`
	Expression string `json:"-"`
	// Hash 是检索词的哈希（报告里不出现检索词本身）。
	Hash string `json:"term_hash"`
}

// FullTextProbes 从一个数据库文件的数据里取出最多 perTable 个检索词（每张全文索引表各取），作为检索结果是否一致的探测。
// 词取自内容块、活动、记忆与人物的文字，经与检索相同的分词（textrules.QueryPhrases）。只返回表达式，不写任何地方。
func FullTextProbes(ctx context.Context, file string, immutable bool, perTable int) ([]FullTextProbe, error) {
	db, err := openFile(file, immutable, true)
	if err != nil {
		return nil, err
	}
	defer db.Close()
	sources := []struct{ table, query string }{
		{"block_fts", "SELECT text FROM block ORDER BY id"},
		{"activity_fts", "SELECT title || ' ' || COALESCE(summary, '') FROM activity ORDER BY seq"},
		{"memory_fts", "SELECT text FROM memory ORDER BY seq"},
		{"person_fts", "SELECT display_name FROM person WHERE status = 'active' ORDER BY seq"},
	}
	var probes []FullTextProbe
	for _, source := range sources {
		rows, err := db.QueryContext(ctx, source.query)
		if err != nil {
			return nil, fmt.Errorf("store: probe terms from %s: %w", source.table, err)
		}
		seen := map[string]bool{}
		var picked []string
		for rows.Next() && len(picked) < perTable {
			var text sql.NullString
			if err := rows.Scan(&text); err != nil {
				rows.Close()
				return nil, err
			}
			for _, term := range textrules.IndexTerms(text.String) {
				if len(picked) >= perTable {
					break
				}
				if seen[term] {
					continue
				}
				seen[term] = true
				picked = append(picked, term)
			}
		}
		if err := errors.Join(rows.Err(), rows.Close()); err != nil {
			return nil, err
		}
		sort.Strings(picked)
		for _, term := range picked {
			expression, ok := FullTextExpression(term, MatchAll)
			if !ok {
				continue
			}
			sum := sha256.Sum256([]byte(term))
			probes = append(probes, FullTextProbe{Table: source.table, Expression: expression, Hash: hex.EncodeToString(sum[:8])})
		}
	}
	return probes, nil
}

// FullTextMatches 在一个数据库文件里执行探测，返回命中的 rowid（升序）。
func FullTextMatches(ctx context.Context, file string, immutable bool, probes []FullTextProbe) ([][]int64, error) {
	db, err := openFile(file, immutable, true)
	if err != nil {
		return nil, err
	}
	defer db.Close()
	out := make([][]int64, len(probes))
	for i, probe := range probes {
		if !slices.Contains(fullTextTables, probe.Table) {
			return nil, fmt.Errorf("store: %q is not a full-text index", probe.Table)
		}
		rows, err := db.QueryContext(ctx, "SELECT rowid FROM "+probe.Table+" WHERE "+probe.Table+" MATCH ? ORDER BY rowid", probe.Expression)
		if err != nil {
			return nil, fmt.Errorf("store: probe %s: %w", probe.Table, err)
		}
		ids := []int64{}
		for rows.Next() {
			var id int64
			if err := rows.Scan(&id); err != nil {
				rows.Close()
				return nil, err
			}
			ids = append(ids, id)
		}
		if err := errors.Join(rows.Err(), rows.Close()); err != nil {
			return nil, err
		}
		out[i] = ids
	}
	return out, nil
}

// MARK: 撤回接管

// ReverseReport 是一次撤回的结果。只有数量与名字。
type ReverseReport struct {
	// DroppedObjects：删掉的表、索引、触发器（类型:名字）。
	DroppedObjects []string `json:"dropped_objects"`
	// DroppedColumns：删掉的列（表.列）。
	DroppedColumns []string `json:"dropped_columns"`
	// ForeignCaptures：不属于本机设备的感知次数（撤回之后它们归到这台 Mac 名下：v7 没有设备的概念）。
	ForeignCaptures int64 `json:"foreign_captures"`
}

// ErrNotHubLineage：数据库不是 Hub 建的或接管过的（没有可撤回的东西）。
var ErrNotHubLineage = errors.New("store: the database was not created or adopted by the Hub")

// ReverseAdoption 把 dir 下 Hub 持有的主数据库原地撤回成 Swift 的 v7 schema（§8.5 的"追加的迁移对旧版本可逆"）：
// 一个事务里删掉接管以来追加的触发器、索引、表与列（host_migration 也删掉，grdb_migrations 原样保留），
// 用与 Swift 逐位一致的分词（textrules，src/proto/conformance/textrules 的向量测试保证）重建四张全文索引，最后核对 schema
// 与基线的对象、列逐项相同。任何一步失败整个回滚，文件与之前相同。
//
// 基线表里的数据一行不动：接管之后写入的感知数据、活动、记忆、人物、删除留下的墓碑都保留。
// 调用方必须保证没有其他连接打开这个文件（Hub 已停止）。
func ReverseAdoption(ctx context.Context, dir string) (ReverseReport, error) {
	var report ReverseReport
	base, err := loadBaseline()
	if err != nil {
		return report, err
	}
	db, err := openFile(filepath.Join(dir, DatabaseFileName), false, false)
	if err != nil {
		return report, err
	}
	defer db.Close()
	conn, err := db.Conn(ctx)
	if err != nil {
		return report, err
	}
	defer conn.Close()
	tx, err := conn.BeginTx(ctx, nil)
	if err != nil {
		return report, err
	}
	defer func() { _ = tx.Rollback() }()

	hasHub, err := tableExists(tx, migrationTable)
	if err != nil {
		return report, err
	}
	if !hasHub {
		return report, ErrNotHubLineage
	}
	applied, err := queryInts(tx, "SELECT version FROM "+migrationTable+" ORDER BY version")
	if err != nil {
		return report, err
	}
	for i, v := range applied {
		if i >= len(migrations) || migrations[i].version != v {
			// 来自更新的 Hub：这个版本不知道它追加了什么，不能安全地撤回。
			return report, domain.Unusable("schema", nil)
		}
	}
	if has, err := tableExists(tx, "capture"); err != nil {
		return report, err
	} else if has {
		hasDevice := false
		columns, err := tableColumns(tx, "capture")
		if err != nil {
			return report, err
		}
		for _, c := range columns {
			hasDevice = hasDevice || c.Name == "device_id"
		}
		if hasDevice {
			if err := tx.QueryRow("SELECT COUNT(*) FROM capture WHERE device_id <> ?", LocalDeviceID).Scan(&report.ForeignCaptures); err != nil {
				return report, err
			}
		}
	}

	// 只对一台设备生效的墓碑（ADR-0025）在 v7 里没有对应物：去掉设备列之后会变成对全部设备生效。它们仍在墓碑日志里，
	// 再次接管时重放。
	if slices.Contains(applied, 7) {
		if _, err := tx.Exec("DELETE FROM tombstone WHERE device_id IS NOT NULL"); err != nil {
			return report, err
		}
	}

	current, err := readSchema(tx)
	if err != nil {
		return report, err
	}
	// 先删触发器与索引（它们引用要删的表与列），再删表，最后删列。外键检查在这个连接上是关闭的。
	type object struct{ kind, name string }
	var extra []object
	for key := range current.objects {
		kind, name, _ := strings.Cut(key, ":")
		if base.objects[key] || strings.HasPrefix(name, "sqlite_autoindex_") {
			continue
		}
		if kind == "table" && isShadowTable(name) {
			continue
		}
		extra = append(extra, object{kind, name})
	}
	rank := map[string]int{"trigger": 0, "view": 1, "index": 2, "table": 3}
	slices.SortFunc(extra, func(a, b object) int {
		if rank[a.kind] != rank[b.kind] {
			return rank[a.kind] - rank[b.kind]
		}
		return strings.Compare(a.name, b.name)
	})
	for _, o := range extra {
		if _, err := tx.Exec("DROP " + strings.ToUpper(o.kind) + " IF EXISTS " + quoteIdent(o.name)); err != nil {
			return report, fmt.Errorf("store: drop %s %s: %w", o.kind, o.name, err)
		}
		report.DroppedObjects = append(report.DroppedObjects, o.kind+":"+o.name)
	}
	for _, table := range keysOf(base.tables) {
		columns, err := tableColumns(tx, table)
		if err != nil {
			return report, err
		}
		want := map[string]bool{}
		for _, c := range base.tables[table] {
			want[c.Name] = true
		}
		for _, c := range columns {
			if want[c.Name] {
				continue
			}
			if _, err := tx.Exec("ALTER TABLE " + quoteIdent(table) + " DROP COLUMN " + quoteIdent(c.Name)); err != nil {
				return report, fmt.Errorf("store: drop column %s.%s: %w", table, c.Name, err)
			}
			report.DroppedColumns = append(report.DroppedColumns, table+"."+c.Name)
		}
	}
	if err := rebuildFullTextIndexes(tx); err != nil {
		return report, fmt.Errorf("store: rebuild full-text indexes: %w", err)
	}

	after, err := readSchema(tx)
	if err != nil {
		return report, err
	}
	if problem := compareSchema(base, after); problem != "" {
		return report, fmt.Errorf("store: the reversed schema is not the v7 baseline: %s", problem)
	}
	var grdb int
	if err := tx.QueryRow("SELECT COUNT(*) FROM grdb_migrations").Scan(&grdb); err != nil {
		return report, err
	}
	if grdb != len(grdbMigrationNames) {
		return report, fmt.Errorf("store: grdb_migrations has %d rows, want %d", grdb, len(grdbMigrationNames))
	}
	if err := tx.Commit(); err != nil {
		return report, err
	}
	// 把 WAL 并回主文件并截断：Swift 的 GRDB 打开它时看到的是一个干净的文件。
	if _, err := conn.ExecContext(ctx, "PRAGMA wal_checkpoint(TRUNCATE)"); err != nil {
		return report, fmt.Errorf("store: checkpoint: %w", err)
	}
	return report, nil
}

// compareSchema 比较两份 schema 的对象与普通表的列；相同时返回空串，否则返回第一处差别（只有名字）。
func compareSchema(want, got baselineSchema) string {
	for key := range got.objects {
		if !want.objects[key] && !strings.Contains(key, ":sqlite_autoindex_") {
			return "unexpected " + key
		}
	}
	for key := range want.objects {
		if !got.objects[key] && !strings.Contains(key, ":sqlite_autoindex_") {
			return "missing " + key
		}
	}
	for table, columns := range want.tables {
		have := got.tables[table]
		if len(have) != len(columns) {
			return fmt.Sprintf("table %s has %d columns, want %d", table, len(have), len(columns))
		}
		for i := range columns {
			if have[i] != columns[i] {
				return fmt.Sprintf("column %s.%s differs", table, columns[i].Name)
			}
		}
	}
	return ""
}

// SchemaMatchesBaseline 只读地检查一个数据库文件的 schema 是否与 v7 基线相同（对象与列逐项）。相同时返回空串。
func SchemaMatchesBaseline(ctx context.Context, file string) (string, error) {
	base, err := loadBaseline()
	if err != nil {
		return "", err
	}
	db, err := openFile(file, false, true)
	if err != nil {
		return "", err
	}
	defer db.Close()
	got, err := readSchema(db)
	if err != nil {
		return "", err
	}
	return compareSchema(base, got), nil
}

// ErrSwiftMigrations：Swift 的数据库不是恰好 v1–v7（更旧、更新或被回退过），这个 Hub 不能接管它。
var ErrSwiftMigrations = errors.New("store: the Swift database is not exactly at schema v1–v7")

// CheckSwiftMigrations 只读地检查一个 Swift 应用的数据库的迁移台账是否恰好是 v1–v7（接管的前提，§8.4 预检）。
// SwiftMemoryTruthSwitched 只读地看 Swift 数据库里有没有"数据库是记忆的真相"的标记（MemoryTruthCursor）。
func SwiftMemoryTruthSwitched(ctx context.Context, file string) (bool, error) {
	db, err := openFile(file, false, true)
	if err != nil {
		return false, err
	}
	defer db.Close()
	var n int
	if err := db.QueryRowContext(ctx, "SELECT COUNT(*) FROM cursor WHERE name = ?", MemoryTruthCursor).Scan(&n); err != nil {
		return false, domain.Unusable("schema", err)
	}
	return n > 0, nil
}

func CheckSwiftMigrations(ctx context.Context, file string) error {
	db, err := openFile(file, false, true)
	if err != nil {
		return err
	}
	defer db.Close()
	rows, err := db.QueryContext(ctx, "SELECT identifier FROM grdb_migrations ORDER BY identifier")
	if err != nil {
		return domain.Unusable("schema", err)
	}
	var names []string
	for rows.Next() {
		var name string
		if err := rows.Scan(&name); err != nil {
			rows.Close()
			return err
		}
		names = append(names, name)
	}
	if err := errors.Join(rows.Err(), rows.Close()); err != nil {
		return err
	}
	want := slices.Clone(grdbMigrationNames)
	slices.Sort(want)
	if !slices.Equal(names, want) {
		return ErrSwiftMigrations
	}
	return nil
}

func keysOf[V any](m map[string]V) []string {
	keys := make([]string, 0, len(m))
	for k := range m {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	return keys
}
