package store

import (
	"bytes"
	"database/sql"
	"errors"
	"fmt"
	"log/slog"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// MARK: StoreSchemaTests（StoreTests.swift）

func TestStoreSchema_DataSurvivesReopening(t *testing.T) {
	dir := t.TempDir()
	s := openStoreAt(t, dir)
	mustWrite(t, s, capture(0))
	noError(t, s.Close())
	reopened := openStoreAt(t, dir)
	equal(t, "observations", stats(t, reopened).Observations, 1)
	problems, err := reopened.IntegrityProblems(ctxBg)
	noError(t, err)
	equal(t, "integrity problems", len(problems), 0)
}

// 主数据库不可重建：打不开时必须报错并保全原文件，不能像派生索引那样删掉重来（不变式 48）。
func TestStoreSchema_UnreadableDatabaseIsKeptNotRecreated(t *testing.T) {
	dir := t.TempDir()
	file := filepath.Join(dir, DatabaseFileName)
	garbage := bytes.Repeat([]byte{0x5A}, 8192)
	noError(t, os.WriteFile(file, garbage, 0o600))
	_, err := Open(ctxBg, dir, testOptions())
	expectError(t, err, domain.ErrUnusable)
	after, err := os.ReadFile(file)
	noError(t, err)
	if !bytes.Equal(after, garbage) {
		t.Fatal("the unreadable database file was modified")
	}
}

// 已发布的迁移不得改名或重排；新增只能追加在末尾。
func TestStoreSchema_MigrationsAreAppendOnly(t *testing.T) {
	equal(t, "first GRDB migration", grdbMigrationNames[0], "v1-observations")
	equal(t, "first hub migration", migrations[0].name, "baseline-v7-grdb")
	equal(t, "second hub migration", migrations[1].name, "devices-sync")
	equal(t, "third hub migration", migrations[2].name, "device-keys-content-refs")
	equal(t, "fourth hub migration", migrations[3].name, "mcp-tokens")
	equal(t, "fifth hub migration", migrations[4].name, "changes-settings")
	equal(t, "sixth hub migration", migrations[5].name, "same-information-levels")
	equal(t, "seventh hub migration", migrations[6].name, "device-tombstones")
	equal(t, "eighth hub migration", migrations[7].name, "mcp-token-device")
	equal(t, "ninth hub migration", migrations[8].name, "device-grants")
	for i, m := range migrations {
		equal(t, "migration version", m.version, i+1)
	}
}

// MARK: 基线 schema

func specSchema(t *testing.T) string {
	t.Helper()
	data, err := os.ReadFile(filepath.Join("..", "..", "testdata", "spec", "schema", "v7-grdb.sql"))
	noError(t, err)
	return string(data)
}

// 内嵌的基线迁移是 testdata/spec/schema/v7-grdb.sql 的逐字副本。
func TestBaseline_EmbeddedDDLIsTheSpecVerbatim(t *testing.T) {
	if baselineSQL != specSchema(t) {
		t.Fatal("migrations/0001_baseline_v7_grdb.sql differs from testdata/spec/schema/v7-grdb.sql")
	}
}

type masterRow struct {
	kind, name, table, sql string
}

func masterRows(t *testing.T, db *sql.DB, where string) []masterRow {
	t.Helper()
	rows, err := db.Query("SELECT type, name, tbl_name, COALESCE(sql, '') FROM sqlite_master " + where + " ORDER BY rowid")
	noError(t, err)
	defer rows.Close()
	var out []masterRow
	for rows.Next() {
		var r masterRow
		noError(t, rows.Scan(&r.kind, &r.name, &r.table, &r.sql))
		out = append(out, r)
	}
	noError(t, rows.Err())
	return out
}

// 只执行基线迁移得到的 sqlite_master，与 GRDB 导出的 DDL 逐条一致：同样的语句文本，同样的顺序。
// （导出的 DDL 就是 sqlite_master.sql 逐行加分号；自动索引没有 sql，不在导出里。）
func TestBaseline_FreshDatabaseMatchesTheGRDBSchemaStatementForStatement(t *testing.T) {
	db, err := sql.Open("sqlite", dataSourceName(filepath.Join(t.TempDir(), "baseline.sqlite"), 5e9, false))
	noError(t, err)
	defer db.Close()
	tx, err := db.Begin()
	noError(t, err)
	noError(t, applyBaseline(tx, 0))
	noError(t, tx.Commit())

	var want []string
	for _, st := range splitSchema(specSchema(t)) {
		want = append(want, st.sql)
	}
	var got []string
	for _, r := range masterRows(t, db, "WHERE sql IS NOT NULL") {
		got = append(got, r.sql)
	}
	if len(got) != len(want) {
		t.Fatalf("sqlite_master has %d statements, the spec has %d", len(got), len(want))
	}
	for i := range want {
		if got[i] != want[i] {
			t.Fatalf("statement %d differs:\n got: %s\nwant: %s", i, got[i], want[i])
		}
	}
	// 台账与 Swift 建的库相同。
	rows, err := db.Query("SELECT identifier FROM grdb_migrations ORDER BY identifier")
	noError(t, err)
	defer rows.Close()
	var names []string
	for rows.Next() {
		var n string
		noError(t, rows.Scan(&n))
		names = append(names, n)
	}
	equalSlices(t, "grdb_migrations", names, grdbMigrationNames)
}

// 新建的库（基线）与真正由 GRDB 创建的库（合成 fixture）在基线对象上完全相同：名称、类型、所属表、语句文本。
func TestBaseline_FreshDatabaseMatchesARealGRDBDatabase(t *testing.T) {
	fresh, err := sql.Open("sqlite", dataSourceName(filepath.Join(t.TempDir(), "baseline.sqlite"), 5e9, false))
	noError(t, err)
	defer fresh.Close()
	tx, err := fresh.Begin()
	noError(t, err)
	noError(t, applyBaseline(tx, 0))
	noError(t, tx.Commit())

	grdb, err := sql.Open("sqlite", dataSourceName(filepath.Join(fixtureDir(t, "grdb-attribution-window"), DatabaseFileName), 5e9, false))
	noError(t, err)
	defer grdb.Close()

	key := func(rows []masterRow) []string {
		var out []string
		for _, r := range rows {
			out = append(out, r.kind+"|"+r.name+"|"+r.table+"|"+r.sql)
		}
		slices.Sort(out)
		return out
	}
	got, want := key(masterRows(t, fresh, "")), key(masterRows(t, grdb, ""))
	equal(t, "object count", len(got), len(want))
	for i := range want {
		if got[i] != want[i] {
			t.Fatalf("object %d differs:\n got: %s\nwant: %s", i, got[i], want[i])
		}
	}
}

func TestOpen_SetsEveryConnectionPragmaExplicitly(t *testing.T) {
	s := openStore(t)
	for _, db := range []*sql.DB{s.writeDB, s.readDB} {
		var mode string
		noError(t, db.QueryRow("PRAGMA journal_mode").Scan(&mode))
		equal(t, "journal_mode", mode, "wal")
		for pragma, want := range map[string]int{"synchronous": 1, "foreign_keys": 1, "secure_delete": 1, "busy_timeout": 5000, "journal_size_limit": 32768, "checkpoint_fullfsync": 1} {
			var got int
			noError(t, db.QueryRow("PRAGMA "+pragma).Scan(&got))
			equal(t, pragma, got, want)
		}
	}
	// 读连接不能写。
	if _, err := s.readDB.Exec("DELETE FROM cursor"); err == nil {
		t.Fatal("a read connection accepted a write")
	}
	// 悬空外键被拒绝。
	err := s.write(ctxBg, func(tx *sql.Tx) error {
		_, err := tx.Exec(
			"INSERT INTO observation (id, capture_id, wall_time, scope, context_id, ocr_state, redaction_version) VALUES ('x', 'missing', 0, 'display', 1, 'empty', 1)")
		return err
	})
	if err == nil {
		t.Fatal("a dangling foreign key was accepted")
	}
}

// MARK: 第二条迁移

func TestDevicesSyncMigration_AddsTablesAndColumnsWithoutTouchingExistingOnes(t *testing.T) {
	s := openStore(t)
	for _, table := range []string{"device", "ingest_stream", "ingest_stream_arrival", "gap", "pending_regeneration"} {
		equal(t, table, count(t, s, "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = ?", table), 1)
	}
	for table, columns := range map[string][]string{
		"capture":     {"device_id", "stream_id", "stream_seq", "device_tz", "received_at"},
		"observation": {"device_id"},
		"device":      {"id", "name", "platform", "roles", "key_fingerprint", "created_at", "last_seen_at", "revoked_at", "tombstone_acked"},
	} {
		for _, column := range columns {
			equal(t, table+"."+column, count(t, s, "SELECT COUNT(*) FROM pragma_table_info(?) WHERE name = ?", table, column), 1)
		}
	}
	// 基线里的每个对象都还在、语句文本不变（追加的列除外）。
	after := map[string]string{}
	for _, r := range masterRows(t, s.readDB, "WHERE sql IS NOT NULL") {
		after[r.name] = r.sql
	}
	for _, st := range splitSchema(baselineSQL) {
		name := objectName(st.sql)
		got, ok := after[name]
		if !ok {
			t.Fatalf("baseline object %s is gone", name)
		}
		if slices.Contains([]string{"capture", "observation", "block", "link", "person", "context", "note", "activity", "tombstone"}, name) {
			// 追加的列写在表级约束之前：原来的每一行都还在。
			for _, line := range strings.Split(st.sql, "\n") {
				if line = strings.TrimRight(strings.TrimSuffix(strings.TrimSuffix(line, " WITHOUT ROWID"), ")"), ","); !strings.Contains(got, line) {
					t.Fatalf("%s was rewritten rather than extended", name)
				}
			}
			continue
		}
		if got != st.sql {
			t.Fatalf("baseline object %s changed", name)
		}
	}
	equal(t, "tombstone.device_id", count(t, s, "SELECT COUNT(*) FROM pragma_table_info('tombstone') WHERE name = 'device_id' AND [notnull] = 0"), 1)
	// 固定的本机设备。
	devices, err := s.Devices(ctxBg)
	noError(t, err)
	equal(t, "devices", len(devices), 1)
	equal(t, "local device", devices[0].ID, LocalDeviceID)
	applied, err := s.AppliedMigrations(ctxBg)
	noError(t, err)
	equalSlices(t, "applied", applied, expectedMigrations(false))
}

// objectName 从 CREATE 语句里取对象名。
func objectName(sqlText string) string {
	fields := strings.Fields(firstLine(sqlText))
	for i, f := range fields {
		if f == "TABLE" || f == "INDEX" || f == "TRIGGER" {
			name := fields[i+1]
			if i := strings.IndexAny(name, "("); i >= 0 {
				name = name[:i]
			}
			return strings.Trim(name, "'")
		}
	}
	return ""
}

// MARK: 接管 Swift 时代的数据库

// 恰好 v1–v7 的 GRDB 数据库：登记为基线已应用，不重建；已有的数据原样可读，归到 local 设备；全文索引用 Go 的分词重建后可检索。
func TestAdoption_AGRDBDatabaseAtV7IsAdoptedInPlace(t *testing.T) {
	dir := fixtureDir(t, "grdb-attribution-window")
	s := openStoreAt(t, dir)
	applied, err := s.AppliedMigrations(ctxBg)
	noError(t, err)
	equalSlices(t, "applied", applied, expectedMigrations(true))

	st := stats(t, s)
	equal(t, "captures", st.Captures, 40)
	equal(t, "observations", st.Observations, 60)
	equal(t, "blocks", st.Blocks, 132)
	equal(t, "contexts", st.Contexts, 4)
	equal(t, "block_fts rows", count(t, s, "SELECT COUNT(*) FROM block_fts"), 132)
	equal(t, "rows on the local device", count(t, s, "SELECT COUNT(*) FROM capture WHERE device_id = 'local'"), 40)
	equal(t, "observations on the local device", count(t, s, "SELECT COUNT(*) FROM observation WHERE device_id = 'local'"), 60)
	equal(t, "rows without a stream", count(t, s, "SELECT COUNT(*) FROM capture WHERE stream_id IS NULL AND received_at IS NULL"), 40)

	// Swift 写下的数据经 Go 的读路径可读、可检索。
	hits := search(t, s, owner, keywords("重构讨论"))
	if len(hits) == 0 {
		t.Fatal("content written by Swift is not searchable after adoption")
	}
	detail := requireObservation(t, s, owner, hits[0].ID)
	if len(detail.Blocks)+len(detail.AXBlocks) == 0 {
		t.Fatal("an adopted observation has no blocks")
	}
	// 短标识照常解析。
	short, err := s.ShortObservationIDs(ctxBg, []string{detail.ID})
	noError(t, err)
	equal(t, "short id length", len(short[detail.ID]), ShortObservationIDLength)
	equal(t, "short id resolves", requireObservation(t, s, owner, strings.ToLower(short[detail.ID])).ID, detail.ID)

	// 接管之后照常写入；再次打开不重复接管。
	expectWritten(t, mustWrite(t, s, capture(0)), 1, 1)
	noError(t, s.Close())
	reopened := openStoreAt(t, dir)
	equal(t, "captures after reopening", stats(t, reopened).Captures, 41)
	problems, err := reopened.IntegrityProblems(ctxBg)
	noError(t, err)
	equal(t, "integrity problems", len(problems), 0)
}

// 差分核对：把 Swift 写下的每条感知数据经 Go 的读路径读出、再经 Go 的写路径原样写回（新的批次与感知数据标识）。
// Go 的去重必须落在 Swift 写下的行上：不新增任何上下文、内容块与提取结果，每条新感知数据的块标识与原来的相同。
func TestAdoption_GoDedupLandsOnTheRowsSwiftWrote(t *testing.T) {
	s := openStoreAt(t, fixtureDir(t, "grdb-attribution-window"))
	before := stats(t, s)
	rows, err := s.readDB.Query("SELECT id FROM observation ORDER BY wall_time, id")
	noError(t, err)
	var ids []string
	for rows.Next() {
		var id string
		noError(t, rows.Scan(&id))
		ids = append(ids, id)
	}
	noError(t, rows.Close())
	equal(t, "observations", len(ids), 60)

	rewrite := func(bs []ObservationBlock) []BlockWrite {
		var out []BlockWrite
		for _, b := range bs {
			out = append(out, BlockWrite{Kind: b.Kind, Text: b.Text, Box: b.Box, Confidence: b.Confidence, Role: b.Role, CloudCheck: "rules-2"})
		}
		return out
	}
	for i, id := range ids {
		d := requireObservation(t, s, owner, id)
		copyID := "copy-" + id
		outcome := mustWrite(t, s, SealedBatch{Capture: CaptureWrite{
			ID: "copy-capture-" + id, WallTime: d.WallTime, MonoTime: uint64(i), TriggerKind: d.TriggerKind, Origin: "test",
			Observations: []ObservationWrite{{
				ID: copyID, Scope: d.Scope, DisplayID: d.DisplayID, WindowID: d.WindowID,
				Context:   ContextWrite{AppName: d.AppName, BundleID: d.BundleID, WindowTitle: d.WindowTitle, CloudCheck: "rules-2"},
				IsFocused: d.IsFocused, Blocks: rewrite(d.Blocks), OCRState: d.OCRState, RedactionVersion: d.RedactionVersion,
				Frame: d.Frame, AXBlocks: rewrite(d.AXBlocks), AXState: d.AXState,
			}},
		}})
		expectWritten(t, outcome, 1, 0)
		copied := requireObservation(t, s, owner, copyID)
		equalSlices(t, "block ids of "+id, blockIDs(copied.Blocks), blockIDs(d.Blocks))
		equalSlices(t, "ax block ids of "+id, blockIDs(copied.AXBlocks), blockIDs(d.AXBlocks))
	}
	after := stats(t, s)
	equal(t, "contexts", after.Contexts, before.Contexts)
	equal(t, "blocks", after.Blocks, before.Blocks)
	equal(t, "contents", after.Contents, before.Contents)
	equal(t, "block references", after.BlockReferences, before.BlockReferences)
	equal(t, "observations", after.Observations, before.Observations+60)
}

// 差分核对：接管时用 Go 的分词重建的全文索引，与 Swift 写下的索引逐项相同（每个词在每一行里的每个位置）。
// 两份 fixture 各比一张表：内容块的索引与记忆的索引。
func TestAdoption_TheRebuiltIndexEqualsTheOneSwiftWrote(t *testing.T) {
	instances := func(t *testing.T, db *sql.DB, table string) []string {
		t.Helper()
		conn, err := db.Conn(ctxBg)
		noError(t, err)
		defer conn.Close()
		_, err = conn.ExecContext(ctxBg, "CREATE VIRTUAL TABLE temp.vocab USING fts5vocab(main, "+table+", 'instance')")
		noError(t, err)
		defer conn.ExecContext(ctxBg, "DROP TABLE temp.vocab")
		rows, err := conn.QueryContext(ctxBg, "SELECT term || '|' || doc || '|' || \"offset\" FROM temp.vocab ORDER BY 1")
		noError(t, err)
		defer rows.Close()
		var out []string
		for rows.Next() {
			var line string
			noError(t, rows.Scan(&line))
			out = append(out, line)
		}
		noError(t, rows.Err())
		return out
	}
	for fixture, table := range map[string]string{"grdb-attribution-window": "block_fts", "grdb-people": "memory_fts"} {
		t.Run(table, func(t *testing.T) {
			dir := fixtureDir(t, fixture)
			raw, err := sql.Open("sqlite", "file:"+filepath.Join(dir, DatabaseFileName))
			noError(t, err)
			bySwift := instances(t, raw, table)
			noError(t, raw.Close())
			if len(bySwift) == 0 {
				t.Fatal("the fixture's index is empty")
			}
			s := openStoreAt(t, dir)
			byGo := instances(t, s.writeDB, table)
			equalSlices(t, "index instances", byGo, bySwift)
			t.Logf("%s: %d term instances identical", table, len(byGo))
		})
	}
}

// 接管没有感知数据、只有记忆的库：记忆的全文索引同样重建。
func TestAdoption_RebuildsTheDerivedIndexesToo(t *testing.T) {
	s := openStoreAt(t, fixtureDir(t, "grdb-people"))
	equal(t, "memories", count(t, s, "SELECT COUNT(*) FROM memory"), 15)
	equal(t, "memory_fts rows", count(t, s, "SELECT COUNT(*) FROM memory_fts"), 15)
	expression, ok := FullTextExpression("博士导师", MatchAll)
	if !ok {
		t.Fatal("no searchable terms")
	}
	if count(t, s, "SELECT COUNT(*) FROM memory WHERE seq IN (SELECT rowid FROM memory_fts WHERE memory_fts MATCH ?)", expression) == 0 {
		t.Fatal("the rebuilt memory index does not find a memory by its text")
	}
}

// 迁移集合不是恰好 v1–v7 的数据库：拒绝，原文件逐字节不变（不删除重建，不变式 48）。
func TestAdoption_OtherMigrationSetsAreRefusedAndTheFileIsKept(t *testing.T) {
	cases := map[string]string{
		"older (v7 not applied)":    "DELETE FROM grdb_migrations WHERE identifier = 'v7-p6-recheck-l0'",
		"newer (an unknown v8)":     "INSERT INTO grdb_migrations (identifier) VALUES ('v8-from-the-future')",
		"people schema rolled back": "DELETE FROM grdb_migrations WHERE identifier = 'v6-people'",
	}
	for name, mutate := range cases {
		t.Run(name, func(t *testing.T) {
			dir := fixtureDir(t, "grdb-attribution-window")
			file := filepath.Join(dir, DatabaseFileName)
			// 改动 fixture（保持 WAL 模式，与 GRDB 建的库相同）；关闭最后一个连接时 WAL 并回主文件。
			db, err := sql.Open("sqlite", "file:"+file+"?_pragma=journal_mode(WAL)")
			noError(t, err)
			_, err = db.Exec(mutate)
			noError(t, errors.Join(err, db.Close()))
			before, err := os.ReadFile(file)
			noError(t, err)

			_, err = Open(ctxBg, dir, testOptions())
			expectError(t, err, domain.ErrUnusable)

			after, err := os.ReadFile(file)
			noError(t, err)
			if !bytes.Equal(before, after) {
				t.Fatal("a refused database file was modified")
			}
			// 逻辑内容没有变：没有版本表，没有新表，数据都在。
			check, err := sql.Open("sqlite", "file:"+file+"?mode=ro")
			noError(t, err)
			defer check.Close()
			var hubTables, captures int
			noError(t, check.QueryRow("SELECT COUNT(*) FROM sqlite_master WHERE name IN ('host_migration', 'device')").Scan(&hubTables))
			noError(t, check.QueryRow("SELECT COUNT(*) FROM capture").Scan(&captures))
			equal(t, "hub tables", hubTables, 0)
			equal(t, "captures", captures, 40)
			noError(t, check.Close())
		})
	}
}

// 不认识的数据库（有表，但既不是 Hub 建的也不是 GRDB 建的）与来自更新版本 Hub 的数据库同样拒绝。
func TestAdoption_UnknownDatabasesAndNewerHubsAreRefused(t *testing.T) {
	t.Run("foreign database", func(t *testing.T) {
		dir := t.TempDir()
		db, err := sql.Open("sqlite", "file:"+filepath.Join(dir, DatabaseFileName))
		noError(t, err)
		_, err = db.Exec("CREATE TABLE something_else (id INTEGER PRIMARY KEY)")
		noError(t, errors.Join(err, db.Close()))
		_, err = Open(ctxBg, dir, testOptions())
		expectError(t, err, domain.ErrUnusable)
	})
	t.Run("newer hub", func(t *testing.T) {
		dir := t.TempDir()
		s := openStoreAt(t, dir)
		mustWrite(t, s, capture(0))
		exec(t, s, "INSERT INTO host_migration (version, name, applied_at) VALUES (99, 'from-the-future', 0)")
		noError(t, s.Close())
		_, err := Open(ctxBg, dir, testOptions())
		expectError(t, err, domain.ErrUnusable)
	})
}

// 迁移中途失败：数据库与打开之前完全相同（一个事务），下次打开照常完成。
func TestMigration_AFailureLeavesTheDatabaseAsItWas(t *testing.T) {
	dir := fixtureDir(t, "grdb-attribution-window")
	original := migrations
	t.Cleanup(func() { migrations = original })
	migrations = append(slices.Clone(original), migration{version: 4, name: "always-fails", apply: func(tx *sql.Tx, _ float64, _ *slog.Logger, _ func(MigrationProgress)) error {
		if _, err := tx.Exec("CREATE TABLE half_done (id INTEGER)"); err != nil {
			return err
		}
		return errInjected
	}})
	_, err := Open(ctxBg, dir, testOptions())
	expectError(t, err, domain.ErrUnusable)

	migrations = original
	s := openStoreAt(t, dir)
	equal(t, "leftover table", count(t, s, "SELECT COUNT(*) FROM sqlite_master WHERE name = 'half_done'"), 0)
	equal(t, "captures", stats(t, s).Captures, 40)
	applied, err := s.AppliedMigrations(ctxBg)
	noError(t, err)
	equalSlices(t, "applied", applied, expectedMigrations(true))
}

// MARK: 备份

func TestBackup_VacuumIntoProducesAnIndependentConsistentSnapshot(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, capture(0, withText("快照里的内容 snapshotword")))
	target := filepath.Join(t.TempDir(), "snapshot", DatabaseFileName)
	noError(t, os.MkdirAll(filepath.Dir(target), 0o700))
	noError(t, s.Backup(ctxBg, target))
	// 目标已存在时拒绝。
	expectError(t, s.Backup(ctxBg, target), domain.ErrInvalidWrite)
	// 快照之后的写入不在快照里。
	mustWrite(t, s, capture(10, withText("之后的内容")))

	snapshot := openStoreAt(t, filepath.Dir(target))
	equal(t, "captures in the snapshot", stats(t, snapshot).Captures, 1)
	equal(t, "hits in the snapshot", len(search(t, snapshot, owner, keywords("snapshotword"))), 1)
	problems, err := snapshot.IntegrityProblems(ctxBg)
	noError(t, err)
	equal(t, "integrity problems", len(problems), 0)
}

// expectedMigrations 是新建（或接管）一个库之后应当已应用的全部迁移。由迁移表得出，新增迁移时不必逐个改测试；
// 迁移的名字与编号本身由 TestStoreSchema_MigrationsAreAppendOnly 钉住。
func expectedMigrations(adopted bool) []string {
	out := make([]string, 0, len(migrations))
	for i, m := range migrations {
		name := fmt.Sprintf("%d:%s", m.version, m.name)
		if i == 0 && adopted {
			name += ":adopted"
		}
		out = append(out, name)
	}
	return out
}
