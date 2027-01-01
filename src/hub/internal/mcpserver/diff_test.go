package mcpserver

import (
	"bufio"
	"compress/gzip"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/control"
	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// 与 Swift 的 amai-mcp 的差分：同一份数据库、同一组工具调用，返回逐字节比较（isError 与文本）。
//
// 生成（testdata/swift-diff.sh；Swift 的进程内 amai-mcp 与这个脚本已移除，最后能重新生成的提交是 171ff95，
// 下面的数据现在是冻结的参照）：
//  1. TestDifferential_WriteFixtures（只在设置了 AMAI_MCP_DIFF_OUT 时运行）用 Go 的存储层建两份合成数据库并写下调用清单：
//     derived：本包测试的合成数据（记忆、活动、笔记、人物、两条感知数据，各种等级）；
//     people：store/testdata 里 Swift（GRDB）建的合成库，经 Go 接管后加上授权。
//  2. 脚本让 Swift 的 amai-mcp（--memory-source database，TZ=Asia/Tokyo，记忆模型为本地 → 不做按需分类）
//     在每份数据库的副本上按客户端执行全部调用，结果写进 testdata/swift-mcp-golden.jsonl；数据库压缩存进 testdata。
//
// 比较（TestDifferential_MatchesSwift）：在同样的数据库上以同样的客户端执行同样的调用，Location 为 Asia/Tokyo、不分类。
//
// 参照不改写。ADR-0024 有意改变的三处（统一的拒绝说明、access 代替 partial、不透明的内容块标识）由 currentNotices
// 换算到参照上，其余内容仍逐字节比较。

type diffCall struct {
	Client string         `json:"client"`
	Name   string         `json:"name"`
	Args   map[string]any `json:"args"`
}

type diffGolden struct {
	Fixture string          `json:"fixture"`
	Client  string          `json:"client"`
	Name    string          `json:"name"`
	Args    json.RawMessage `json:"args"`
	IsError bool            `json:"isError"`
	Text    string          `json:"text"`
}

func TestDifferential_WriteFixtures(t *testing.T) {
	out := os.Getenv("AMAI_MCP_DIFF_OUT")
	if out == "" {
		t.Skip("set AMAI_MCP_DIFF_OUT to write the differential fixtures (the Swift side was removed after 171ff95)")
	}
	writeFixture := func(name string, s *store.Store, calls []diffCall) {
		dir := filepath.Join(out, name)
		noError(t, os.MkdirAll(filepath.Join(dir, "store"), 0o755))
		noError(t, s.Backup(ctxBg, filepath.Join(dir, "store", store.DatabaseFileName)))
		data, err := json.Marshal(calls)
		noError(t, err)
		noError(t, os.WriteFile(filepath.Join(dir, "calls.json"), data, 0o644))
	}
	grant := func(s *store.Store, client string, scope domain.AccessScope, level domain.PrivacyLevel) {
		noError(t, s.SetGrant(ctxBg, domain.External("mcp:"+client), scope, level, store.GrantOptions{SensitiveConfirmed: level > domain.Personal}, base))
	}

	// derived
	s := openTestStore(t)
	seeded := seedDerived(t, s)
	seedObservationAs(t, s, "c2", "obs-2", base.Add(3*time.Hour))
	_, err := s.CreateMemory(ctxBg, store.MemoryWrite{
		Category: "work", Section: store.Str("Projects"), Text: "Atlas ships the \"v2\" loader / streaming\nsecond line",
		Attributes: map[string]string{"status": "active", "Owner": "林溪", "due": "2026-11-20"},
		SourceDays: []string{"2026-10-18", testDay, "2026-10-17"}, Privacy: fixed(domain.Shareable),
	}, nil, domain.AuthorImporter(), base.Add(time.Minute))
	noError(t, err)
	_, err = s.CreateMemory(ctxBg, store.MemoryWrite{
		Category: "social", Section: store.Str("关系"), Text: "林溪是同一个研究室的同学", Privacy: fixed(domain.Personal),
	}, nil, domain.AuthorImporter(), base)
	noError(t, err)
	_, err = s.CreateNote(ctxBg, store.DayNotes(testDay), "Digest: a long refactor day", domain.Verdict(domain.Personal, domain.BasisRule("migration")), store.NoteAuthorImportedDigest, base)
	noError(t, err)
	grant(s, "diff", domain.ScopeMemory("work"), domain.Sensitive)
	grant(s, "diff", domain.ScopeMemory("general"), domain.Sensitive)
	grant(s, "diff", domain.ScopeMemory("health"), domain.Personal)
	grant(s, "diff", domain.ScopeMemory("social"), domain.Personal)
	grant(s, "diff", domain.ScopeActivity, domain.Sensitive)
	grant(s, "diff", domain.ScopeObservation, domain.Personal)
	grant(s, "activity-only", domain.ScopeActivity, domain.Personal)
	var calls []diffCall
	add := func(name string, args map[string]any, clients ...string) {
		if len(clients) == 0 {
			clients = []string{"diff", "activity-only", "nobody"}
		}
		for _, client := range clients {
			calls = append(calls, diffCall{Client: client, Name: name, Args: args})
		}
	}
	for _, query := range []string{"project salary sleep", "project", "SQLite", "Atlas loader", "!!! ???", "   ", "林溪", "vault passphrase"} {
		add("search_memory", map[string]any{"query": query})
	}
	add("search_memory", map[string]any{"query": "project", "limit": 1})
	add("search_memory", map[string]any{"query": "project plan", "limit": 2.7})
	add("search_memory", map[string]any{})
	for _, date := range []string{testDay, "2026-01-02", "2026-13-40", " 2026-10-19 ", "last week"} {
		add("get_timeline", map[string]any{"date": date})
	}
	add("get_timeline", map[string]any{})
	for _, category := range []string{"work", "general", "health", "finance", "social", "daily", "../work"} {
		add("get_memory", map[string]any{"category": category})
	}
	add("get_memory", map[string]any{"category": "work", "topic": "compensation"})
	add("get_memory", map[string]any{"category": "work", "topic": " PROJECTS "})
	add("get_memory", map[string]any{"category": "work", "topic": "no such topic"})
	add("get_memory", map[string]any{"category": "work", "topic": ""})
	add("get_evidence", map[string]any{"kind": "memory", "id": seeded.project})
	add("get_evidence", map[string]any{"kind": "activity", "id": seeded.planning})
	add("get_evidence", map[string]any{"kind": "activity", "id": seeded.salary})
	add("get_evidence", map[string]any{"kind": "memory", "id": seeded.vault})
	add("get_evidence", map[string]any{"kind": "memory", "id": "no-such"})
	add("get_evidence", map[string]any{"kind": "note", "id": "x"})
	add("get_evidence", map[string]any{"kind": "memory"})
	add("search_observations", map[string]any{})
	for _, args := range []map[string]any{
		{"query": "project"}, {"query": "工资条"}, {"query": "release"}, {"app": "Saf"}, {"window_title": "plan"}, {"app": "Xcode", "query": "draft"},
		{"from": "2026-10-19T05:00:00Z"}, {"from": "2026-10-19T00:00:00Z", "to": "2026-10-19T04:00:00+09:00"},
		{"from": "上周"}, {"to": "2026-10-19"}, {"query": "release", "limit": 1e300}, {"limit": 1},
	} {
		add("search_observations", args)
	}
	for _, id := range []string{"obs-1", "obs-2", "nope"} {
		add("get_observation", map[string]any{"id": id})
	}
	add("get_observation", map[string]any{})
	add("no_such_tool", map[string]any{"x": 1})
	writeFixture("derived", s, calls)

	// people：Swift 建的库，Go 接管
	dir := t.TempDir()
	gunzipFile(t, filepath.Join("..", "store", "testdata", "grdb-people.sqlite.gz"), filepath.Join(dir, store.DatabaseFileName))
	people, err := store.Open(ctxBg, dir, store.Options{Logger: discardLogger()})
	noError(t, err)
	defer people.Close()
	for _, category := range store.MemoryCategories() {
		grant(people, "diff", domain.ScopeMemory(category), domain.Personal)
	}
	grant(people, "diff", domain.ScopeActivity, domain.Personal)
	grant(people, "shareable", domain.ScopeMemory("social"), domain.Shareable)
	calls = nil
	for _, query := range []string{"陈晓", "Atlas", "林溪 周远", "马拉松", "评测脚本", "Kate kliu"} {
		add("search_memory", map[string]any{"query": query}, "diff", "shareable")
	}
	for _, category := range store.MemoryCategories() {
		add("get_memory", map[string]any{"category": category}, "diff", "shareable")
	}
	add("get_memory", map[string]any{"category": "social", "topic": "约定"}, "diff")
	add("get_memory", map[string]any{"category": "work", "topic": "atlas"}, "diff")
	add("get_timeline", map[string]any{"date": "2026-10-12"}, "diff", "shareable")
	add("search_observations", map[string]any{"query": "陈晓"}, "diff")
	writeFixture("people", people, calls)
}

func gunzipFile(t *testing.T, from, to string) {
	t.Helper()
	in, err := os.Open(from)
	noError(t, err)
	defer in.Close()
	reader, err := gzip.NewReader(in)
	noError(t, err)
	out, err := os.Create(to)
	noError(t, err)
	_, err = io.Copy(out, reader)
	noError(t, err)
	noError(t, out.Close())
}

func TestDifferential_MatchesSwift(t *testing.T) {
	file, err := os.Open(filepath.Join("testdata", "swift-mcp-golden.jsonl"))
	noError(t, err)
	defer file.Close()
	tokyo, err := time.LoadLocation("Asia/Tokyo")
	noError(t, err)
	servers := map[string]*Server{}
	server := func(fixture string) *Server {
		if s, ok := servers[fixture]; ok {
			return s
		}
		dir := t.TempDir()
		gunzipFile(t, filepath.Join("testdata", "diff-"+fixture+".sqlite.gz"), filepath.Join(dir, store.DatabaseFileName))
		s, err := store.Open(ctxBg, dir, store.Options{Logger: discardLogger()})
		noError(t, err)
		t.Cleanup(func() { _ = s.Close() })
		// 参照里没有类别判定（ADR-0024 决定一）：把活动与屏幕内容都记为只涉及目标，并给读它们的客户端开放目标（那里没有记忆）。
		judge(t, s, domain.TopicsOf("goals"))
		for _, client := range []string{"diff", "activity-only"} {
			noError(t, s.SetGrant(ctxBg, domain.External("mcp:"+client), domain.ScopeMemory("goals"), domain.Sensitive, store.GrantOptions{SensitiveConfirmed: true}, base))
		}
		srv, err := New(Options{Store: s, Settings: alwaysOn{}, Location: tokyo, Logger: discardLogger()})
		noError(t, err)
		servers[fixture] = srv
		return srv
	}
	scanner := bufio.NewScanner(file)
	scanner.Buffer(make([]byte, 1<<20), 16<<20)
	total, mismatched := 0, 0
	for scanner.Scan() {
		var golden diffGolden
		noError(t, json.Unmarshal(scanner.Bytes(), &golden))
		total++
		srv, principal := server(golden.Fixture), domain.External("mcp:"+golden.Client)
		result := resultText(srv.call(ctxBg, principal, golden.Name, golden.Args, control.Undecided))
		golden.Text = currentNotices(t, srv, principal, golden)
		if result.isError != golden.IsError || result.text != golden.Text {
			mismatched++
			t.Errorf("%s %s %s %s:\n go (error %v):\n%s\n swift (error %v):\n%s", golden.Fixture, golden.Client, golden.Name, golden.Args,
				result.isError, result.text, golden.IsError, golden.Text)
		}
	}
	noError(t, scanner.Err())
	if total < 100 {
		t.Fatalf("only %d golden calls", total)
	}
	t.Logf("%d calls compared with Swift amai-mcp, %d mismatched", total, mismatched)
}

var (
	goldenNotGranted = regexp.MustCompile(`^This MCP client \(external:mcp:[^)]*\) has not been granted access to this part of Amai's data\. The user can grant it in Amai's settings\.$`)
	goldenPartial    = regexp.MustCompile(`\n *"partial" : (?:true|false),|,\n *"partial" : (?:true|false)`)
	goldenBlock      = regexp.MustCompile(`(?m)^( *)"id" : ([0-9]+),$`)
)

// currentNotices 把 Swift 的一条返回换算成 ADR-0024 之后的写法。
func currentNotices(t *testing.T, srv *Server, principal domain.Principal, golden diffGolden) string {
	t.Helper()
	text := golden.Text
	if golden.IsError {
		if goldenNotGranted.MatchString(text) || text == "No such observation, or this client may not read it" ||
			text == "No such item, or this client may not read it" {
			return messageUnavailable(principal)
		}
		return text
	}
	text = goldenPartial.ReplaceAllString(text, "")
	text = goldenBlock.ReplaceAllStringFunc(text, func(line string) string {
		parts := goldenBlock.FindStringSubmatch(line)
		id, err := strconv.ParseInt(parts[2], 10, 64)
		noError(t, err)
		return parts[1] + `"id" : "` + srv.blockIdentifier(principal, id) + `",`
	})
	// access 按字母序排在每一种结果的第一个键。
	access, err := srv.access(ctxBg, principal)
	noError(t, err)
	field := strings.TrimSuffix(strings.TrimPrefix(encodeSwiftJSON(object{"access": access}), "{\n"), "\n}")
	return "{\n" + field + ",\n" + strings.TrimPrefix(text, "{\n")
}
