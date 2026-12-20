package memorygen

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/json"
	"fmt"
	"io"
	"log/slog"
	"regexp"
	"strings"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
	"github.com/Penrose0v0/Amai/src/hub/internal/toolloop"
)

// 记忆生成各测试文件共用的夹具，对应 Tests/AmaiMemoryAgentTests/WriterTestSupport.swift。
// 数据都是合成的，写进临时目录里的真实数据库；工具调用走完整路径
// （agent.ScriptedExecutor → agent.RunHost 的参数校验与结果封装 → 工具 → Writer → 存储层）。

// fixtureBase：2026-10-19T03:00:00Z（Fixture.base）。
var fixtureBase = time.Unix(1_792_378_800, 0).UTC()

// 隐私等级的指针写法；未分类是 nil。Swift 的 .shareable / .personal / .sensitive / .restricted / .cloudProhibited。
var (
	fixtureL0 = domain.Level(domain.Shareable)
	fixtureL1 = domain.Level(domain.Personal)
	fixtureL2 = domain.Level(domain.Sensitive)
	fixtureL3 = domain.Level(domain.Restricted)
	fixtureL4 = domain.Level(domain.CloudProhibited)
)

var fixtureContext = context.Background()

// fixtureAt 对应 Fixture.at：基准时间之后若干分钟。
func fixtureAt(minutes float64) time.Time {
	return fixtureBase.Add(time.Duration(minutes * 60 * float64(time.Second)))
}

// fixtureTime 对应 Fixture.time：工具参数里的时间写法（UTC）。
func fixtureTime(minutes float64) string {
	return FormatToolTime(fixtureAt(minutes), time.UTC)
}

// fixtureVerdict 对应 Fixture.verdict：有等级时是自动分类的结论，没有等级时是 nil（未分类，入库时的常态）。
func fixtureVerdict(level *domain.PrivacyLevel) *domain.PrivacyVerdict {
	if level == nil {
		return nil
	}
	return domain.Verdict(*level, domain.BasisAuto("test"))
}

// fixtureJSON 对应 Fixture.json：工具参数的 JSON（键排序）。用序列化而不是手写拼接：测试里的"恶意输入"要原样到达工具。
func fixtureJSON(object map[string]any) string {
	var buffer bytes.Buffer
	encoder := json.NewEncoder(&buffer)
	encoder.SetEscapeHTML(false)
	if err := encoder.Encode(object); err != nil {
		panic(err)
	}
	return strings.TrimRight(buffer.String(), "\n")
}

// fixtureStore 在临时目录里新建一个真实的数据库，测试结束时关闭。时钟固定（基准时间之后 100000 分钟）：
// 没有显式给出时间的地方也不依赖真实时间。对应 Swift 测试里的 AmaiDatabase.inMemory()。
func fixtureStore(t testing.TB) *store.Store {
	t.Helper()
	s, err := store.Open(fixtureContext, t.TempDir(), store.Options{
		Now:    func() time.Time { return fixtureAt(100_000) },
		Logger: slog.New(slog.NewTextHandler(io.Discard, nil)),
	})
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	t.Cleanup(func() { _ = s.Close() })
	return s
}

// fixtureLine 是合成感知数据的一行文字与它的等级（nil 是未分类）。
type fixtureLine struct {
	Text  string
	Level *domain.PrivacyLevel
}

// fixtureObservation 是 fixtureObserve 的可选项；默认值与 Fixture.observe 相同。
type fixtureObservation struct {
	App        string
	Bundle     string
	Title      *string
	AppLevel   *domain.PrivacyLevel
	TitleLevel *domain.PrivacyLevel
	// Scope 默认 window。
	Scope string
}

type fixtureObserveOption func(*fixtureObservation)

func fixtureApp(app, bundle string) fixtureObserveOption {
	return func(o *fixtureObservation) { o.App, o.Bundle = app, bundle }
}
func fixtureTitle(title string) fixtureObserveOption {
	return func(o *fixtureObservation) { o.Title = &title }
}
func fixtureAppLevel(level *domain.PrivacyLevel) fixtureObserveOption {
	return func(o *fixtureObservation) { o.AppLevel = level }
}
func fixtureTitleLevel(level *domain.PrivacyLevel) fixtureObserveOption {
	return func(o *fixtureObservation) { o.TitleLevel = level }
}
func fixtureScope(scope string) fixtureObserveOption {
	return func(o *fixtureObservation) { o.Scope = scope }
}

// fixtureBox 是合成内容块的位置。
func fixtureBox(x, y, width, height float64) *store.Box {
	return &store.Box{X: x, Y: y, Width: width, Height: height}
}

// fixtureBlockWrites 把若干行变成带位置的内容块：第 index 行在 y = 0.05 × index（Fixture.observe 的写法）。
func fixtureBlockWrites(lines []fixtureLine) []store.BlockWrite {
	blocks := make([]store.BlockWrite, len(lines))
	for index, line := range lines {
		confidence := float32(0.9)
		blocks[index] = store.BlockWrite{
			Text: line.Text, Box: fixtureBox(0.1, 0.05*float64(index), 0.5, 0.03), Confidence: &confidence,
			Privacy: fixtureVerdict(line.Level), CloudCheck: "test",
		}
	}
	return blocks
}

// fixtureWrite 写入一次合成的感知（本机直接写入，不属于任何发件流）。
func fixtureWrite(t testing.TB, s *store.Store, capture store.CaptureWrite) {
	t.Helper()
	outcome, err := s.Write(fixtureContext, store.SealedBatch{Capture: capture})
	if err != nil {
		t.Fatalf("write %s: %v", capture.ID, err)
	}
	if outcome.Result != store.Written {
		t.Fatalf("write %s: result = %v, want written", capture.ID, outcome.Result)
	}
}

// fixtureObserve 对应 Fixture.observe：写一条合成的感知数据（批次 "c-<id>"，窗口级，有焦点，触发 click）。
// 等级为 nil 的内容块是"未分类"。默认应用 Xcode、没有标题、应用与标题的等级 L1。
func fixtureObserve(t testing.TB, s *store.Store, minute float64, id string, lines []fixtureLine, options ...fixtureObserveOption) {
	t.Helper()
	spec := fixtureObservation{App: "Xcode", Bundle: "com.apple.dt.Xcode", AppLevel: fixtureL1, TitleLevel: fixtureL1, Scope: "window"}
	for _, option := range options {
		option(&spec)
	}
	display := uint32(1)
	fixtureWrite(t, s, store.CaptureWrite{
		ID: "c-" + id, WallTime: fixtureAt(minute), MonoTime: uint64(minute*60*1e9) + 1, TriggerKind: "click", Origin: "test",
		Observations: []store.ObservationWrite{{
			ID: id, Scope: spec.Scope, DisplayID: &display,
			Context: store.ContextWrite{
				AppName: &spec.App, BundleID: &spec.Bundle, WindowTitle: spec.Title,
				AppPrivacy: fixtureVerdict(spec.AppLevel), TitlePrivacy: fixtureVerdict(spec.TitleLevel), CloudCheck: "test",
			},
			IsFocused: true, Blocks: fixtureBlockWrites(lines), OCRState: "fresh", RedactionVersion: 1,
		}},
	})
}

// fixtureDetail 以用户本人读取一条感知数据（全部可见）；读不到时测试失败。
func fixtureDetail(t testing.TB, s *store.Store, observation string) *store.ObservationDetail {
	t.Helper()
	detail, err := s.Observation(fixtureContext, domain.Owner(), observation)
	if err != nil {
		t.Fatalf("observation %s: %v", observation, err)
	}
	if detail == nil {
		t.Fatalf("observation %s is missing", observation)
	}
	return detail
}

// fixtureBlocks 对应 Fixture.blocks：一条感知数据的内容块标识，按阅读顺序（用户本人的视角：全部可见）。
func fixtureBlocks(t testing.TB, s *store.Store, observation string) []int64 {
	t.Helper()
	detail := fixtureDetail(t, s, observation)
	ids := make([]int64, len(detail.Blocks))
	for i := range detail.Blocks {
		ids[i] = detail.Blocks[i].ID
	}
	return ids
}

// fixtureUUID 生成一个随机 UUID，写法与 Swift 的 UUID().uuidString 相同（大写）。
func fixtureUUID() string {
	var b [16]byte
	if _, err := rand.Read(b[:]); err != nil {
		panic(err)
	}
	b[6] = (b[6] & 0x0F) | 0x40
	b[8] = (b[8] & 0x3F) | 0x80
	return fmt.Sprintf("%08X-%04X-%04X-%04X-%012X", b[0:4], b[4:6], b[6:8], b[8:10], b[10:16])
}

// testSessionOptions 是 newTestSession 的可选项；零值即 Swift 的默认值。
type testSessionOptions struct {
	// Cloud：以用户选定的云端模型为引擎运行（云端引擎）；否则是本机引擎。两者读得到的范围相同，
	// 区别是云端引擎要有用户选定它时写下的授权。
	Cloud bool
	// Unauthorized：云端引擎还没有被用户选定（Swift 的 authorized: false）。只在 Cloud 为真时有意义。
	Unauthorized bool
	// Mode 为空时是 ModeIncremental。
	Mode Mode
	// Start、End 为零值时是 fixtureBase 与 fixtureAt(120)。
	Start, End time.Time
	// Language 为空时是简体中文。
	Language Language
	// Policy 为 nil 时是 DefaultPolicy()。
	Policy *Policy
}

// testSession 是一次"运行"：一个运行记录、一个 Writer、一套工具目录。可以分多次发出工具调用，后面的调用可以用前面结果里的标识——
// 每次调用由一个新的脚本化执行器与宿主执行，但读取记录、证据索引与写入状态是同一份。对应 Swift 测试的 Session。
type testSession struct {
	t        testing.TB
	Store    *store.Store
	RunID    string
	Ledger   *RunReadLedger
	Evidence *RunEvidenceIndex
	Writer   *Writer
	Catalog  toolloop.Catalog
	Cloud    bool
}

// newTestSession 建一次运行。options 至多给一个。
func newTestSession(t testing.TB, s *store.Store, options ...testSessionOptions) *testSession {
	t.Helper()
	var option testSessionOptions
	if len(options) > 0 {
		option = options[0]
	}
	if option.Mode == "" {
		option.Mode = ModeIncremental
	}
	if option.Start.IsZero() {
		option.Start = fixtureBase
	}
	if option.End.IsZero() {
		option.End = fixtureAt(120)
	}
	if option.Language == "" {
		option.Language = LanguageZhHans
	}
	policy := DefaultPolicy()
	if option.Policy != nil {
		policy = *option.Policy
	}
	session := &testSession{
		t: t, Store: s, RunID: fixtureUUID(), Ledger: NewRunReadLedger(), Evidence: NewRunEvidenceIndex(), Cloud: option.Cloud,
	}
	if option.Cloud && !option.Unauthorized {
		if err := s.AuthorizeCloudEngine(fixtureContext, "tester", false, fixtureBase); err != nil {
			t.Fatalf("authorize cloud engine: %v", err)
		}
	}
	start, end := option.Start, option.End
	err := s.BeginRun(fixtureContext, store.AgentRunStart{
		ID: session.RunID, Mode: string(option.Mode), RangeStart: &start, RangeEnd: &end, Executor: "scripted",
	}, fixtureBase)
	if err != nil {
		t.Fatalf("begin run: %v", err)
	}
	session.Writer = NewWriter(WriterOptions{
		Store: s, Run: RunScope{ID: session.RunID, Mode: option.Mode, Start: start, End: end, Model: "scripted"},
		Evidence: session.Evidence, Language: option.Language, Location: time.UTC, Policy: policy,
	})
	session.Catalog, err = NewCatalog(ToolEnvironment{
		Store: s, Ledger: session.Ledger, Evidence: session.Evidence, Writer: session.Writer,
		Location: time.UTC, Language: option.Language, Policy: policy,
	}, nil)
	if err != nil {
		t.Fatalf("catalog: %v", err)
	}
	return session
}

// Principal 是这次运行的访问主体（存储层的类型）。
func (s *testSession) Principal() domain.Principal {
	if s.Cloud {
		return domain.CloudEngine("tester")
	}
	return domain.OnDevice("tester")
}

// WriteToolsReady 报告写入工具是不是已经合入（不再是 tools_write_stub.go 的占位）。
// 需要写入工具的测试步骤在它为假时不执行，测试末尾用 SkipUnlessWriteToolsReady 标成跳过。
func (s *testSession) WriteToolsReady() bool {
	tool, ok := s.Catalog.Tool("upsert_activity")
	return ok && tool.Description() != "stub"
}

// SkipUnlessWriteToolsReady：写入工具还是占位时把测试标成跳过（前面已经执行的断言照常生效）。
func (s *testSession) SkipUnlessWriteToolsReady() {
	s.t.Helper()
	if !s.WriteToolsReady() {
		s.t.Skip("等写入工具合入：需要写入工具的步骤没有执行")
	}
}

// fixtureRunCalls 用脚本化的执行器走完整的工具调用路径：参数校验、访问主体、结果封装都是真实的。
// 第一轮发出全部调用，第二轮收下结果并结束。maxToolCalls 为 0 时用 agent.NewBudgets 的默认值。
func fixtureRunCalls(
	t testing.TB, catalog toolloop.Catalog, cloud bool, calls []toolloop.ScriptedCall, resultBudget, maxToolCalls, maxInvalid int,
) []toolloop.Invocation {
	t.Helper()
	var collected []toolloop.Invocation
	configuration := toolloop.DefaultScriptedConfig()
	configuration.PrincipalName = "tester"
	configuration.SendsDataOffDevice = cloud
	executor := toolloop.NewScriptedExecutor(configuration, func(_ context.Context, round int, previous []toolloop.Invocation) toolloop.Action {
		if round == 0 {
			return toolloop.Calls(calls...)
		}
		collected = append([]toolloop.Invocation(nil), previous...)
		return toolloop.FinishWith("done")
	})
	budgets := toolloop.NewBudgets(4, 100_000, 30*time.Second)
	if maxToolCalls > 0 {
		budgets.MaxToolCalls = maxToolCalls
	}
	if maxInvalid > 0 {
		budgets.MaxConsecutiveInvalidToolCalls = maxInvalid
	}
	budgets.MaxToolResultCharacters = resultBudget
	request := toolloop.RunRequest{Tools: catalog, Budgets: budgets}
	request.Hooks.Logger = slog.New(slog.NewTextHandler(io.Discard, nil))
	result := executor.Run(fixtureContext, request, nil)
	if result.Status() != toolloop.StatusCompleted {
		t.Errorf("run status = %v, want completed", result.Status())
	}
	return collected
}

// Calls 发出一批工具调用，返回各自的结果。预算与 Swift 的 Session.calls 相同（工具调用上限 200、连续无效调用上限 100）；
// resultBudget 是单条结果的字符上限（Swift 的默认值 12000）。
func (s *testSession) Calls(calls []toolloop.ScriptedCall, resultBudget int) []toolloop.Invocation {
	s.t.Helper()
	return fixtureRunCalls(s.t, s.Catalog, s.Cloud, calls, resultBudget, 200, 100)
}

// Call 发出一次工具调用（结果上限 12000 个字符）。arguments 为 nil 时是 `{}`。
func (s *testSession) Call(name string, arguments map[string]any) toolloop.Invocation {
	s.t.Helper()
	if arguments == nil {
		arguments = map[string]any{}
	}
	results := s.Calls([]toolloop.ScriptedCall{toolloop.Call(name, fixtureJSON(arguments))}, 12_000)
	if len(results) != 1 {
		s.t.Fatalf("%s: got %d results, want 1", name, len(results))
	}
	return results[0]
}

// Audit 是这次运行在审计表里的记录，按写入的先后。
func (s *testSession) Audit() []store.AgentRunWrite {
	s.t.Helper()
	writes, err := s.Store.RunWrites(fixtureContext, domain.Owner(), s.RunID)
	if err != nil {
		s.t.Fatalf("run writes: %v", err)
	}
	return writes
}

var fixtureRejectCodePattern = regexp.MustCompile(`^[a-z0-9_]{1,48}$`)

// ExpectRejected 断言一次写入被拒绝：模型得到失败说明，审计表的最后一条是这个原因代码（并且只是代码）。
func (s *testSession) ExpectRejected(invocation toolloop.Invocation, code string) {
	s.t.Helper()
	if invocation.Outcome != toolloop.OutcomeToolError {
		s.t.Errorf("outcome = %v, want tool_error: %s", invocation.Outcome, invocation.Text)
	}
	if !strings.Contains(invocation.Text, "没有写入") {
		s.t.Errorf("rejection does not say nothing was written: %s", invocation.Text)
	}
	audit := s.Audit()
	if len(audit) == 0 {
		s.t.Fatalf("no audit rows: %s", invocation.Text)
	}
	last := audit[len(audit)-1]
	if last.Accepted {
		s.t.Errorf("last audit row is accepted, want rejected")
	}
	if last.RejectReason == nil || *last.RejectReason != code {
		got := "<nil>"
		if last.RejectReason != nil {
			got = *last.RejectReason
		}
		s.t.Errorf("reject reason = %s, want %s: %s", got, code, invocation.Text)
	}
	if last.RejectReason == nil || !fixtureRejectCodePattern.MatchString(*last.RejectReason) {
		s.t.Errorf("reject reason is not a bare code")
	}
}

// ExpectAccepted 断言一次写入被接受：审计表的最后一条是接受，没有拒绝原因。
func (s *testSession) ExpectAccepted(invocation toolloop.Invocation) {
	s.t.Helper()
	if invocation.Outcome != toolloop.OutcomeOK {
		s.t.Errorf("outcome = %v, want ok: %s", invocation.Outcome, invocation.Text)
	}
	audit := s.Audit()
	if len(audit) == 0 {
		s.t.Fatalf("no audit rows: %s", invocation.Text)
	}
	last := audit[len(audit)-1]
	if !last.Accepted {
		s.t.Errorf("last audit row is rejected, want accepted: %s", invocation.Text)
	}
	if last.RejectReason != nil {
		s.t.Errorf("accepted write has a reject reason %q", *last.RejectReason)
	}
}

var (
	fixtureMemoryIDPattern   = regexp.MustCompile(`\[(m-[0-9a-f]{8})\]`)
	fixtureActivityIDPattern = regexp.MustCompile(`\[a:([0-9A-F\-]{36})\]`)
)

// fixtureMemoryID 从工具结果里取出记忆的标识（`[m-1a2b3c4d]`）。对应 memoryID(in:)。
func fixtureMemoryID(t testing.TB, invocation toolloop.Invocation) string {
	t.Helper()
	match := fixtureMemoryIDPattern.FindStringSubmatch(invocation.Text)
	if match == nil {
		t.Fatalf("no memory id in: %s", invocation.Text)
	}
	return match[1]
}

// fixtureActivityID 从工具结果里取出活动的标识（`[a:UUID]`）。对应 activityID(in:)。
func fixtureActivityID(t testing.TB, invocation toolloop.Invocation) string {
	t.Helper()
	match := fixtureActivityIDPattern.FindStringSubmatch(invocation.Text)
	if match == nil {
		t.Fatalf("no activity id in: %s", invocation.Text)
	}
	return match[1]
}

// fixtureDerivedCounts 是派生数据的行数：断言"被拒绝的写入没有留下任何改动"用。对应 DerivedCounts。可以用 == 比较。
type fixtureDerivedCounts struct {
	Activities int
	Memories   int
	Links      int
}

func fixtureCountDerived(t testing.TB, s *store.Store) fixtureDerivedCounts {
	t.Helper()
	statistics, err := s.DerivedStatistics(fixtureContext)
	if err != nil {
		t.Fatalf("derived statistics: %v", err)
	}
	return fixtureDerivedCounts{Activities: statistics.Activities, Memories: statistics.Memories, Links: statistics.Links}
}

// fixtureUnwrap 取出工具结果里放在"不可信数据"标记之间的正文；没有标记时测试失败。
// 逐字节断言工具输出时用它：宿主加在标记之外的行不属于工具的输出。
func fixtureUnwrap(t testing.TB, invocation toolloop.Invocation) string {
	t.Helper()
	text := invocation.Text
	open := strings.Index(text, toolloop.EnvelopeOpenMarker)
	closing := strings.LastIndex(text, toolloop.EnvelopeCloseMarker)
	if open < 0 || closing < open {
		t.Fatalf("no envelope in: %s", text)
	}
	body := text[open+len(toolloop.EnvelopeOpenMarker) : closing]
	// 标记与正文之间各有一个换行（agent.WrapEnvelope）。
	return strings.TrimSuffix(strings.TrimPrefix(body, "\n"), "\n")
}
