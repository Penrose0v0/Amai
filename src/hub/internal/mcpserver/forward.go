package mcpserver

import (
	"bufio"
	"bytes"
	"context"
	"crypto/sha256"
	"crypto/tls"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"mime"
	"net"
	"net/http"
	"os"
	"strings"
	"sync"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/localipc"
)

// stdio 入口：外部 Agent 以子进程启动 `amai-hub mcp`，经 stdin / stdout 交换 MCP 帧（每行一条 JSON-RPC 消息）。
// 这个进程只做转发：每条帧以一个 POST 送到运行中的 Hub 的对外 MCP 端点（带令牌），回复（JSON 或 SSE）逐条写回 stdout。
// 它不打开数据库、不读模型配置、不调用模型。取代 Swift 的 amai-mcp 进程（Sources/AmaiMCPServer/main.swift），
// 后者直接打开主数据库并在自己的进程里调用云端模型。
//
// 客户端身份由令牌决定（取代 `--client`）；Hub 没在运行时，每个请求得到一条说明原因的 JSON-RPC 错误，stderr 也有一行说明。

// 环境变量。令牌优先放在文件或环境变量里：命令行参数对同一用户的其他进程可见。
const (
	EnvForwardURL       = "AMAI_MCP_URL"
	EnvForwardToken     = "AMAI_MCP_TOKEN"
	EnvForwardTokenFile = "AMAI_MCP_TOKEN_FILE"
	// EnvForwardFingerprint：Hub 在另一台机器上时，它的证书指纹。
	EnvForwardFingerprint = "AMAI_MCP_HUB_FINGERPRINT"
)

// ForwardOptions 配置 stdio 转发。
type ForwardOptions struct {
	// URL 是 Hub 的对外 MCP 端点：`http://127.0.0.1:<端口>/mcp`，本机通道（localipc.URL：`unix:<套接字路径>` 或
	// `pipe:<管道名>`，HTTP 路径为 EndpointPath），
	// 或另一台机器上的 Hub：`https://<地址>:<端口>/mcp`。
	URL string
	// Fingerprint 是 https 端点的证书指纹（DER 的 SHA-256，十六进制）：Hub 用自签证书，只认指纹。https 时必须给出。
	Fingerprint string
	// Token 是这个客户端的令牌。
	Token string
	// Stderr 收诊断信息（不含消息内容与令牌）；nil 时用 os.Stderr。
	Stderr io.Writer
	// Node 是发请求用的 HTTP 客户端；nil 时按 URL 构造。
	Client *http.Client
	// MaxInFlight 是同时转发的请求数上限；不大于零时为 16。
	MaxInFlight int
	// Reconnect 不为 nil 时：Hub 连不上（连接失败）就调用它（例如按需把 Hub 起来），用它返回的端点再试一次。
	Reconnect func(ctx context.Context) (url string, err error)
}

// ForwardOptionsFromArgs 从命令行参数与环境变量读取转发配置（参数优先）：
//
//	--url <端点>          或 AMAI_MCP_URL
//	--fingerprint <指纹>  或 AMAI_MCP_HUB_FINGERPRINT（端点是 https 时必须给出）
//	--token-file <路径>   或 AMAI_MCP_TOKEN_FILE（文件内容去掉首尾空白即令牌）
//	--token <令牌>        或 AMAI_MCP_TOKEN（参数形式会出现在进程列表里，不建议）
func ForwardOptionsFromArgs(args []string, getenv func(string) string) (ForwardOptions, error) {
	values := map[string]string{}
	for i := 0; i < len(args); i++ {
		name, value, hasValue := strings.Cut(args[i], "=")
		switch name {
		case "--url", "--fingerprint", "--token", "--token-file":
		default:
			return ForwardOptions{}, fmt.Errorf("unknown argument %q (expected --url, --fingerprint, --token-file or --token)", name)
		}
		if !hasValue {
			if i+1 >= len(args) {
				return ForwardOptions{}, fmt.Errorf("%s needs a value", name)
			}
			i++
			value = args[i]
		}
		values[name] = value
	}
	pick := func(flag, env string) string {
		if v, ok := values[flag]; ok {
			return v
		}
		return getenv(env)
	}
	opts := ForwardOptions{URL: pick("--url", EnvForwardURL), Token: pick("--token", EnvForwardToken)}
	if strings.HasPrefix(opts.URL, "https:") {
		opts.Fingerprint = strings.ToLower(pick("--fingerprint", EnvForwardFingerprint))
		if raw, err := hex.DecodeString(opts.Fingerprint); err != nil || len(raw) != sha256.Size {
			return ForwardOptions{}, fmt.Errorf("an https endpoint needs the hub's certificate fingerprint: pass --fingerprint or set %s", EnvForwardFingerprint)
		}
	}
	if file := pick("--token-file", EnvForwardTokenFile); file != "" && values["--token"] == "" {
		data, err := os.ReadFile(file)
		if err != nil {
			return ForwardOptions{}, fmt.Errorf("cannot read the token file: %w", err)
		}
		opts.Token = strings.TrimSpace(string(data))
	}
	if opts.URL == "" {
		return ForwardOptions{}, fmt.Errorf("no Amai MCP endpoint: pass --url or set %s", EnvForwardURL)
	}
	if opts.Token == "" {
		return ForwardOptions{}, fmt.Errorf("no Amai MCP token: pass --token-file or set %s (Amai issues one per client)", EnvForwardTokenFile)
	}
	return opts, nil
}

// metaProtocolVersion 是 2026-07-28 起每个请求在 `_meta` 里声明协议版本的键（SEP-2575）。
const metaProtocolVersion = "io.modelcontextprotocol/protocolVersion"

// maxFrameBytes 是一条 stdin 帧的上限（与 Hub 端 1 MiB 的请求体上限相配，留出余量）。
const maxFrameBytes = 4 << 20

type forwarder struct {
	opts     ForwardOptions
	connMu   sync.Mutex
	endpoint string
	client   *http.Client
	// custom：调用方给了 HTTP 客户端（测试）；换端点时不重建。
	custom bool
	out    io.Writer
	stderr io.Writer

	writeMu sync.Mutex
	// inFlight 是进行中的单条请求：id（JSON 原文）→ 取消它的函数。
	inFlight sync.Map
	// negotiated 是旧版握手（initialize）商定的协议版本；之后的请求带上 MCP-Protocol-Version 头。
	versionMu  sync.Mutex
	negotiated string
	// 同类的诊断只写一次。
	reported sync.Map
}

// Forward 在 in / out 与 Hub 的端点之间转发 MCP 帧，直到 in 结束（或 ctx 结束）。返回前等进行中的请求完成。
// 只有读 in 出错时返回错误；Hub 不可达、令牌被拒等都以 JSON-RPC 错误回给客户端。
func Forward(ctx context.Context, in io.Reader, out io.Writer, opts ForwardOptions) error {
	f := &forwarder{opts: opts, out: out, stderr: opts.Stderr, client: opts.Client, custom: opts.Client != nil}
	if f.stderr == nil {
		f.stderr = os.Stderr
	}
	f.configure(opts.URL)
	limit := opts.MaxInFlight
	if limit <= 0 {
		limit = 16
	}
	slots := make(chan struct{}, limit)
	var inFlight sync.WaitGroup
	defer inFlight.Wait()

	reader := bufio.NewReaderSize(in, 64<<10)
	for {
		frame, err := readFrame(reader)
		if len(bytes.TrimSpace(frame)) > 0 {
			select {
			case slots <- struct{}{}:
			case <-ctx.Done():
				return nil
			}
			// 登记在读下一条之前完成：紧跟着来的取消要找得到它。
			info := inspectFrame(frame)
			call, done := f.track(ctx, info)
			inFlight.Add(1)
			go func() {
				defer inFlight.Done()
				defer func() { <-slots }()
				defer done()
				f.forward(call, frame, info)
			}()
		}
		if errors.Is(err, io.EOF) {
			return nil
		}
		if err != nil {
			return err
		}
		if ctx.Err() != nil {
			return nil
		}
	}
}

// track 登记一条进行中的请求，让客户端可以取消它。
func (f *forwarder) track(ctx context.Context, info frameInfo) (call context.Context, done func()) {
	call, cancel := context.WithCancel(ctx)
	if len(info.ids) != 1 {
		return call, cancel
	}
	id := string(info.ids[0])
	f.inFlight.Store(id, cancel)
	return call, func() {
		f.inFlight.Delete(id)
		cancel()
	}
}

// configure 按端点地址设置请求的目标与 HTTP 客户端。
func (f *forwarder) configure(url string) {
	f.connMu.Lock()
	defer f.connMu.Unlock()
	if address, ok := localipc.ParseURL(url); ok {
		address = strings.TrimPrefix(address, "//")
		f.endpoint = "http://localhost" + EndpointPath
		if !f.custom {
			f.client = &http.Client{Transport: &http.Transport{
				DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) { return localipc.Dial(ctx, address) },
			}}
		}
		return
	}
	f.endpoint = url
	switch {
	case f.custom:
	case f.remote():
		f.client = &http.Client{Transport: pinnedTransport(f.opts.Fingerprint)}
	default:
		f.client = &http.Client{}
	}
}

// remote：Hub 在另一台机器上。
func (f *forwarder) remote() bool { return strings.HasPrefix(f.opts.URL, "https:") }

// pinnedTransport 只认指纹对得上的证书。连不上（对方睡眠、换了网络）与断了却没有收到通知的连接要在十几秒内发现，
// 否则 Agent 的一次调用会挂上一分多钟。
func pinnedTransport(fingerprint string) *http.Transport {
	return &http.Transport{
		DialContext:         (&net.Dialer{Timeout: 10 * time.Second, KeepAlive: 15 * time.Second}).DialContext,
		TLSHandshakeTimeout: 10 * time.Second,
		IdleConnTimeout:     90 * time.Second,
		ForceAttemptHTTP2:   true,
		HTTP2:               &http.HTTP2Config{SendPingTimeout: 15 * time.Second, PingTimeout: 10 * time.Second},
		TLSClientConfig: &tls.Config{
			MinVersion: tls.VersionTLS13,
			// 自签证书：默认的链校验换成指纹校验（每次握手都做，会话恢复时也做）。
			InsecureSkipVerify: true,
			VerifyConnection: func(state tls.ConnectionState) error {
				if len(state.PeerCertificates) == 0 {
					return errors.New("the hub presented no certificate")
				}
				sum := sha256.Sum256(state.PeerCertificates[0].Raw)
				if hex.EncodeToString(sum[:]) != fingerprint {
					return errHubIdentity
				}
				return nil
			},
		},
	}
}

var errHubIdentity = errors.New("the hub's certificate does not match the paired one")

func (f *forwarder) target() (string, *http.Client) {
	f.connMu.Lock()
	defer f.connMu.Unlock()
	return f.endpoint, f.client
}

// readFrame 读一行。超长的行读完丢弃，返回一个会被服务端拒绝的空对象（客户端得到解析错误）。
func readFrame(r *bufio.Reader) ([]byte, error) {
	var frame []byte
	for {
		chunk, err := r.ReadSlice('\n')
		if len(frame)+len(chunk) <= maxFrameBytes {
			frame = append(frame, chunk...)
		} else {
			frame = []byte("{}")
		}
		if errors.Is(err, bufio.ErrBufferFull) {
			continue
		}
		return frame, err
	}
}

// frameInfo 是一条帧里转发需要知道的部分：请求的 id（回错误用）、方法名、声明的协议版本，
// 以及单条消息时 2026-07-28 的标准请求头要带的名称（tools/call、prompts/get 的 name，resources/read 的 uri）。
type frameInfo struct {
	ids     []json.RawMessage
	methods []string
	version string
	name    string
	hasName bool
	// once：操作设备的工具，重复一次就是再做一次。
	once bool
	// cancels 是这条通知要取消的请求的 id。
	cancels string
}

func inspectFrame(frame []byte) frameInfo {
	type message struct {
		ID     json.RawMessage `json:"id"`
		Method string          `json:"method"`
		Params struct {
			Meta      map[string]any  `json:"_meta"`
			Name      *string         `json:"name"`
			URI       *string         `json:"uri"`
			RequestID json.RawMessage `json:"requestId"`
		} `json:"params"`
	}
	var messages []message
	trimmed := bytes.TrimSpace(frame)
	if len(trimmed) > 0 && trimmed[0] == '[' {
		_ = json.Unmarshal(trimmed, &messages)
	} else {
		var one message
		if json.Unmarshal(trimmed, &one) == nil {
			messages = []message{one}
		}
	}
	var info frameInfo
	for _, m := range messages {
		if m.Method != "" && len(m.ID) > 0 && string(m.ID) != "null" {
			info.ids = append(info.ids, m.ID)
		}
		info.methods = append(info.methods, m.Method)
		if m.Method == "tools/call" && m.Params.Name != nil && changesDevice(*m.Params.Name) {
			info.once = true
		}
		if v, ok := m.Params.Meta[metaProtocolVersion].(string); ok && info.version == "" {
			info.version = v
		}
	}
	if len(messages) == 1 {
		switch m := messages[0]; m.Method {
		case "tools/call", "prompts/get":
			if m.Params.Name != nil {
				info.name, info.hasName = *m.Params.Name, true
			}
		case "resources/read":
			if m.Params.URI != nil {
				info.name, info.hasName = *m.Params.URI, true
			}
		case "notifications/cancelled":
			info.cancels = string(m.Params.RequestID)
		}
	}
	return info
}

// standardHeadersVersion 是要求标准请求头（Mcp-Method、Mcp-Name）的第一个协议版本（SEP-2243）。
// 版本是 YYYY-MM-DD，按字符串比较即按时间比较。
const standardHeadersVersion = "2026-07-28"

// setStandardHeaders 给 2026-07-28 起的单条请求加上 Mcp-Method 与（需要时）Mcp-Name：Streamable HTTP 的服务端
// 用它们路由，缺了会以 -32020 拒绝。客户端经 stdio 发来的帧里没有 HTTP 头，由转发进程按消息本身补上。
// 批量的帧不加（2026-07-28 不再支持批量）。
func setStandardHeaders(header http.Header, info frameInfo, version string) {
	if version < standardHeadersVersion || len(info.methods) != 1 || info.methods[0] == "" {
		return
	}
	header.Set("Mcp-Method", info.methods[0])
	if info.hasName {
		header.Set("Mcp-Name", headerSafe(info.name))
	}
}

// headerSafe 与 SEP-2243 的规则相同：非可见 ASCII、首尾空白、或本身像是已编码的值时，包成 =?base64?…?=。
func headerSafe(value string) string {
	needs := value != "" && (value[0] == ' ' || value[0] == '\t' || value[len(value)-1] == ' ' || value[len(value)-1] == '\t')
	for _, c := range value {
		if c < 0x20 || c > 0x7E {
			needs = true
		}
	}
	if strings.HasPrefix(value, "=?base64?") && strings.HasSuffix(value, "?=") {
		needs = true
	}
	if !needs {
		return value
	}
	return "=?base64?" + base64.StdEncoding.EncodeToString([]byte(value)) + "?="
}

// neverSent：连接都没有建立，请求肯定没有送到。
func neverSent(err error) bool {
	var op *net.OpError
	return errors.As(err, &op) && op.Op == "dial"
}

func (f *forwarder) forward(ctx context.Context, frame []byte, info frameInfo) {
	if info.cancels != "" {
		// Hub 的端点是无状态的：断开那个请求就是取消，通知本身不必送过去。
		if cancel, ok := f.inFlight.Load(info.cancels); ok {
			cancel.(context.CancelFunc)()
		}
		return
	}
	version := info.version
	initializing := len(info.methods) == 1 && info.methods[0] == "initialize"
	if version == "" && !initializing {
		f.versionMu.Lock()
		version = f.negotiated
		f.versionMu.Unlock()
	}
	send := func() (*http.Response, error) {
		endpoint, client := f.target()
		request, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(bytes.TrimSpace(frame)))
		if err != nil {
			return nil, err
		}
		request.Header.Set("Content-Type", "application/json")
		request.Header.Set("Accept", "application/json, text/event-stream")
		request.Header.Set("Authorization", "Bearer "+f.opts.Token)
		if version != "" {
			request.Header.Set("MCP-Protocol-Version", version)
		}
		setStandardHeaders(request.Header, info, version)
		return client.Do(request)
	}
	// 读取可以重复，操作设备不行：请求可能已经送到，只是没有等到回答。
	again := func(err error) bool { return err != nil && ctx.Err() == nil && (!info.once || neverSent(err)) }
	response, err := send()
	if again(err) && f.remote() && !errors.Is(err, errHubIdentity) {
		// 空闲之后断掉的连接：换一条新的再试一次。
		f.configure(f.opts.URL)
		response, err = send()
	}
	if again(err) && f.opts.Reconnect != nil {
		// Hub 不在（App 没有运行、按需启动的 Hub 空闲退出了）：把它起来，再试一次。
		if url, reconnectErr := f.opts.Reconnect(ctx); reconnectErr == nil {
			f.configure(url)
			response, err = send()
		} else {
			if _, seen := f.reported.LoadOrStore("reconnect", true); !seen {
				fmt.Fprintf(f.stderr, "amai-hub mcp: Amai's hub could not be started (%s)\n", time.Now().Format(time.RFC3339))
			}
		}
	}
	if err != nil {
		if ctx.Err() != nil {
			return
		}
		switch {
		case info.once && !neverSent(err) && !errors.Is(err, errHubIdentity):
			f.fail(info, "interrupted", messageInterrupted)
		case errors.Is(err, errHubIdentity):
			f.fail(info, "identity", "The Amai Hub's identity has changed since this Mac was paired. Pair this Mac with the hub again in Amai's settings.")
		case f.remote():
			f.fail(info, "unreachable", "The Amai Hub on the other computer cannot be reached. Check that it is awake, Amai is running there, and both are on the same network.")
		default:
			f.fail(info, "unreachable", "Amai is not running, or its MCP endpoint cannot be reached. Start Amai and try again.")
		}
		return
	}
	defer response.Body.Close()
	switch {
	case response.StatusCode == http.StatusAccepted:
		return
	case response.StatusCode == http.StatusUnauthorized:
		f.fail(info, "token", "Amai rejected this MCP client's token. It may have been revoked; issue a new one in Amai's settings.")
		return
	case response.StatusCode == http.StatusForbidden:
		f.fail(info, "forbidden", "Amai refused the request (host or origin check).")
		return
	}
	mediaType, _, _ := mime.ParseMediaType(response.Header.Get("Content-Type"))
	switch mediaType {
	case "text/event-stream":
		if !f.relayEvents(response.Body, initializing) && ctx.Err() == nil {
			f.fail(info, "interrupted", messageInterrupted)
		}
	case "application/json":
		body, err := io.ReadAll(io.LimitReader(response.Body, 64<<20))
		if err != nil {
			f.fail(info, "interrupted", messageInterrupted)
			return
		}
		f.emit(body, initializing)
	default:
		f.fail(info, fmt.Sprintf("http-%d", response.StatusCode), fmt.Sprintf("Amai's MCP endpoint answered HTTP %d.", response.StatusCode))
	}
}

const messageInterrupted = "The connection to Amai was interrupted. If this was meant to change something, it is unknown whether it was done; check before trying again."

// relayEvents 把 SSE 的每个事件的 data 写成一行。一条都没有收到时返回 false。
func (f *forwarder) relayEvents(body io.Reader, initializing bool) (relayed bool) {
	scanner := bufio.NewScanner(body)
	scanner.Buffer(make([]byte, 64<<10), 64<<20)
	var data [][]byte
	flush := func() {
		if len(data) > 0 {
			f.emit(bytes.Join(data, []byte("\n")), initializing)
			data, relayed = nil, true
		}
	}
	for scanner.Scan() {
		line := scanner.Bytes()
		if len(line) == 0 {
			flush()
			continue
		}
		if value, ok := bytes.CutPrefix(line, []byte("data:")); ok {
			data = append(data, bytes.Clone(bytes.TrimPrefix(value, []byte(" "))))
		}
	}
	if scanner.Err() == nil {
		flush()
	}
	return relayed
}

// emit 写一条消息（压成一行）。旧版握手的回复里记下商定的协议版本。
func (f *forwarder) emit(message []byte, initializing bool) {
	var compact bytes.Buffer
	if err := json.Compact(&compact, message); err != nil || compact.Len() == 0 {
		return
	}
	if initializing {
		var reply struct {
			Result struct {
				ProtocolVersion string `json:"protocolVersion"`
			} `json:"result"`
		}
		if json.Unmarshal(compact.Bytes(), &reply) == nil && reply.Result.ProtocolVersion != "" {
			f.versionMu.Lock()
			f.negotiated = reply.Result.ProtocolVersion
			f.versionMu.Unlock()
		}
	}
	compact.WriteByte('\n')
	f.writeMu.Lock()
	defer f.writeMu.Unlock()
	_, _ = f.out.Write(compact.Bytes())
}

// fail 给帧里的每个请求回一条 JSON-RPC 错误（通知没有回复），并在 stderr 写一行说明（同类只写一次）。
func (f *forwarder) fail(info frameInfo, kind, message string) {
	if _, seen := f.reported.LoadOrStore(kind, true); !seen {
		fmt.Fprintf(f.stderr, "amai-hub mcp: %s (%s)\n", message, time.Now().Format(time.RFC3339))
	}
	for _, id := range info.ids {
		reply, _ := json.Marshal(map[string]any{
			"jsonrpc": "2.0", "id": id,
			"error": map[string]any{"code": -32000, "message": message},
		})
		f.emit(reply, false)
	}
}
