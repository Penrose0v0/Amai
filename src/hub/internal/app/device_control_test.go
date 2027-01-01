package app

import (
	"context"
	"encoding/json"
	"net/http"
	"slices"
	"strings"
	"testing"
	"time"

	"connectrpc.com/connect"
	"github.com/modelcontextprotocol/go-sdk/mcp"
	"google.golang.org/protobuf/types/known/timestamppb"

	amaiv1 "github.com/Penrose0v0/Amai/src/hub/gen/amai/v1"
	"github.com/Penrose0v0/Amai/src/hub/gen/amai/v1/amaiv1connect"
	"github.com/Penrose0v0/Amai/src/hub/internal/app/apptest"
	"github.com/Penrose0v0/Amai/src/hub/internal/auth"
	"github.com/Penrose0v0/Amai/src/hub/internal/mcpserver"
)

// 设备操控（ADR-0031）的整条路径：外部 Agent 经 TLS 上的 MCP 调用工具，Hub 问用户，设备经 Attach 的流收到操作并交回结果。
// 规则与时限的细节在 internal/control 的测试里。

func (th *testHub) deviceControl(e apptest.Endpoint, token string) amaiv1connect.DeviceControlServiceClient {
	// 常开的流：不用带总时限的客户端。
	client := &http.Client{Transport: e.HTTP.Transport}
	return amaiv1connect.NewDeviceControlServiceClient(client, e.BaseURL, connect.WithInterceptors(headerInterceptor{token}))
}

type bearerTransport struct {
	token string
	next  http.RoundTripper
}

func (b bearerTransport) RoundTrip(r *http.Request) (*http.Response, error) {
	r = r.Clone(r.Context())
	r.Header.Set("Authorization", "Bearer "+b.token)
	return b.next.RoundTrip(r)
}

// agent 打开对外 MCP 的总开关，用官方 SDK 的客户端经 TLS 连上 Hub 的 MCP 端点。
func (th *testHub) agent(client string) *mcp.ClientSession {
	th.t.Helper()
	th.setMCP(true)
	token, _, err := th.hub.Store.IssueMCPToken(ctxBg, client, "", time.Now())
	if err != nil {
		th.t.Fatal(err)
	}
	session, err := mcp.NewClient(&mcp.Implementation{Name: "tests", Version: "1"}, nil).Connect(ctxBg, &mcp.StreamableClientTransport{
		Endpoint: th.remote.BaseURL + mcpserver.EndpointPath, MaxRetries: -1, DisableStandaloneSSE: true,
		HTTPClient: &http.Client{Transport: bearerTransport{token, th.remote.HTTP.Transport}},
	}, nil)
	if err != nil {
		th.t.Fatal(err)
	}
	th.t.Cleanup(func() { _ = session.Close() })
	return session
}

func (th *testHub) setMCP(enabled bool) {
	th.t.Helper()
	body, _ := json.Marshal(map[string]bool{"mcp_enabled": enabled})
	if status, data, err := th.local.Do(http.MethodPatch, "/v1/admin/host-settings", th.localToken, "application/json", body); err != nil || status != http.StatusOK {
		th.t.Fatalf("mcp switch: %d %s %v", status, data, err)
	}
}

// callTool 返回工具的文字结果与是否出错。
func callTool(t *testing.T, ctx context.Context, session *mcp.ClientSession, name string, args map[string]any) (*mcp.CallToolResult, string) {
	t.Helper()
	result, err := session.CallTool(ctx, &mcp.CallToolParams{Name: name, Arguments: args})
	if err != nil {
		t.Fatalf("%s: %v", name, err)
	}
	return result, result.Content[0].(*mcp.TextContent).Text
}

func toolNames(t *testing.T, session *mcp.ClientSession) []string {
	t.Helper()
	list, err := session.ListTools(ctxBg, nil)
	if err != nil {
		t.Fatal(err)
	}
	var names []string
	for _, tool := range list.Tools {
		names = append(names, tool.Name)
	}
	return names
}

// attach 以一台设备的身份连上来，把收到的操作放进 channel；第一条心跳到了才返回。
func attach(t *testing.T, client amaiv1connect.DeviceControlServiceClient, capabilities ...amaiv1.DeviceCapability) (operations chan *amaiv1.DeviceOperation, cancelled chan string, ended chan error, stop func()) {
	t.Helper()
	ctx, cancel := context.WithCancel(ctxBg)
	t.Cleanup(cancel)
	stream, err := client.Attach(ctx, connect.NewRequest(&amaiv1.AttachRequest{Capabilities: capabilities, Shell: "zsh"}))
	if err != nil || !stream.Receive() || stream.Msg().GetKeepAlive() == nil {
		t.Fatalf("attach: %v %v", err, stream.Err())
	}
	operations, cancelled, ended = make(chan *amaiv1.DeviceOperation, 8), make(chan string, 8), make(chan error, 1)
	go func() {
		for stream.Receive() {
			if operation := stream.Msg().GetOperation(); operation != nil {
				operations <- operation
			} else if id := stream.Msg().GetCancelOperationId(); id != "" {
				cancelled <- id
			}
		}
		ended <- stream.Err()
	}()
	return operations, cancelled, ended, cancel
}

const (
	canView    = amaiv1.DeviceCapability_DEVICE_CAPABILITY_VIEW
	canOpen    = amaiv1.DeviceCapability_DEVICE_CAPABILITY_OPEN
	canCommand = amaiv1.DeviceCapability_DEVICE_CAPABILITY_COMMAND
	canInput   = amaiv1.DeviceCapability_DEVICE_CAPABILITY_INPUT
	modeNone   = amaiv1.DeviceGrantMode_DEVICE_GRANT_MODE_UNSPECIFIED
	modeAsk    = amaiv1.DeviceGrantMode_DEVICE_GRANT_MODE_ASK
	modeAllow  = amaiv1.DeviceGrantMode_DEVICE_GRANT_MODE_ALLOW
	modeAgent  = amaiv1.DeviceGrantMode_DEVICE_GRANT_MODE_AGENT
)

func grant(client amaiv1connect.DeviceControlServiceClient, device string, capability amaiv1.DeviceCapability, mode amaiv1.DeviceGrantMode) error {
	_, err := client.SetDeviceGrant(ctxBg, connect.NewRequest(&amaiv1.SetDeviceGrantRequest{
		Grant: &amaiv1.DeviceGrant{Principal: "external:mcp:amai-agent", DeviceId: device, Capability: capability, Mode: mode},
	}))
	return err
}

func receive[T any](t *testing.T, what string, from <-chan T) T {
	t.Helper()
	select {
	case value := <-from:
		return value
	case <-time.After(10 * time.Second):
		t.Fatalf("timed out waiting for %s", what)
		panic("unreachable")
	}
}

func TestDeviceControl_FromTheAgentToTheDeviceAndBack(t *testing.T) {
	th := startHub(t, nil)
	const canary = "CANARY-DEVICE-7731"
	mac, macToken := th.pairDevice(auth.RoleSensor, auth.RoleOwner)
	device := th.deviceControl(th.remote, macToken)
	ui := th.deviceControl(th.local, th.localToken)
	session := th.agent("amai-agent")

	// 没有授权：看不到设备工具，调用时与不存在的工具一样。
	if names := toolNames(t, session); len(names) != 6 || slices.Contains(names, "run_command") {
		t.Fatalf("tools without a grant: %v", names)
	}
	if result, text := callTool(t, ctxBg, session, "run_command", map[string]any{"command": "ls"}); !result.IsError || text != "Unknown tool run_command" {
		t.Fatalf("without a grant: %q", text)
	}

	for capability, mode := range map[amaiv1.DeviceCapability]amaiv1.DeviceGrantMode{canView: modeAllow, canCommand: modeAsk, canOpen: modeAsk} {
		if err := grant(ui, mac.ID, capability, mode); err != nil {
			t.Fatal(err)
		}
	}
	if names := toolNames(t, session); len(names) != 12 {
		t.Fatalf("tools with a grant: %v", names)
	}
	if names := toolNames(t, th.agent("another")); len(names) != 6 {
		t.Fatalf("another client's tools: %v", names)
	}
	if result, text := callTool(t, ctxBg, session, "get_current_context", nil); !result.IsError || !strings.Contains(text, "not connected") {
		t.Fatalf("offline: %q", text)
	}

	operations, _, _, _ := attach(t, device, canView, canOpen, canCommand)
	_, listed := callTool(t, ctxBg, session, "list_devices", nil)
	var devices struct {
		Devices []struct {
			ID, Name, Shell string
			Online          bool
			Can             map[string]string
		}
	}
	if err := json.Unmarshal([]byte(listed), &devices); err != nil || len(devices.Devices) != 1 || !devices.Devices[0].Online ||
		devices.Devices[0].ID != mac.ID || devices.Devices[0].Shell != "zsh" || devices.Devices[0].Can["view"] != "allow" || devices.Devices[0].Can["command"] != "ask" {
		t.Fatalf("list_devices: %s", listed)
	}

	// 实时上下文：直接执行；文字再过一遍外发闸门。
	go func() {
		operation := <-operations
		_, _ = device.Complete(ctxBg, connect.NewRequest(&amaiv1.CompleteRequest{OperationId: operation.GetId(), Outcome: &amaiv1.CompleteRequest_Context{
			Context: &amaiv1.ScreenContext{
				CaptureTime: timestamppb.New(time.Unix(1_800_000_000, 0)), TimeZone: "Asia/Tokyo",
				Focus:      &amaiv1.AssistantFocus{AppName: new("Safari"), WindowTitle: new("路线图"), SelectedText: new(canary)},
				ScreenText: new("第一行\npassword: hunter2-" + canary),
			},
		}}))
	}()
	_, text := callTool(t, ctxBg, session, "get_current_context", nil)
	var seen map[string]any
	if err := json.Unmarshal([]byte(text), &seen); err != nil || seen["app"] != "Safari" || seen["window_title"] != "路线图" || seen["selected_text"] != canary ||
		seen["time"] != "2027-01-15T17:00:00+09:00" || !strings.Contains(seen["window_text"].(string), "第一行") || strings.Contains(text, "hunter2") {
		t.Fatalf("get_current_context: %s", text)
	}

	// 命令：没有界面连着时不执行。
	if result, text := callTool(t, ctxBg, session, "run_command", map[string]any{"command": "ls"}); !result.IsError || !strings.Contains(text, "not open anywhere") {
		t.Fatalf("nobody to ask: %q", text)
	}
	watch, err := ui.WatchApprovals(ctxBg, connect.NewRequest(&amaiv1.WatchApprovalsRequest{}))
	if err != nil || !watch.Receive() || len(watch.Msg().GetApprovals()) != 0 {
		t.Fatalf("watch: %v %v", err, watch.Err())
	}
	type answer struct {
		result *mcp.CallToolResult
		text   string
	}
	answers := make(chan answer, 1)
	command := "echo " + canary
	go func() {
		result, text := callTool(t, ctxBg, session, "run_command", map[string]any{"device": "测试设备", "command": command, "timeout_seconds": 5})
		answers <- answer{result, text}
	}()
	if !watch.Receive() || len(watch.Msg().GetApprovals()) != 1 {
		t.Fatalf("the approval did not arrive: %v", watch.Err())
	}
	approval := watch.Msg().GetApprovals()[0]
	if approval.GetOperation().GetRun().GetCommand() != command || approval.GetDeviceId() != mac.ID || approval.GetDeviceName() != "测试设备" ||
		approval.GetPrincipal() != "external:mcp:amai-agent" || approval.GetLeaseSeconds() != 0 {
		t.Fatalf("approval %v", approval)
	}
	select {
	case operation := <-operations:
		t.Fatalf("the device got %v before the user decided", operation)
	case <-time.After(100 * time.Millisecond):
	}
	decide := func(decision amaiv1.ApprovalDecision) error {
		_, err := ui.DecideApproval(ctxBg, connect.NewRequest(&amaiv1.DecideApprovalRequest{ApprovalId: approval.GetId(), Decision: decision}))
		return err
	}
	if err := decide(amaiv1.ApprovalDecision_APPROVAL_DECISION_ALLOW_FOR_A_WHILE); code(err) != connect.CodeInvalidArgument {
		t.Fatalf("a lease for a command: %v", err)
	}
	if err := decide(amaiv1.ApprovalDecision_APPROVAL_DECISION_ALLOW_ONCE); err != nil {
		t.Fatal(err)
	}
	operation := receive(t, "the operation", operations)
	if operation.GetRun().GetCommand() != command || operation.GetTimeoutSeconds() != 5 || operation.GetId() != approval.GetOperation().GetId() {
		t.Fatalf("operation %v", operation)
	}
	if _, err := device.Complete(ctxBg, connect.NewRequest(&amaiv1.CompleteRequest{OperationId: operation.GetId(), Outcome: &amaiv1.CompleteRequest_Run{
		Run: &amaiv1.RunResult{ExitCode: new(int32(3)), Stdout: canary + "\n", Stderr: "warning"},
	}})); err != nil {
		t.Fatal(err)
	}
	got := receive(t, "the answer", answers)
	if got.result.IsError || !strings.Contains(got.text, canary) || !strings.Contains(got.text, `"exit_code" : 3`) {
		t.Fatalf("run_command: %s", got.text)
	}
	if err := decide(amaiv1.ApprovalDecision_APPROVAL_DECISION_DENY); code(err) != connect.CodeNotFound {
		t.Fatalf("deciding twice: %v", err)
	}

	// 由 Agent 决定：约定在 _meta 里，它决定之后才到设备；用户不会再被问。
	if err := grant(ui, mac.ID, canCommand, modeAgent); err != nil {
		t.Fatal(err)
	}
	decided := func(decision string) *mcp.CallToolResult {
		t.Helper()
		result, err := session.CallTool(ctxBg, &mcp.CallToolParams{Meta: mcp.Meta{"amai/decision": decision}, Name: "run_command", Arguments: map[string]any{"command": command}})
		if err != nil {
			t.Fatal(err)
		}
		return result
	}
	if result := decided("offered"); !result.IsError || result.Meta["amai/decision"] != "needed" || result.Meta["amai/device"] != "测试设备" {
		t.Fatalf("the agent has to decide: %+v", result)
	}
	go func() {
		operation := <-operations
		_, _ = device.Complete(ctxBg, connect.NewRequest(&amaiv1.CompleteRequest{OperationId: operation.GetId(),
			Outcome: &amaiv1.CompleteRequest_Run{Run: &amaiv1.RunResult{ExitCode: new(int32(0))}}}))
	}()
	if result := decided("given"); result.IsError || result.Meta["amai/decision"] != nil {
		t.Fatalf("the agent decided: %+v", result)
	}

	// 对外 MCP 的总开关也管设备工具。
	th.setMCP(false)
	if result, text := callTool(t, ctxBg, session, "get_current_context", nil); !result.IsError || !strings.Contains(text, "turned off") {
		t.Fatalf("with MCP turned off: %q", text)
	}
	th.setMCP(true)

	// 现状与授权：给设置页。
	state, err := ui.GetDeviceControl(ctxBg, connect.NewRequest(&amaiv1.GetDeviceControlRequest{}))
	if err != nil || len(state.Msg.GetAttached()) != 1 || state.Msg.GetAttached()[0].GetDeviceId() != mac.ID || len(state.Msg.GetAttached()[0].GetCapabilities()) != 3 ||
		len(state.Msg.GetGrants()) != 3 {
		t.Fatalf("GetDeviceControl: %v %v", state, err)
	}

	// 日志里有操作的种类与结果，没有内容。
	logs := th.logs.String()
	for _, expected := range []string{`"kind":"run"`, `"outcome":"unattended"`, `"outcome":"agent_decides"`, `"outcome":"ok"`, `"kind":"read_context"`} {
		if !strings.Contains(logs, expected) {
			t.Fatalf("the log is missing %s", expected)
		}
	}
	if strings.Contains(logs, canary) || strings.Contains(logs, "测试设备") {
		t.Fatal("the log contains what was run or read")
	}
}

// Agent 中断这一轮（取消工具调用）：设备收到取消。设备断开：Agent 得到"不知道有没有完成"。
func TestDeviceControl_CancellationAndDisconnection(t *testing.T) {
	th := startHub(t, nil)
	mac, macToken := th.pairDevice(auth.RoleSensor)
	if err := grant(th.deviceControl(th.local, th.localToken), mac.ID, canView, modeAllow); err != nil {
		t.Fatal(err)
	}
	device, session := th.deviceControl(th.remote, macToken), th.agent("amai-agent")
	operations, cancelled, _, stop := attach(t, device, canView)

	ctx, cancel := context.WithCancel(ctxBg)
	done := make(chan error, 1)
	go func() {
		_, err := session.CallTool(ctx, &mcp.CallToolParams{Name: "get_current_screen", Arguments: map[string]any{}})
		done <- err
	}()
	operation := receive(t, "the operation", operations)
	cancel()
	if err := receive(t, "the call to end", done); err == nil {
		t.Fatal("the cancelled call succeeded")
	}
	if id := receive(t, "the cancellation", cancelled); id != operation.GetId() {
		t.Fatalf("cancelled %s, want %s", id, operation.GetId())
	}

	answers := make(chan string, 1)
	go func() {
		_, text := callTool(t, ctxBg, session, "get_current_screen", nil)
		answers <- text
	}()
	receive(t, "the operation", operations)
	stop()
	if text := receive(t, "the answer", answers); !strings.Contains(text, "unknown whether it finished") {
		t.Fatalf("after losing the device: %q", text)
	}
}

// 谁能做什么：只有 sensor 角色能等操作，只有 owner 角色能看授权、改授权、批准；吊销设备立即断开它并删掉它的授权。
func TestDeviceControl_Roles(t *testing.T) {
	th := startHub(t, nil)
	sensor, sensorToken := th.pairDevice(auth.RoleSensor)
	_, ownerToken := th.pairDevice(auth.RoleOwner)
	asSensor, asOwner := th.deviceControl(th.remote, sensorToken), th.deviceControl(th.remote, ownerToken)

	refused := func(what string, err error) {
		t.Helper()
		if code(err) != connect.CodePermissionDenied {
			t.Fatalf("%s: %v", what, err)
		}
	}
	stream, err := asOwner.Attach(ctxBg, connect.NewRequest(&amaiv1.AttachRequest{}))
	if err == nil {
		stream.Receive()
		err = stream.Err()
	}
	refused("an owner attaching", err)
	_, err = asOwner.Complete(ctxBg, connect.NewRequest(&amaiv1.CompleteRequest{}))
	refused("an owner completing", err)
	watch, err := asSensor.WatchApprovals(ctxBg, connect.NewRequest(&amaiv1.WatchApprovalsRequest{}))
	if err == nil {
		watch.Receive()
		err = watch.Err()
	}
	refused("a sensor watching approvals", err)
	refused("a sensor granting itself", grant(asSensor, sensor.ID, canCommand, modeAsk))
	_, err = asSensor.DecideApproval(ctxBg, connect.NewRequest(&amaiv1.DecideApprovalRequest{Decision: amaiv1.ApprovalDecision_APPROVAL_DECISION_ALLOW_ONCE}))
	refused("a sensor approving", err)
	_, err = asSensor.GetDeviceControl(ctxBg, connect.NewRequest(&amaiv1.GetDeviceControlRequest{}))
	refused("a sensor reading the grants", err)

	for what, err := range map[string]error{
		"commands without asking": grant(asOwner, sensor.ID, canCommand, modeAllow),
		"input without view":      grant(asOwner, sensor.ID, canInput, modeAsk),
		"no capability":           grant(asOwner, sensor.ID, 0, modeAsk),
	} {
		if code(err) != connect.CodeInvalidArgument {
			t.Fatalf("%s: %v", what, err)
		}
	}
	_, err = asOwner.SetDeviceGrant(ctxBg, connect.NewRequest(&amaiv1.SetDeviceGrantRequest{
		Grant: &amaiv1.DeviceGrant{Principal: "assistant", DeviceId: sensor.ID, Capability: canView, Mode: modeAsk},
	}))
	if code(err) != connect.CodeInvalidArgument {
		t.Fatalf("a grant to the assistant: %v", err)
	}
	if err := grant(asOwner, "dev-missing", canView, modeAsk); code(err) != connect.CodeNotFound {
		t.Fatalf("a missing device: %v", err)
	}

	if err := grant(asOwner, sensor.ID, canView, modeAsk); err != nil {
		t.Fatal(err)
	}
	_, _, ended, _ := attach(t, asSensor, canView)
	if status, _ := th.revoke(sensor.ID); status != http.StatusOK {
		t.Fatalf("revoke: %d", status)
	}
	if err := receive(t, "the stream to end", ended); code(err) != connect.CodeUnauthenticated {
		t.Fatalf("the revoked device's stream ended with %v", err)
	}
	state, err := asOwner.GetDeviceControl(ctxBg, connect.NewRequest(&amaiv1.GetDeviceControlRequest{}))
	if err != nil || len(state.Msg.GetAttached()) != 0 || len(state.Msg.GetGrants()) != 0 {
		t.Fatalf("after revoking: %v %v", state, err)
	}
	if err := grant(asOwner, sensor.ID, canView, modeNone); err != nil {
		t.Fatalf("removing what is gone: %v", err)
	}
}

// 常开的流不占并发位置；新的连接取代旧的；Hub 关闭时不必等它们。
func TestDeviceControl_StandingStreams(t *testing.T) {
	th := startHub(t, func(c *Config) { c.PerDeviceConcurrency = 1 })
	mac, macToken := th.pairDevice(auth.RoleSensor, auth.RoleOwner)
	device := th.deviceControl(th.remote, macToken)
	_, _, first, _ := attach(t, device, canView)
	watch, err := device.WatchApprovals(ctxBg, connect.NewRequest(&amaiv1.WatchApprovalsRequest{}))
	if err != nil || !watch.Receive() {
		t.Fatalf("watch: %v %v", err, watch.Err())
	}
	if err := grant(device, mac.ID, canView, modeAsk); err != nil {
		t.Fatalf("an ordinary request beside the standing streams: %v", err)
	}
	_, _, second, _ := attach(t, device, canView)
	if err := receive(t, "the first connection to end", first); code(err) != connect.CodeAborted {
		t.Fatalf("the replaced connection ended with %v", err)
	}

	started := time.Now()
	shutdown(t, th)
	if elapsed := time.Since(started); elapsed > 5*time.Second {
		t.Fatalf("shutting down took %s", elapsed)
	}
	if err := receive(t, "the second connection to end", second); code(err) != connect.CodeUnavailable {
		t.Fatalf("at shutdown the stream ended with %v", err)
	}
	for watch.Receive() {
	}
	if code(watch.Err()) != connect.CodeUnavailable {
		t.Fatalf("at shutdown the watch ended with %v", watch.Err())
	}
}
