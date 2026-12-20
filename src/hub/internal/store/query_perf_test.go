package store

import (
	"database/sql"
	"errors"
	"fmt"
	"math/rand"
	"os"
	"path/filepath"
	"strconv"
	"sync"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 两个慢查询（docs/audits/2026-12-16-host-adoption-rehearsal.md 第 5 节第 5 条）的等价性测试与基准。
//
//   - LatestObservationTime 必须与"SearchObservations(Limit 1) 第一条的 LastSeen"相同，对每种访问主体、每种时间范围；
//   - Statistics 必须与改写之前的逐项查询（statisticsReference，原样保留在这里作对照）相同。
//
// 基准用合成的大库：AMAI_BENCH_OBSERVATIONS（缺省 1,000,000）条感知数据，约 1/3 的内容块有等级。
// 生成一次放在 AMAI_BENCH_DIR（缺省临时目录）里，之后的运行复用：
//
//	AMAI_BENCH_DIR=/tmp/amai-bench go test -run '^$' -bench 'Latest|Statistics' -benchtime 3x ./internal/store/

// statisticsReference 是改写之前的 Statistics 的查询（只有数据库部分），用来核对改写之后结果相同、并作基准的"之前"。
func statisticsReference(s *Store) (Statistics, error) {
	var stats Statistics
	err := s.read(ctxBg, func(tx *sql.Tx) error {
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
			{&stats.UnclassifiedBlocks, "SELECT COUNT(*) FROM block WHERE privacy_level IS NULL"},
			{&stats.DeferredObservations, "SELECT COUNT(*) FROM deferred_ocr"},
			{&stats.DeferredRecognitions, "SELECT COUNT(*) FROM deferred_ocr WHERE same_as IS NULL"},
		}
		for _, c := range counts {
			if err := tx.QueryRow(c.query).Scan(c.into); err != nil {
				return err
			}
		}
		if err := tx.QueryRow(
			"SELECT COUNT(*), COALESCE(SUM(LENGTH(CAST(text AS BLOB))), 0) FROM block WHERE kind = 'ax_node'",
		).Scan(&stats.AXBlocks, &stats.AXBlockBytes); err != nil {
			return err
		}
		if err := tx.QueryRow("SELECT COUNT(*), COALESCE(SUM(LENGTH(CAST(text AS BLOB))), 0) FROM block").Scan(&stats.Blocks, &stats.BlockBytes); err != nil {
			return err
		}
		rows, err := tx.Query("SELECT privacy_level, COUNT(*) FROM block WHERE privacy_level IS NOT NULL GROUP BY 1")
		if err != nil {
			return err
		}
		for rows.Next() {
			var level, n int
			if err := rows.Scan(&level, &n); err != nil {
				rows.Close()
				return err
			}
			if level >= 0 && level < len(stats.BlocksByLevel) {
				stats.BlocksByLevel[level] = n
			}
		}
		if err := errors.Join(rows.Err(), rows.Close()); err != nil {
			return err
		}
		var first, last sql.NullFloat64
		if err := tx.QueryRow("SELECT MIN(wall_time), MAX(wall_time) FROM capture").Scan(&first, &last); err != nil {
			return err
		}
		stats.Earliest, stats.Latest = nullTime(first), nullTime(last)
		var index sql.NullInt64
		if err := tx.QueryRow("SELECT SUM(pgsize) FROM dbstat WHERE name LIKE 'block_fts%'").Scan(&index); err == nil && index.Valid {
			stats.IndexBytes = &index.Int64
		}
		return nil
	})
	return stats, err
}

// latestViaSearch 是改写之前 GetLatestObservationTime 的做法。
func latestViaSearch(s *Store, principal domain.Principal, query ObservationQuery) (*time.Time, error) {
	query.Limit = 1
	hits, err := s.SearchObservations(ctxBg, principal, query)
	if err != nil || len(hits) == 0 {
		return nil, err
	}
	return &hits[0].LastSeen, nil
}

func sameTime(a, b *time.Time) bool {
	if a == nil || b == nil {
		return a == nil && b == nil
	}
	return a.Equal(*b)
}

// 小库上逐个核对：各种访问主体（用户本人、本机引擎、有授权与没有授权的下游、内置助手）、各种时间范围。
func TestLatestObservationTime_MatchesTheSearch(t *testing.T) {
	s := openStore(t)
	// 等级不同的内容：L0、L1、L2、未分类，以及应用或标题可见而内容不可见的。
	mustWrite(t, s, capture(0, withText("公开 public line"), withLevels(l0)))
	mustWrite(t, s, capture(100, withText("个人 personal line"), withLevels(l1)))
	mustWrite(t, s, capture(200, withText("敏感 sensitive line"), withLevels(l2), withAppLevel(l2), withTitle("t"), withTitleLevel(l2)))
	mustWrite(t, s, capture(300, withText("未分类 unclassified line")))
	mustWrite(t, s, capture(400, withText("应用可见 app visible"), withLevels(l3), withAppLevel(l0)))
	mustWrite(t, s, capture(500, withText("标题可见 title visible"), withLevels(l3), withAppLevel(l3), withTitle("Visible title"), withTitleLevel(l1)))
	mustWrite(t, s, capture(600, withText("全部 L3 restricted"), withLevels(l3), withAppLevel(l3), withTitle("x"), withTitleLevel(l3)))
	mustWrite(t, s, capture(700, withSkip("paused")))
	// 同一份内容连续出现（合并成一组）。
	mustWrite(t, s, capture(800, withText("连续 repeated"), withLevels(l0)))
	mustWrite(t, s, capture(850, withText("连续 repeated"), withLevels(l0)))
	noError(t, s.SetGrant(ctxBg, cloud, domain.ScopeObservation, domain.Personal, GrantOptions{}, at(0)))

	ungranted := domain.External("nobody")
	principals := []domain.Principal{owner, local, cloud, ungranted, domain.Assistant()}
	ranges := [][2]*time.Time{
		{nil, nil}, {ptr(at(0)), ptr(at(250))}, {ptr(at(350)), nil}, {nil, ptr(at(450))}, {ptr(at(610)), ptr(at(790))},
		{ptr(at(801)), ptr(at(849))}, {ptr(at(10_000)), nil},
	}
	for _, p := range principals {
		for _, r := range ranges {
			query := ObservationQuery{Limit: 1, From: r[0], To: r[1]}
			want, wantErr := latestViaSearch(s, p, query)
			got, gotErr := s.LatestObservationTime(ctxBg, p, query)
			if (wantErr == nil) != (gotErr == nil) || (wantErr != nil && !errors.Is(gotErr, domain.ErrAccessDenied)) {
				t.Fatalf("%s %v: errors differ: search %v, latest %v", p.Identifier(), r, wantErr, gotErr)
			}
			if !sameTime(want, got) {
				t.Fatalf("%s %v: search %v, latest %v", p.Identifier(), r, want, got)
			}
		}
	}
	// 关键词全是停用词：两者都没有结果。
	if got, err := s.LatestObservationTime(ctxBg, owner, ObservationQuery{Limit: 1, Keywords: "the of"}); err != nil || got != nil {
		t.Fatalf("stop words: %v %v", got, err)
	}
}

func ptr[T any](v T) *T { return &v }

// 改写之后的统计与改写之前逐项相同（合成的 GRDB 库与 Go 写入的库各一份）。
func TestStatistics_MatchesTheReferenceQueries(t *testing.T) {
	check := func(name string, s *Store) {
		t.Helper()
		want, err := statisticsReference(s)
		noError(t, err)
		got, err := s.Statistics(ctxBg)
		noError(t, err)
		got.FileBytes = 0
		if fmt.Sprintf("%+v", statsView(got)) != fmt.Sprintf("%+v", statsView(want)) {
			t.Fatalf("%s:\n got  %+v\n want %+v", name, statsView(got), statsView(want))
		}
		// 这个构建带 dbstat：全文索引的大小真的比较过了，不是两边都为空。
		if got.IndexBytes == nil || *got.IndexBytes == 0 || (name != "grdb-people" && got.Blocks == 0) {
			t.Fatalf("%s: nothing was compared (%+v)", name, statsView(got))
		}
	}
	for _, fixture := range []string{"grdb-attribution-window", "grdb-people"} {
		check(fixture, openStoreAt(t, fixtureDir(t, fixture)))
	}
	s := openStore(t)
	mustWrite(t, s, capture(0, withText("一\n二\n三"), withLevels(l0, l1, nil)))
	mustWrite(t, s, capture(10, withSkip("paused")))
	check("written", s)
}

// statsView 把指针字段换成值，便于比较与打印。
func statsView(s Statistics) map[string]any {
	out := map[string]any{"stats": fmt.Sprintf("%v %v %v %v %v %v %v %v %v %v %v %v %v %v %v %v %v",
		s.Captures, s.SkippedCaptures, s.Observations, s.ObservationsWithText, s.ObservationsWithAX, s.Contexts, s.Contents,
		s.AXContents, s.BlockReferences, s.AXBlockReferences, s.UnclassifiedBlocks, s.DeferredObservations, s.DeferredRecognitions,
		s.AXBlocks, s.AXBlockBytes, s.Blocks, s.BlockBytes), "levels": s.BlocksByLevel}
	if s.Earliest != nil {
		out["earliest"] = s.Earliest.UnixNano()
	}
	if s.Latest != nil {
		out["latest"] = s.Latest.UnixNano()
	}
	if s.IndexBytes != nil {
		out["index"] = *s.IndexBytes
	}
	return out
}

// MARK: 基准

var (
	benchOnce  sync.Once
	benchDir   string
	benchError error
)

// benchStore 打开（第一次时生成）合成的大库。
func benchStore(b *testing.B) *Store {
	b.Helper()
	benchOnce.Do(func() {
		n := 1_000_000
		if v, err := strconv.Atoi(os.Getenv("AMAI_BENCH_OBSERVATIONS")); err == nil && v > 0 {
			n = v
		}
		root := os.Getenv("AMAI_BENCH_DIR")
		if root == "" {
			root = os.TempDir()
		}
		benchDir = filepath.Join(root, fmt.Sprintf("amai-query-bench-%d", n))
		if _, err := os.Stat(filepath.Join(benchDir, "ready")); err == nil {
			return
		}
		_ = os.RemoveAll(benchDir)
		benchError = generateBenchStore(benchDir, n)
	})
	if benchError != nil {
		b.Fatal(benchError)
	}
	s, err := Open(ctxBg, benchDir, testOptions())
	if err != nil {
		b.Fatal(err)
	}
	b.Cleanup(func() { _ = s.Close() })
	return s
}

// generateBenchStore 直接写表（不经入库路径，快得多）：n 条感知数据，每条一次采集；500 个上下文；
// 每 4 条感知数据共用一份内容，每份内容 8 个内容块，其中一半与别的内容共用；内容块约 1/3 有等级（L0–L3）。
// 时间从 2026-01-01 起每 5 秒一条。全文索引不建（两个查询都不用它）。
func generateBenchStore(dir string, n int) error {
	s, err := Open(ctxBg, dir, testOptions())
	if err != nil {
		return err
	}
	defer s.Close()
	r := rand.New(rand.NewSource(1))
	letters := "abcdefghijklmnopqrstuvwxyz "
	text := func() string {
		buf := make([]byte, 20+r.Intn(80))
		for i := range buf {
			buf[i] = letters[r.Intn(len(letters))]
		}
		return string(buf)
	}
	level := func() any {
		if r.Intn(3) != 0 {
			return nil
		}
		return r.Intn(4)
	}
	start := float64(time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC).Unix())
	const contexts = 500
	err = s.write(ctxBg, func(tx *sql.Tx) error {
		for c := 1; c <= contexts; c++ {
			if _, err := tx.Exec(`INSERT INTO context (id, hash, app_name, bundle_id, window_title, app_level, title_level, cloud_check)
				VALUES (?, ?, ?, ?, ?, ?, ?, 'test')`, c, []byte(fmt.Sprintf("ctx-%d", c)), fmt.Sprintf("App %d", c%40),
				fmt.Sprintf("com.example.app%d", c%40), fmt.Sprintf("Window %d", c), level(), level()); err != nil {
				return err
			}
		}
		return nil
	})
	if err != nil {
		return err
	}
	var blockID int64
	const batch = 20_000
	for done := 0; done < n; done += batch {
		err := s.write(ctxBg, func(tx *sql.Tx) error {
			insertCapture, _ := tx.Prepare(`INSERT INTO capture (id, wall_time, mono_time, trigger_kind, skip_reason, origin) VALUES (?, ?, ?, 'timer', ?, 'bench')`)
			insertObservation, _ := tx.Prepare(`INSERT INTO observation (id, capture_id, wall_time, scope, context_id, text_content_id, ax_content_id, ocr_state, redaction_version)
				VALUES (?, ?, ?, 'window', ?, ?, ?, 'fresh', 1)`)
			insertContent, _ := tx.Prepare(`INSERT INTO content (id, context_id, kind, hash, block_count, bytes, layout_complete, first_seen) VALUES (?, ?, ?, ?, 8, 0, 1, ?)`)
			insertBlock, _ := tx.Prepare(`INSERT INTO block (id, context_id, kind, hash, text, privacy_level, cloud_check) VALUES (?, ?, ?, ?, ?, ?, 'test')`)
			insertRef, _ := tx.Prepare(`INSERT INTO content_block (content_id, ordinal, block_id) VALUES (?, ?, ?)`)
			defer func() {
				for _, st := range []*sql.Stmt{insertCapture, insertObservation, insertContent, insertBlock, insertRef} {
					_ = st.Close()
				}
			}()
			for i := done; i < min(done+batch, n); i++ {
				wall := start + float64(i)*5
				context := 1 + (i/20)%contexts
				var skip any
				if i%97 == 0 {
					skip = "paused"
				}
				captureID := fmt.Sprintf("c-%08d", i)
				if _, err := insertCapture.Exec(captureID, wall, i, skip); err != nil {
					return err
				}
				contentID := int64(i/4 + 1)
				kind := "ocr"
				if contentID%5 == 0 {
					kind = "ax"
				}
				if i%4 == 0 {
					if _, err := insertContent.Exec(contentID, context, kind, []byte(fmt.Sprintf("content-%d", contentID)), wall); err != nil {
						return err
					}
					for ordinal := range 8 {
						id := blockID - int64(r.Intn(50))
						if ordinal%2 == 0 || id < 1 {
							blockID++
							id = blockID
							blockKind := "ocr_line"
							if kind == "ax" {
								blockKind = "ax_node"
							}
							if _, err := insertBlock.Exec(id, context, blockKind, []byte(fmt.Sprintf("block-%d", id)), text(), level()); err != nil {
								return err
							}
						}
						if _, err := insertRef.Exec(contentID, ordinal, id); err != nil {
							return err
						}
					}
				}
				var textContent, axContent any = contentID, nil
				if kind == "ax" {
					textContent, axContent = nil, contentID
				}
				if _, err := insertObservation.Exec("o-"+captureID, captureID, wall, context, textContent, axContent); err != nil {
					return err
				}
			}
			return nil
		})
		if err != nil {
			return err
		}
	}
	if err := s.SetGrant(ctxBg, domain.External("bench"), domain.ScopeObservation, domain.Personal, GrantOptions{}, time.Now()); err != nil {
		return err
	}
	return os.WriteFile(filepath.Join(dir, "ready"), nil, 0o600)
}

func BenchmarkLatestObservationTime(b *testing.B) {
	s := benchStore(b)
	for _, p := range []domain.Principal{owner, domain.External("bench")} {
		b.Run("search/"+p.Identifier(), func(b *testing.B) {
			for b.Loop() {
				if _, err := latestViaSearch(s, p, ObservationQuery{}); err != nil {
					b.Fatal(err)
				}
			}
		})
		b.Run("index/"+p.Identifier(), func(b *testing.B) {
			for b.Loop() {
				if _, err := s.LatestObservationTime(ctxBg, p, ObservationQuery{Limit: 1}); err != nil {
					b.Fatal(err)
				}
			}
		})
	}
}

func BenchmarkStatistics(b *testing.B) {
	s := benchStore(b)
	b.Run("before", func(b *testing.B) {
		for b.Loop() {
			if _, err := statisticsReference(s); err != nil {
				b.Fatal(err)
			}
		}
	})
	b.Run("after", func(b *testing.B) {
		for b.Loop() {
			if _, err := s.Statistics(ctxBg); err != nil {
				b.Fatal(err)
			}
		}
	})
}
