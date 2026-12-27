package store

import (
	"context"
	"database/sql"
	_ "embed"
	"fmt"
	"log/slog"
	"os"
	"path/filepath"
	"slices"
	"strings"

	"github.com/Penrose0v0/Amai/src/hub/internal/diskspace"
	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 基线 schema：testdata/spec/schema/v7-grdb.sql 的逐字副本（由 GRDB 创建的数据库导出的完整 DDL）。
// 测试核对两份文件逐字节相同，并核对新建的库的 sqlite_master 与这份 DDL 一致。
//
//go:embed migrations/0001_baseline_v7_grdb.sql
var baselineSQL string

//go:embed migrations/0002_devices_sync.sql
var devicesSyncSQL string

//go:embed migrations/0003_device_keys_content_refs.sql
var deviceKeysContentRefsSQL string

//go:embed migrations/0005_changes_settings.sql
var changesSettingsSQL string

//go:embed migrations/0007_device_tombstones.sql
var deviceTombstonesSQL string

//go:embed migrations/0008_mcp_token_device.sql
var mcpTokenDeviceSQL string

// grdbMigrationNames 是 Swift 时代的迁移名（AmaiDatabase.migrationNames）。接管的条件是台账里恰好是这七条。
var grdbMigrationNames = []string{
	"v1-observations", "v2-derived", "v3-images", "v4-classification-cache", "v5-run-diagnostics", "v6-people", "v7-p6-recheck-l0",
}

// LocalDeviceID 是固定的本机设备：Swift 时代写下的行，以及不带设备标识的写入，都归到它名下。
const LocalDeviceID = "local"

// migrationTable 是 Hub 自己的版本表。grdb_migrations 保留不动（它是基线 schema 的一部分）。
const migrationTable = "host_migration"

type migration struct {
	version int
	name    string
	// rewrites：改写已有的数据。事务提交之前改动的页都在 WAL 里，开始之前先确认磁盘放得下。
	rewrites bool
	apply    func(tx *sql.Tx, now float64, log *slog.Logger, progress func(MigrationProgress)) error
}

// MigrationProgress 是正在进行的迁移的进度（Options.MigrationProgress）。只有要改写已有数据、耗时随数据增长的迁移才报告。
type MigrationProgress struct {
	Name    string
	Percent int
}

// schemaOnly 用于只改 schema、没有什么要记进日志的迁移。
func schemaOnly(apply func(tx *sql.Tx, now float64) error) func(*sql.Tx, float64, *slog.Logger, func(MigrationProgress)) error {
	return func(tx *sql.Tx, now float64, _ *slog.Logger, _ func(MigrationProgress)) error { return apply(tx, now) }
}

// migrations 只能追加；已发布的迁移不得修改。
var migrations = []migration{
	{version: 1, name: "baseline-v7-grdb", apply: schemaOnly(applyBaseline)},
	{version: 2, name: "devices-sync", apply: schemaOnly(applyDevicesSync)},
	{version: 3, name: "device-keys-content-refs", apply: schemaOnly(applyDeviceKeysContentRefs)},
	{version: 4, name: "mcp-tokens", apply: schemaOnly(applyMCPTokens)},
	{version: 5, name: "changes-settings", apply: schemaOnly(applyChangesSettings)},
	{version: 6, name: "same-information-levels", rewrites: true, apply: applySameInformationLevels},
	{version: 7, name: "device-tombstones", apply: schemaOnly(applyDeviceTombstones)},
	{version: 8, name: "mcp-token-device", apply: schemaOnly(applyMCPTokenDevice)},
	{version: 9, name: "device-grants", apply: schemaOnly(applyDeviceGrants)},
}

// migrate 在一个事务里完成接管与全部待执行的迁移：失败时数据库与打开之前完全相同。
func (s *Store) migrate(ctx context.Context) error {
	now := toUnix(s.now())
	if s.progress == nil {
		s.progress = func(MigrationProgress) {}
	}
	err := s.write(ctx, func(tx *sql.Tx) error {
		applied, err := prepareMigrationTable(tx, now)
		if err != nil {
			return err
		}
		for _, m := range migrations {
			if slices.Contains(applied, m.version) {
				continue
			}
			if m.rewrites {
				if err := s.checkUpgradeSpace(); err != nil {
					return err
				}
			}
			if err := m.apply(tx, now, s.log, s.progress); err != nil {
				return domain.Unusable(migrationReason+m.name, err)
			}
			if _, err := tx.Exec("INSERT INTO "+migrationTable+" (version, name, applied_at) VALUES (?, ?, ?)", m.version, m.name, now); err != nil {
				return domain.Unusable(migrationReason+m.name, err)
			}
		}
		return nil
	})
	if err != nil {
		if _, ok := err.(*domain.Error); ok {
			return err
		}
		return domain.Unusable("migrate", err)
	}
	return nil
}

// 打开失败的原因（domain.Error.Reason）里，调用方要区别对待的两种。
const (
	migrationReason = "migration:"
	diskSpaceReason = "disk-space"
)

// IsMigrationError：迁移中途失败，数据库与打开之前相同。
func IsMigrationError(err *domain.Error) bool { return strings.HasPrefix(err.Reason, migrationReason) }

// IsDiskSpaceError：磁盘空间不够迁移，还没有开始改动。
func IsDiskSpaceError(err *domain.Error) bool { return err.Reason == diskSpaceReason }

// freeDiskSpace 只供测试替换。
var freeDiskSpace = diskspace.Free

// checkUpgradeSpace：在日常库的副本上实测，改写过程里 WAL 与数据库的增长合计约为原大小的一半，这里要求四分之三。
func (s *Store) checkUpgradeSpace() error {
	info, err := os.Stat(filepath.Join(s.dir, DatabaseFileName))
	if err != nil {
		return err
	}
	free, err := freeDiskSpace(s.dir)
	if err != nil {
		return err
	}
	if need := info.Size()/4*3 + 16<<20; free < need {
		return domain.Unusable(diskSpaceReason, fmt.Errorf("need %d MB, have %d MB", need>>20, free>>20))
	}
	return nil
}

// prepareMigrationTable 识别数据库的来历，返回已应用的迁移版本。
//
//   - 已有 host_migration：Hub 建的或已接管的库。版本里有这个版本不认识的（来自更新的 Hub）→ 拒绝。
//   - 没有 host_migration，有 grdb_migrations：Swift 时代的库。恰好 v1–v7 → 登记基线为已应用（不重建），
//     并用 Go 的分词重建全文索引；其他集合（更旧、更新、被回退过）→ 拒绝。
//   - 一张表都没有：新库。
//   - 其余：不认识的数据库 → 拒绝。
//
// 拒绝即返回 domain.ErrUnusable；调用方的事务回滚，原文件不动（不变式 48）。
func prepareMigrationTable(tx *sql.Tx, now float64) ([]int, error) {
	hasHub, err := tableExists(tx, migrationTable)
	if err != nil {
		return nil, err
	}
	if hasHub {
		applied, err := queryInts(tx, "SELECT version FROM "+migrationTable+" ORDER BY version")
		if err != nil {
			return nil, err
		}
		// 必须是已知迁移的一个前缀：有空洞或有不认识的版本都说明这个库不是这个版本能安全写入的。
		for i, v := range applied {
			if i >= len(migrations) || migrations[i].version != v {
				return nil, domain.Unusable("schema", nil)
			}
		}
		return applied, nil
	}
	createTable := "CREATE TABLE " + migrationTable + " (version INTEGER PRIMARY KEY, name TEXT NOT NULL, applied_at REAL NOT NULL)"
	hasGRDB, err := tableExists(tx, "grdb_migrations")
	if err != nil {
		return nil, err
	}
	if hasGRDB {
		names, err := queryStrings(tx, "SELECT identifier FROM grdb_migrations ORDER BY identifier")
		if err != nil {
			return nil, err
		}
		want := slices.Clone(grdbMigrationNames)
		slices.Sort(want)
		if !slices.Equal(names, want) {
			return nil, domain.Unusable("schema", nil)
		}
		if _, err := tx.Exec(createTable); err != nil {
			return nil, err
		}
		if _, err := tx.Exec("INSERT INTO "+migrationTable+" (version, name, applied_at) VALUES (1, ?, ?)", migrations[0].name+":adopted", now); err != nil {
			return nil, err
		}
		// 全文索引是可重建数据：接管时用 Go 的分词重建，比证明两种语言的分词逐位一致更可靠（§7.4）。
		if err := rebuildFullTextIndexes(tx); err != nil {
			return nil, err
		}
		return []int{1}, nil
	}
	var objects int
	if err := tx.QueryRow("SELECT COUNT(*) FROM sqlite_master").Scan(&objects); err != nil {
		return nil, err
	}
	if objects != 0 {
		return nil, domain.Unusable("schema", nil)
	}
	if _, err := tx.Exec(createTable); err != nil {
		return nil, err
	}
	return nil, nil
}

// applyBaseline 逐条执行基线 DDL，建出与 GRDB 创建的数据库相同的 schema，并写下 v1–v7 的台账。
func applyBaseline(tx *sql.Tx, _ float64) error {
	for _, st := range splitSchema(baselineSQL) {
		if st.implicit {
			continue
		}
		if _, err := tx.Exec(st.sql); err != nil {
			return fmt.Errorf("baseline statement %q: %w", firstLine(st.sql), err)
		}
	}
	// 台账与 Swift 建的库相同：新建的库与接管来的库不可区分。
	for _, name := range grdbMigrationNames {
		if _, err := tx.Exec("INSERT INTO grdb_migrations (identifier) VALUES (?)", name); err != nil {
			return err
		}
	}
	return nil
}

// applyDevicesSync 是第二条迁移：设备、发件流与确认状态、缺口、待补做，以及 capture / observation 的设备列。
func applyDevicesSync(tx *sql.Tx, now float64) error {
	for _, st := range splitSchema(devicesSyncSQL) {
		if _, err := tx.Exec(st.sql); err != nil {
			return fmt.Errorf("devices-sync statement %q: %w", firstLine(st.sql), err)
		}
	}
	// 固定的本机设备。平台未知：它代表"这个数据库原来所在的那台机器"，之后由同机 Node 登记时补全。
	_, err := tx.Exec(
		"INSERT INTO device (id, name, platform, roles, created_at) VALUES (?, ?, ?, ?, ?)",
		LocalDeviceID, LocalDeviceID, "unknown", "sensor,owner", now,
	)
	return err
}

// applyDeviceKeysContentRefs 是第三条迁移：设备公钥一列，以及按内容哈希查找的索引。
func applyDeviceKeysContentRefs(tx *sql.Tx, _ float64) error {
	for _, st := range splitSchema(deviceKeysContentRefsSQL) {
		if _, err := tx.Exec(st.sql); err != nil {
			return fmt.Errorf("device-keys-content-refs statement %q: %w", firstLine(st.sql), err)
		}
	}
	return nil
}

// applyDeviceTombstones 是第七条迁移：墓碑的设备范围（ADR-0025）。
func applyDeviceTombstones(tx *sql.Tx, _ float64) error {
	for _, st := range splitSchema(deviceTombstonesSQL) {
		if _, err := tx.Exec(st.sql); err != nil {
			return fmt.Errorf("device-tombstones statement %q: %w", firstLine(st.sql), err)
		}
	}
	return nil
}

// schemaStatement 是 DDL 文件里的一条语句。
type schemaStatement struct {
	// sql 是去掉末尾分号、以及 .schema 给虚表加的注释之后的语句，与 sqlite_master.sql 的写法相同。
	sql string
	// implicit：SQLite 自己创建的对象（sqlite_sequence、FTS5 的影子表）。导出的 DDL 里有它们，但不能也不需要手工执行。
	implicit bool
}

// splitSchema 把 `.schema` 形式的 DDL 切成语句。语句以行尾的分号结束；触发器以 `END;` 结束。
// 以 `--` 开头的行在语句之外时是文件注释，跳过；语句内部的注释原样保留（它们是 sqlite_master.sql 的一部分）。
func splitSchema(text string) []schemaStatement {
	var out []schemaStatement
	var current []string
	for _, line := range strings.Split(text, "\n") {
		if len(current) == 0 && (strings.TrimSpace(line) == "" || strings.HasPrefix(strings.TrimSpace(line), "--")) {
			continue
		}
		current = append(current, line)
		if !strings.HasSuffix(line, ";") {
			continue
		}
		if strings.HasPrefix(current[0], "CREATE TRIGGER") && line != "END;" {
			continue
		}
		sqlText := strings.TrimSuffix(strings.Join(current, "\n"), ";")
		current = nil
		if strings.HasPrefix(sqlText, "CREATE VIRTUAL TABLE") {
			// `.schema` 在虚表之后加一行 /* 表名(列) */，它不属于语句。
			if i := strings.LastIndex(sqlText, "\n/*"); i >= 0 && strings.HasSuffix(sqlText, "*/") {
				sqlText = sqlText[:i]
			}
		}
		implicit := strings.HasPrefix(sqlText, "CREATE TABLE sqlite_sequence") ||
			(strings.HasPrefix(sqlText, "CREATE TABLE '") && strings.Contains(firstLine(sqlText), "_fts_"))
		out = append(out, schemaStatement{sql: sqlText, implicit: implicit})
	}
	return out
}

func firstLine(s string) string {
	if i := strings.IndexByte(s, '\n'); i >= 0 {
		return s[:i]
	}
	return s
}

func tableExists(tx *sql.Tx, name string) (bool, error) {
	var n int
	err := tx.QueryRow("SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = ?", name).Scan(&n)
	return n > 0, err
}

func queryInts(tx *sql.Tx, query string, args ...any) ([]int, error) {
	rows, err := tx.Query(query, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []int
	for rows.Next() {
		var v int
		if err := rows.Scan(&v); err != nil {
			return nil, err
		}
		out = append(out, v)
	}
	return out, rows.Err()
}

func queryInt64s(tx *sql.Tx, query string, args ...any) ([]int64, error) {
	rows, err := tx.Query(query, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []int64
	for rows.Next() {
		var v int64
		if err := rows.Scan(&v); err != nil {
			return nil, err
		}
		out = append(out, v)
	}
	return out, rows.Err()
}

func queryStrings(tx *sql.Tx, query string, args ...any) ([]string, error) {
	rows, err := tx.Query(query, args...)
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

// AppliedMigrations 返回已应用的迁移版本与名称，供诊断使用。
func (s *Store) AppliedMigrations(ctx context.Context) ([]string, error) {
	var out []string
	err := s.read(ctx, func(tx *sql.Tx) error {
		var err error
		out, err = queryStrings(tx, "SELECT version || ':' || name FROM "+migrationTable+" ORDER BY version")
		return err
	})
	return out, err
}
