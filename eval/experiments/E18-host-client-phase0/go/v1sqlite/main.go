// V1：modernc.org/sqlite 是否开箱支持主数据库用到的 SQLite 特性。
// 只在临时目录里建库，不接触任何正式数据。
package main

import (
	"database/sql"
	"fmt"
	"os"
	"path/filepath"
	"strings"

	_ "modernc.org/sqlite"
)

func must(err error, what string) {
	if err != nil {
		fmt.Printf("FAIL %-34s %v\n", what, err)
		failed = true
	} else {
		fmt.Printf("ok   %s\n", what)
	}
}

var failed bool

func main() {
	dir, _ := os.MkdirTemp("", "e18-v1-")
	defer os.RemoveAll(dir)
	path := filepath.Join(dir, "t.sqlite")
	dsn := "file:" + path + "?_pragma=journal_mode(WAL)&_pragma=synchronous(NORMAL)&_pragma=foreign_keys(ON)&_pragma=secure_delete(ON)&_pragma=busy_timeout(5000)"
	db, err := sql.Open("sqlite", dsn)
	if err != nil {
		panic(err)
	}
	defer db.Close()

	var ver string
	db.QueryRow("select sqlite_version()").Scan(&ver)
	fmt.Println("sqlite_version:", ver)
	rows, _ := db.Query("pragma compile_options")
	var opts []string
	for rows.Next() {
		var s string
		rows.Scan(&s)
		opts = append(opts, s)
	}
	rows.Close()
	for _, want := range []string{"ENABLE_FTS5", "ENABLE_JSON1", "ENABLE_DBSTAT_VTAB", "SECURE_DELETE", "ENABLE_RTREE"} {
		found := false
		for _, o := range opts {
			if strings.Contains(o, want) {
				found = true
			}
		}
		fmt.Printf("compile_option %-20s %v\n", want, found)
	}
	for _, p := range []string{"journal_mode", "synchronous", "foreign_keys", "secure_delete", "busy_timeout"} {
		var v string
		db.QueryRow("pragma " + p).Scan(&v)
		fmt.Printf("pragma %-14s = %s\n", p, v)
	}

	_, err = db.Exec(`CREATE VIRTUAL TABLE block_fts USING fts5(terms, content='', contentless_delete=1, tokenize='unicode61')`)
	must(err, "fts5 contentless_delete=1")
	_, err = db.Exec(`INSERT INTO block_fts(rowid, terms) VALUES (1,'你好 好世 世界 hello'),(2,'世界 界和 和平 world'),(3,'alpha beta')`)
	must(err, "fts5 insert with rowid")
	var n int
	err = db.QueryRow(`SELECT count(*) FROM block_fts WHERE block_fts MATCH ?`, `"世界"`).Scan(&n)
	must(err, "fts5 MATCH phrase")
	fmt.Println("  match 世界 =", n, "(期望 2)")
	err = db.QueryRow(`SELECT count(*) FROM block_fts WHERE block_fts MATCH ?`, `"你好 好世"`).Scan(&n)
	must(err, "fts5 adjacent phrase")
	fmt.Println("  match \"你好 好世\" =", n, "(期望 1)")
	err = db.QueryRow(`SELECT count(*) FROM block_fts WHERE block_fts MATCH ?`, `"世"*`).Scan(&n)
	must(err, "fts5 prefix")
	fmt.Println("  match 世* =", n, "(期望 2)")
	_, err = db.Exec(`DELETE FROM block_fts WHERE rowid = 2`)
	must(err, "fts5 contentless DELETE by rowid")
	db.QueryRow(`SELECT count(*) FROM block_fts WHERE block_fts MATCH ?`, `"世界"`).Scan(&n)
	fmt.Println("  删除后 match 世界 =", n, "(期望 1)")
	_, err = db.Exec(`INSERT INTO block_fts(block_fts) VALUES('optimize')`)
	must(err, "fts5 optimize")
	var rank float64
	err = db.QueryRow(`SELECT rank FROM block_fts WHERE block_fts MATCH 'hello' ORDER BY rank LIMIT 1`).Scan(&rank)
	must(err, "fts5 bm25 rank")

	_, err = db.Exec(`CREATE TABLE link(from_kind TEXT, from_id TEXT, to_kind TEXT, to_id TEXT, PRIMARY KEY(from_kind,from_id,to_kind,to_id)) WITHOUT ROWID`)
	must(err, "WITHOUT ROWID")
	_, err = db.Exec(`CREATE TABLE block(id INTEGER PRIMARY KEY AUTOINCREMENT, context_id INTEGER, privacy_level INTEGER, privacy_basis TEXT, text TEXT)`)
	must(err, "AUTOINCREMENT")
	_, err = db.Exec(`CREATE INDEX block_unclassified ON block(context_id) WHERE privacy_level IS NULL AND (privacy_basis IS NULL OR privacy_basis != 'user')`)
	must(err, "partial index")
	_, err = db.Exec(`INSERT INTO block(context_id, text) VALUES (1,'a'),(1,'b'),(2,'c')`)
	must(err, "insert")
	err = db.QueryRow(`SELECT count(*) FROM block WHERE id IN (SELECT value FROM json_each(?))`, `[1,3]`).Scan(&n)
	must(err, "json_each(?)")
	err = db.QueryRow(`SELECT max(rn) FROM (SELECT row_number() OVER (PARTITION BY context_id ORDER BY id) rn FROM block)`).Scan(&n)
	must(err, "window function")
	err = db.QueryRow(`WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM c WHERE x<5) SELECT sum(x) FROM c`).Scan(&n)
	must(err, "recursive CTE")
	err = db.QueryRow(`SELECT count(*) FROM block INDEXED BY block_unclassified WHERE privacy_level IS NULL AND (privacy_basis IS NULL OR privacy_basis != 'user') AND context_id = 1`).Scan(&n)
	must(err, "INDEXED BY")
	err = db.QueryRow(`SELECT count(*) FROM block WHERE (context_id, text) IN (VALUES (1,'a'),(2,'c'))`).Scan(&n)
	must(err, "row-value IN")
	_, err = db.Exec(`CREATE TABLE blob(id INTEGER PRIMARY KEY, path TEXT); CREATE TABLE blob_trash(id INTEGER PRIMARY KEY, path TEXT);
		CREATE TRIGGER blob_file_trashed_on_delete AFTER DELETE ON blob BEGIN INSERT INTO blob_trash(path) VALUES (OLD.path); END;
		INSERT INTO blob(path) VALUES ('x'); DELETE FROM blob;`)
	must(err, "trigger")
	db.QueryRow(`SELECT count(*) FROM blob_trash`).Scan(&n)
	fmt.Println("  blob_trash rows =", n, "(期望 1)")
	_, err = db.Exec(`PRAGMA wal_checkpoint(TRUNCATE)`)
	must(err, "wal_checkpoint(TRUNCATE)")
	_, err = db.Exec(`VACUUM INTO ?`, filepath.Join(dir, "backup.sqlite"))
	must(err, "VACUUM INTO")
	var qc string
	err = db.QueryRow(`PRAGMA quick_check`).Scan(&qc)
	must(err, "quick_check")
	fmt.Println("  quick_check =", qc)
	err = db.QueryRow(`SELECT count(*) FROM dbstat`).Scan(&n)
	must(err, "dbstat (可选)")
	if failed {
		os.Exit(1)
	}
}
