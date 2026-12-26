package store

import (
	"bytes"
	"context"
	"database/sql"
	"errors"
	"fmt"
	"log/slog"
	"path/filepath"
	"reflect"
	"strings"
	"sync"
	"testing"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/overview"
)

// 取数层自身的性质：与算法包文档里的输入约定（Source + Assemble）等价、读事务中途失败不留下任何东西、
// 整个计算来自同一个快照、并发安全、日志不含内容。

// overviewSourceForTest 按 overview 包文档里"取数层要填的输入"把数据库读成 Source：整张表读进来，可见性全部用内存版判定。
// 它与正式的取数（流式、可见性在 SQL 里）是两种独立的写法，结果必须相同。
func overviewSourceForTest(t *testing.T, s *Store, principal domain.Principal, from, to float64) *overview.Source {
	t.Helper()
	src := &overview.Source{}
	noError(t, s.read(ctxBg, func(tx *sql.Tx) error {
		vis, err := visibilityFor(tx, principal, domain.ScopeObservation)
		if err != nil {
			return err
		}
		src.UnclassifiedVisible = vis.allows(sql.NullInt64{}, sql.NullInt64{})
		var previous string
		err = eachRow(tx, `
			SELECT c.id, c.wall_time, c.idle_seconds, c.skip_reason, o.id, o.context_id, o.text_content_id, o.scope, o.is_focused
			FROM capture c LEFT JOIN observation o ON o.capture_id = c.id
			WHERE c.wall_time >= ? AND c.wall_time < ?
			ORDER BY c.wall_time, c.id, o.is_focused DESC,
			         CASE o.scope WHEN 'window' THEN 0 WHEN 'display' THEN 1 ELSE 2 END, o.id`,
			[]any{from, to},
			func(rows *sql.Rows) error {
				var captureID string
				var wall float64
				var idle sql.NullFloat64
				var skip, observation, scope sql.NullString
				var contextID, contentID, focused sql.NullInt64
				if err := rows.Scan(&captureID, &wall, &idle, &skip, &observation, &contextID, &contentID, &scope, &focused); err != nil {
					return err
				}
				var surface *overview.SourceSurface
				if observation.Valid {
					surface = &overview.SourceSurface{Observation: observation.String}
					if contextID.Valid {
						surface.Context = &contextID.Int64
					}
					if contentID.Valid {
						surface.Content = &contentID.Int64
					}
				}
				if len(src.Captures) == 0 || captureID != previous {
					previous = captureID
					capture := overview.SourceCapture{Time: wall, SkipReason: stringPointer(skip), Primary: surface}
					if idle.Valid {
						capture.IdleSeconds = &idle.Float64
					}
					src.Captures = append(src.Captures, capture)
					return nil
				}
				if surface != nil && scope.String == "window" && focused.Valid && focused.Int64 == 0 &&
					surface.Context != nil && surface.Content != nil {
					last := &src.Captures[len(src.Captures)-1]
					last.Background = append(last.Background, *surface)
				}
				return nil
			},
		)
		if err != nil {
			return err
		}
		err = eachRow(tx, "SELECT id, app_name, bundle_id, window_title, app_level, title_level FROM context ORDER BY id", nil,
			func(rows *sql.Rows) error {
				var row overview.SourceContext
				var app, bundle, title sql.NullString
				var appLevel, titleLevel sql.NullInt64
				if err := rows.Scan(&row.ID, &app, &bundle, &title, &appLevel, &titleLevel); err != nil {
					return err
				}
				row.AppVisible, row.TitleVisible = vis.allows(appLevel, sql.NullInt64{}), vis.allows(titleLevel, sql.NullInt64{})
				if row.AppVisible {
					row.AppName, row.BundleID = stringPointer(app), stringPointer(bundle)
				}
				if row.TitleVisible {
					row.WindowTitle = stringPointer(title)
				}
				src.Contexts = append(src.Contexts, row)
				return nil
			})
		if err != nil {
			return err
		}
		err = eachRow(tx, "SELECT id, text, privacy_level FROM block ORDER BY id", nil, func(rows *sql.Rows) error {
			var row overview.SourceBlock
			var level sql.NullInt64
			if err := rows.Scan(&row.ID, &row.Text, &level); err != nil {
				return err
			}
			if vis.allows(level, sql.NullInt64{}) {
				src.Blocks = append(src.Blocks, row)
			}
			return nil
		})
		if err != nil {
			return err
		}
		err = eachRow(tx, "SELECT content_id, block_id FROM content_block ORDER BY content_id, ordinal", nil, func(rows *sql.Rows) error {
			var contentID, blockID int64
			if err := rows.Scan(&contentID, &blockID); err != nil {
				return err
			}
			if n := len(src.Contents); n == 0 || src.Contents[n-1].ID != contentID {
				src.Contents = append(src.Contents, overview.SourceContent{ID: contentID})
			}
			last := &src.Contents[len(src.Contents)-1]
			last.Blocks = append(last.Blocks, blockID)
			return nil
		})
		if err != nil {
			return err
		}
		type pair struct {
			ax   int64
			text sql.NullInt64
		}
		index := map[pair]int{}
		var pairs []pair
		err = eachRow(tx, "SELECT id, text_content_id, ax_content_id FROM observation WHERE ax_content_id IS NOT NULL ORDER BY id", nil,
			func(rows *sql.Rows) error {
				var id string
				var key pair
				if err := rows.Scan(&id, &key.text, &key.ax); err != nil {
					return err
				}
				i, ok := index[key]
				if !ok {
					i = len(src.Annotations)
					index[key] = i
					pairs = append(pairs, key)
					src.Annotations = append(src.Annotations, overview.SourceAnnotation{})
				}
				src.Annotations[i].Observations = append(src.Annotations[i].Observations, id)
				return nil
			})
		if err != nil {
			return err
		}
		for i, key := range pairs {
			ax, err := blocksOf(tx, key.ax)
			if err != nil {
				return err
			}
			src.Annotations[i].Ax = overviewElements(filterBlocks(ax, vis))
			if key.text.Valid {
				text, err := blocksOf(tx, key.text.Int64)
				if err != nil {
					return err
				}
				src.Annotations[i].Text = overviewElements(filterBlocks(text, vis))
			}
		}
		return nil
	}))
	return src
}

// normalizedTimeline 把空的切片与映射统一成 nil：两种写法一个预先分配、一个不分配，这不属于内容。
func normalizedTimeline(timeline *overview.Timeline) overview.Timeline {
	out := *timeline
	if len(out.Steps) == 0 {
		out.Steps = nil
	}
	if len(out.Contexts) == 0 {
		out.Contexts = nil
	}
	if len(out.SkipReasons) == 0 {
		out.SkipReasons = nil
	}
	if len(out.Blocks) == 0 {
		out.Blocks = nil
	}
	if len(out.Contents) == 0 {
		out.Contents = nil
	}
	if len(out.Background) == 0 {
		out.Background = nil
	}
	if len(out.Drafts) == 0 {
		out.Drafts = nil
	}
	if len(out.Labels) == 0 {
		out.Labels = nil
	}
	return out
}

func TestOverview_FetchMatchesAssemble(t *testing.T) {
	compared, steps, annotated := 0, 0, 0
	for _, name := range overviewGoldenDatabases {
		s := openStoreAt(t, fixtureDir(t, filepath.Join("overview", name)))
		var first, last float64
		noError(t, s.readDB.QueryRow("SELECT MIN(wall_time), MAX(wall_time) FROM capture").Scan(&first, &last))
		ranges := [][2]float64{{first - 60, last + 60}, {first + 600, first + 1800}, {first, last}, {last, first}}
		principals := []domain.Principal{
			owner, local, domain.CloudEngine("claude-code"), domain.External("mcp:reader"), domain.External("mcp:trusted"),
		}
		budgets := []overview.Budget{overview.Tokens(1500), overview.Characters(6000)}
		parameters := []overview.Parameters{overview.DefaultParameters(), overview.DefaultParameters(), overview.DefaultParameters()}
		// 关掉后台窗口、线索与标签时相应的部分不算：两条路径也要一致。
		parameters[1].BackgroundShare, parameters[1].CueBonus = 0, 0
		parameters[2].LabelExtraScalars = 0
		for _, principal := range principals {
			for _, r := range ranges {
				src := overviewSourceForTest(t, s, principal, r[0], r[1])
				for _, budget := range budgets {
					for _, p := range parameters {
						var fetched *overview.Timeline
						var d overviewDiagnostics
						noError(t, s.read(ctxBg, func(tx *sql.Tx) error {
							vis, err := visibilityFor(tx, principal, domain.ScopeObservation)
							if err != nil {
								return err
							}
							fetched, err = s.overviewTimeline(tx, r[0], r[1], "", vis, budget, p, &d)
							return err
						}))
						assembled := overview.Assemble(src, budget, p)
						if got, want := normalizedTimeline(fetched), normalizedTimeline(assembled); !reflect.DeepEqual(got, want) {
							t.Fatalf("%s as %s [%v, %v) %v: the fetched timeline differs from Assemble(Source)\nfetched:   %d steps, %d contexts, %d blocks, %d contents, %d background, %d drafts, %d labels\nassembled: %d steps, %d contexts, %d blocks, %d contents, %d background, %d drafts, %d labels",
								name, principal.Identifier(), r[0], r[1], budget,
								len(got.Steps), len(got.Contexts), len(got.Blocks), len(got.Contents), len(got.Background), len(got.Drafts), len(got.Labels),
								len(want.Steps), len(want.Contexts), len(want.Blocks), len(want.Contents), len(want.Background), len(want.Drafts), len(want.Labels))
						}
						compared++
						steps += len(fetched.Steps)
						annotated += len(fetched.Drafts) + len(fetched.Labels)
						equal(t, "visible captures", d.VisibleCaptures, len(fetched.Steps))
					}
				}
			}
		}
	}
	t.Logf("%d timelines identical (%d steps, %d annotated observations)", compared, steps, annotated)
	if steps == 0 || annotated == 0 {
		t.Fatal("the fixtures no longer exercise steps and annotations")
	}
}

// 四条主查询加上访问判定、标注与取回文字：数量不随数据量增长（标注按不同的内容对各读一次）。
func TestOverview_QueryCountDoesNotGrowWithCaptures(t *testing.T) {
	s := openStore(t)
	grantOverview(t, s)
	queries := func(to float64, principal domain.Principal) int {
		_, d, err := s.perceptionOverview(ctxBg, principal, toUnix(at(0)), toUnix(at(to)), overview.Tokens(4000), overview.DefaultParameters())
		noError(t, err)
		return d.Queries
	}
	equal(t, "nothing to read", queries(600, owner), 1)
	hold(t, s, 0, 20, page("第一份文档"), -1)
	few := queries(600, owner)
	hold(t, s, 200, 200, page("第二份文档"), -1, shotApp("Numbers", "表格"))
	equal(t, "owner", queries(3000, owner), few)
	// 用户本人之外的主体多一次授权查询。
	equal(t, "downstream", queries(3000, cloud), few+1)
	equal(t, "owner query count", few, 5)
}

// 读事务中途失败：返回错误、不返回半份概览，数据库不变，读连接归还（之后的读取照常）。
func TestOverview_AFailureInsideTheReadLeavesNothingBehind(t *testing.T) {
	s := openStoreAt(t, fixtureDir(t, filepath.Join("overview", "window")))
	var first, last float64
	noError(t, s.readDB.QueryRow("SELECT MIN(wall_time), MAX(wall_time) FROM capture").Scan(&first, &last))
	run := func() (overview.Overview, error) {
		result, _, err := s.perceptionOverview(ctxBg, local, first, last+1, overview.Tokens(4000), overview.DefaultParameters())
		return result, err
	}
	baseline, err := run()
	noError(t, err)
	equal(t, "baseline has excerpts", baseline.Statistics.ExcerptCount > 0, true)
	before := fingerprint(t, s)
	points := []string{
		"overview.after-captures", "overview.after-blocks", "overview.after-annotation-rows", "overview.after-timeline", "overview.texts",
	}
	for _, point := range points {
		// 每个注入点失败的次数多于读连接池的大小：连接没有归还的话，后面的读取会等不到连接。
		for attempt := 0; attempt < 5; attempt++ {
			reached := false
			s.failpoint = func(name string) error {
				if name == point {
					reached = true
					return errInjected
				}
				return nil
			}
			result, err := run()
			s.failpoint = nil
			equal(t, point+" reached", reached, true)
			expectError(t, err, errInjected)
			if !reflect.DeepEqual(result, overview.Overview{}) {
				t.Fatalf("%s: a partial overview was returned", point)
			}
		}
		again, err := run()
		noError(t, err)
		if !reflect.DeepEqual(again, baseline) {
			t.Fatalf("after a failure at %s the overview differs", point)
		}
	}
	equal(t, "database unchanged", fingerprint(t, s), before)
}

// 上下文取消：已经取消的不开始；计算中途取消的不返回概览。
func TestOverview_ACancelledContextReturnsNothing(t *testing.T) {
	s := openStoreAt(t, fixtureDir(t, filepath.Join("overview", "window")))
	var first, last float64
	noError(t, s.readDB.QueryRow("SELECT MIN(wall_time), MAX(wall_time) FROM capture").Scan(&first, &last))
	cancelled, cancel := context.WithCancel(ctxBg)
	cancel()
	_, err := s.PerceptionOverview(cancelled, owner, fromUnix(first), fromUnix(last+1), overview.Tokens(4000))
	expectError(t, err, context.Canceled)

	for _, point := range []string{"overview.after-captures", "overview.after-blocks", "overview.after-timeline", "overview.texts"} {
		ctx, cancel := context.WithCancel(ctxBg)
		s.failpoint = func(name string) error {
			if name == point {
				cancel()
			}
			return nil
		}
		result, _, err := s.perceptionOverview(ctx, owner, first, last+1, overview.Tokens(4000), overview.DefaultParameters())
		s.failpoint = nil
		cancel()
		if !errors.Is(err, context.Canceled) {
			t.Fatalf("cancelled at %s: error = %v", point, err)
		}
		if !reflect.DeepEqual(result, overview.Overview{}) {
			t.Fatalf("cancelled at %s: a partial overview was returned", point)
		}
	}
	_, err = s.PerceptionOverview(ctxBg, owner, fromUnix(first), fromUnix(last+1), overview.Tokens(4000))
	noError(t, err)
}

// 时间线、短标识与最后取回的摘录文字来自同一个快照：计算中途别的连接写入新的采集、改掉块的文字，这一次的结果不受影响。
func TestOverview_TheWholeComputationReadsOneSnapshot(t *testing.T) {
	for _, point := range []string{"overview.after-captures", "overview.after-blocks", "overview.after-timeline", "overview.texts"} {
		s := openStore(t)
		hold(t, s, 0, 20, page("快照之前的文档"), -1)
		run := func() overview.Overview { return overviewTo(t, s, 600, owner) }
		baseline := run()
		expectContains(t, everythingIn(baseline), "快照之前的文档")

		wrote := false
		s.failpoint = func(name string) error {
			if name != point || wrote {
				return nil
			}
			wrote = true
			// 别的连接上的两个已提交的写事务：一次新的采集，以及把已有的文字改掉。
			if _, err := s.Write(ctxBg, shot(205, page("快照之后才写入的文档"), shotApp("Notes", "新窗口"))); err != nil {
				return err
			}
			_, err := s.writeDB.Exec("UPDATE block SET text = '被改掉的文字 ' || id")
			return err
		}
		during := run()
		s.failpoint = nil
		equal(t, "written during "+point, wrote, true)
		if !reflect.DeepEqual(during, baseline) {
			t.Fatalf("a write during the read (at %s) changed its result:\n%s", point, during.Render(nil))
		}
		// 之后的读取看到新的状态。
		after := run()
		expectContains(t, everythingIn(after), "被改掉的文字", "Notes")
		expectAbsent(t, everythingIn(after), "快照之前的文档")
		equal(t, "captures after", after.Statistics.CaptureCount, 21)
	}
}

// 并发：概览与写入同时进行（开竞态检测运行）；每一次读到的都是某个一致的快照。
func TestOverview_ConcurrentReadsAndWrites(t *testing.T) {
	s := openStore(t)
	grantOverview(t, s)
	hold(t, s, 0, 20, page("并发之前的文档"), -1)
	var wg sync.WaitGroup
	errs := make(chan error, 64)
	wg.Add(1)
	go func() {
		defer wg.Done()
		for i := 0; i < 60; i++ {
			if _, err := s.Write(ctxBg, shot(200+float64(i)*10, page(fmt.Sprintf("并发写入的文档 %d", i/10)), shotApp("Numbers", "表格"))); err != nil {
				errs <- err
				return
			}
		}
	}()
	for r := 0; r < 6; r++ {
		wg.Add(1)
		go func(r int) {
			defer wg.Done()
			principal := []domain.Principal{owner, local, cloud}[r%3]
			previous := 0
			for i := 0; i < 25; i++ {
				result, err := s.PerceptionOverview(ctxBg, principal, at(0), at(1000), overview.Tokens(2000))
				if err != nil {
					errs <- err
					return
				}
				// 采集只增不减；段里的采集数加起来等于统计里的总数（同一个快照）。
				total := 0
				for _, segment := range result.Segments {
					total += segment.CaptureCount
				}
				if total != result.Statistics.CaptureCount || result.Statistics.CaptureCount < previous || result.Statistics.CaptureCount < 20 {
					errs <- fmt.Errorf("inconsistent overview: %d in segments, %d in statistics, %d before", total, result.Statistics.CaptureCount, previous)
					return
				}
				previous = result.Statistics.CaptureCount
				if budget := overview.Tokens(2000); budget.Cost(result.Render(nil)) > budget.Limit {
					errs <- fmt.Errorf("over budget")
					return
				}
			}
		}(r)
	}
	wg.Wait()
	close(errs)
	for err := range errs {
		t.Fatal(err)
	}
	// 写完之后：同样的数据与参数得到同样的结果。
	a := overviewTo(t, s, 1000, cloud)
	b := overviewTo(t, s, 1000, cloud)
	if !reflect.DeepEqual(a, b) {
		t.Fatal("the same data gave two different overviews")
	}
	equal(t, "captures", a.Statistics.CaptureCount, 80)
}

// 日志里只有数量与耗时：没有文字、标题、应用名、跳过原因，也没有感知数据的标识。
func TestOverview_LogsCarryNoContent(t *testing.T) {
	var log bytes.Buffer
	options := testOptions()
	options.Logger = slog.New(slog.NewTextHandler(&log, &slog.HandlerOptions{Level: slog.LevelDebug}))
	s, err := Open(ctxBg, t.TempDir(), options)
	noError(t, err)
	t.Cleanup(func() { _ = s.Close() })
	text := "公开的发布说明 release notes\n我的项目笔记 project plan\n工资条明细 salary slip"
	for i := 0; i < 12; i++ {
		mustWrite(t, s, shot(float64(i)*10, text, shotLevels(l0, l1, l2), shotApp("Safari", "混合页面")))
	}
	for i := 0; i < 12; i++ {
		mustWrite(t, s, shot(120+float64(i)*10, "", shotSkip("excludedApp")))
	}
	grantOverview(t, s)
	log.Reset()
	for _, principal := range []domain.Principal{owner, local, cloud} {
		result := overviewTo(t, s, 600, principal)
		equal(t, "has excerpts", result.Statistics.ExcerptCount > 0, true)
	}
	_, err = s.PerceptionOverview(ctxBg, domain.External("nobody"), at(0), at(600), overview.Tokens(4000))
	expectError(t, err, domain.ErrAccessDenied)
	s.failpoint = failAt("overview.texts")
	_, err = s.PerceptionOverview(ctxBg, owner, at(0), at(600), overview.Tokens(4000))
	s.failpoint = nil
	expectError(t, err, errInjected)

	logged := log.String()
	equal(t, "one line per overview", strings.Count(logged, "msg=overview"), 3)
	expectContains(t, logged, "captures=24", "visible=", "segments=", "excerpts=", "queries=", "loadMs=", "buildMs=")
	expectAbsent(t, logged, "release", "project", "salary", "发布说明", "笔记", "工资条", "Safari", "com.example", "混合页面",
		"excludedApp", "o-0", "o-10", "c-0")
	// 访问被拒的错误文字只有主体与范围。
	equal(t, "denied error", strings.Contains(err.Error(), "Safari"), false)
}
