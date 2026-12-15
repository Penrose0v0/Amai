// V2：Go（modernc.org/sqlite）能否无损读写由 GRDB 创建的主数据库。
// 输入是 amai-agent synth 生成的合成数据库；只在它的副本上操作。
package main

import (
	"crypto/sha256"
	"database/sql"
	"encoding/base64"
	"fmt"
	"io"
	"math"
	"os"
	"path/filepath"
	"sort"
	"strings"

	_ "modernc.org/sqlite"
)

func cp(src, dst string) {
	in, err := os.Open(src)
	if err != nil {
		return
	}
	defer in.Close()
	out, _ := os.Create(dst)
	defer out.Close()
	io.Copy(out, in)
}

func h(s string, n int) []byte { x := sha256.Sum256([]byte(s)); return x[:n] }

func main() {
	src, work := os.Args[1], os.Args[2]
	os.MkdirAll(work, 0o700)
	for _, f := range []string{"amai.sqlite", "amai.sqlite-wal", "amai.sqlite-shm"} {
		cp(filepath.Join(src, f), filepath.Join(work, f))
	}
	dsn := "file:" + filepath.Join(work, "amai.sqlite") + "?_pragma=foreign_keys(ON)&_pragma=secure_delete(ON)&_pragma=busy_timeout(5000)"
	db, err := sql.Open("sqlite", dsn)
	if err != nil {
		panic(err)
	}
	defer db.Close()
	db.SetMaxOpenConns(1)

	var s string
	db.QueryRow("pragma journal_mode").Scan(&s)
	fmt.Println("journal_mode:", s)
	db.QueryRow("pragma quick_check").Scan(&s)
	fmt.Println("quick_check:", s)
	fk, _ := db.Query("pragma foreign_key_check")
	nfk := 0
	for fk.Next() {
		nfk++
	}
	fk.Close()
	fmt.Println("foreign_key_check violations:", nfk)

	// 迁移台账
	rows, _ := db.Query("select identifier from grdb_migrations order by rowid")
	var ids []string
	for rows.Next() {
		rows.Scan(&s)
		ids = append(ids, s)
	}
	rows.Close()
	fmt.Println("grdb_migrations:", strings.Join(ids, ","))

	// 每张表每列的存储类型分布（只列有数据的表）
	trows, _ := db.Query("select name from sqlite_master where type='table' and name not like 'sqlite_%' and name not like '%_fts%' and name != 'grdb_migrations' order by name")
	var tables []string
	for trows.Next() {
		trows.Scan(&s)
		tables = append(tables, s)
	}
	trows.Close()
	fmt.Println("tables:", len(tables))
	for _, t := range tables {
		var n int
		db.QueryRow("select count(*) from " + t).Scan(&n)
		if n == 0 {
			continue
		}
		crow, _ := db.Query("select name, type from pragma_table_info(?)", t)
		type col struct{ name, decl string }
		var cols []col
		for crow.Next() {
			var c col
			crow.Scan(&c.name, &c.decl)
			cols = append(cols, c)
		}
		crow.Close()
		var parts []string
		for _, c := range cols {
			q, _ := db.Query(fmt.Sprintf("select typeof(%q), count(*) from %s group by 1", c.name, t))
			var ts []string
			for q.Next() {
				var ty string
				var k int
				q.Scan(&ty, &k)
				ts = append(ts, ty)
			}
			q.Close()
			sort.Strings(ts)
			parts = append(parts, fmt.Sprintf("%s[%s]=%s", c.name, c.decl, strings.Join(ts, "/")))
		}
		fmt.Printf("  %s (%d rows): %s\n", t, n, strings.Join(parts, " "))
	}

	// 去重哈希在 Go 里复现
	ok, bad := 0, 0
	r, _ := db.Query("select hash, coalesce(bundle_id,''), coalesce(app_name,''), coalesce(window_title,'') from context")
	for r.Next() {
		var hash []byte
		var b, a, t string
		r.Scan(&hash, &b, &a, &t)
		if string(h(b+"\x1f"+a+"\x1f"+t, 16)) == string(hash) {
			ok++
		} else {
			bad++
		}
	}
	r.Close()
	fmt.Printf("context.hash 复现: %d 一致 / %d 不一致\n", ok, bad)

	ok, bad = 0, 0
	blockHash := map[int64][]byte{}
	r, _ = db.Query("select id, hash, kind, text, x, y, w, h, role from block")
	for r.Next() {
		var id int64
		var hash []byte
		var kind, text string
		var x, y, w, hh sql.NullInt64
		var role sql.NullString
		r.Scan(&id, &hash, &kind, &text, &x, &y, &w, &hh, &role)
		blockHash[id] = hash
		box := "-"
		if x.Valid {
			q := func(v int64) string { return fmt.Sprint(int64(math.Round(float64(v) / 10))) }
			box = q(x.Int64) + "," + q(y.Int64) + "," + q(w.Int64) + "," + q(hh.Int64)
		}
		parts := []string{kind, text, box}
		if role.Valid {
			parts = append(parts, role.String)
		}
		if string(h(strings.Join(parts, "\x1f"), 12)) == string(hash) {
			ok++
		} else {
			bad++
		}
	}
	r.Close()
	fmt.Printf("block.hash 复现（坐标由存储值 /10 反推）: %d 一致 / %d 不一致\n", ok, bad)

	ok, bad = 0, 0
	r, _ = db.Query("select id, hash from content")
	type ch struct {
		id   int64
		hash []byte
	}
	var cs []ch
	for r.Next() {
		var c ch
		r.Scan(&c.id, &c.hash)
		cs = append(cs, c)
	}
	r.Close()
	for _, c := range cs {
		q, _ := db.Query("select block_id from content_block where content_id = ? order by ordinal", c.id)
		var b64 []string
		for q.Next() {
			var bid int64
			q.Scan(&bid)
			b64 = append(b64, base64.StdEncoding.EncodeToString(blockHash[bid]))
		}
		q.Close()
		if string(h(strings.Join(b64, ","), 16)) == string(c.hash) {
			ok++
		} else {
			bad++
		}
	}
	fmt.Printf("content.hash 复现: %d 一致 / %d 不一致\n", ok, bad)

	// FTS：读 GRDB 写入的索引
	var n int
	err = db.QueryRow(`select count(*) from block where id in (select rowid from block_fts where block_fts match ?)`, `"重构"`).Scan(&n)
	fmt.Println("block_fts match \"重构\":", n, err)

	// Go 写入：一条新的 capture + observation（沿用已有的上下文与内容），一个事务
	var ctx, content sql.NullInt64
	db.QueryRow("select context_id, text_content_id from observation where text_content_id is not null limit 1").Scan(&ctx, &content)
	if !ctx.Valid {
		fmt.Println("no observation to clone; skip write test")
		return
	}
	tx, _ := db.Begin()
	_, e1 := tx.Exec(`insert into capture(id, wall_time, mono_time, trigger_kind, origin) values (?,?,?,?,?)`,
		"019B0000-0000-7000-8000-00000000E018", 1792479999.5, int64(42), "manual", "e18-go")
	_, e2 := tx.Exec(`insert into observation(id, capture_id, wall_time, scope, context_id, is_focused, text_content_id, ocr_state, ax_state, image_state, redaction_version)
		values (?,?,?,?,?,?,?,?,?,?,?)`, "E0180000-0000-4000-8000-000000000001", "019B0000-0000-7000-8000-00000000E018", 1792479999.5, "window", ctx.Int64, 1, content.Int64, "reused", "none", "none", 2)
	_, e3 := tx.Exec(`insert into block(context_id, kind, hash, text, cloud_check) values (?,?,?,?,?)`, ctx.Int64, "ocr_line", h("ocr_line\x1fGo 写入的一行 e18canary\x1f-", 12), "Go 写入的一行 e18canary", "rules-2")
	var bid int64
	tx.QueryRow("select last_insert_rowid()").Scan(&bid)
	_, e4 := tx.Exec(`insert into block_fts(rowid, terms) values (?, ?)`, bid, "go 写入 入的 的一 一行 e18canary")
	fmt.Println("go write errs:", e1, e2, e3, e4, "commit:", tx.Commit())
	// 外键应拒绝悬空引用
	_, e5 := db.Exec(`insert into observation(id, capture_id, wall_time, scope, context_id, ocr_state, redaction_version) values ('x','no-such-capture',0,'window',?, 'none', 2)`, ctx.Int64)
	fmt.Println("dangling FK rejected:", e5 != nil)
	db.Exec("pragma wal_checkpoint(TRUNCATE)")
	db.QueryRow("pragma quick_check").Scan(&s)
	fmt.Println("quick_check after write:", s)
}
