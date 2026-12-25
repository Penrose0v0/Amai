package mcpserver

import (
	"context"
	"database/sql"
	"encoding/json"
	"io"
	"log/slog"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/modelcontextprotocol/go-sdk/mcp"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/privacy"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// 测试只用合成数据；时间全部显式给出。对应 Tests/AmaiMCPTests 的夹具。

// base：2026-10-19T03:00:00Z（Swift 测试的 1_792_378_800）。
var base = time.Unix(1_792_378_800, 0).UTC()

const testDay = "2026-10-19"

var ctxBg = context.Background()

func discardLogger() *slog.Logger { return slog.New(slog.NewTextHandler(io.Discard, nil)) }

// switchSettings 是可以在测试里拨动的总开关。
type switchSettings struct {
	enabled atomic.Bool
	broken  atomic.Bool
}

func (s *switchSettings) MCPEnabled(context.Context) (bool, error) {
	if s.broken.Load() {
		return false, io.ErrUnexpectedEOF
	}
	return s.enabled.Load(), nil
}

func openTestStore(t *testing.T) *store.Store {
	t.Helper()
	s, err := store.Open(ctxBg, t.TempDir(), store.Options{Now: func() time.Time { return base.Add(100 * time.Hour) }, Logger: discardLogger()})
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	t.Cleanup(func() { _ = s.Close() })
	return s
}

// fixture 是一个运行中的对外 MCP：真实的主数据库、真实的 HTTP 监听（回环地址）、经 Serve 提供服务。
type fixture struct {
	t        *testing.T
	store    *store.Store
	settings *switchSettings
	server   *Server
	url      string
	address  string
	// chosen 是测试自己用 grant 开放过的范围，open 不改它们。
	chosen map[string]bool
}

type fixtureOptions struct {
	disabled   bool
	classifier Classifier
	recall     func(ctx context.Context, principal domain.Principal) (RecallSource, error)
	location   *time.Location
	now        func() time.Time
}

func newFixture(t *testing.T, s *store.Store, opts fixtureOptions) *fixture {
	t.Helper()
	settings := &switchSettings{}
	settings.enabled.Store(!opts.disabled)
	location := opts.location
	if location == nil {
		location = time.UTC
	}
	now := opts.now
	if now == nil {
		now = func() time.Time { return base }
	}
	server, err := New(Options{
		Store: s, Settings: settings, Classifier: opts.classifier, Recall: opts.recall, Location: location, Now: now, Logger: discardLogger(),
	})
	if err != nil {
		t.Fatal(err)
	}
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(ctxBg)
	done := make(chan error, 1)
	go func() { done <- server.Serve(ctx, listener) }()
	t.Cleanup(func() {
		cancel()
		if err := <-done; err != nil {
			t.Errorf("serve: %v", err)
		}
	})
	address := listener.Addr().String()
	return &fixture{t: t, store: s, settings: settings, server: server, url: "http://" + address + EndpointPath, address: address, chosen: map[string]bool{}}
}

func (f *fixture) issue(client string) string {
	f.t.Helper()
	token, _, err := f.store.IssueMCPToken(ctxBg, client, "", base)
	if err != nil {
		f.t.Fatal(err)
	}
	return token
}

func (f *fixture) grant(client string, scope domain.AccessScope, level domain.PrivacyLevel) {
	f.t.Helper()
	f.chosen[client+"/"+scope.StorageValue()] = true
	f.set(client, scope, level)
}

func (f *fixture) set(client string, scope domain.AccessScope, level domain.PrivacyLevel) {
	f.t.Helper()
	err := f.store.SetGrant(ctxBg, domain.External("mcp:"+client), scope, level, store.GrantOptions{SensitiveConfirmed: level > domain.Personal}, base)
	if err != nil {
		f.t.Fatal(err)
	}
}

// open 开放一个范围，另把测试没有自己开放过的类别也开放到同样的等级：不考察类别的测试用它。
func (f *fixture) open(client string, scope domain.AccessScope, level domain.PrivacyLevel) {
	f.t.Helper()
	f.grant(client, scope, level)
	for _, category := range memoryCategories {
		category := domain.ScopeMemory(category)
		if !f.chosen[client+"/"+category.StorageValue()] {
			f.set(client, category, level)
		}
	}
}

// judge 把现在的全部屏幕内容、活动与每天的笔记记为涉及这些类别（不经模型）。
func judge(t *testing.T, s *store.Store, topics domain.Topics) {
	t.Helper()
	db, err := sql.Open("sqlite", filepath.Join(s.Directory(), store.DatabaseFileName)+"?_pragma=busy_timeout(5000)")
	noError(t, err)
	defer db.Close()
	for _, statement := range []string{
		"UPDATE block SET own_topics = ?1, topics = ?1", "UPDATE context SET app_topics = ?1, title_topics = ?1",
		"UPDATE activity SET topics = ?1", "UPDATE note SET topics = ?1 WHERE scope LIKE 'daily:%'",
	} {
		_, err := db.Exec(statement, int64(topics))
		noError(t, err)
	}
}

// headerTransport 给每个请求加上固定的头（令牌），并记下服务端看到的协议版本头。
type headerTransport struct {
	header   http.Header
	mu       sync.Mutex
	versions []string
}

func (h *headerTransport) RoundTrip(r *http.Request) (*http.Response, error) {
	r = r.Clone(r.Context())
	for key, values := range h.header {
		r.Header[key] = values
	}
	h.mu.Lock()
	h.versions = append(h.versions, r.Header.Get("Mcp-Protocol-Version"))
	h.mu.Unlock()
	return http.DefaultTransport.RoundTrip(r)
}

func (h *headerTransport) seenVersions() []string {
	h.mu.Lock()
	defer h.mu.Unlock()
	return append([]string(nil), h.versions...)
}

// connect 用官方 SDK 的客户端经 Streamable HTTP 连接。version 为空时用 SDK 的最新版本（2026-07-28）。
func (f *fixture) connect(token, version string) (*mcp.ClientSession, *headerTransport) {
	f.t.Helper()
	transport := &headerTransport{header: http.Header{}}
	if token != "" {
		transport.header.Set("Authorization", "Bearer "+token)
	}
	client := mcp.NewClient(&mcp.Implementation{Name: "amai-tests", Version: "1"}, nil)
	session, err := client.Connect(ctxBg, &mcp.StreamableClientTransport{
		Endpoint: f.url, HTTPClient: &http.Client{Transport: transport}, MaxRetries: -1, DisableStandaloneSSE: true,
	}, &mcp.ClientSessionOptions{ProtocolVersion: version})
	if err != nil {
		f.t.Fatalf("connect: %v", err)
	}
	f.t.Cleanup(func() { _ = session.Close() })
	return session, transport
}

// client 是常用的组合：给客户端签发令牌并连接。
func (f *fixture) client(name string) *mcp.ClientSession {
	f.t.Helper()
	session, _ := f.connect(f.issue(name), "")
	return session
}

type toolResult struct {
	isError bool
	text    string
}

func call(t *testing.T, session *mcp.ClientSession, name string, args map[string]any) toolResult {
	t.Helper()
	if args == nil {
		args = map[string]any{}
	}
	result, err := session.CallTool(ctxBg, &mcp.CallToolParams{Name: name, Arguments: args})
	if err != nil {
		t.Fatalf("%s: %v", name, err)
	}
	return resultText(result)
}

func resultText(result *mcp.CallToolResult) toolResult {
	var parts []string
	for _, content := range result.Content {
		if text, ok := content.(*mcp.TextContent); ok {
			parts = append(parts, text.Text)
		}
	}
	return toolResult{isError: result.IsError, text: strings.Join(parts, "")}
}

func expect(t *testing.T, ok bool, format string, args ...any) {
	t.Helper()
	if !ok {
		t.Errorf(format, args...)
	}
}

func must[T any](t *testing.T) func(T, error) T {
	return func(v T, err error) T {
		t.Helper()
		if err != nil {
			t.Fatal(err)
		}
		return v
	}
}

func noError(t *testing.T, err error) {
	t.Helper()
	if err != nil {
		t.Fatal(err)
	}
}

// MARK: 合成数据

func verdict(level domain.PrivacyLevel) *domain.PrivacyVerdict {
	return domain.Verdict(level, domain.BasisAuto("test"))
}

func fixed(level domain.PrivacyLevel) store.DerivedPrivacy {
	return store.FixedPrivacy(*domain.Verdict(level, domain.BasisRule("migration")))
}

// seededDerived 对应 MCPDatabaseMemoryTests.Fixture.seed：
//   - 感知数据 obs-1（L1）。
//   - 活动：planning（L1，证据是 obs-1）、salary（L2）、unsorted（未分类），都在同一天。
//   - 记忆：work 里的 project（L1，证据是 planning）与 negotiation（L2）；health 的 sleep（L2）；
//     general 的 mystery（未分类）与 vault（L4，用户设定）。
//   - 笔记：work 的手写笔记（L1）、当天的手写笔记（L1）与一条未分类的当天笔记。
//   - 另有一个人物（L0）：人物不经 MCP 暴露。
type seededDerived struct {
	planning, salary, project, vault string
}

func seedDerived(t *testing.T, s *store.Store) seededDerived {
	t.Helper()
	_, err := s.Write(ctxBg, store.SealedBatch{Capture: store.CaptureWrite{
		ID: "c1", WallTime: base, MonoTime: 1, TriggerKind: "click", Origin: "test",
		Observations: []store.ObservationWrite{{
			ID: "obs-1", Scope: "display",
			Context: store.ContextWrite{
				AppName: store.Str("Xcode"), BundleID: store.Str("com.apple.dt.Xcode"), WindowTitle: store.Str("plan.md"),
				AppPrivacy: verdict(domain.Personal), TitlePrivacy: verdict(domain.Personal), CloudCheck: "test",
			},
			Blocks:   []store.BlockWrite{{Text: "refactor plan draft", Privacy: verdict(domain.Personal), CloudCheck: "test"}},
			OCRState: "fresh", RedactionVersion: 1,
		}},
	}})
	noError(t, err)
	system := domain.AuthorSystem("legacy:extraction")
	activity := func(offset time.Duration, title, summary string, confidence float64, privacy store.DerivedPrivacy, links []store.LinkWrite) string {
		t.Helper()
		outcome, err := s.UpsertActivity(ctxBg, store.ActivityWrite{
			Day: testDay, Start: base.Add(offset), End: base.Add(offset + 1500*time.Second),
			Title: title, Summary: summary, Category: "work", Confidence: &confidence, Privacy: privacy,
		}, links, system, base)
		noError(t, err)
		if outcome.Kind != store.ActivityCreated {
			t.Fatalf("activity %q not created", title)
		}
		return outcome.ID
	}
	var seeded seededDerived
	seeded.planning = activity(0, "Refactor planning", "Drafted the storage project plan", 0.9, fixed(domain.Personal),
		[]store.LinkWrite{store.KeyLink(store.ObservationTarget("obs-1"))})
	seeded.salary = activity(time.Hour, "Payroll review", "Checked the salary statement", 0.3, fixed(domain.Sensitive), nil)
	activity(2*time.Hour, "Unsorted browsing", "Something unclassified project", 0.8, store.InheritedPrivacy(store.PrivacyFloor{}), nil)

	memory := func(category string, section *string, text string, privacy store.DerivedPrivacy, author domain.WriteAuthor, links []store.LinkWrite) string {
		t.Helper()
		created, err := s.CreateMemory(ctxBg, store.MemoryWrite{
			Category: category, Section: section, Text: text, SourceDays: []string{testDay}, Privacy: privacy,
		}, links, author, base)
		noError(t, err)
		return created.ID
	}
	importer := domain.AuthorImporter()
	seeded.project = memory("work", store.Str("Projects"), "The Amai project stores observations in SQLite", fixed(domain.Personal), importer,
		[]store.LinkWrite{store.KeyLink(store.ActivityTarget(seeded.planning))})
	memory("work", store.Str("Compensation"), "Preparing a salary negotiation", fixed(domain.Sensitive), importer, nil)
	memory("health", store.Str("Sleep"), "Sleeps about seven hours", fixed(domain.Sensitive), importer, nil)
	memory("general", nil, "A mystery project fact nobody classified", store.InheritedPrivacy(store.PrivacyFloor{}), importer, nil)
	seeded.vault = memory("general", nil, "The vault project passphrase hint",
		store.FixedPrivacy(*domain.Verdict(domain.CloudProhibited, domain.BasisUser)), domain.AuthorUser(), nil)

	personal := domain.Verdict(domain.Personal, domain.BasisRule("migration"))
	must[string](t)(s.CreateNote(ctxBg, store.CategoryNotes("work"), "Handwritten: ask about the roadmap", personal, store.NoteAuthorImporter, base))
	must[string](t)(s.CreateNote(ctxBg, store.DayNotes(testDay), "Handwritten: long day", personal, store.NoteAuthorImporter, base))
	must[string](t)(s.CreateNote(ctxBg, store.DayNotes(testDay), "Unlabelled day scribble", nil, store.NoteAuthorImporter, base))

	_, err = s.CreatePerson(ctxBg, store.PersonWrite{DisplayName: "Zephyrine Quill", Privacy: fixed(domain.Shareable)}, nil, nil, importer, base)
	noError(t, err)
	return seeded
}

// seedObservation 对应 MCPObservationTests.Fixture.seed：一条感知数据，四行，等级分别是 L0、L1、L2、未分类；窗口标题是 L2。
func seedObservation(t *testing.T, s *store.Store) {
	t.Helper()
	seedObservationAs(t, s, "c1", "obs-1", base)
}

func seedObservationAs(t *testing.T, s *store.Store, captureID, observationID string, at time.Time) {
	t.Helper()
	lines := []struct {
		text  string
		level *domain.PrivacyLevel
	}{
		{"公开的发布说明 release", domain.Level(domain.Shareable)}, {"我的项目笔记 project", domain.Level(domain.Personal)},
		{"工资条明细 salary", domain.Level(domain.Sensitive)}, {"来历不明的一行 unknown", nil},
	}
	var blocks []store.BlockWrite
	for _, line := range lines {
		blocks = append(blocks, store.BlockWrite{Text: line.text, Privacy: &domain.PrivacyVerdict{Level: line.level, Basis: domain.BasisAuto("test")}, CloudCheck: "test"})
	}
	_, err := s.Write(ctxBg, store.SealedBatch{Capture: store.CaptureWrite{
		ID: captureID, WallTime: at, MonoTime: uint64(at.Sub(base).Seconds()) + 1, TriggerKind: "click", Origin: "test",
		Observations: []store.ObservationWrite{{
			ID: observationID, Scope: "display",
			Context: store.ContextWrite{
				AppName: store.Str("Safari"), BundleID: store.Str("com.apple.Safari"), WindowTitle: store.Str("私人页面"),
				AppPrivacy: verdict(domain.Personal), TitlePrivacy: verdict(domain.Sensitive), CloudCheck: "test",
			},
			Blocks: blocks, OCRState: "fresh", RedactionVersion: 1,
		}},
	}})
	noError(t, err)
}

// MARK: 按需分类

// fakeClassifier 给每个目标同一个等级；level 为 nil 时失败（超时）。对应 MCPOnDemandClassificationTests.Fake。
type fakeClassifier struct {
	level *domain.PrivacyLevel
	calls atomic.Int64
}

func (f *fakeClassifier) Identifier() string { return "fake-cloud" }

func (f *fakeClassifier) Classify(_ context.Context, batch privacy.Batch) (privacy.Result, error) {
	f.calls.Add(1)
	if f.level == nil {
		return privacy.Result{}, privacy.ErrTimedOut
	}
	levels := map[privacy.Target]domain.PrivacyLevel{}
	for target := range batch.Targets() {
		levels[target] = *f.level
	}
	return privacy.Result{Levels: levels}, nil
}

func newService(s *store.Store, classifier privacy.Classifier) *privacy.Service {
	options := privacy.DefaultServiceOptions()
	options.Logger = discardLogger()
	service := privacy.NewService(s, privacy.StoreDerived(s), func(context.Context) privacy.Availability {
		return privacy.Available(classifier, "fake-cloud")
	}, options)
	return service
}

// MARK: stdio 转发子进程

// 测试二进制以 AMAI_MCP_TEST_FORWARD=1 启动时就是转发进程本身（mcp.CommandTransport 启动它）。
func TestMain(m *testing.M) {
	if os.Getenv("AMAI_MCP_TEST_FORWARD") == "1" {
		opts, err := ForwardOptionsFromArgs(os.Args[1:], os.Getenv)
		if err != nil {
			_, _ = os.Stderr.WriteString("amai-hub mcp: " + err.Error() + "\n")
			os.Exit(2)
		}
		if err := Forward(context.Background(), os.Stdin, os.Stdout, opts); err != nil {
			os.Exit(1)
		}
		os.Exit(0)
	}
	os.Exit(m.Run())
}

func jsonString(v any) string {
	data, _ := json.Marshal(v)
	return string(data)
}

// unavailableTo 是这个客户端读不到时得到的那一句话。
func unavailableTo(client string) string { return messageUnavailable(domain.External("mcp:" + client)) }
