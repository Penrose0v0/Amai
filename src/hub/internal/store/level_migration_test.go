package store

import (
	"bufio"
	"database/sql"
	"errors"
	"fmt"
	"math/rand"
	"os"
	osexec "os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"testing"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 第六条迁移（ADR-0024）：清除截断过的定级、建立同一信息的对应关系、让依据失效定级的派生数据等待重新分类。
// 数据库先由现在的代码写成，再退回到第五条迁移之后的样子（与旧版写下的库相同：没有新的列与表），重新打开即执行迁移。

const legacyModel = "auto:llm:claude-haiku:p6"

// legacyDatabase 建一个旧版的数据库：populate 写入数据，levels 之后用 SQL 直接改成旧版会留下的等级。返回目录。
func legacyDatabase(t *testing.T, populate func(s *Store), levels func(db *sql.DB)) string {
	t.Helper()
	dir := t.TempDir()
	s, err := Open(ctxBg, dir, testOptions())
	noError(t, err)
	populate(s)
	noError(t, s.Close())
	db, err := sql.Open("sqlite", filepath.Join(dir, DatabaseFileName))
	noError(t, err)
	db.SetMaxOpenConns(1)
	for _, statement := range []string{
		"DROP INDEX block_text_key", "DROP INDEX block_same_group", "DROP TABLE block_part", "DROP TABLE level_history",
		"ALTER TABLE block DROP COLUMN own_level", "ALTER TABLE block DROP COLUMN own_basis",
		"ALTER TABLE block DROP COLUMN text_key", "ALTER TABLE block DROP COLUMN same_group",
		"ALTER TABLE link DROP COLUMN located", "ALTER TABLE person DROP COLUMN privacy_stale",
		"ALTER TABLE block DROP COLUMN own_topics", "ALTER TABLE block DROP COLUMN topics",
		"ALTER TABLE context DROP COLUMN app_topics", "ALTER TABLE context DROP COLUMN title_topics", "ALTER TABLE note DROP COLUMN topics",
		"ALTER TABLE activity DROP COLUMN topics", "ALTER TABLE activity DROP COLUMN topic_parts", "ALTER TABLE activity DROP COLUMN evidence_topics",
		"ALTER TABLE tombstone DROP COLUMN device_id", "ALTER TABLE mcp_token DROP COLUMN device_id",
		"DROP TABLE device_grant",
		"DELETE FROM host_migration WHERE version >= 6",
	} {
		_, err := db.Exec(statement)
		noError(t, err)
	}
	levels(db)
	noError(t, db.Close())
	return dir
}

func mustExec(t *testing.T, db *sql.DB, query string, args ...any) {
	t.Helper()
	result, err := db.Exec(query, args...)
	noError(t, err)
	if n, _ := result.RowsAffected(); n == 0 && strings.HasPrefix(query, "UPDATE") {
		t.Fatalf("%q changed nothing", query)
	}
}

func setLevel(t *testing.T, db *sql.DB, kind, text string, level any, basis string) {
	t.Helper()
	mustExec(t, db, "UPDATE block SET privacy_level = ?, privacy_basis = ? WHERE kind = ? AND text = ?", level, basis, kind, text)
}

func derivedRow(t *testing.T, s *Store, kind, id string) (level, floor int, stale bool) {
	t.Helper()
	noError(t, s.readDB.QueryRow("SELECT COALESCE(privacy_level, -1), COALESCE(privacy_floor, -1), privacy_floor_unclassified FROM "+kind+" WHERE id = ?", id).
		Scan(&level, &floor, &stale))
	return level, floor, stale
}

var longText = "会议纪要：" + strings.Repeat("今天讨论了下一阶段的安排与分工。", 25) + "王芳的银行卡余额是 12,345 元"

func TestLevelMigration_ClearsTruncatedRatingsAndKeepsUserAndL4(t *testing.T) {
	variants := map[string]struct {
		level any
		basis string
		want  int
	}{
		"模型": {1, legacyModel, -1}, "用户": {1, "user", 1}, "本地检测": {4, "auto:rules-9", 4}, "沿用用户": {1, "auto:llm:reuse-user", 1}, "未分类": {nil, "", -1},
	}
	dir := legacyDatabase(t, func(s *Store) {
		i := 0.0
		for name := range variants {
			mustWrite(t, s, capture(i*10, withText(name+longText+"\n"+name+menuLine), withTitle(name)))
			i++
		}
	}, func(db *sql.DB) {
		for name, v := range variants {
			if v.level != nil {
				setLevel(t, db, "ocr_line", name+longText, v.level, v.basis)
				// 短的文字从未被截断：模型的定级照旧有效。
				setLevel(t, db, "ocr_line", name+menuLine, 1, legacyModel)
			}
		}
	})
	s := openStoreAt(t, dir)
	want := map[string]int{}
	for name, v := range variants {
		want["ocr_line:"+name+longText] = v.want
		want["ocr_line:"+name+menuLine] = 1
		if v.level == nil {
			want["ocr_line:"+name+menuLine] = -1
		}
	}
	expectLevels(t, s, want)
	// 清除的那一条重新进入分类队列。
	pending, err := s.PendingPrivacyContexts(ctxBg, at(0), 10)
	noError(t, err)
	if len(pending) == 0 {
		t.Fatal("nothing is waiting for classification")
	}
}

func TestLevelMigration_UnifiesExistingRepresentations(t *testing.T) {
	lines := []placed{{salaryLine, 0.1, 0.03}, {menuLine, 0.2, 0.03}}
	dir := legacyDatabase(t, func(s *Store) {
		mustWrite(t, s, dualCapture(0, lines, lines))
		mustWrite(t, s, capture(10, withText("上一行内容占位\n"+salaryLine), withTitle("甲")))
		mustWrite(t, s, capture(20, withText(salaryLine), withTitle("甲")))
	}, func(db *sql.DB) {
		setLevel(t, db, "ocr_line", salaryLine, 1, legacyModel)
		setLevel(t, db, "ax_node", salaryLine, 3, legacyModel)
		setLevel(t, db, "ax_node", menuLine, 0, legacyModel)
		mustExec(t, db, "UPDATE block SET privacy_level = NULL, privacy_basis = NULL WHERE text = ? AND context_id = (SELECT context_id FROM observation WHERE id = 'o-c-10.0') AND y = (SELECT MIN(y) FROM block WHERE text = ? AND kind = 'ocr_line')", salaryLine, salaryLine)
	})
	s := openStoreAt(t, dir)
	pair := requireObservation(t, s, owner, "o-c-0.0")
	equalSlices(t, "ocr", levelsOf(pair.Blocks), []int{3, -1}) // 原来未分类的那一行不随同一句话得到 L0
	equalSlices(t, "ax", levelsOf(pair.AXBlocks), []int{3, 0})
	equalSlices(t, "scrolled", levelsOf(requireObservation(t, s, owner, "o-c-10.0").Blocks), []int{-1, 1})
	equalSlices(t, "scrolled back", levelsOf(requireObservation(t, s, owner, "o-c-20.0").Blocks), []int{-1}) // 同上
}

// 升级之前未分类的内容（用户 2026-12-24 的决定）：不随历史里相同的文字得到等级，只在自己被重新定级时开放；
// 定级时仍然取同一信息里最高的。L4 照常传给它。
func TestLevelMigration_UnratedHistoryIsOnlyOpenedByItsOwnRating(t *testing.T) {
	const old, secret = "o-c-20.0", "o-c-30.0"
	dir := legacyDatabase(t, func(s *Store) {
		mustWrite(t, s, dualCapture(0, []placed{{salaryLine, 0.1, 0.03}}, nil))
		mustWrite(t, s, dualCapture(10, []placed{{menuLine, 0.1, 0.03}}, nil))
		// 同样两句话换了位置，各有两种表示，都没有等级。
		mustWrite(t, s, dualCapture(20, []placed{{salaryLine, 0.3, 0.03}, {menuLine, 0.5, 0.03}}, []placed{{salaryLine, 0.3, 0.03}, {menuLine, 0.5, 0.03}}))
		mustWrite(t, s, dualCapture(30, []placed{{"会议室 301 的预订已经确认", 0.1, 0.03}}, nil))
		mustWrite(t, s, dualCapture(40, []placed{{"会议室 301 的预订已经确认", 0.4, 0.03}}, nil))
	}, func(db *sql.DB) {
		mustExec(t, db, "UPDATE block SET privacy_level = 2, privacy_basis = ? WHERE id = (SELECT MIN(id) FROM block WHERE text = ?)", legacyModel, salaryLine)
		mustExec(t, db, "UPDATE block SET privacy_level = 0, privacy_basis = ? WHERE id = (SELECT MIN(id) FROM block WHERE text = ?)", legacyModel, menuLine)
		mustExec(t, db, "UPDATE block SET privacy_level = 4, privacy_basis = 'auto:rules-9' WHERE id = (SELECT MAX(id) FROM block WHERE text LIKE '会议室%')")
	})
	s := openStoreAt(t, dir)
	levels := func(id string) []int {
		o := requireObservation(t, s, owner, id)
		return append(levelsOf(o.Blocks), levelsOf(o.AXBlocks)...)
	}
	equalSlices(t, "after the upgrade", levels(old), []int{-1, -1, -1, -1})
	equalSlices(t, "L4 still reaches the same sentence", levels(secret), []int{4})

	// 升级之后写入的同一句话照常得到等级；旧的不因此改变。
	mustWrite(t, s, dualCapture(50, []placed{{salaryLine, 0.7, 0.03}, {menuLine, 0.8, 0.03}}, nil))
	equalSlices(t, "new content", levels("o-c-50.0"), []int{2, 0})
	equalSlices(t, "after new content", levels(old), []int{-1, -1, -1, -1})
	contexts, err := s.UnclassifiedContextIDsForObservations(ctxBg, []string{old})
	noError(t, err)
	_, err = s.ReusePrivacyClassifications(ctxBg, contexts)
	noError(t, err)
	equalSlices(t, "after reuse", levels(old), []int{-1, -1, -1, -1})
	// 历史里的另一份重新定级，也不带动没有读到的这几份。
	setBlock(t, s, blockID(t, s, "ocr_line", menuLine), l1, testModel)
	equalSlices(t, "after another copy was rated", levels(old), []int{-1, -1, -1, -1})

	// 读到时：同一信息只评一次，结果写给范围里的每一份；工资那一行仍是同一信息里最高的 L2。
	window, err := s.PrivacyClassificationWindow(ctxBg, local, contexts[0], 100, 0, RestrictToObservations([]string{old}))
	noError(t, err)
	equal(t, "items", len(window.Blocks), 2)
	for _, b := range window.Blocks {
		equal(t, "covers", len(b.Covers), 1)
		_, err := s.SetBlockPrivacy(ctxBg, append([]int64{b.ID}, b.Covers...), l0, testModel, noOpts)
		noError(t, err)
	}
	equalSlices(t, "rated on demand", levels(old), []int{2, 1, 2, 1})
}

// 整段与它的各行都是升级之前留下的：只评整段，各行一起得到结果。
func TestLevelMigration_UnratedLinesAreCoveredByTheirParagraph(t *testing.T) {
	para, lines := paragraph(0)
	dir := legacyDatabase(t, func(s *Store) {
		mustWrite(t, s, dualCapture(0, lines, []placed{{para, 0.10, 0.09}}))
	}, func(*sql.DB) {})
	s := openStoreAt(t, dir)
	contexts, err := s.UnclassifiedContextIDsForObservations(ctxBg, []string{"o-c-0.0"})
	noError(t, err)
	window, err := s.PrivacyClassificationWindow(ctxBg, local, contexts[0], 100, 0, PrivacyBlockRestriction{})
	noError(t, err)
	equal(t, "items", len(window.Blocks), 1)
	equal(t, "text", window.Blocks[0].Text, para)
	equal(t, "covers", len(window.Blocks[0].Covers), len(lines))
}

func TestLevelMigration_ReportsProgressAndNeedsDiskSpace(t *testing.T) {
	populate := func(s *Store) {
		for i := range 5 {
			mustWrite(t, s, dualCapture(float64(i*10), []placed{{salaryLine, 0.1, 0.03}}, []placed{{salaryLine, 0.1, 0.03}}, withTitle(fmt.Sprint("窗口", i))))
		}
	}
	dir := legacyDatabase(t, populate, func(db *sql.DB) { setLevel(t, db, "ax_node", salaryLine, 2, legacyModel) })
	original := freeDiskSpace
	t.Cleanup(func() { freeDiskSpace = original })
	freeDiskSpace = func(string) (int64, error) { return 1 << 20, nil }
	var reported []int
	opts := testOptions()
	opts.MigrationProgress = func(p MigrationProgress) { reported = append(reported, p.Percent) }
	_, err := Open(ctxBg, dir, opts)
	var failure *domain.Error
	if !errors.As(err, &failure) || !IsDiskSpaceError(failure) || IsMigrationError(failure) {
		t.Fatalf("not a disk space error: %v", err)
	}
	equal(t, "reported before the check", len(reported), 0)

	freeDiskSpace = original
	s, err := Open(ctxBg, dir, opts)
	noError(t, err)
	noError(t, s.Close())
	if len(reported) < 8 || !slices.IsSorted(reported) || reported[len(reported)-1] != 99 {
		t.Errorf("progress = %v", reported)
	}
	var cache int
	s = openStoreAt(t, dir)
	noError(t, s.writeDB.QueryRow("PRAGMA cache_size").Scan(&cache))
	equal(t, "cache", cache, -2000)
	// 新建的库与已经升级过的库没有什么要报告。
	reported = nil
	fresh, err := Open(ctxBg, t.TempDir(), opts)
	noError(t, err)
	noError(t, fresh.Close())
	equal(t, "fresh", len(reported), 0)
}

// 升级进行到一半时进程被 kill -9：数据库与升级之前相同，下一次打开从头完成。每个阶段各杀一次。
func TestLevelMigration_SurvivesBeingKilled(t *testing.T) {
	if dir := os.Getenv("AMAI_TEST_KILL_DIR"); dir != "" {
		// 被杀的那个进程（测试程序自己再启动一次）：到指定的进度时告诉父进程，然后停在事务中间。
		at, _ := strconv.Atoi(os.Getenv("AMAI_TEST_KILL_AT"))
		opts := testOptions()
		opts.MigrationProgress = func(p MigrationProgress) {
			if p.Percent >= at {
				fmt.Println("reached")
				select {}
			}
		}
		_, err := Open(ctxBg, dir, opts)
		t.Fatalf("not killed: %v", err)
	}
	dir := legacyDatabase(t, func(s *Store) {
		for i := range 40 {
			mustWrite(t, s, dualCapture(float64(i*10), []placed{{salaryLine, 0.1, 0.03}, {fmt.Sprint(longText, i), 0.3, 0.03}},
				[]placed{{salaryLine, 0.1, 0.03}}, withTitle(fmt.Sprint("窗口", i))))
		}
	}, func(db *sql.DB) {
		setLevel(t, db, "ax_node", salaryLine, 2, legacyModel)
		mustExec(t, db, "UPDATE block SET privacy_level = 1, privacy_basis = ? WHERE privacy_level IS NULL", legacyModel)
	})
	state := func() (version, columns int, levels string) {
		db, err := sql.Open("sqlite", filepath.Join(dir, DatabaseFileName))
		noError(t, err)
		defer db.Close()
		noError(t, db.QueryRow(`SELECT (SELECT MAX(version) FROM host_migration), (SELECT COUNT(*) FROM pragma_table_info('block')),
			(SELECT GROUP_CONCAT(id || ':' || COALESCE(privacy_level, '-')) FROM (SELECT * FROM block ORDER BY id))`).Scan(&version, &columns, &levels))
		return version, columns, levels
	}
	version, columns, levels := state()
	equal(t, "version before", version, 5)
	for _, at := range []string{"3", "40", "75", "95", "99"} {
		cmd := osexec.Command(os.Args[0], "-test.run=^TestLevelMigration_SurvivesBeingKilled$")
		cmd.Env = append(os.Environ(), "AMAI_TEST_KILL_DIR="+dir, "AMAI_TEST_KILL_AT="+at)
		out, err := cmd.StdoutPipe()
		noError(t, err)
		noError(t, cmd.Start())
		line, err := bufio.NewReader(out).ReadString('\n')
		noError(t, cmd.Process.Kill())
		_ = cmd.Wait()
		noError(t, err)
		equal(t, "child", line, "reached\n")
		v, c, l := state()
		if v != version || c != columns || l != levels {
			t.Fatalf("killed at %s%%: version %d with %d columns, levels unchanged: %v", at, v, c, l == levels)
		}
	}
	s := openStoreAt(t, dir)
	problems, err := s.IntegrityProblems(ctxBg)
	noError(t, err)
	equal(t, "problems", len(problems), 0)
	equal(t, "version after", count(t, s, "SELECT MAX(version) FROM host_migration"), len(migrations))
	equal(t, "salary lines", count(t, s, "SELECT COUNT(*) FROM block WHERE text = ? AND privacy_level = 2", salaryLine), 80)
	equal(t, "cleared", count(t, s, "SELECT COUNT(*) FROM block WHERE privacy_level IS NULL"), 40)
}

// 用户给一份表示设的等级更低时，升级不替用户调低另一份；更高时一起升高。
func TestLevelMigration_AUserSettingNeverLowersTheOtherRepresentation(t *testing.T) {
	lines := []placed{{salaryLine, 0.1, 0.03}, {menuLine, 0.2, 0.03}}
	dir := legacyDatabase(t, func(s *Store) { mustWrite(t, s, dualCapture(0, lines, lines)) }, func(db *sql.DB) {
		setLevel(t, db, "ocr_line", salaryLine, 0, "user")
		setLevel(t, db, "ax_node", salaryLine, 3, legacyModel)
		setLevel(t, db, "ocr_line", menuLine, 3, "user")
		setLevel(t, db, "ax_node", menuLine, 0, legacyModel)
	})
	expectLevels(t, openStoreAt(t, dir), map[string]int{
		"ocr_line:" + salaryLine: 0, "ax_node:" + salaryLine: 3, "ocr_line:" + menuLine: 3, "ax_node:" + menuLine: 3,
	})
}

func TestLevelMigration_DerivedDataDoesNotKeepInvalidatedLevels(t *testing.T) {
	var fromLong, fromShort, viaActivity, userSet, prohibited, long, activity string
	var person, unrelated string
	dir := legacyDatabase(t, func(s *Store) {
		mustWrite(t, s, capture(0, withText(longText), withTitle("甲")))
		mustWrite(t, s, capture(10, withText(menuLine), withTitle("乙")))
		mustWrite(t, s, capture(20, withText("身份证号已涂掉"), withTitle("甲")))
		observed := func(id string) []LinkWrite { return []LinkWrite{KeyLink(ObservationTarget(id))} }
		fromLong = addMemory(t, s, memoryWrite("讨论了下一阶段的安排"), observed("o-c-0.0"), agent)
		fromShort = addMemory(t, s, memoryWrite("食堂周三有番茄炒蛋"), observed("o-c-10.0"), agent)
		activity = addActivity(t, s, activityWrite(0), observed("o-c-0.0"), agent)
		viaActivity = addMemory(t, s, memoryWrite("在写会议纪要"), []LinkWrite{KeyLink(ActivityTarget(activity))}, agent)
		userSet = addMemory(t, s, memoryWrite("用户定过级的"), observed("o-c-0.0"), agent)
		prohibited = addMemory(t, s, memoryWrite("引用了 L4"), append(observed("o-c-0.0"), observed("o-c-20.0")...), agent)
		long = addMemory(t, s, memoryWrite(longText), observed("o-c-10.0"), agent)
		for _, p := range []struct {
			into   *string
			name   string
			memory string
		}{{&person, "王芳", fromLong}, {&unrelated, "陈晨", fromShort}} {
			record, err := s.CreatePerson(ctxBg, PersonWrite{DisplayName: p.name, Privacy: inherited(l1)}, nil, []string{p.memory}, agent, at(0))
			noError(t, err)
			*p.into = record.ID
		}
	}, func(db *sql.DB) {
		setLevel(t, db, "ocr_line", longText, 2, legacyModel)
		setLevel(t, db, "ocr_line", menuLine, 0, legacyModel)
		setLevel(t, db, "ocr_line", "身份证号已涂掉", 4, "auto:rules-9")
		mustExec(t, db, "UPDATE memory SET privacy_level = 2 WHERE id IN (?, ?)", fromLong, viaActivity)
		mustExec(t, db, "UPDATE activity SET privacy_level = 2")
		mustExec(t, db, "UPDATE memory SET privacy_level = 0, privacy_basis = 'user', privacy_floor = NULL WHERE id = ?", userSet)
		mustExec(t, db, "UPDATE memory SET privacy_level = 4 WHERE id = ?", prohibited)
	})
	s := openStoreAt(t, dir)
	for _, c := range []struct {
		name, kind, id string
		level, floor   int
		stale          bool
	}{
		{"cites a cleared rating", "memory", fromLong, -1, 2, true},
		{"cites a stale activity", "memory", viaActivity, -1, 2, true},
		{"the activity", "activity", activity, -1, 2, true},
		{"unrelated", "memory", fromShort, 1, 1, false},
		{"set by the user", "memory", userSet, 0, -1, false},
		// 未分类的内容引擎可以处理，L4 的不行：作废的只是 L0–L3。
		{"cites L4", "memory", prohibited, 4, 1, true},
		{"long text of its own", "memory", long, -1, 1, true},
	} {
		level, floor, stale := derivedRow(t, s, c.kind, c.id)
		if level != c.level || floor != c.floor || stale != c.stale {
			t.Errorf("%s: level %d floor %d stale %v, want %d %d %v", c.name, level, floor, stale, c.level, c.floor, c.stale)
		}
	}

	// 下游看不到作废的；即使授权到最高的 L2。
	noError(t, s.SetGrant(ctxBg, downstream, domain.ScopeMemory("work"), domain.Sensitive, GrantOptions{SensitiveConfirmed: true}, at(0)))
	var visible []string
	for _, m := range searchMemories(t, s, downstream, nil) {
		visible = append(visible, m.ID)
	}
	slices.Sort(visible)
	want := []string{fromShort, userSet}
	slices.Sort(want)
	equalSlices(t, "visible downstream", visible, want)

	personLevel := func(id string) int {
		record, err := s.Person(ctxBg, owner, id)
		noError(t, err)
		return levelInt(record.PrivacyLevel)
	}
	equal(t, "person citing a stale memory", personLevel(person), -1)
	equal(t, "unrelated person", personLevel(unrelated), 1)

	// 证据之后到期、只补证据而不声明等级的写入、来源的等级变化，都不会让作废的等级复活。
	_, err := s.AddLinks(ctxBg, MemoryRef(fromLong), []LinkWrite{KeyLink(ObservationTarget("o-c-10.0"))}, agent, at(5))
	noError(t, err)
	equal(t, "after more evidence", first(derivedRow(t, s, "memory", fromLong)), -1)

	// 重新分类：不低于原来的等级；人物档案随它的依据恢复。
	written, err := s.ApplyDerivedClassification(ctxBg, map[DerivedClassificationTarget]domain.PrivacyLevel{
		ClassifyMemory(fromLong): domain.Shareable, ClassifyMemory(viaActivity): domain.Restricted,
	}, testModel)
	noError(t, err)
	equal(t, "rated again", written, 2)
	equal(t, "lower rating keeps the old level", first(derivedRow(t, s, "memory", fromLong)), 2)
	equal(t, "higher rating", first(derivedRow(t, s, "memory", viaActivity)), 3)
	equal(t, "person after its source was rated", personLevel(person), 2)
}

func first(level, _ int, _ bool) int { return level }

// 用户删除来源之后，作废的等级仍然不会复活（下限的并入不清除作废标记）。
func TestLevelMigration_LosingEvidenceDoesNotRestoreAStaleLevel(t *testing.T) {
	var id string
	dir := legacyDatabase(t, func(s *Store) {
		mustWrite(t, s, capture(0, withText(longText+"\n"+menuLine)))
		id = addMemory(t, s, memoryWrite("讨论了安排"), []LinkWrite{KeyLink(ObservationTarget("o-c-0.0"))}, agent)
	}, func(db *sql.DB) {
		setLevel(t, db, "ocr_line", longText, 1, legacyModel)
		setLevel(t, db, "ocr_line", menuLine, 2, legacyModel)
		mustExec(t, db, "UPDATE memory SET privacy_level = 2")
	})
	s := openStoreAt(t, dir)
	equal(t, "stale", first(derivedRow(t, s, "memory", id)), -1)
	setBlock(t, s, blockID(t, s, "ocr_line", menuLine), l3, testModel)
	_, err := s.PurgeObservations(ctxBg, at(100))
	noError(t, err)
	level, floor, stale := derivedRow(t, s, "memory", id)
	if level != -1 || floor != 3 || !stale {
		t.Fatalf("after expiry: level %d floor %d stale %v", level, floor, stale)
	}
}

// 标题与笔记同样清除。
func TestLevelMigration_ClearsTitlesAndNotes(t *testing.T) {
	longTitle := strings.Repeat("很长的窗口标题", 60)
	dir := legacyDatabase(t, func(s *Store) {
		mustWrite(t, s, capture(0, withTitle(longTitle)))
		mustWrite(t, s, capture(10, withTitle("短标题")))
	}, func(db *sql.DB) {
		mustExec(t, db, "UPDATE context SET title_level = 0, title_basis = ?, app_level = 0, app_basis = ?", legacyModel, legacyModel)
		for i, body := range []string{longText, "短笔记"} {
			mustExec(t, db, `INSERT INTO note (id, scope, body, position, origin, privacy_level, privacy_basis, created_at, updated_at)
				VALUES (?, 'work', ?, ?, 'user', 0, ?, 0, 0)`, fmt.Sprintf("n%d", i), []byte(body), i, legacyModel)
		}
	})
	s := openStoreAt(t, dir)
	equal(t, "long title", count(t, s, "SELECT COUNT(*) FROM context WHERE window_title = ? AND title_level IS NULL AND app_level = 0", longTitle), 1)
	equal(t, "short title", count(t, s, "SELECT COUNT(*) FROM context WHERE title_level = 0"), 1)
	equal(t, "long note", count(t, s, "SELECT COUNT(*) FROM note WHERE id = 'n0' AND privacy_level IS NULL"), 1)
	equal(t, "short note", count(t, s, "SELECT COUNT(*) FROM note WHERE id = 'n1' AND privacy_level = 0"), 1)
}

// 迁移一次算出的对应关系，与逐条写入时建立的相同。
func TestLevelMigration_FindsTheSameRelationsAsIngestion(t *testing.T) {
	relations := func(s *Store) []string {
		out, err := queryRows(s.readDB, func(rows *sql.Rows) (string, error) {
			var v string
			return v, rows.Scan(&v)
		}, `SELECT 'part ' || part_id || ' ' || whole_id || ' ' || mutual FROM block_part
			UNION ALL SELECT 'key ' || id || ' ' || COALESCE(text_key, '-') FROM block
			UNION ALL SELECT 'group ' || GROUP_CONCAT(id) FROM (SELECT id, same_group FROM block WHERE same_group IS NOT NULL ORDER BY id) GROUP BY same_group
			ORDER BY 1`)
		noError(t, err)
		return out
	}
	texts := []string{salaryLine, menuLine, "会议室 301 的预订已经确认", "确定", longText}
	para, paraLines := paragraph(0)
	rng := rand.New(rand.NewSource(7))
	var written []string
	dir := legacyDatabase(t, func(s *Store) {
		for i := range 60 {
			var ocr, ax []placed
			for range 4 {
				ocr = append(ocr, placed{texts[rng.Intn(len(texts))], 0.05 * float64(rng.Intn(8)), 0.03})
				ax = append(ax, placed{texts[rng.Intn(len(texts))], 0.05 * float64(rng.Intn(8)), 0.03})
			}
			if i%3 == 0 {
				ocr, ax = append(ocr, paraLines...), append(ax, placed{para, 0.10, 0.09})
			}
			mustWrite(t, s, dualCapture(float64(i*10), ocr, ax, withTitle(fmt.Sprint("窗口", rng.Intn(3)))))
		}
		written = relations(s)
	}, func(*sql.DB) {})
	equalSlices(t, "relations", relations(openStoreAt(t, dir)), written)
	kinds := map[string]int{}
	for _, r := range written {
		kinds[strings.Fields(r)[0]]++
	}
	if kinds["part"] == 0 || kinds["group"] == 0 {
		t.Fatalf("the case covers no relations: %v", kinds)
	}
}

// 随机的旧数据库：任何一条数据的等级只会不变、升高或变成未分类；用户设定的与 L4 不变；
// 再打开一次不改变任何东西；之后全部重算一遍，结果与迁移写下的相同。
func TestLevelMigration_NeverOpensAnythingFurther(t *testing.T) {
	texts := []string{salaryLine, menuLine, "会议室 301 的预订已经确认", "确定", "体检报告显示血压偏高需要复查", longText, longText + "补充说明"}
	para, paraLines := paragraph(0)
	for seed := range int64(12) {
		t.Run(fmt.Sprint(seed), func(t *testing.T) {
			rng := rand.New(rand.NewSource(seed))
			pick := func() []placed {
				var out []placed
				for i, n := 0, 1+rng.Intn(5); i < n; i++ {
					out = append(out, placed{texts[rng.Intn(len(texts))], 0.05 * float64(rng.Intn(8)), 0.03})
				}
				return out
			}
			var memories, activities []string
			dir := legacyDatabase(t, func(s *Store) {
				for i := range 25 {
					ocr, ax := pick(), pick()
					if rng.Intn(3) == 0 {
						ocr, ax = append(ocr, paraLines...), append(ax, placed{para, 0.10, 0.09})
					}
					if rng.Intn(2) == 0 {
						ax = append(ax, ocr...)
					}
					mustWrite(t, s, dualCapture(float64(i*10), ocr, ax, withTitle(fmt.Sprint("窗口", rng.Intn(3)))))
				}
				source := func() LinkWrite {
					return KeyLink(ObservationTarget(fmt.Sprintf("o-c-%d.0", rng.Intn(25)*10)))
				}
				for range 8 {
					activities = append(activities, addActivity(t, s, activityWrite(float64(rng.Intn(100))), []LinkWrite{source(), source()}[:1+rng.Intn(1)], agent))
				}
				for i := range 12 {
					link := source()
					if rng.Intn(3) == 0 {
						link = KeyLink(ActivityTarget(activities[rng.Intn(len(activities))]))
					}
					memories = append(memories, addMemory(t, s, memoryWrite(fmt.Sprint("第几条记忆", i)), []LinkWrite{link}, agent))
				}
			}, func(db *sql.DB) {
				var ids []int64
				rows, err := db.Query("SELECT id FROM block")
				noError(t, err)
				for rows.Next() {
					var id int64
					noError(t, rows.Scan(&id))
					ids = append(ids, id)
				}
				noError(t, errors.Join(rows.Err(), rows.Close()))
				for _, id := range ids {
					switch n := rng.Intn(10); {
					case n < 5:
						mustExec(t, db, "UPDATE block SET privacy_level = ?, privacy_basis = ? WHERE id = ?", rng.Intn(4), legacyModel, id)
					case n < 6:
						mustExec(t, db, "UPDATE block SET privacy_level = ?, privacy_basis = 'user' WHERE id = ?", rng.Intn(5), id)
					case n < 7:
						mustExec(t, db, "UPDATE block SET privacy_level = 4, privacy_basis = 'auto:rules-9' WHERE id = ?", id)
					}
				}
				for _, kind := range []string{"activity", "memory"} {
					// 旧规则：下限与证据里最高的。
					mustExec(t, db, `UPDATE `+kind+` SET privacy_level = MAX(privacy_floor, COALESCE((SELECT MAX(b.privacy_level) FROM link l
						JOIN observation o ON o.id = l.to_id JOIN content_block cb ON cb.content_id IN (o.text_content_id, o.ax_content_id)
						JOIN block b ON b.id = cb.block_id WHERE l.from_kind = ? AND l.from_id = `+kind+`.id AND l.to_kind = 'observation'), 0),
						COALESCE((SELECT MAX(a.privacy_level) FROM link l JOIN activity a ON a.id = l.to_id
						WHERE l.from_kind = ? AND l.from_id = `+kind+`.id AND l.to_kind = 'activity'), 0))`, kind, kind)
				}
			})
			snapshot := func(db *sql.DB) map[string][2]string {
				rows, err := db.Query(`SELECT 'block:' || id, COALESCE(privacy_level, -1), COALESCE(privacy_basis, '') FROM block
					UNION ALL SELECT 'memory:' || id, COALESCE(privacy_level, -1), privacy_basis FROM memory
					UNION ALL SELECT 'activity:' || id, COALESCE(privacy_level, -1), privacy_basis FROM activity`)
				noError(t, err)
				defer rows.Close()
				out := map[string][2]string{}
				for rows.Next() {
					var key string
					var v [2]string
					noError(t, rows.Scan(&key, &v[0], &v[1]))
					out[key] = v
				}
				noError(t, rows.Err())
				return out
			}
			db, err := sql.Open("sqlite", filepath.Join(dir, DatabaseFileName))
			noError(t, err)
			before := snapshot(db)
			noError(t, db.Close())
			s := openStoreAt(t, dir)
			after := snapshot(s.readDB)
			opened := 0
			for key, old := range before {
				now := after[key]
				switch {
				case (old[1] == "user" || old[0] == "4") && now[0] != old[0]:
					t.Errorf("%s: L%s (%s) became %s (%s)", key, old[0], old[1], now[0], now[1])
				case now[0] != "-1" && now[0] < old[0]:
					t.Errorf("%s was lowered from %s (%s) to %s (%s)", key, old[0], old[1], now[0], now[1])
				case strings.HasPrefix(key, "block:") && old[0] == "-1" && now[0] != "-1" && now[0] != "4":
					t.Errorf("%s was unclassified and became L%s", key, now[0])
				case now[0] == "-1" && old[0] != "-1":
					opened++
				}
			}
			if opened == 0 {
				t.Error("nothing was cleared: the case does not cover the migration")
			}
			noError(t, s.write(ctxBg, func(tx *sql.Tx) error {
				ids, err := queryInt64s(tx, "SELECT id FROM block")
				if err != nil {
					return err
				}
				changes, err := refreshBlockLevels(tx, ids)
				if err == nil && len(changes) > 0 {
					t.Errorf("recomputing changes %d blocks", len(changes))
				}
				return err
			}))
			changed, err := s.RecalculateInheritedPrivacy(ctxBg)
			noError(t, err)
			equal(t, "recomputed derived rows", changed, 0)
			noError(t, s.Close())
			again := openStoreAt(t, dir)
			for key, v := range snapshot(again.readDB) {
				if v != after[key] {
					t.Errorf("%s changed when reopened", key)
				}
			}
		})
	}
}

// 中途失败时数据库与升级之前相同；撤回接管时追加的迁移时，新的列与表一并去掉，生效等级留在原处。
func TestLevelMigration_FailureAndReversal(t *testing.T) {
	dir := fixtureDir(t, "grdb-attribution-window")
	original := migrations
	t.Cleanup(func() { migrations = original })
	migrations = append(slices.Clone(original), migration{version: 7, name: "always-fails", apply: schemaOnly(func(*sql.Tx, float64) error { return errInjected })})
	_, err := Open(ctxBg, dir, testOptions())
	expectError(t, err, domain.ErrUnusable)
	extras := func() (columns, blocks, rated int) {
		db, err := sql.Open("sqlite", filepath.Join(dir, DatabaseFileName))
		noError(t, err)
		noError(t, db.QueryRow(`SELECT (SELECT COUNT(*) FROM pragma_table_info('block') WHERE name IN ('own_level', 'own_basis', 'text_key', 'same_group'))
			+ (SELECT COUNT(*) FROM pragma_table_info('link') WHERE name = 'located') + (SELECT COUNT(*) FROM pragma_table_info('person') WHERE name = 'privacy_stale')
			+ (SELECT COUNT(*) FROM sqlite_master WHERE name = 'block_part'), (SELECT COUNT(*) FROM block), (SELECT COALESCE(SUM(privacy_level + 1), 0) FROM block)`).
			Scan(&columns, &blocks, &rated))
		noError(t, db.Close())
		return columns, blocks, rated
	}
	columns, blocks, _ := extras()
	equal(t, "leftover", columns, 0)

	migrations = original
	s, err := Open(ctxBg, dir, testOptions())
	noError(t, err)
	_, err = s.SetBlockPrivacy(ctxBg, blockIDs(requireObservation(t, s, owner, firstObservation(t, s)).Blocks), l2, testModel, noOpts)
	noError(t, err)
	noError(t, s.Close())
	columns, _, rated := extras()
	equal(t, "added", columns, 7)
	_, err = ReverseAdoption(ctxBg, dir)
	noError(t, err)
	columns, kept, ratedAfter := extras()
	equal(t, "after the reversal", columns, 0)
	equal(t, "blocks", kept, blocks)
	equal(t, "levels", ratedAfter, rated)
}

func firstObservation(t *testing.T, s *Store) string {
	t.Helper()
	var id string
	noError(t, s.readDB.QueryRow("SELECT id FROM observation WHERE text_content_id IS NOT NULL LIMIT 1").Scan(&id))
	return id
}
