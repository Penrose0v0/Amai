package control

import (
	"context"
	"errors"
	"io"
	"log/slog"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	amaiv1 "github.com/Penrose0v0/Amai/src/hub/gen/amai/v1"
	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// 这里测规则与时限（时长调短）；经真实的传输层与 MCP 的整条路径在 internal/app 的 device_control_test.go。

var agent = domain.External("mcp:agent")

type fixture struct {
	t     *testing.T
	store *store.Store
	c     *Controller
}

func newFixture(t *testing.T, opts Options) *fixture {
	t.Helper()
	t.Parallel()
	logger := slog.New(slog.NewTextHandler(io.Discard, nil))
	s, err := store.Open(context.Background(), t.TempDir(), store.Options{Logger: logger})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = s.Close() })
	for _, id := range []string{"mac", "pc"} {
		if err := s.RegisterDevice(context.Background(), store.Device{ID: id, Name: strings.ToUpper(id), Platform: "macos", Roles: []string{"sensor"}}, time.Now()); err != nil {
			t.Fatal(err)
		}
	}
	opts.Store, opts.Logger = s, logger
	c, err := New(opts)
	if err != nil {
		t.Fatal(err)
	}
	return &fixture{t: t, store: s, c: c}
}

func (f *fixture) grant(device string, capability domain.DeviceCapability, mode domain.DeviceGrantMode) {
	f.t.Helper()
	if err := f.store.SetDeviceGrant(context.Background(), agent, device, capability, mode, time.Now()); err != nil {
		f.t.Fatal(err)
	}
	f.c.granted(permission{agent.Identifier(), device, capability}, mode)
}

var everything = []domain.DeviceCapability{domain.DeviceView, domain.DeviceOpen, domain.DeviceCommand, domain.DeviceInput}

// attach 连上一台设备，按 answer 回答每个操作；answer 返回 nil 表示不回答。
func (f *fixture) attach(id string, answer func(*amaiv1.DeviceOperation) *amaiv1.CompleteRequest) (n *node, received func() []string) {
	n = f.c.attach(id, everything, "zsh")
	var mu sync.Mutex
	var log []string
	go func() {
		for {
			select {
			case <-n.gone:
				return
			case event := <-n.events:
				mu.Lock()
				if operation := event.GetOperation(); operation != nil {
					_, kind := capabilityOf(operation)
					log = append(log, kind)
				} else {
					log = append(log, "cancel")
				}
				mu.Unlock()
				if operation := event.GetOperation(); operation != nil && answer != nil {
					if result := answer(operation); result != nil {
						result.OperationId = operation.Id
						f.c.complete(id, result)
					}
				}
			}
		}
	}()
	return n, func() []string {
		mu.Lock()
		defer mu.Unlock()
		return append([]string(nil), log...)
	}
}

func (f *fixture) device(id string) Device {
	f.t.Helper()
	devices, err := f.c.Devices(context.Background(), agent)
	if err != nil {
		f.t.Fatal(err)
	}
	for _, d := range devices {
		if d.ID == id {
			return d
		}
	}
	f.t.Fatalf("%s is not among the granted devices", id)
	return Device{}
}

// do 执行一个操作，返回结果类别："ok"、拒绝的类别或错误。
func (f *fixture) do(ctx context.Context, device Device, operation *amaiv1.DeviceOperation) string {
	f.t.Helper()
	return f.decided(ctx, device, operation, Undecided)
}

func (f *fixture) decided(ctx context.Context, device Device, operation *amaiv1.DeviceOperation, decision Decision) string {
	result, err := f.c.Do(ctx, agent, device, operation, decision)
	var refused *Refused
	switch {
	case errors.Is(err, ErrAgentDecides):
		return "agent_decides"
	case errors.As(err, &refused):
		return refused.outcome
	case err != nil:
		return err.Error()
	case result.GetFailure() != nil:
		return result.GetFailure().GetReason().String()
	}
	return "ok"
}

func run(command string) *amaiv1.DeviceOperation {
	return &amaiv1.DeviceOperation{TimeoutSeconds: 1, Action: &amaiv1.DeviceOperation_Run{Run: &amaiv1.RunAction{Command: command}}}
}

func look() *amaiv1.DeviceOperation {
	return &amaiv1.DeviceOperation{TimeoutSeconds: 1, Action: &amaiv1.DeviceOperation_ReadScreen{ReadScreen: &amaiv1.ReadScreenAction{}}}
}

func click() *amaiv1.DeviceOperation {
	return &amaiv1.DeviceOperation{TimeoutSeconds: 1, Action: &amaiv1.DeviceOperation_Input{Input: &amaiv1.InputAction{ScreenshotId: "s"}}}
}

func succeed(operation *amaiv1.DeviceOperation) *amaiv1.CompleteRequest {
	if operation.GetRun() != nil {
		return &amaiv1.CompleteRequest{Outcome: &amaiv1.CompleteRequest_Run{Run: &amaiv1.RunResult{}}}
	}
	return &amaiv1.CompleteRequest{Outcome: &amaiv1.CompleteRequest_Screenshot{Screenshot: &amaiv1.DeviceScreenshot{Id: "s"}}}
}

func eventually(t *testing.T, what string, condition func() bool) {
	t.Helper()
	for deadline := time.Now().Add(5 * time.Second); time.Now().Before(deadline); time.Sleep(2 * time.Millisecond) {
		if condition() {
			return
		}
	}
	t.Fatalf("timed out waiting for %s", what)
}

func want(t *testing.T, what, got, want string) {
	t.Helper()
	if got != want {
		t.Fatalf("%s: got %q, want %q", what, got, want)
	}
}

// decideNext 等下一个待批准的操作出现，作出决定，返回它。
func (f *fixture) decideNext(decision amaiv1.ApprovalDecision) *amaiv1.DeviceApproval {
	f.t.Helper()
	var next *amaiv1.DeviceApproval
	eventually(f.t, "an approval", func() bool {
		if approvals := f.c.waiting().Approvals; len(approvals) > 0 {
			next = approvals[0]
		}
		return next != nil
	})
	if err := f.c.decide(next.Id, decision); err != nil {
		f.t.Fatal(err)
	}
	return next
}

// 没有授权、不在线、做不到、没有界面：都不执行，也不会交给设备。
func TestDo_RefusesWithoutAskingWhenItCannotRun(t *testing.T) {
	f := newFixture(t, Options{})
	ctx := context.Background()
	if devices, err := f.c.Devices(ctx, agent); err != nil || len(devices) != 0 {
		t.Fatalf("devices without grants: %v %v", devices, err)
	}
	f.grant("mac", domain.DeviceView, domain.DeviceAllow)
	if devices, _ := f.c.Devices(ctx, domain.External("mcp:someone-else")); len(devices) != 0 {
		t.Fatalf("another client sees %v", devices)
	}
	want(t, "offline", f.do(ctx, f.device("mac"), look()), "offline")
	n, received := f.attach("mac", succeed)
	want(t, "granted and online", f.do(ctx, f.device("mac"), look()), "ok")
	want(t, "a capability that was not granted", f.do(ctx, f.device("mac"), run("ls")), "not_granted")
	f.grant("mac", domain.DeviceCommand, domain.DeviceAsk)
	want(t, "nobody to ask", f.do(ctx, f.device("mac"), run("ls")), "unattended")

	// 授权列表是调用之前读的；真正执行时以存储里现在的为准。
	before := f.device("mac")
	f.grant("mac", domain.DeviceView, "")
	want(t, "revoked after listing", f.do(ctx, before, look()), "not_granted")

	f.c.detach(n)
	f.c.attach("mac", []domain.DeviceCapability{domain.DeviceView}, "")
	want(t, "a capability the device lacks", f.do(ctx, f.device("mac"), run("ls")), "unsupported")
	want(t, "what reached the device", strings.Join(received(), " "), "read_screen")
}

// asks 执行一个操作，看它是直接有了结果，还是停下来问用户（问就撤回，返回 "asks"）。
func (f *fixture) asks(device string, operation *amaiv1.DeviceOperation) string {
	f.t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	outcome := make(chan string, 1)
	go func() { outcome <- f.do(ctx, f.device(device), operation) }()
	for {
		select {
		case result := <-outcome:
			return result
		case <-time.After(2 * time.Millisecond):
			if len(f.c.waiting().Approvals) > 0 {
				cancel()
				<-outcome
				return "asks"
			}
		}
	}
}

// 由 Agent 决定：它决定了才执行，不需要界面开着。不会自己决定的 Agent 仍由用户批准；它说决定了，也只在这种授权方式下算数。
func TestDo_LeavesTheDecisionToTheAgent(t *testing.T) {
	f := newFixture(t, Options{})
	ctx := context.Background()
	f.grant("mac", domain.DeviceCommand, domain.DeviceAgent)
	want(t, "offline comes first", f.decided(ctx, f.device("mac"), run("ls"), CanDecide), "offline")
	_, received := f.attach("mac", succeed)
	want(t, "it has to decide", f.decided(ctx, f.device("mac"), run("ls"), CanDecide), "agent_decides")
	want(t, "an agent that cannot, with nobody to ask", f.do(ctx, f.device("mac"), run("ls")), "unattended")
	if got := received(); len(got) != 0 {
		t.Fatalf("the device got %v before anybody decided", got)
	}
	want(t, "it decided", f.decided(ctx, f.device("mac"), run("ls"), Decided), "ok")
	f.c.watch()
	want(t, "an agent that cannot", f.asks("mac", run("ls")), "asks")
	want(t, "another capability", f.decided(ctx, f.device("mac"), look(), Decided), "not_granted")

	f.grant("mac", domain.DeviceCommand, domain.DeviceAsk)
	for _, decision := range []Decision{CanDecide, Decided} {
		ctx, cancel := context.WithCancel(ctx)
		outcome := make(chan string, 1)
		go func() { outcome <- f.decided(ctx, f.device("mac"), run("ls"), decision) }()
		eventually(t, "the question to the user", func() bool { return len(f.c.waiting().Approvals) == 1 })
		cancel()
		<-outcome
	}
	want(t, "what reached the device", strings.Join(received(), " "), "run")
}

// 没有人答复时到期就算拒绝。
func TestDo_ApprovalTimesOut(t *testing.T) {
	f := newFixture(t, Options{ApprovalTimeout: 20 * time.Millisecond})
	f.grant("mac", domain.DeviceCommand, domain.DeviceAsk)
	_, received := f.attach("mac", succeed)
	f.c.watch()
	want(t, "no answer", f.do(context.Background(), f.device("mac"), run("ls")), "approval_timeout")
	if len(f.c.waiting().Approvals) != 0 || len(received()) != 0 {
		t.Fatal("the request is still there, or reached the device")
	}
}

// 批准一次只管这一次；批准的内容就是交给设备的内容；拒绝、界面离开都不执行。
func TestDo_AsksEachTime(t *testing.T) {
	f := newFixture(t, Options{})
	f.grant("mac", domain.DeviceCommand, domain.DeviceAsk)
	var got []*amaiv1.DeviceOperation
	_, received := f.attach("mac", func(operation *amaiv1.DeviceOperation) *amaiv1.CompleteRequest {
		got = append(got, operation)
		return succeed(operation)
	})
	w := f.c.watch()
	device, ctx := f.device("mac"), context.Background()
	outcome := make(chan string, 1)
	start := func(command string) { go func() { outcome <- f.do(ctx, device, run(command)) }() }

	start("uname -a")
	shown := f.decideNext(amaiv1.ApprovalDecision_APPROVAL_DECISION_ALLOW_ONCE)
	want(t, "allowed", <-outcome, "ok")
	if shown.GetOperation().GetRun().GetCommand() != "uname -a" || shown.GetDeviceName() != "MAC" || shown.GetPrincipal() != "external:mcp:agent" ||
		shown.GetLeaseSeconds() != 0 || shown.GetCapability() != amaiv1.DeviceCapability_DEVICE_CAPABILITY_COMMAND {
		t.Fatalf("shown %v", shown)
	}
	if len(got) != 1 || got[0] != shown.GetOperation() {
		t.Fatalf("the device got %v, the user approved %v", got, shown.GetOperation())
	}

	start("ls")
	f.decideNext(amaiv1.ApprovalDecision_APPROVAL_DECISION_DENY)
	want(t, "denied", <-outcome, "denied")

	start("ls")
	var id string
	eventually(t, "the approval", func() bool {
		if a := f.c.waiting().Approvals; len(a) == 1 {
			id = a[0].Id
		}
		return id != ""
	})
	// 命令没有"一段时间内允许"。
	if err := f.c.decide(id, amaiv1.ApprovalDecision_APPROVAL_DECISION_ALLOW_FOR_A_WHILE); err != errNoLease {
		t.Fatalf("a lease for commands: %v", err)
	}
	if err := f.c.decide(id, amaiv1.ApprovalDecision_APPROVAL_DECISION_UNSPECIFIED); err != nil {
		t.Fatal(err)
	}
	want(t, "an empty decision", <-outcome, "denied")
	if err := f.c.decide(id, amaiv1.ApprovalDecision_APPROVAL_DECISION_ALLOW_ONCE); err != errNoApproval {
		t.Fatalf("deciding twice: %v", err)
	}

	start("ls")
	eventually(t, "the approval", func() bool { return len(f.c.waiting().Approvals) == 1 })
	f.c.unwatch(w)
	want(t, "the last window closed", <-outcome, "unattended")
	want(t, "what reached the device", strings.Join(received(), " "), "run")
}

// "一段时间内允许"只对同一个 Agent、同一台设备、同一项能力有效；到期、授权改动之后重新询问。
func TestDo_Leases(t *testing.T) {
	var ahead atomic.Int64
	f := newFixture(t, Options{Now: func() time.Time { return time.Now().Add(time.Duration(ahead.Load())) }})
	for _, device := range []string{"mac", "pc"} {
		f.grant(device, domain.DeviceView, domain.DeviceAsk)
		f.grant(device, domain.DeviceInput, domain.DeviceAsk)
		f.attach(device, succeed)
	}
	f.c.watch()
	outcome := make(chan string, 2)
	allow := func(requests int) {
		t.Helper()
		for range requests {
			go func() { outcome <- f.do(context.Background(), f.device("mac"), look()) }()
		}
		eventually(t, "the approvals", func() bool { return len(f.c.waiting().Approvals) == requests })
		f.decideNext(amaiv1.ApprovalDecision_APPROVAL_DECISION_ALLOW_FOR_A_WHILE)
		for range requests {
			want(t, "allowed for a while", <-outcome, "ok")
		}
	}
	// 两个同时等着：答一次，两个都放行。
	allow(2)
	want(t, "within the lease", f.asks("mac", look()), "ok")
	if leases := f.c.waiting().Leases; len(leases) != 1 || leases[0].GetDeviceName() != "MAC" || leases[0].GetCapability() != amaiv1.DeviceCapability_DEVICE_CAPABILITY_VIEW {
		t.Fatalf("leases %v", leases)
	}
	want(t, "another capability", f.asks("mac", click()), "asks")
	want(t, "another device", f.asks("pc", look()), "asks")

	// 用同样的授权再写一次就是停止。
	f.grant("mac", domain.DeviceView, domain.DeviceAsk)
	want(t, "after stopping", f.asks("mac", look()), "asks")

	allow(1)
	ahead.Store(int64(defaultLease - time.Minute))
	want(t, "shortly before it expires", f.asks("mac", look()), "ok")
	ahead.Store(int64(defaultLease + time.Minute))
	want(t, "after it expired", f.asks("mac", look()), "asks")
	if leases := f.c.waiting().Leases; len(leases) != 0 {
		t.Fatalf("leases %v", leases)
	}
}

// 交给设备之后失去联系：报告不知道有没有完成，不重发；设备迟到的回答没有人要。
func TestDo_NeverRepeatsAnOperation(t *testing.T) {
	f := newFixture(t, Options{AnswerGrace: 50 * time.Millisecond})
	f.grant("mac", domain.DeviceView, domain.DeviceAllow)
	ids := make(chan string, 8)
	answer := func(operation *amaiv1.DeviceOperation) *amaiv1.CompleteRequest { ids <- operation.Id; return nil }
	n, received := f.attach("mac", answer)
	ctx := context.Background()
	outcome := make(chan string, 1)

	quick := look() // 时限为 0：只等 AnswerGrace
	quick.TimeoutSeconds = 0
	want(t, "no answer", f.do(ctx, f.device("mac"), quick), "timeout")
	eventually(t, "the cancellation", func() bool { return strings.Join(received(), " ") == "read_screen cancel" })
	if f.c.complete("mac", &amaiv1.CompleteRequest{OperationId: <-ids, Outcome: succeed(look()).Outcome}) {
		t.Fatal("a late answer was accepted")
	}

	go func() { outcome <- f.do(ctx, f.device("mac"), look()) }()
	eventually(t, "the operation", func() bool { return len(received()) == 3 })
	_, again := f.attach("mac", succeed)
	want(t, "the device attached again", <-outcome, "disconnected")
	select {
	case <-n.gone:
	default:
		t.Fatal("the old connection is still in use")
	}
	f.c.detach(n) // 旧的流这时才结束：不影响新的
	want(t, "the new connection", f.do(ctx, f.device("mac"), look()), "ok")
	want(t, "what the new connection got", strings.Join(again(), " "), "read_screen")

	// 别的设备不能代答。
	<-ids
	f.attach("mac", answer)
	f.attach("pc", nil)
	go func() { outcome <- f.do(ctx, f.device("mac"), quick) }()
	if f.c.complete("pc", &amaiv1.CompleteRequest{OperationId: <-ids, Outcome: succeed(look()).Outcome}) {
		t.Fatal("another device answered")
	}
	want(t, "only the wrong device answered", <-outcome, "timeout")
}

// Agent 不再等、用户撤销授权、Hub 关闭：等批准的撤下，正在执行的让设备中止。
func TestDo_StopsWhenTheGrantOrTheAgentGoesAway(t *testing.T) {
	f := newFixture(t, Options{})
	f.grant("mac", domain.DeviceView, domain.DeviceAllow)
	f.grant("mac", domain.DeviceInput, domain.DeviceAsk)
	f.grant("mac", domain.DeviceCommand, domain.DeviceAsk)
	_, received := f.attach("mac", nil)
	f.c.watch()
	outcome := make(chan string, 1)

	ctx, cancel := context.WithCancel(context.Background())
	go func() { outcome <- f.do(ctx, f.device("mac"), run("sleep 100")) }()
	eventually(t, "the approval", func() bool { return len(f.c.waiting().Approvals) == 1 })
	cancel()
	want(t, "the agent gave up waiting", <-outcome, "context canceled")
	if len(f.c.waiting().Approvals) != 0 {
		t.Fatal("the approval is still shown")
	}

	ctx, cancel = context.WithCancel(context.Background())
	go func() { outcome <- f.do(ctx, f.device("mac"), look()) }()
	eventually(t, "the operation", func() bool { return len(received()) == 1 })
	cancel()
	want(t, "the agent gave up", <-outcome, "context canceled")
	eventually(t, "the cancellation", func() bool { return strings.Join(received(), " ") == "read_screen cancel" })

	// 撤销查看：输入以它为前提，等着批准的点击也不再有效。
	go func() { outcome <- f.do(context.Background(), f.device("mac"), click()) }()
	eventually(t, "the approval", func() bool { return len(f.c.waiting().Approvals) == 1 })
	f.grant("mac", domain.DeviceView, "")
	want(t, "revoked while waiting", <-outcome, "grant_changed")

	go func() { outcome <- f.do(context.Background(), f.device("mac"), run("ls")) }()
	eventually(t, "the approval", func() bool { return len(f.c.waiting().Approvals) == 1 })
	f.c.Close()
	f.c.Close()
	want(t, "the hub closed", <-outcome, "closing")
	want(t, "after closing", f.do(context.Background(), f.device("mac"), run("ls")), "closing")
}

// 一个 Agent 不能用请求淹没用户，也不能占满一台设备。
func TestDo_Limits(t *testing.T) {
	f := newFixture(t, Options{})
	f.grant("mac", domain.DeviceCommand, domain.DeviceAsk)
	f.attach("mac", nil)
	f.c.watch()
	ctx, cancel := context.WithCancel(context.Background())
	outcomes := make(chan string, maxRunning)
	for range maxPendingApprovals {
		go func() { outcomes <- f.do(ctx, f.device("mac"), run("ls")) }()
	}
	eventually(t, "the approvals", func() bool { return len(f.c.waiting().Approvals) == maxPendingApprovals })
	want(t, "one more", f.do(ctx, f.device("mac"), run("ls")), "too_many_approvals")
	for range maxPendingApprovals {
		f.decideNext(amaiv1.ApprovalDecision_APPROVAL_DECISION_ALLOW_ONCE)
	}
	cancel()
	for range maxPendingApprovals {
		<-outcomes
	}

	f.grant("mac", domain.DeviceView, domain.DeviceAllow)
	ctx, cancel = context.WithCancel(context.Background())
	for range maxRunning {
		go func() { outcomes <- f.do(ctx, f.device("mac"), look()) }()
	}
	eventually(t, "the device to be busy", func() bool {
		f.c.mu.Lock()
		defer f.c.mu.Unlock()
		return len(f.c.running) == maxRunning
	})
	want(t, "a busy device", f.do(ctx, f.device("mac"), look()), "busy")
	cancel()
	for range maxRunning {
		<-outcomes
	}
}

// 回答的种类对不上时不交给 Agent。
func TestDo_RejectsAnAnswerOfAnotherKind(t *testing.T) {
	f := newFixture(t, Options{})
	f.grant("mac", domain.DeviceView, domain.DeviceAllow)
	f.attach("mac", func(*amaiv1.DeviceOperation) *amaiv1.CompleteRequest {
		return &amaiv1.CompleteRequest{Outcome: &amaiv1.CompleteRequest_Run{Run: &amaiv1.RunResult{Stdout: "x"}}}
	})
	want(t, "outcome", f.do(context.Background(), f.device("mac"), look()), "mismatch")
}
