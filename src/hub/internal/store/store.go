// Package store 是 Hub 的主数据库：感知数据、活动记录、长期记忆、来源关联、隐私等级与授权都在这一个 SQLite 文件里（ADR-0014）。
//
// 这是唯一导入数据库驱动、唯一直接读写主数据库的包（docs/host-client-architecture.md §7.2）。
// 每个返回内容的读取方法都显式接收访问主体（domain.Principal），过滤在这里完成；
// 只返回数量、时间、标识、布尔值的统计类方法不带主体。返回全等级原文的辅助函数不导出。
//
// 行为以 Swift 的 AmaiStore 及其测试为准（保留业务语义与行为契约，不逐行翻译）。
package store

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"log/slog"
	"math"
	"os"
	"path/filepath"
	"sync"
	"time"

	"modernc.org/sqlite" // 只有这个包可以导入数据库驱动。

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// DatabaseFileName 是主数据库的文件名（与 Swift 的 AmaiDatabase.databaseFileName 相同，接管时原地打开）。
const DatabaseFileName = "amai.sqlite"

// Options 是打开主数据库的选项。零值可用。
type Options struct {
	// Now 是可注入的时钟；为 nil 时用 time.Now。方法签名里显式带 now 的以参数为准。
	Now func() time.Time
	// Logger 为 nil 时用 slog.Default()。日志里绝不记录内容字段（文字、标题、正文）。
	Logger *slog.Logger
	// BusyTimeout 是每个连接的忙等超时；为 0 时取 5 秒。
	BusyTimeout time.Duration
	// ReadConnections 是读连接池的大小；为 0 时取 4。
	ReadConnections int
	// AdditionalLocalOnlyApps 是用户追加的"内容绝不发给云端模型"的应用（bundle id，以 "." 结尾的是前缀）。
	// 摄入时的 L4 复检与规则升级后的重检都用它，与 textrules 内置的清单取并集。
	AdditionalLocalOnlyApps []string
	// MigrationProgress 在打开时改写已有数据的迁移进行期间反复调用（同一个 goroutine），可为 nil。
	MigrationProgress func(MigrationProgress)
}

// Store 是打开的主数据库。并发安全：写操作经唯一的写连接串行，每个业务写操作一个事务；读操作走读连接池。
type Store struct {
	dir     string
	writeDB *sql.DB // 专用写连接（SetMaxOpenConns(1)）。SQLite 的单写者由它显式表达，不依赖忙等。
	readDB  *sql.DB // 只读连接池（query_only）。
	journal *tombstoneJournal
	now     func() time.Time
	log     *slog.Logger
	l4Apps  []string
	// busyTimeout 是每个连接的忙等超时。
	busyTimeout time.Duration
	// eraseMu 串行化用户删除与墓碑重放：墓碑编号的分配、日志的追加与数据库里的墓碑必须按同一个顺序发生。
	eraseMu sync.Mutex

	progress func(MigrationProgress)

	// derived 是派生数据逻辑接入感知数据事务的钩子（见 hooks.go）。默认什么都不做。
	derived derivedHooks
	// blobs 是图像部分的钩子（见 hooks.go）。默认什么都不做。
	blobs blobHooks
	// failpoint 只供测试：在写事务的命名位置注入错误，验证"事务中途失败后状态不变"。
	failpoint func(name string) error
	// sleep 只供测试替换：截断 WAL 被读者挡住时的等待。
	sleep func(ctx context.Context, d time.Duration) error
}

// Open 打开（必要时创建）dir 下的主数据库，执行迁移并重放墓碑日志。
//
// 三种情况（对应 AmaiDatabase.swift 的 init(directory:) 与不变式 48）：
//   - 文件不存在或是空库：建出基线 schema，再执行追加的迁移；
//   - Swift 时代的数据库（grdb_migrations 里恰好是 v1–v7）：登记为基线已应用，不重建，再执行追加的迁移；
//   - 其余（打不开、迁移集合对不上、来自更新的版本）：返回 domain.ErrUnusable，原文件原样保留，不删除重建。
func Open(ctx context.Context, dir string, opts Options) (*Store, error) {
	s := &Store{
		dir:      dir,
		now:      opts.Now,
		log:      opts.Logger,
		l4Apps:   append([]string(nil), opts.AdditionalLocalOnlyApps...),
		progress: opts.MigrationProgress,
		derived:  noDerivedData{},
		blobs:    noBlobs{},
		sleep:    sleepContext,
	}
	// 图像部分（image_store.go）：在重放墓碑日志之前装上，重放删掉的图像文件才清得掉。
	s.blobs = newImageStore(s)
	// 派生数据的逻辑（derived_lifecycle.go）接进感知数据一侧的事务。
	s.derived = derivedData{s: s}
	if s.now == nil {
		s.now = time.Now
	}
	if s.log == nil {
		s.log = slog.Default()
	}
	busy := opts.BusyTimeout
	if busy <= 0 {
		busy = 5 * time.Second
	}
	s.busyTimeout = busy
	readers := opts.ReadConnections
	if readers <= 0 {
		readers = 4
	}
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return nil, domain.Unusable("directory", err)
	}
	abs, err := filepath.Abs(filepath.Join(dir, DatabaseFileName))
	if err != nil {
		return nil, domain.Unusable("path", err)
	}

	s.writeDB, err = sql.Open("sqlite", dataSourceName(abs, busy, false))
	if err != nil {
		return nil, domain.Unusable("open", err)
	}
	s.writeDB.SetMaxOpenConns(1)
	// 连接不过期：每连接的 PRAGMA 在建连时设置，长期持有同一个写连接。
	s.writeDB.SetConnMaxLifetime(0)
	if err := s.verifyConnection(ctx); err != nil {
		_ = s.writeDB.Close()
		return nil, err
	}
	if err := s.migrate(ctx); err != nil {
		_ = s.writeDB.Close()
		return nil, err
	}

	// 墓碑日志独立于数据库文件（ADR-0021 第 6 条）。打开时以日志与墓碑表的并集为准：
	// 数据库是从旧快照恢复来的时，日志里多出来的墓碑在这里重放，命中的数据在开始服务之前删除。
	s.journal, err = openTombstoneJournal(filepath.Join(dir, tombstoneJournalFileName))
	if err != nil {
		_ = s.writeDB.Close()
		return nil, domain.Unusable("tombstone-journal", err)
	}
	if err := s.reconcileTombstones(ctx); err != nil {
		_ = s.journal.close()
		_ = s.writeDB.Close()
		return nil, domain.Unusable("tombstone-replay", err)
	}

	s.readDB, err = sql.Open("sqlite", dataSourceName(abs, busy, true))
	if err != nil {
		_ = s.journal.close()
		_ = s.writeDB.Close()
		return nil, domain.Unusable("open", err)
	}
	s.readDB.SetMaxOpenConns(readers)
	s.readDB.SetMaxIdleConns(readers)
	if err := s.readDB.PingContext(ctx); err != nil {
		_ = s.Close()
		return nil, domain.Unusable("open", err)
	}
	return s, nil
}

// dataSourceName 给出一个连接的 DSN。每个连接显式设置 WAL、synchronous=NORMAL、foreign_keys、secure_delete 与忙等超时：
// 前三项在 Swift 里来自 GRDB 的默认值，代码里没有显式写，这里必须写（§7.4）。
// secure_delete：删除的内容在页面里清零，用户删除数据后不应还能从文件里恢复出来。
// journal_size_limit(32768)：Swift 没有显式写，靠的是 macOS 系统 SQLite 的编译缺省值（32768）；modernc 的缺省是 -1，
// 检查点之后 WAL 文件从不截断（Benchmark 的 Hub 驱动对照里存储增长多出约 4 MB，docs/benchmark.md §7.6）。
// 这里显式写成与 Swift 相同的值，WAL 里已经检查点的旧帧也不会长期留在文件里。
// checkpoint_fullfsync：在 macOS 上 fsync 不等磁盘写完，断电时顺序可能乱，检查点到一半会损坏数据库；打开之后检查点用
// F_FULLFSYNC。同样是 Swift 靠系统 SQLite 的编译缺省值得到的，modernc 的缺省是关闭。其他平台上没有作用。
func dataSourceName(absPath string, busy time.Duration, readOnly bool) string {
	q := "_pragma=busy_timeout(" + fmt.Sprint(busy.Milliseconds()) + ")" +
		"&_pragma=journal_mode(WAL)&_pragma=synchronous(NORMAL)&_pragma=foreign_keys(ON)&_pragma=secure_delete(ON)&_pragma=journal_size_limit(32768)" +
		"&_pragma=checkpoint_fullfsync(ON)"
	if readOnly {
		// 读连接不能写：访问过滤之外再加一层，读路径上的 SQL 错误不会改动数据。
		q += "&_pragma=query_only(ON)"
	} else {
		// 写事务一开始就取写锁（BEGIN IMMEDIATE）：事务里"先查后写"不会在升级锁时失败。
		q += "&_txlock=immediate"
	}
	return FileURI(absPath) + "?" + q
}

// verifyConnection 确认写连接真的打开了数据库，并且每连接的设置已经生效。
func (s *Store) verifyConnection(ctx context.Context) error {
	var mode string
	if err := s.writeDB.QueryRowContext(ctx, "PRAGMA journal_mode").Scan(&mode); err != nil {
		return domain.Unusable("open", err)
	}
	var foreignKeys, secureDelete int
	if err := s.writeDB.QueryRowContext(ctx, "PRAGMA foreign_keys").Scan(&foreignKeys); err != nil {
		return domain.Unusable("open", err)
	}
	if err := s.writeDB.QueryRowContext(ctx, "PRAGMA secure_delete").Scan(&secureDelete); err != nil {
		return domain.Unusable("open", err)
	}
	if mode != "wal" || foreignKeys != 1 || secureDelete != 1 {
		return domain.Unusable("pragma", nil)
	}
	// 读一次 schema：不是数据库的文件在这里报错（之前的 PRAGMA 不一定会读文件头）。
	var n int
	if err := s.writeDB.QueryRowContext(ctx, "SELECT COUNT(*) FROM sqlite_master").Scan(&n); err != nil {
		return domain.Unusable("open", err)
	}
	return nil
}

// Close 关闭全部连接与墓碑日志。关闭之后这个对象不能再用。
func (s *Store) Close() error {
	var errs []error
	if s.readDB != nil {
		errs = append(errs, s.readDB.Close())
	}
	if s.writeDB != nil {
		errs = append(errs, s.writeDB.Close())
	}
	if s.journal != nil {
		errs = append(errs, s.journal.close())
	}
	return errors.Join(errs...)
}

// Directory 返回数据库文件所在目录。
func (s *Store) Directory() string { return s.dir }

// write 在唯一的写连接上执行一个事务：fn 返回错误或 panic 时整个回滚。每个业务写操作恰好调用一次。
func (s *Store) write(ctx context.Context, fn func(tx *sql.Tx) error) (err error) {
	tx, err := s.writeDB.BeginTx(ctx, nil)
	if err != nil {
		return fmt.Errorf("store: begin write: %w", err)
	}
	defer func() {
		if p := recover(); p != nil {
			_ = tx.Rollback()
			panic(p)
		}
	}()
	if err := fn(tx); err != nil {
		if rbErr := tx.Rollback(); rbErr != nil && !errors.Is(rbErr, sql.ErrTxDone) {
			return errors.Join(err, fmt.Errorf("store: rollback: %w", rbErr))
		}
		return err
	}
	if err := tx.Commit(); err != nil {
		return fmt.Errorf("store: commit: %w", err)
	}
	return nil
}

// read 在读连接池上执行一个只读事务：fn 里的多条查询看到同一个快照。
func (s *Store) read(ctx context.Context, fn func(tx *sql.Tx) error) error {
	tx, err := s.readDB.BeginTx(ctx, &sql.TxOptions{ReadOnly: true})
	if err != nil {
		return fmt.Errorf("store: begin read: %w", err)
	}
	defer func() { _ = tx.Rollback() }()
	return fn(tx)
}

// fail 是写事务里的故障注入点；正式运行时 failpoint 为 nil。
func (s *Store) fail(name string) error {
	if s.failpoint == nil {
		return nil
	}
	return s.failpoint(name)
}

// IntegrityProblems 做完整性检查（quick_check）。耗时随数据库大小增长，应在后台调用。
// 返回发现的问题；为空表示正常。对应 AmaiDatabase.integrityProblems。
func (s *Store) IntegrityProblems(ctx context.Context) ([]string, error) {
	var out []string
	err := s.read(ctx, func(tx *sql.Tx) error {
		// FTS5 在每个连接上缓存索引的结构，只在打开游标时核对它是否过期；完整性检查不打开游标。
		// 别的连接压实或重建过索引之后，一个早先查询过的读连接会拿着过期的结构去检查，把正常的索引报成损坏
		//（实测：用户删除或重建索引之后必现）。先在同一个读事务里各打开一次游标，让缓存与这个快照一致。
		for _, table := range fullTextTables {
			var n int
			if err := tx.QueryRow("SELECT COUNT(*) FROM (SELECT rowid FROM " + table + " LIMIT 1)").Scan(&n); err != nil {
				return err
			}
		}
		rows, err := tx.Query("PRAGMA quick_check")
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var line string
			if err := rows.Scan(&line); err != nil {
				return err
			}
			out = append(out, line)
		}
		return rows.Err()
	})
	if err != nil {
		return nil, err
	}
	if len(out) == 1 && out[0] == "ok" {
		return nil, nil
	}
	return out, nil
}

// Backup 把整个数据库复制成一个独立的文件（VACUUM INTO：一致的快照，运行时也可以做）。
// 目标已存在时拒绝。对应 AmaiDatabase+MemoryTruth.swift 的 backup(to:)。
//
// 快照不含墓碑日志：恢复快照时把它放回原目录（日志还在）再打开，Open 会重放日志（ADR-0021 第 6 条）。
func (s *Store) Backup(ctx context.Context, file string) error {
	if _, err := os.Lstat(file); err == nil {
		return domain.InvalidWrite("backup target exists")
	} else if !errors.Is(err, os.ErrNotExist) {
		return err
	}
	// VACUUM 不能在事务里做：直接在写连接上执行（它与其他写操作经同一个连接串行）。
	if _, err := s.writeDB.ExecContext(ctx, "VACUUM INTO ?", file); err != nil {
		return fmt.Errorf("store: backup: %w", err)
	}
	return nil
}

// 时间：存储用 Unix 秒的 REAL，与 Swift 写下的库一致。

func toUnix(t time.Time) float64 {
	return float64(t.Unix()) + float64(t.Nanosecond())/1e9
}

func fromUnix(v float64) time.Time {
	sec, frac := math.Modf(v)
	return time.Unix(int64(sec), int64(math.Round(frac*1e9))).UTC()
}

// isBusy 报告错误是不是 SQLITE_BUSY（别的连接占着锁）。
func isBusy(err error) bool {
	var se *sqlite.Error
	return errors.As(err, &se) && se.Code()&0xff == 5
}

func sleepContext(ctx context.Context, d time.Duration) error {
	timer := time.NewTimer(d)
	defer timer.Stop()
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-timer.C:
		return nil
	}
}

func placeholders(n int) string {
	if n <= 0 {
		return ""
	}
	b := make([]byte, 0, n*3)
	for i := 0; i < n; i++ {
		if i > 0 {
			b = append(b, ',', ' ')
		}
		b = append(b, '?')
	}
	return string(b)
}

func anySlice[T any](items []T) []any {
	out := make([]any, len(items))
	for i, v := range items {
		out[i] = v
	}
	return out
}
