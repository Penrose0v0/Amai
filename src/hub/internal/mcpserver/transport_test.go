package mcpserver

import (
	"encoding/json"
	"net/http"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"testing"

	"github.com/modelcontextprotocol/go-sdk/mcp"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/localipc"
)

// 工具清单与 Swift 的 amai-mcp 一致：testdata/spec/mcp/tools.json 起初是 Swift 实际列出的结果，之后有意的改动见它的 README（原由 testdata/spec/mcp/gen/gen.sh 生成；生成器已随 Swift 后端移除（最后能重新生成的提交是 171ff95），向量现在是冻结的参照）。
// 名称、标题、说明、参数 schema、注解、顺序逐值比较；serverInfo 的名称与标题、instructions、tools 能力也比较。
func TestTools_MatchTheSwiftServer(t *testing.T) {
	data, err := os.ReadFile(filepath.Join("..", "..", "testdata", "spec", "mcp", "tools.json"))
	noError(t, err)
	var spec struct {
		ServerInfo   struct{ Name, Title string }
		Capabilities map[string]any
		Instructions string
		Tools        []any
	}
	noError(t, json.Unmarshal(data, &spec))
	if len(spec.Tools) != 6 {
		t.Fatalf("spec lists %d tools", len(spec.Tools))
	}

	s := openTestStore(t)
	f := newFixture(t, s, fixtureOptions{})
	token := f.issue(desktop)
	for _, version := range []string{"", "2025-11-25", "2025-06-18"} {
		session, _ := f.connect(token, version)
		listed, err := session.ListTools(ctxBg, nil)
		noError(t, err)
		encoded, err := json.Marshal(listed.Tools)
		noError(t, err)
		var got []any
		noError(t, json.Unmarshal(encoded, &got))
		if !reflect.DeepEqual(got, spec.Tools) {
			for i := range min(len(got), len(spec.Tools)) {
				if !reflect.DeepEqual(got[i], spec.Tools[i]) {
					t.Errorf("version %q tool %d differs:\n go:    %s\n swift: %s", version, i, jsonString(got[i]), jsonString(spec.Tools[i]))
				}
			}
			t.Fatalf("version %q: tools differ from Swift (%d vs %d)", version, len(got), len(spec.Tools))
		}
		init := session.InitializeResult()
		expect(t, init.ServerInfo.Name == spec.ServerInfo.Name && init.ServerInfo.Title == spec.ServerInfo.Title, "serverInfo %+v", init.ServerInfo)
		expect(t, init.Instructions == spec.Instructions, "instructions differ: %q", init.Instructions)
		expect(t, init.Capabilities.Tools != nil && !init.Capabilities.Tools.ListChanged, "tools capability %+v", init.Capabilities.Tools)
		expect(t, spec.Capabilities["tools"].(map[string]any)["listChanged"] == false, "spec capability")
	}
}

// 新旧两个规范版本：无状态的处理器既服务 2026-07-28（server/discover，每个请求带 MCP-Protocol-Version），
// 也服务 2025-11-25 与更早的客户端（initialize 握手；SDK 为每个请求合成已初始化的临时会话）。
func TestTransport_ServesOldAndNewProtocolVersions(t *testing.T) {
	s := openTestStore(t)
	seedObservation(t, s)
	f := newFixture(t, s, fixtureOptions{})
	f.open(desktop, domain.ScopeObservation, domain.Personal)
	token := f.issue(desktop)
	for _, c := range []struct{ asked, negotiated string }{
		{"", "2026-07-28"}, {"2025-11-25", "2025-11-25"}, {"2025-06-18", "2025-06-18"}, {"2025-03-26", "2025-03-26"},
	} {
		session, transport := f.connect(token, c.asked)
		expect(t, session.InitializeResult().ProtocolVersion == c.negotiated, "asked %q, negotiated %q", c.asked, session.InitializeResult().ProtocolVersion)
		result := call(t, session, "get_observation", map[string]any{"id": "obs-1"})
		expect(t, !result.isError && strings.Contains(result.text, "release"), "%q: %s", c.asked, result.text)
		seen := transport.seenVersions()
		// 第一个请求（握手或 discover）之后，每个请求都带商定的版本头。
		expect(t, len(seen) >= 2 && seen[len(seen)-1] == c.negotiated, "%q: headers %v", c.asked, seen)
		t.Logf("asked %q → negotiated %s; MCP-Protocol-Version headers sent: %v", c.asked, c.negotiated, seen)
	}
}

func post(t *testing.T, url string, header map[string]string, body string) *http.Response {
	t.Helper()
	request, err := http.NewRequest(http.MethodPost, url, strings.NewReader(body))
	noError(t, err)
	request.Header.Set("Content-Type", "application/json")
	request.Header.Set("Accept", "application/json, text/event-stream")
	for key, value := range header {
		if key == "Host" {
			request.Host = value
		} else {
			request.Header.Set(key, value)
		}
	}
	response, err := http.DefaultClient.Do(request)
	noError(t, err)
	t.Cleanup(func() { _ = response.Body.Close() })
	return response
}

const listRequest = `{"jsonrpc":"2.0","id":1,"method":"tools/list"}`

// 令牌、Host、Origin：没有令牌、令牌不对、吊销之后一律 401；Host 不对、带不认识的 Origin 一律 403。
func TestTransport_TokenHostAndOrigin(t *testing.T) {
	s := openTestStore(t)
	seedObservation(t, s)
	f := newFixture(t, s, fixtureOptions{})
	f.open(desktop, domain.ScopeObservation, domain.Personal)
	token := f.issue(desktop)
	bearer := "Bearer " + token

	expect(t, post(t, f.url, map[string]string{"Authorization": bearer}, listRequest).StatusCode == http.StatusOK, "a valid request was refused")
	for name, header := range map[string]map[string]string{
		"no token":         {},
		"wrong token":      {"Authorization": "Bearer amai_mcp_" + strings.Repeat("A", 43)},
		"not bearer":       {"Authorization": "Basic " + token},
		"token in a query": {"Authorization": ""},
	} {
		response := post(t, f.url, header, listRequest)
		expect(t, response.StatusCode == http.StatusUnauthorized, "%s: status %d", name, response.StatusCode)
	}
	hostile := post(t, f.url, map[string]string{"Authorization": bearer, "Host": "evil.example:80"}, listRequest)
	expect(t, hostile.StatusCode == http.StatusForbidden, "foreign Host: %d", hostile.StatusCode)
	origin := post(t, f.url, map[string]string{"Authorization": bearer, "Origin": "https://evil.example"}, listRequest)
	expect(t, origin.StatusCode == http.StatusForbidden, "Origin: %d", origin.StatusCode)
	localhost := post(t, strings.Replace(f.url, "127.0.0.1", "localhost", 1), map[string]string{"Authorization": bearer}, listRequest)
	expect(t, localhost.StatusCode == http.StatusOK, "localhost:<port> refused: %d", localhost.StatusCode)
	// 无状态：GET（独立的 SSE 流）与 DELETE（结束会话）不提供。
	get, err := http.NewRequest(http.MethodGet, f.url, nil)
	noError(t, err)
	get.Header.Set("Authorization", bearer)
	response, err := http.DefaultClient.Do(get)
	noError(t, err)
	_ = response.Body.Close()
	expect(t, response.StatusCode == http.StatusMethodNotAllowed, "GET: %d", response.StatusCode)

	// 吊销之后立即失效：已经连上的会话的下一次调用就被拒绝。
	session, _ := f.connect(token, "")
	expect(t, !call(t, session, "get_observation", map[string]any{"id": "obs-1"}).isError, "before revocation")
	tokens, err := s.MCPTokens(ctxBg)
	noError(t, err)
	revoked, err := s.RevokeMCPToken(ctxBg, tokens[0].ID, base)
	noError(t, err)
	expect(t, revoked, "not revoked")
	_, err = session.CallTool(ctxBg, &mcp.CallToolParams{Name: "get_observation", Arguments: map[string]any{"id": "obs-1"}})
	expect(t, err != nil && strings.Contains(err.Error(), "Unauthorized"), "call after revocation: %v", err)
	expect(t, post(t, f.url, map[string]string{"Authorization": bearer}, listRequest).StatusCode == http.StatusUnauthorized, "revoked token accepted")
}

// 令牌决定客户端：同一个端点上，两个令牌各自得到自己客户端的授权。
func TestTransport_TokenDeterminesTheClient(t *testing.T) {
	s := openTestStore(t)
	seedObservation(t, s)
	f := newFixture(t, s, fixtureOptions{})
	f.open("atd", domain.ScopeObservation, domain.Shareable)
	f.open(desktop, domain.ScopeObservation, domain.Personal)
	atd := call(t, f.client("atd"), "get_observation", map[string]any{"id": "obs-1"})
	expect(t, strings.Contains(atd.text, "release") && !strings.Contains(atd.text, "project"), "atd (L0): %s", atd.text)
	desktopResult := call(t, f.client(desktop), "get_observation", map[string]any{"id": "obs-1"})
	expect(t, strings.Contains(desktopResult.text, "project"), "desktop (L1): %s", desktopResult.text)
	nobody := call(t, f.client("nobody"), "get_observation", map[string]any{"id": "obs-1"})
	expect(t, nobody.isError && nobody.text == unavailableTo("nobody"), "nobody: %s", nobody.text)
	expect(t, strings.Contains(nobody.text, "external:mcp:nobody"), "principal in the message: %s", nobody.text)
}

// 只有已知的外部客户端调用能走到工具：Handler 之外直接调用（没有令牌信息）一律拒绝。
func TestTransport_ToolsRequireAnAuthenticatedClient(t *testing.T) {
	expect(t, clientFromExtra(nil) == "", "nil extra")
	expect(t, clientFromExtra(&mcp.RequestExtra{}) == "", "no token info")
	expect(t, slices.Contains(listenerHosts(fakeAddr{localipc.Network, "endpoint"}), "localhost"), "local hosts")
}

type fakeAddr struct{ network, address string }

func (a fakeAddr) Network() string { return a.network }
func (a fakeAddr) String() string  { return a.address }
