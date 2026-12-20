package store

import (
	"bufio"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 与 Swift 产物的差分：testdata/grdb-people 是 Swift（amai-agent synth --scenario people）写下的 15 条记忆；
// testdata/swift-memory-golden.txt 是当时的 Swift 工具（amai-mcp 的数据库读取路径）在它的副本上的输出
// （生成脚本 swift-memory-golden.sh 已随 Swift 后端移除，最后能重新生成的提交是 171ff95；现在是冻结的参照）。Go 接管同一份数据库后，读出的内容、memory_fts 的检索结果与顺序要与之逐条相同。

type goldenSection struct {
	tool, argument string
	lines          []string
}

func readMemoryGolden(t *testing.T) []goldenSection {
	t.Helper()
	file, err := os.Open(filepath.Join("testdata", "swift-memory-golden.txt"))
	noError(t, err)
	defer file.Close()
	var sections []goldenSection
	scanner := bufio.NewScanner(file)
	for scanner.Scan() {
		line := scanner.Text()
		if rest, ok := strings.CutPrefix(line, "### "); ok {
			tool, argument, _ := strings.Cut(rest, " ")
			sections = append(sections, goldenSection{tool: tool, argument: argument})
			continue
		}
		if len(sections) == 0 {
			t.Fatalf("golden line before any header: %q", line)
		}
		last := &sections[len(sections)-1]
		last.lines = append(last.lines, line)
	}
	noError(t, scanner.Err())
	return sections
}

// 检索（关键词取并集，BM25 排序）与按分区读取：条目、顺序、分区、小节与文字都与 Swift 的输出相同。
func TestSwiftGolden_MemorySearchAndCategoryReadsMatchTheSwiftTool(t *testing.T) {
	s := openStoreAt(t, fixtureDir(t, "grdb-people"))
	// 与生成脚本相同的主体与授权：external:mcp:golden，各分区上限 L1。
	reader := domain.External("mcp:golden")
	for _, category := range MemoryCategories() {
		grant(t, s, reader, domain.ScopeMemory(category), domain.Personal, GrantOptions{})
	}
	sections := readMemoryGolden(t)
	searches, reads := 0, 0
	for _, section := range sections {
		var got []string
		switch section.tool {
		case "search_memory":
			searches++
			records := searchMemories(t, s, reader, func(q *MemoryQuery) {
				q.Keywords, q.Match, q.Limit = section.argument, MatchAny, 50
			})
			for _, r := range records {
				got = append(got, strings.Join([]string{r.ID, r.Category, str(r.Section), r.Text}, "\t"))
			}
		case "get_memory":
			reads++
			records := searchMemories(t, s, reader, func(q *MemoryQuery) {
				q.Categories, q.Limit = []string{section.argument}, 1000
			})
			for _, r := range records {
				got = append(got, strings.Join([]string{r.ID, str(r.Section), r.Text}, "\t"))
			}
		default:
			t.Fatalf("unknown golden tool %q", section.tool)
		}
		equalSlices(t, section.tool+" "+section.argument, got, section.lines)
	}
	if searches < 10 || reads < 5 {
		t.Fatalf("golden file is incomplete: %d searches, %d category reads", searches, reads)
	}
}

// Swift 写下的每一行记忆，Go 读出的每个字段都与库里的原值相同（文字逐字节、小节、来源、等级与由来、顺序、时间）。
func TestSwiftGolden_EveryFieldOfASwiftWrittenMemoryIsReadBack(t *testing.T) {
	s := openStoreAt(t, fixtureDir(t, "grdb-people"))
	rows, err := s.readDB.Query(
		`SELECT id, category, section, text, attributes, source_days, position, status, origin, privacy_level, privacy_basis,
		        created_at, updated_at FROM memory ORDER BY seq`)
	noError(t, err)
	type raw struct {
		id, category, section, text, attributes, sourceDays, status, origin, basis string
		position, level                                                            int
		createdAt, updatedAt                                                       float64
	}
	var all []raw
	for rows.Next() {
		var r raw
		noError(t, rows.Scan(&r.id, &r.category, &r.section, &r.text, &r.attributes, &r.sourceDays, &r.position, &r.status,
			&r.origin, &r.level, &r.basis, &r.createdAt, &r.updatedAt))
		all = append(all, r)
	}
	noError(t, rows.Close())
	equal(t, "memories written by Swift", len(all), 15)
	for _, r := range all {
		m := requireMemory(t, s, owner, r.id)
		equal(t, r.id+" category", m.Category, r.category)
		equal(t, r.id+" section", str(m.Section), r.section)
		equal(t, r.id+" text", m.Text, r.text)
		equal(t, r.id+" position", m.Position, r.position)
		equal(t, r.id+" status", string(m.Status), r.status)
		equal(t, r.id+" origin", m.Origin, r.origin)
		equal(t, r.id+" level", levelInt(m.PrivacyLevel), r.level)
		equal(t, r.id+" basis", string(*m.PrivacyBasis), r.basis)
		equal(t, r.id+" created", toUnix(m.CreatedAt), r.createdAt)
		equal(t, r.id+" updated", toUnix(m.UpdatedAt), r.updatedAt)
		// Swift 写的 JSON（空的属性与来源日期）按同样的值解出，Go 重新编码的文本也与 Swift 的相同。
		attributes, err := encodeStringMap(m.Attributes)
		noError(t, err)
		equal(t, r.id+" attributes", attributes, r.attributes)
		days, err := encodeStrings(m.SourceDays)
		noError(t, err)
		equal(t, r.id+" source days", days, r.sourceDays)
		// 导入的记忆不受用户修改保护。
		equal(t, r.id+" protected", m.IsUserProtected(), false)
	}
	// 统计与 Swift 写下的行一致。
	st, err := s.DerivedStatistics(ctxBg)
	noError(t, err)
	equal(t, "memories", st.Memories, 15)
	equal(t, "social", st.ActiveMemoriesByCategory["social"], 10)
	equal(t, "unclassified", st.UnclassifiedMemories, 0)
}

// 在 Swift 写下的库上继续写：与已有的记忆逐字节相同的文字不重复创建；改写留下历史版本；新建的标识不与已有的相撞。
func TestSwiftGolden_WritesContinueOnASwiftWrittenDatabase(t *testing.T) {
	s := openStoreAt(t, fixtureDir(t, "grdb-people"))
	existing := searchMemories(t, s, owner, func(q *MemoryQuery) { q.Keywords = "马拉松" })
	equal(t, "found", len(existing), 1)
	again, err := s.CreateMemory(ctxBg, memoryWrite(existing[0].Text, memCategory(existing[0].Category)), nil, agent, at(0))
	noError(t, err)
	equal(t, "same id", again.ID, existing[0].ID)
	equal(t, "already existed", again.AlreadyExisted, true)
	// 属性没有变（Swift 写的是 {}）：不算内容修改，不留历史版本。
	changed, err := s.UpdateMemory(ctxBg, existing[0].ID, MemoryChange{Attributes: map[string]string{}}, nil, agent, at(1))
	noError(t, err)
	equal(t, "unchanged", changed, false)
	changed, err = s.UpdateMemory(ctxBg, existing[0].ID, MemoryChange{Text: Str("计划和周远一起报名明年四月的半程马拉松")}, nil, agent, at(2))
	noError(t, err)
	equal(t, "changed", changed, true)
	revisions, err := s.MemoryRevisions(ctxBg, owner, existing[0].ID)
	noError(t, err)
	equal(t, "revisions", len(revisions), 1)
	equal(t, "revision text", revisions[0].Text, existing[0].Text)
	equal(t, "search follows the rewrite", len(searchMemories(t, s, owner, func(q *MemoryQuery) { q.Keywords = "四月" })), 1)
	problems, err := s.IntegrityProblems(ctxBg)
	noError(t, err)
	equal(t, "integrity problems", len(problems), 0)
}
