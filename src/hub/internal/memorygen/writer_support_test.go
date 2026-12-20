package memorygen

import (
	"context"
	"encoding/json"
	"io"
	"log/slog"
	"regexp"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
	"github.com/Penrose0v0/Amai/src/hub/internal/toolloop"
)

// 写入侧测试的公共部分。对应 Tests/AmaiMemoryAgentTests/WriterTestSupport.swift。
// 数据都是合成的，写进临时目录里的真实数据库；工具调用走完整路径
// （ScriptedExecutor → RunHost 的参数校验与结果封装 → 工具 → Writer → 存储层）。
//
// 读取工具在这一阶段还是占位：需要"先读到内容块"的地方用 wtSession.read（带着访问主体读一条感知数据并记进
// RunEvidenceIndex，即 get_observation 对证据索引做的事）代替，或者在 evidence 里同时给出 `o:<标识>`。

var (
	// wtBase：2026-10-19T03:00:00Z
	wtBase = time.Unix(1_792_378_800, 0).UTC()
	wtCtx  = context.Background()

	wtOwner = domain.Owner()
	wtL0    = domain.Level(domain.Shareable)
	wtL1    = domain.Level(domain.Personal)
	wtL2    = domain.Level(domain.Sensitive)
	wtL3    = domain.Level(domain.Restricted)
	wtL4    = domain.Level(domain.CloudProhibited)
)

func wtContains(s, sub string) bool { return strings.Contains(s, sub) }

func wtAt(minutes float64) time.Time {
	return wtBase.Add(time.Duration(minutes * float64(time.Minute)))
}

// wtTime 是工具参数里的时间写法（UTC）。
func wtTime(minutes float64) string { return FormatToolTime(wtAt(minutes), time.UTC) }

func wtVerdict(level *domain.PrivacyLevel) *domain.PrivacyVerdict {
	if level == nil {
		return nil
	}
	return &domain.PrivacyVerdict{Level: level, Basis: domain.BasisAuto("test")}
}

func wtQuietLogger() *slog.Logger { return slog.New(slog.NewTextHandler(io.Discard, nil)) }

// wtOpenStore 在临时目录里新建一个数据库。存储层自己的时钟固定在基准时间之后很久。
func wtOpenStore(t *testing.T) *store.Store {
	t.Helper()
	database, err := store.Open(wtCtx, t.TempDir(), store.Options{
		Now: func() time.Time { return wtAt(100_000) }, Logger: wtQuietLogger(),
	})
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	t.Cleanup(func() { _ = database.Close() })
	return database
}

// wtLine 是一个内容块：文字与等级（nil 是"未分类"，入库时的常态）。
type wtLine struct {
	text  string
	level *domain.PrivacyLevel
}

type wtObservation struct {
	app, bundle string
	title       *string
	appLevel    *domain.PrivacyLevel
	titleLevel  *domain.PrivacyLevel
	ax          []store.BlockWrite
}

type wtObserveOption func(*wtObservation)

func wtApp(app, bundle string) wtObserveOption {
	return func(o *wtObservation) { o.app, o.bundle = app, bundle }
}
func wtTitle(title string) wtObserveOption { return func(o *wtObservation) { o.title = &title } }
func wtAppLevel(level *domain.PrivacyLevel) wtObserveOption {
	return func(o *wtObservation) { o.appLevel = level }
}
func wtTitleLevel(level *domain.PrivacyLevel) wtObserveOption {
	return func(o *wtObservation) { o.titleLevel = level }
}

// wtAX 加一个辅助功能内容块（角色与位置）。
func wtAX(text, role string, box store.Box, level *domain.PrivacyLevel) wtObserveOption {
	return func(o *wtObservation) {
		o.ax = append(o.ax, store.BlockWrite{
			Kind: "ax_node", Text: text, Box: &box, Role: &role, Privacy: wtVerdict(level), CloudCheck: "test",
		})
	}
}

// wtObserve 写一条合成的感知数据。对应 Fixture.observe。
func wtObserve(t *testing.T, database *store.Store, minute float64, id string, lines []wtLine, options ...wtObserveOption) {
	t.Helper()
	spec := wtObservation{app: "Xcode", bundle: "com.apple.dt.Xcode", appLevel: wtL1, titleLevel: wtL1}
	for _, option := range options {
		option(&spec)
	}
	confidence := float32(0.9)
	display := uint32(1)
	blocks := make([]store.BlockWrite, len(lines))
	for i, line := range lines {
		blocks[i] = store.BlockWrite{
			Text: line.text, Box: &store.Box{X: 0.1, Y: 0.05 * float64(i), Width: 0.5, Height: 0.03},
			Confidence: &confidence, Privacy: wtVerdict(line.level), CloudCheck: "test",
		}
	}
	observation := store.ObservationWrite{
		ID: id, Scope: "window", DisplayID: &display,
		Context: store.ContextWrite{
			AppName: &spec.app, BundleID: &spec.bundle, WindowTitle: spec.title,
			AppPrivacy: wtVerdict(spec.appLevel), TitlePrivacy: wtVerdict(spec.titleLevel), CloudCheck: "test",
		},
		IsFocused: true, Blocks: blocks, OCRState: "fresh", RedactionVersion: 1,
	}
	if len(spec.ax) > 0 {
		observation.AXBlocks = spec.ax
		observation.AXState = "fresh"
	}
	_, err := database.Write(wtCtx, store.SealedBatch{Capture: store.CaptureWrite{
		ID: "c-" + id, WallTime: wtAt(minute), MonoTime: uint64(minute*60*1e9) + 1, TriggerKind: "click", Origin: "test",
		Observations: []store.ObservationWrite{observation},
	}})
	if err != nil {
		t.Fatalf("observe %s: %v", id, err)
	}
}

// wtBlocks 是一条感知数据的内容块标识，按阅读顺序（用户本人的视角：全部可见）。
func wtBlocks(t *testing.T, database *store.Store, observation string) []int64 {
	t.Helper()
	detail, err := database.Observation(wtCtx, wtOwner, observation)
	if err != nil || detail == nil {
		t.Fatalf("observation %s: %v", observation, err)
	}
	ids := make([]int64, len(detail.Blocks))
	for i, block := range detail.Blocks {
		ids[i] = block.ID
	}
	return ids
}

// wtJSON 是工具参数的 JSON。用序列化而不是手写拼接：测试里的"恶意输入"要原样到达工具。
func wtJSON(t *testing.T, object map[string]any) string {
	t.Helper()
	raw, err := json.Marshal(object)
	if err != nil {
		t.Fatalf("arguments: %v", err)
	}
	return string(raw)
}

// wtSession 是一次"运行"：一个运行记录、一个 Writer、一套工具目录。可以分多次发出工具调用，
// 后面的调用可以用前面结果里的标识——每次调用由一个新的脚本化执行器与宿主执行，但证据索引与写入状态是同一份。
// 对应 Session。
type wtSession struct {
	t        *testing.T
	store    *store.Store
	runID    string
	ledger   *RunReadLedger
	evidence *RunEvidenceIndex
	writer   *Writer
	catalog  toolloop.Catalog
	// 以用户选定的云端模型为引擎运行；否则是本机引擎。两者读得到的范围相同，区别是云端引擎要有用户选定它时写下的授权。
	cloud bool
}

type wtSessionConfig struct {
	cloud        bool
	unauthorized bool
	mode         Mode
	start, end   time.Time
	language     Language
	policy       Policy
	// 写入时刻（存储层的 now）。
	now time.Time
}

type wtSessionOption func(*wtSessionConfig)

func wtCloud() wtSessionOption        { return func(c *wtSessionConfig) { c.cloud = true } }
func wtUnauthorized() wtSessionOption { return func(c *wtSessionConfig) { c.unauthorized = true } }
func wtMode(mode Mode) wtSessionOption {
	return func(c *wtSessionConfig) { c.mode = mode }
}
func wtLanguage(language Language) wtSessionOption {
	return func(c *wtSessionConfig) { c.language = language }
}
func wtPolicy(policy Policy) wtSessionOption {
	return func(c *wtSessionConfig) { c.policy = policy }
}
func wtRange(start, end time.Time) wtSessionOption {
	return func(c *wtSessionConfig) { c.start, c.end = start, end }
}

func wtNewSession(t *testing.T, database *store.Store, options ...wtSessionOption) *wtSession {
	t.Helper()
	config := wtSessionConfig{
		mode: ModeIncremental, start: wtBase, end: wtAt(120), language: LanguageZhHans, policy: DefaultPolicy(), now: wtAt(130),
	}
	for _, option := range options {
		option(&config)
	}
	runID, err := newRunID()
	if err != nil {
		t.Fatal(err)
	}
	if config.cloud && !config.unauthorized {
		if err := database.AuthorizeCloudEngine(wtCtx, "tester", false, config.now); err != nil {
			t.Fatalf("authorize: %v", err)
		}
	}
	start, end := config.start, config.end
	if err := database.BeginRun(wtCtx, store.AgentRunStart{
		ID: runID, Mode: string(config.mode), RangeStart: &start, RangeEnd: &end, Executor: "scripted",
	}, config.now); err != nil {
		t.Fatalf("begin run: %v", err)
	}
	session := &wtSession{
		t: t, store: database, runID: runID, ledger: NewRunReadLedger(), evidence: NewRunEvidenceIndex(), cloud: config.cloud,
	}
	session.writer = NewWriter(WriterOptions{
		Store: database, Run: RunScope{ID: runID, Mode: config.mode, Start: start, End: end, Model: "scripted"},
		Evidence: session.evidence, Language: config.language, Location: time.UTC, Policy: config.policy,
		SuggestsClassification: true, Now: func() time.Time { return config.now }, Logger: wtQuietLogger(),
	})
	catalog, err := NewCatalog(ToolEnvironment{
		Store: database, Ledger: session.ledger, Evidence: session.evidence, Writer: session.writer,
		Location: time.UTC, Language: config.language, Policy: config.policy,
	}, nil)
	if err != nil {
		t.Fatalf("catalog: %v", err)
	}
	session.catalog = catalog
	return session
}

func (s *wtSession) principal() domain.Principal {
	if s.cloud {
		return domain.CloudEngine("tester")
	}
	return domain.OnDevice("tester")
}

func (s *wtSession) executorConfig() toolloop.ScriptedConfig {
	config := toolloop.DefaultScriptedConfig()
	config.PrincipalName = "tester"
	config.SendsDataOffDevice = s.cloud
	return config
}

func wtBudgets() toolloop.Budgets {
	budgets := toolloop.NewBudgets(4, 100_000, 30*time.Second)
	budgets.MaxToolCalls = 200
	budgets.MaxToolResultCharacters = 12_000
	budgets.MaxConsecutiveInvalidToolCalls = 100
	return budgets
}

// calls 在一轮里发出这些工具调用，返回各自的结果（模型会看到的样子）。
func (s *wtSession) calls(calls ...toolloop.ScriptedCall) []toolloop.Invocation {
	s.t.Helper()
	var collected []toolloop.Invocation
	executor := toolloop.NewScriptedExecutor(s.executorConfig(), func(_ context.Context, round int, previous []toolloop.Invocation) toolloop.Action {
		if round == 0 {
			return toolloop.Calls(calls...)
		}
		collected = previous
		return toolloop.FinishWith("done")
	})
	result := executor.Run(wtCtx, toolloop.RunRequest{
		Tools: s.catalog, Budgets: wtBudgets(), Hooks: toolloop.RunHooks{Logger: wtQuietLogger()},
	}, nil)
	if result.Status() != toolloop.StatusCompleted {
		s.t.Fatalf("scripted run status = %v", result.Status())
	}
	if len(collected) != len(calls) {
		s.t.Fatalf("got %d invocations for %d calls", len(collected), len(calls))
	}
	return collected
}

func (s *wtSession) call(name string, arguments map[string]any) toolloop.Invocation {
	s.t.Helper()
	return s.calls(toolloop.Call(name, wtJSON(s.t, arguments)))[0]
}

// read 带着这次运行的访问主体读一条感知数据，并把其中可见的内容块记进证据索引：
// get_observation 对 RunEvidenceIndex 做的事（读取工具接入之后改回调用那个工具）。
func (s *wtSession) read(observation string) {
	s.t.Helper()
	detail, err := s.store.Observation(wtCtx, s.principal(), observation)
	if err != nil {
		s.t.Fatalf("read %s: %v", observation, err)
	}
	if detail != nil {
		s.evidence.Note(detail)
	}
}

// audit 是这次运行在审计表里的记录，按写入的先后。
func (s *wtSession) audit() []store.AgentRunWrite {
	s.t.Helper()
	writes, err := s.store.RunWrites(wtCtx, wtOwner, s.runID)
	if err != nil {
		s.t.Fatalf("run writes: %v", err)
	}
	return writes
}

var wtCodePattern = regexp.MustCompile(`^[a-z0-9_]{1,48}$`)

// expectRejected 断言一次写入被拒绝：模型得到失败说明，审计表的最后一条是这个原因代码（并且只是代码）。
// message 非空时还断言模型看到的是完整的这句说明。
func (s *wtSession) expectRejected(invocation toolloop.Invocation, code string, message ...string) {
	s.t.Helper()
	if invocation.Outcome != toolloop.OutcomeToolError {
		s.t.Errorf("outcome = %v, want tool_error (%s): %s", invocation.Outcome, code, invocation.Text)
	}
	if !strings.Contains(invocation.Text, "没有写入：") {
		s.t.Errorf("rejection text has no 没有写入: %s", invocation.Text)
	}
	for _, text := range message {
		if !strings.Contains(invocation.Text, "没有写入："+text) {
			s.t.Errorf("rejection (%s) text = %s\nwant 没有写入：%s", code, invocation.Text, text)
		}
	}
	audit := s.audit()
	if len(audit) == 0 {
		s.t.Fatalf("no audit record for a rejected write (%s)", code)
	}
	last := audit[len(audit)-1]
	if last.Accepted {
		s.t.Errorf("last audit record is accepted, want %s", code)
	}
	if last.RejectReason == nil || *last.RejectReason != code {
		s.t.Errorf("reject reason = %v, want %s: %s", wtDeref(last.RejectReason), code, invocation.Text)
	} else if !wtCodePattern.MatchString(*last.RejectReason) {
		s.t.Errorf("reject reason %q is not a bare code", *last.RejectReason)
	}
}

func (s *wtSession) expectAccepted(invocation toolloop.Invocation) {
	s.t.Helper()
	if invocation.Outcome != toolloop.OutcomeOK {
		s.t.Errorf("outcome = %v, want ok: %s", invocation.Outcome, invocation.Text)
	}
	audit := s.audit()
	if len(audit) == 0 {
		s.t.Fatalf("no audit record for an accepted write")
	}
	last := audit[len(audit)-1]
	if !last.Accepted || last.RejectReason != nil {
		s.t.Errorf("last audit record = %+v (%s), want accepted: %s", last, wtDeref(last.RejectReason), invocation.Text)
	}
}

func wtDeref(value *string) string {
	if value == nil {
		return "<nil>"
	}
	return *value
}

// wtWrite 是审计记录的期望值。id 为空表示没有标识，reason 为空表示没有拒绝原因。
func wtWrite(kind, id, operation string, accepted bool, reason string) store.AgentRunWrite {
	write := store.AgentRunWrite{TargetKind: kind, Operation: operation, Accepted: accepted}
	if id != "" {
		write.TargetID = &id
	}
	if reason != "" {
		write.RejectReason = &reason
	}
	return write
}

func wtSameWrite(a, b store.AgentRunWrite) bool {
	return a.TargetKind == b.TargetKind && a.Operation == b.Operation && a.Accepted == b.Accepted &&
		wtDeref(a.TargetID) == wtDeref(b.TargetID) && wtDeref(a.RejectReason) == wtDeref(b.RejectReason)
}

func (s *wtSession) expectAudit(want ...store.AgentRunWrite) {
	s.t.Helper()
	got := s.audit()
	if len(got) != len(want) {
		s.t.Fatalf("audit has %d records, want %d: %+v", len(got), len(want), wtAuditText(got))
	}
	for i := range want {
		if !wtSameWrite(got[i], want[i]) {
			s.t.Errorf("audit[%d] = %s, want %s", i, wtAuditText(got[i:i+1]), wtAuditText(want[i:i+1]))
		}
	}
}

func wtAuditText(writes []store.AgentRunWrite) string {
	parts := make([]string, len(writes))
	for i, write := range writes {
		parts[i] = write.TargetKind + "/" + wtDeref(write.TargetID) + "/" + write.Operation + "/" +
			map[bool]string{true: "accepted", false: "rejected"}[write.Accepted] + "/" + wtDeref(write.RejectReason)
	}
	return strings.Join(parts, ", ")
}

var (
	wtMemoryIDPattern   = regexp.MustCompile(`\[(m-[0-9a-f]{8})\]`)
	wtActivityIDPattern = regexp.MustCompile(`\[a:([0-9A-F\-]{36})\]`)
	wtPersonIDPattern   = regexp.MustCompile(`\[p:([0-9A-F\-]{36})\]`)
)

func wtMatchID(t *testing.T, pattern *regexp.Regexp, invocation toolloop.Invocation) string {
	t.Helper()
	match := pattern.FindStringSubmatch(invocation.Text)
	if match == nil {
		t.Fatalf("no identifier in the tool result: %s", invocation.Text)
	}
	return match[1]
}

// wtMemoryID 从工具结果里取出记忆的标识（`[m-1a2b3c4d]`）。
func wtMemoryID(t *testing.T, invocation toolloop.Invocation) string {
	t.Helper()
	return wtMatchID(t, wtMemoryIDPattern, invocation)
}

// wtActivityID 从工具结果里取出活动的标识（`[a:UUID]`）。
func wtActivityID(t *testing.T, invocation toolloop.Invocation) string {
	t.Helper()
	return wtMatchID(t, wtActivityIDPattern, invocation)
}

// wtPersonID 从工具结果里取出人物的标识（`[p:UUID]`）。
func wtPersonID(t *testing.T, invocation toolloop.Invocation) string {
	t.Helper()
	return wtMatchID(t, wtPersonIDPattern, invocation)
}

// wtCounts 是派生数据的行数：断言"被拒绝的写入没有留下任何改动"用。对应 DerivedCounts。
type wtCounts struct {
	activities, memories, links, people int
}

func wtCount(t *testing.T, database *store.Store) wtCounts {
	t.Helper()
	statistics, err := database.DerivedStatistics(wtCtx)
	if err != nil {
		t.Fatalf("statistics: %v", err)
	}
	return wtCounts{
		activities: statistics.Activities, memories: statistics.Memories, links: statistics.Links, people: statistics.People,
	}
}

func wtActivity(t *testing.T, database *store.Store, id string) *store.ActivityRecord {
	t.Helper()
	record, err := database.Activity(wtCtx, wtOwner, id)
	if err != nil || record == nil {
		t.Fatalf("activity %s: %v", id, err)
	}
	return record
}

func wtMemory(t *testing.T, database *store.Store, id string) *store.MemoryRecord {
	t.Helper()
	record, err := database.Memory(wtCtx, wtOwner, id)
	if err != nil || record == nil {
		t.Fatalf("memory %s: %v", id, err)
	}
	return record
}

// wtEvidence 是一条记忆或活动的证据的终点，按存储层返回的顺序。
func wtEvidence(t *testing.T, database *store.Store, source store.DerivedRef) []store.EvidenceLink {
	t.Helper()
	list, err := database.Evidence(wtCtx, wtOwner, source)
	if err != nil || list == nil {
		t.Fatalf("evidence of %s: %v", source.ID(), err)
	}
	return list.Links
}

func wtTargets(links []store.EvidenceLink) map[store.EvidenceTarget]bool {
	targets := map[store.EvidenceTarget]bool{}
	for _, link := range links {
		targets[link.Target] = true
	}
	return targets
}

func wtSameTargets(links []store.EvidenceLink, want ...store.EvidenceTarget) bool {
	got := wtTargets(links)
	if len(got) != len(want) || len(links) != len(want) {
		return false
	}
	for _, target := range want {
		if !got[target] {
			return false
		}
	}
	return true
}

func wtLevelIs(level *domain.PrivacyLevel, want domain.PrivacyLevel) bool {
	return level != nil && *level == want
}

// wtMerge 合并两组工具参数（后面的覆盖前面的；值为 nil 的键被去掉）。
func wtMerge(base map[string]any, extra map[string]any) map[string]any {
	merged := map[string]any{}
	for key, value := range base {
		merged[key] = value
	}
	for key, value := range extra {
		if value == nil {
			delete(merged, key)
		} else {
			merged[key] = value
		}
	}
	return merged
}

func wtBlockRef(id int64) string { return "b:" + strconv.FormatInt(id, 10) }
