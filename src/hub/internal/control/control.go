// Package control 是设备操控（ADR-0031）：外部 Agent 的操作经这里核对授权、请用户批准、交给连着的设备执行、等回结果。
//
//   - 授权（哪个 Agent 在哪台设备上能用哪项能力）在存储里，每个操作都重新读，改动立即生效。
//   - 连着的设备、等待批准的操作、"一段时间内允许"都只在内存里：Hub 重启后没有哪个操作还算批准过。
//   - 没有界面连着、超时、连接断开，一律按拒绝处理。
//   - 一个操作至多交给设备一次。交出去之后失去联系，就报告"不知道有没有完成"，不重发。
//
// 日志只有操作的种类、设备、Agent、结果类别与耗时，不含命令、路径、屏幕内容与输出。
package control

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"log/slog"
	"slices"
	"strings"
	"sync"
	"time"

	"google.golang.org/protobuf/proto"
	"google.golang.org/protobuf/types/known/timestamppb"

	amaiv1 "github.com/Penrose0v0/Amai/src/hub/gen/amai/v1"
	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

const (
	defaultApprovalTimeout = 2 * time.Minute
	defaultLease           = 10 * time.Minute
	defaultKeepAlive       = 20 * time.Second
	// defaultAnswerGrace：设备自己的时限之外，再等它这么久交回结果。
	defaultAnswerGrace = 15 * time.Second
	// maxPendingApprovals：一个 Agent 同时最多有这么多操作等用户批准。
	maxPendingApprovals = 3
	// maxRunning：一台设备上同时最多有这么多操作（含等待批准的）。
	maxRunning = 8
)

// Options 配置 Controller。时长为零时取缺省值（测试用更短的）。
type Options struct {
	Store *store.Store
	// Logger 为 nil 时用 slog.Default()，Now 为 nil 时用 time.Now。
	Logger *slog.Logger
	Now    func() time.Time

	ApprovalTimeout, Lease, KeepAlive, AnswerGrace time.Duration
}

// Controller 是设备操控。并发安全。
type Controller struct {
	opts Options
	log  *slog.Logger
	now  func() time.Time

	mu      sync.Mutex
	closed  chan struct{}
	nodes   map[string]*node
	running map[string]*running
	// approvals 从旧到新。
	approvals []*approval
	watchers  map[*watcher]struct{}
	leases    map[permission]lease
}

// lease 是用户选过的"一段时间内允许"。
type lease struct {
	until      time.Time
	deviceName string
}

// permission 是"谁、在哪台设备上、用哪项能力"。
type permission struct {
	principal, device string
	capability        domain.DeviceCapability
}

// node 是一台连着的设备。
type node struct {
	device       string
	capabilities []domain.DeviceCapability
	shell        string
	events       chan *amaiv1.AttachResponse
	// gone 在流结束或被新的连接取代时关闭；replaced 说明是后者。
	gone     chan struct{}
	replaced bool
}

// running 是一个进行中的操作（从登记到得到结果）。
type running struct {
	permission permission
	cancel     context.CancelCauseFunc
	// node 与 reply 在交给设备之后才有。
	node  *node
	reply chan *amaiv1.CompleteRequest
}

type verdict int

const (
	denied verdict = iota
	allowed
	// unattended：没有界面连着了。
	unattended
)

type approval struct {
	view       *amaiv1.DeviceApproval
	permission permission
	decided    chan verdict
}

// watcher 是一个正在显示待批准操作的界面。
type watcher struct{ changed chan struct{} }

// New 创建 Controller。
func New(opts Options) (*Controller, error) {
	if opts.Store == nil {
		return nil, errors.New("control: a store is required")
	}
	for _, d := range []struct {
		value    *time.Duration
		fallback time.Duration
	}{
		{&opts.ApprovalTimeout, defaultApprovalTimeout}, {&opts.Lease, defaultLease},
		{&opts.KeepAlive, defaultKeepAlive}, {&opts.AnswerGrace, defaultAnswerGrace},
	} {
		if *d.value <= 0 {
			*d.value = d.fallback
		}
	}
	c := &Controller{
		opts: opts, log: opts.Logger, now: opts.Now, closed: make(chan struct{}),
		nodes: map[string]*node{}, running: map[string]*running{}, watchers: map[*watcher]struct{}{}, leases: map[permission]lease{},
	}
	if c.log == nil {
		c.log = slog.Default()
	}
	if c.now == nil {
		c.now = time.Now
	}
	return c, nil
}

// Close 结束全部常开的流与进行中的操作。在关闭传输层之前调用：它要等在途的请求结束。
func (c *Controller) Close() {
	c.mu.Lock()
	defer c.mu.Unlock()
	select {
	case <-c.closed:
		return
	default:
	}
	close(c.closed)
	for _, r := range c.running {
		r.cancel(errClosing)
	}
}

// MARK: 给 Agent

// Refused 是操作没有（或不确定有没有）完成的原因。文字是英文，直接交给 Agent。
type Refused struct {
	Message string
	// outcome 是进日志的结果类别。
	outcome string
}

func (r *Refused) Error() string { return r.Message }

func refuse(outcome, format string, args ...any) *Refused {
	return &Refused{Message: fmt.Sprintf(format, args...), outcome: outcome}
}

var (
	errChanged = errors.New("control: the grant was changed")
	errClosing = errors.New("control: the hub is closing")
)

// Decision 是 Agent 自己对一个操作的决定，只在授权方式是 domain.DeviceAgent 时有用（ADR-0033）。
// 它由 Agent 的程序给出，不在模型写的参数里。
type Decision string

const (
	// Undecided：这个 Agent 不会自己决定。按每次询问处理。
	Undecided Decision = ""
	// CanDecide：它会，但还没有决定。轮到它决定时返回 ErrAgentDecides，什么都不做。
	CanDecide Decision = "offered"
	// Decided：它按自己的权限决定了要做，需要问用户的已经问过。
	Decided Decision = "given"
)

// ErrAgentDecides：这个操作由 Agent 决定，决定之后再来一次。
var ErrAgentDecides = errors.New("control: the agent decides on this")

// Device 是一个 Agent 得到授权的一台设备。
type Device struct {
	ID, Name, Platform string
	// Granted 是用户授权给它的能力与方式。
	Granted map[domain.DeviceCapability]domain.DeviceGrantMode
	// Online 为 false 时下面两项为空。
	Online bool
	// Able 是设备现在做得到的事；Shell 是运行命令所用的 shell。
	Able  []domain.DeviceCapability
	Shell string
}

// Devices 返回这个 Agent 得到授权的设备，按登记的先后。没有任何授权时为空。
func (c *Controller) Devices(ctx context.Context, principal domain.Principal) ([]Device, error) {
	grants, err := c.opts.Store.DeviceGrants(ctx)
	if err != nil {
		return nil, err
	}
	granted := map[string]map[domain.DeviceCapability]domain.DeviceGrantMode{}
	for _, g := range grants {
		if g.Principal != principal.Identifier() {
			continue
		}
		if granted[g.DeviceID] == nil {
			granted[g.DeviceID] = map[domain.DeviceCapability]domain.DeviceGrantMode{}
		}
		granted[g.DeviceID][g.Capability] = g.Mode
	}
	if len(granted) == 0 {
		return nil, nil
	}
	registered, err := c.opts.Store.Devices(ctx)
	if err != nil {
		return nil, err
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	var out []Device
	for _, d := range registered {
		if granted[d.ID] == nil || d.RevokedAt != nil {
			continue
		}
		device := Device{ID: d.ID, Name: d.Name, Platform: d.Platform, Granted: granted[d.ID]}
		if n := c.nodes[d.ID]; n != nil {
			device.Online, device.Able, device.Shell = true, slices.Clone(n.capabilities), n.shell
		}
		out = append(out, device)
	}
	return out, nil
}

// Do 在一台设备上执行一个操作：核对授权，需要时等用户批准，交给设备，等回结果。operation 的标识与主体由这里填。
//
// 没有执行或不确定有没有完成时返回 *Refused。设备自己报告的失败不是错误，在返回值的 failure 里。
func (c *Controller) Do(ctx context.Context, principal domain.Principal, device Device, operation *amaiv1.DeviceOperation, decision Decision) (*amaiv1.CompleteRequest, error) {
	started := time.Now()
	capability, kind := capabilityOf(operation)
	result, err := c.do(ctx, permission{principal.Identifier(), device.ID, capability}, device, operation, decision)
	outcome := "ok"
	var refused *Refused
	switch {
	case errors.Is(err, ErrAgentDecides):
		outcome = "agent_decides"
	case errors.As(err, &refused):
		outcome = refused.outcome
	case err != nil:
		outcome = "error"
	case result.GetFailure() != nil:
		outcome = "device:" + strings.ToLower(strings.TrimPrefix(result.GetFailure().GetReason().String(), "DEVICE_FAILURE_REASON_"))
	}
	c.log.Info("device operation", "principal", principal.Identifier(), "device", device.ID, "kind", kind, "outcome", outcome,
		"ms", time.Since(started).Milliseconds())
	return result, err
}

func (c *Controller) do(ctx context.Context, p permission, device Device, operation *amaiv1.DeviceOperation, decision Decision) (*amaiv1.CompleteRequest, error) {
	notGranted := refuse("not_granted", "The user has not allowed %q on %s. They can change this in Amai's settings.", string(p.capability), device.Name)
	if device.Granted[p.capability] == "" {
		return nil, notGranted
	}
	operation = proto.CloneOf(operation)
	operation.Id, operation.Principal = "op-"+randomID(), p.principal

	ctx, cancel := context.WithCancelCause(ctx)
	defer cancel(nil)
	n, err := c.begin(operation.Id, &running{permission: p, cancel: cancel}, device)
	if err != nil {
		return nil, err
	}
	defer c.end(operation.Id)

	// 登记之后再读一次授权：在这之前的撤销这里看得到，在这之后的会中止已经登记的操作。
	mode, err := c.opts.Store.DeviceGrantMode(ctx, p.principal, p.device, p.capability)
	if err != nil {
		return nil, err
	}
	if mode == "" {
		return nil, notGranted
	}
	switch {
	case mode == domain.DeviceAllow, mode == domain.DeviceAgent && decision == Decided:
	case mode == domain.DeviceAgent && decision == CanDecide:
		return nil, ErrAgentDecides
	default:
		if err := c.approve(ctx, p, n, device, operation); err != nil {
			return nil, err
		}
	}
	return c.execute(ctx, n, device, operation)
}

// begin 登记一个操作：设备必须连着、做得到这件事，并且没有太多操作在进行。
func (c *Controller) begin(id string, r *running, device Device) (*node, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	select {
	case <-c.closed:
		return nil, refuse("closing", "Amai is shutting down.")
	default:
	}
	n := c.nodes[device.ID]
	if n == nil {
		return nil, refuse("offline", "%s is not connected right now, or the user has turned off remote control on it.", device.Name)
	}
	if !slices.Contains(n.capabilities, r.permission.capability) {
		return nil, refuse("unsupported", "%s cannot do this right now (%q): the platform does not support it, or a system permission is missing.",
			device.Name, string(r.permission.capability))
	}
	count := 0
	for _, other := range c.running {
		if other.permission.device == device.ID {
			count++
		}
	}
	if count >= maxRunning {
		return nil, refuse("busy", "Too many operations are in progress on %s. Wait for them to finish.", device.Name)
	}
	c.running[id] = r
	return n, nil
}

func (c *Controller) end(id string) {
	c.mu.Lock()
	defer c.mu.Unlock()
	delete(c.running, id)
}

// approve 请用户批准。返回 nil 表示可以执行。
func (c *Controller) approve(ctx context.Context, p permission, n *node, device Device, operation *amaiv1.DeviceOperation) error {
	c.mu.Lock()
	if l, ok := c.leases[p]; ok && c.now().Before(l.until) {
		c.mu.Unlock()
		return nil
	}
	if len(c.watchers) == 0 {
		c.mu.Unlock()
		return refuse("unattended", "This needs the user's approval, but Amai is not open anywhere to ask them. It was not done.")
	}
	mine := 0
	for _, other := range c.approvals {
		if other.permission.principal == p.principal {
			mine++
		}
	}
	if mine >= maxPendingApprovals {
		c.mu.Unlock()
		return refuse("too_many_approvals", "The user already has %d of your requests to decide on. Wait for them.", mine)
	}
	a := &approval{
		permission: p, decided: make(chan verdict, 1),
		view: &amaiv1.DeviceApproval{
			Id: "ap-" + randomID(), Principal: p.principal, DeviceId: device.ID, DeviceName: device.Name,
			Capability: capabilityToProto(p.capability), Operation: operation,
			ExpireTime: timestamppb.New(c.now().Add(c.opts.ApprovalTimeout)), LeaseSeconds: int32(c.leaseFor(p.capability).Seconds()),
		},
	}
	c.approvals = append(c.approvals, a)
	c.notifyLocked()
	c.mu.Unlock()
	defer c.withdraw(a)

	timer := time.NewTimer(c.opts.ApprovalTimeout)
	defer timer.Stop()
	select {
	case v := <-a.decided:
		switch v {
		case allowed:
			return nil
		case unattended:
			return refuse("unattended", "Amai was closed before the user decided. It was not done.")
		default:
			return refuse("denied", "The user denied this. It was not done. Do not try the same thing another way; ask them what they want instead.")
		}
	case <-timer.C:
		return refuse("approval_timeout", "The user did not answer in time. It was not done.")
	case <-n.gone:
		return refuse("offline", "%s disconnected before the user decided. It was not done.", device.Name)
	case <-ctx.Done():
		return c.interrupted(ctx, "It was not done.")
	}
}

// leaseFor 是这项能力可以一次允许多久；零表示只能逐次批准。
func (c *Controller) leaseFor(capability domain.DeviceCapability) time.Duration {
	if capability == domain.DeviceCommand {
		return 0
	}
	return c.opts.Lease
}

// execute 把操作交给设备，等回结果。
func (c *Controller) execute(ctx context.Context, n *node, device Device, operation *amaiv1.DeviceOperation) (*amaiv1.CompleteRequest, error) {
	reply := make(chan *amaiv1.CompleteRequest, 1)
	c.mu.Lock()
	if c.nodes[device.ID] != n {
		c.mu.Unlock()
		return nil, refuse("offline", "%s disconnected. It was not done.", device.Name)
	}
	if ctx.Err() != nil {
		c.mu.Unlock()
		return nil, c.interrupted(ctx, "It was not done.")
	}
	select {
	case n.events <- &amaiv1.AttachResponse{Event: &amaiv1.AttachResponse_Operation{Operation: operation}}:
	default:
		c.mu.Unlock()
		return nil, refuse("busy", "%s is not keeping up. It was not done.", device.Name)
	}
	r := c.running[operation.Id]
	r.node, r.reply = n, reply
	c.mu.Unlock()

	const unknown = "It is unknown whether it finished; check before trying again."
	timer := time.NewTimer(time.Duration(operation.TimeoutSeconds)*time.Second + c.opts.AnswerGrace)
	defer timer.Stop()
	select {
	case result := <-reply:
		if !answers(result, operation) {
			return nil, refuse("mismatch", "%s gave an answer that does not match the request. %s", device.Name, unknown)
		}
		return result, nil
	case <-n.gone:
		return nil, refuse("disconnected", "The connection to %s was lost. %s", device.Name, unknown)
	case <-timer.C:
		c.cancelOnDevice(n, operation.Id)
		return nil, refuse("timeout", "%s did not answer in time. %s", device.Name, unknown)
	case <-ctx.Done():
		c.cancelOnDevice(n, operation.Id)
		return nil, c.interrupted(ctx, unknown)
	}
}

// interrupted 是操作被外面中止时的回答；Agent 自己取消时原样返回 context 的错误（没有人在等回答了）。
func (c *Controller) interrupted(ctx context.Context, state string) error {
	switch context.Cause(ctx) {
	case errChanged:
		return refuse("grant_changed", "The user has just changed or withdrawn this permission. %s", state)
	case errClosing:
		return refuse("closing", "Amai is shutting down. %s", state)
	default:
		return ctx.Err()
	}
}

// cancelOnDevice 让设备中止一个 Hub 不再等的操作。送不进去说明连接已经跟不上了，流断开时设备同样会中止。
func (c *Controller) cancelOnDevice(n *node, id string) {
	select {
	case n.events <- &amaiv1.AttachResponse{Event: &amaiv1.AttachResponse_CancelOperationId{CancelOperationId: id}}:
	default:
	}
}

// MARK: 给设备

// attach 登记一台连上来的设备，取代它之前的连接。
func (c *Controller) attach(device string, capabilities []domain.DeviceCapability, shell string) *node {
	n := &node{device: device, capabilities: capabilities, shell: shell, events: make(chan *amaiv1.AttachResponse, 32), gone: make(chan struct{})}
	c.mu.Lock()
	defer c.mu.Unlock()
	if old := c.nodes[device]; old != nil {
		old.replaced = true
		close(old.gone)
	}
	c.nodes[device] = n
	return n
}

func (c *Controller) detach(n *node) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if n.replaced {
		return
	}
	delete(c.nodes, n.device)
	close(n.gone)
}

// complete 交回一个操作的结果。没有人在等它时返回 false。
func (c *Controller) complete(device string, result *amaiv1.CompleteRequest) bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	r := c.running[result.GetOperationId()]
	if r == nil || r.node == nil || r.node != c.nodes[device] || r.reply == nil {
		return false
	}
	r.reply <- result
	r.reply = nil
	return true
}

// attached 返回连着的设备，按标识。
func (c *Controller) attached() []*amaiv1.AttachedDevice {
	c.mu.Lock()
	defer c.mu.Unlock()
	out := make([]*amaiv1.AttachedDevice, 0, len(c.nodes))
	for id, n := range c.nodes {
		d := &amaiv1.AttachedDevice{DeviceId: id}
		for _, capability := range n.capabilities {
			d.Capabilities = append(d.Capabilities, capabilityToProto(capability))
		}
		out = append(out, d)
	}
	slices.SortFunc(out, func(a, b *amaiv1.AttachedDevice) int { return strings.Compare(a.DeviceId, b.DeviceId) })
	return out
}

// MARK: 给界面

func (c *Controller) watch() *watcher {
	w := &watcher{changed: make(chan struct{}, 1)}
	c.mu.Lock()
	defer c.mu.Unlock()
	c.watchers[w] = struct{}{}
	return w
}

// unwatch：最后一个界面离开时，等着的操作都按拒绝处理。
func (c *Controller) unwatch(w *watcher) {
	c.mu.Lock()
	defer c.mu.Unlock()
	delete(c.watchers, w)
	if len(c.watchers) == 0 {
		for len(c.approvals) > 0 {
			c.settleLocked(c.approvals[0], unattended)
		}
	}
}

// waiting 是界面要显示的全部：等待批准的操作，与还没到期的"一段时间内允许"。
func (c *Controller) waiting() *amaiv1.WatchApprovalsResponse {
	c.mu.Lock()
	defer c.mu.Unlock()
	out := &amaiv1.WatchApprovalsResponse{}
	for _, a := range c.approvals {
		out.Approvals = append(out.Approvals, a.view)
	}
	for p, l := range c.leases {
		if !c.now().Before(l.until) {
			delete(c.leases, p)
			continue
		}
		out.Leases = append(out.Leases, &amaiv1.DeviceLease{
			Principal: p.principal, DeviceId: p.device, DeviceName: l.deviceName, Capability: capabilityToProto(p.capability),
			ExpireTime: timestamppb.New(l.until),
		})
	}
	slices.SortFunc(out.Leases, func(a, b *amaiv1.DeviceLease) int { return a.ExpireTime.AsTime().Compare(b.ExpireTime.AsTime()) })
	return out
}

var (
	errNoApproval = errors.New("control: no such approval")
	errNoLease    = errors.New("control: this capability is approved one operation at a time")
)

// decide 记下用户的决定。
func (c *Controller) decide(id string, decision amaiv1.ApprovalDecision) error {
	c.mu.Lock()
	defer c.mu.Unlock()
	i := slices.IndexFunc(c.approvals, func(a *approval) bool { return a.view.Id == id })
	if i < 0 {
		return errNoApproval
	}
	a := c.approvals[i]
	switch decision {
	case amaiv1.ApprovalDecision_APPROVAL_DECISION_ALLOW_ONCE:
		c.settleLocked(a, allowed)
	case amaiv1.ApprovalDecision_APPROVAL_DECISION_ALLOW_FOR_A_WHILE:
		duration := c.leaseFor(a.permission.capability)
		if duration == 0 {
			return errNoLease
		}
		c.leases[a.permission] = lease{until: c.now().Add(duration), deviceName: a.view.DeviceName}
		// 同一项权限的其他请求不必再问。
		for _, other := range slices.Clone(c.approvals) {
			if other.permission == a.permission {
				c.settleLocked(other, allowed)
			}
		}
	default:
		c.settleLocked(a, denied)
	}
	return nil
}

// withdraw 撤下一个不再需要答复的请求；已经有结果时什么都不做。
func (c *Controller) withdraw(a *approval) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.settleLocked(a, denied)
}

func (c *Controller) settleLocked(a *approval, v verdict) {
	i := slices.Index(c.approvals, a)
	if i < 0 {
		return
	}
	c.approvals = slices.Delete(c.approvals, i, i+1)
	a.decided <- v
	c.notifyLocked()
}

func (c *Controller) notifyLocked() {
	for w := range c.watchers {
		select {
		case w.changed <- struct{}{}:
		default:
		}
	}
}

// granted 在一项授权改变之后调用："一段时间内允许"作废；不是改成直接执行时，进行中的操作（含等待批准的）一并中止。
// 撤销查看时输入也没有了（store.SetDeviceGrant）。
func (c *Controller) granted(p permission, mode domain.DeviceGrantMode) {
	affected := []permission{p}
	if mode == "" && p.capability == domain.DeviceView {
		affected = append(affected, permission{p.principal, p.device, domain.DeviceInput})
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	for _, p := range affected {
		delete(c.leases, p)
		for _, r := range c.running {
			if r.permission == p && mode != domain.DeviceAllow {
				r.cancel(errChanged)
			}
		}
	}
	c.notifyLocked()
}

// MARK: 契约与内部写法的对应

func capabilityOf(operation *amaiv1.DeviceOperation) (capability domain.DeviceCapability, kind string) {
	switch operation.GetAction().(type) {
	case *amaiv1.DeviceOperation_ReadContext:
		return domain.DeviceView, "read_context"
	case *amaiv1.DeviceOperation_ReadScreen:
		return domain.DeviceView, "read_screen"
	case *amaiv1.DeviceOperation_Open:
		return domain.DeviceOpen, "open"
	case *amaiv1.DeviceOperation_Run:
		return domain.DeviceCommand, "run"
	case *amaiv1.DeviceOperation_Input:
		return domain.DeviceInput, "input"
	}
	return "", "unknown"
}

// answers 报告结果的种类是不是这个操作该有的。
func answers(result *amaiv1.CompleteRequest, operation *amaiv1.DeviceOperation) bool {
	switch result.GetOutcome().(type) {
	case *amaiv1.CompleteRequest_Failure:
		return true
	case *amaiv1.CompleteRequest_Context:
		return operation.GetReadContext() != nil
	case *amaiv1.CompleteRequest_Screenshot:
		return operation.GetReadScreen() != nil || operation.GetInput() != nil
	case *amaiv1.CompleteRequest_Opened:
		return operation.GetOpen() != nil
	case *amaiv1.CompleteRequest_Run:
		return operation.GetRun() != nil
	}
	return false
}

func capabilityToProto(c domain.DeviceCapability) amaiv1.DeviceCapability {
	switch c {
	case domain.DeviceView:
		return amaiv1.DeviceCapability_DEVICE_CAPABILITY_VIEW
	case domain.DeviceOpen:
		return amaiv1.DeviceCapability_DEVICE_CAPABILITY_OPEN
	case domain.DeviceCommand:
		return amaiv1.DeviceCapability_DEVICE_CAPABILITY_COMMAND
	case domain.DeviceInput:
		return amaiv1.DeviceCapability_DEVICE_CAPABILITY_INPUT
	}
	return amaiv1.DeviceCapability_DEVICE_CAPABILITY_UNSPECIFIED
}

func capabilityFromProto(c amaiv1.DeviceCapability) domain.DeviceCapability {
	for _, capability := range []domain.DeviceCapability{domain.DeviceView, domain.DeviceOpen, domain.DeviceCommand, domain.DeviceInput} {
		if capabilityToProto(capability) == c {
			return capability
		}
	}
	return ""
}

func randomID() string {
	var raw [12]byte
	_, _ = rand.Read(raw[:]) // crypto/rand.Read 不会失败（失败时进程终止）
	return hex.EncodeToString(raw[:])
}
