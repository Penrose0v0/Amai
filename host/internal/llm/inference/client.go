package inference

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"iter"
	"log/slog"
	"net"
	"net/http"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/Penrose0v0/Amai/host/internal/llm"
)

// Endpoint 是推理服务的地址。对应 InferenceEndpoint。
type Endpoint struct {
	network string
	address string
	host    string
}

// UnixSocket 是同机的 Unix socket。
func UnixSocket(path string) Endpoint {
	return Endpoint{network: "unix", address: path}
}

// TCP 是明文 HTTP 的 TCP 地址。回环地址用于同机；跨设备部署需要先有传输加密，这里没有实现。
func TCP(host string, port int) Endpoint {
	return Endpoint{network: "tcp", address: net.JoinHostPort(host, strconv.Itoa(port)), host: host}
}

// IsOnDevice 报告请求是否留在本机：Unix socket 与回环地址（`127.0.0.1`、`::1`、`localhost`）为 true，
// 其他地址一律为 false（保守：认不出来的地址按离开本机处理）。对应 InferenceEndpoint.isOnDevice。
func (e Endpoint) IsOnDevice() bool {
	if e.network == "unix" {
		return true
	}
	return slices.Contains([]string{"127.0.0.1", "::1", "localhost"}, strings.ToLower(e.host))
}

// String 给出地址（不含令牌）。
func (e Endpoint) String() string { return e.network + ":" + e.address }

func (e Endpoint) hostHeader() string {
	if e.network == "unix" {
		return "localhost"
	}
	return e.address
}

// ServiceError 是服务明确给出的错误（非流式接口的错误响应，或流里的 `error` 事件）。不是瞬时失败：
// 模型没装、加载失败、生成失败、令牌不对，重发同一份请求结果不会变。对应 RemoteInferenceError 里来自服务的几种情况。
//
// Error() 只给出代码：Message 可能带有模型运行时的错误描述，不进入日志与运行记录。
type ServiceError struct {
	// CodeModelNotInstalled、CodeLoadFailed、CodeGenerationFailed、CodeUnauthorized 等；
	// 响应不是约定的格式时为 `http_<状态码>`。
	Code string
	// 服务给出的说明（模型没装时是模型标签）。
	Message string
}

func (e *ServiceError) Error() string { return "inference: " + e.Code }

// LogValue 只输出代码。
func (e *ServiceError) LogValue() slog.Value { return slog.StringValue(e.Code) }

// ErrInteractiveActivityUnknown：服务的健康信息里没有"最近有没有交互式请求"这一项（早于这个字段的服务）。
var ErrInteractiveActivityUnknown = errors.New("inference: the service does not report interactive activity")

// Client 是推理服务的客户端：每次调用一个连接，断开连接即取消。可以并发使用。
// 对应 InferenceServiceClient。
type Client struct {
	endpoint Endpoint
	token    string
	http     *http.Client
}

// NewClient 创建客户端。token 是服务的 bearer 令牌。
func NewClient(endpoint Endpoint, token string) *Client {
	dialer := &net.Dialer{}
	transport := &http.Transport{
		// 推理服务在本机或局域网里：不走环境变量配置的代理。
		Proxy: nil,
		DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
			return dialer.DialContext(ctx, endpoint.network, endpoint.address)
		},
		// 一个连接一个请求（服务端也是这样实现的）：取消一次调用就是关掉它的连接。
		DisableKeepAlives:  true,
		DisableCompression: true,
	}
	return &Client{endpoint: endpoint, token: token, http: &http.Client{
		Transport: transport,
		// 服务不会重定向；不把令牌与请求内容带到别的地址去。
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}}
}

// Endpoint 返回服务的地址。
func (c *Client) Endpoint() Endpoint { return c.endpoint }

// Health 对应 `GET /v1/health`。
func (c *Client) Health(ctx context.Context) (Health, error) {
	var health Health
	return health, c.call(ctx, http.MethodGet, "/v1/health", nil, &health)
}

// InteractiveRecentlyActive 报告服务那边是否有交互式请求正在进行、在排队，或刚刚结束（服务用的时间窗是 30 秒）。
// 后台工作在开始新的一批之前检查它，用户正在对话时整批推迟——对应 Swift 进程内的
// InferenceGate.shared.interactiveRecentlyActive()。
//
// 服务不给出这一项时返回 ErrInteractiveActivityUnknown；由调用方决定这种情况下推迟还是照常进行。
func (c *Client) InteractiveRecentlyActive(ctx context.Context) (bool, error) {
	health, err := c.Health(ctx)
	if err != nil {
		return false, err
	}
	if health.InteractiveRecentlyActive == nil {
		return false, ErrInteractiveActivityUnknown
	}
	return *health.InteractiveRecentlyActive, nil
}

// Models 对应 `GET /v1/models`：目录、是否已下载、是否已加载。
func (c *Client) Models(ctx context.Context) (ModelsResponse, error) {
	var models ModelsResponse
	return models, c.call(ctx, http.MethodGet, "/v1/models", nil, &models)
}

// Prepare 对应 `POST /v1/prepare`：预填充，完成后返回。
func (c *Client) Prepare(ctx context.Context, model string, priority Priority, request llm.Request) error {
	return c.call(ctx, http.MethodPost, "/v1/prepare", ChatCall{Model: model, Priority: priority, Request: NewRequest(request)}, nil)
}

// Reset 对应 `POST /v1/reset`：丢掉这个模型的全部对话缓存。
func (c *Client) Reset(ctx context.Context, model string) error {
	return c.call(ctx, http.MethodPost, "/v1/reset", ModelCall{Model: model}, nil)
}

// SetResidency 对应 `POST /v1/residency`：idleUnload 为 nil 表示常驻；warmUp 为 true 时立即加载。
func (c *Client) SetResidency(ctx context.Context, model string, idleUnload *time.Duration, warmUp bool) error {
	call := ResidencyCall{Model: model, WarmUp: &warmUp}
	if idleUnload != nil {
		seconds := idleUnload.Seconds()
		call.IdleUnloadSeconds = &seconds
	}
	return c.call(ctx, http.MethodPost, "/v1/residency", call, nil)
}

// Embed 对应 `POST /v1/embed`。model 为空时用服务的默认向量模型。
func (c *Client) Embed(ctx context.Context, texts []string, kind EmbedKind, model string) (EmbedResponse, error) {
	call := EmbedCall{Texts: texts, Kind: kind}
	if call.Texts == nil {
		call.Texts = []string{}
	}
	if model != "" {
		call.Model = &model
	}
	var response EmbedResponse
	return response, c.call(ctx, http.MethodPost, "/v1/embed", call, &response)
}

// Chat 对应 `POST /v1/chat`：流式生成一轮，响应是分块传输的 NDJSON。
//
// 取消：取消 ctx 或停止迭代——连接随之断开，服务端停止生成并让出闸门。
// 流在 `finished` 之前结束（没有错误事件）时给出 llm.IncompleteStream。
func (c *Client) Chat(ctx context.Context, model string, priority Priority, request llm.Request) iter.Seq2[llm.Event, error] {
	return func(yield func(llm.Event, error) bool) {
		// 停止迭代时取消请求：连接被关掉。
		ctx, cancel := context.WithCancel(ctx)
		defer cancel()
		response, err := c.send(ctx, http.MethodPost, "/v1/chat", ChatCall{Model: model, Priority: priority, Request: NewRequest(request)})
		if err != nil {
			yield(nil, err)
			return
		}
		defer response.Body.Close()
		if response.StatusCode != http.StatusOK || !slices.Contains(response.TransferEncoding, "chunked") {
			yield(nil, c.failure(ctx, response))
			return
		}
		reader := bufio.NewReader(response.Body)
		for {
			line, readErr := reader.ReadBytes('\n')
			if line = bytes.TrimSpace(line); len(line) > 0 {
				var event Event
				if err := json.Unmarshal(line, &event); err != nil {
					// 响应不是约定的格式（或最后一行只到了一半）。
					yield(nil, ended(ctx, llm.IncompleteStream{}))
					return
				}
				if event.Type == "error" {
					yield(nil, eventError(event))
					return
				}
				// 不认识的事件类型跳过：以后服务端加新事件时旧客户端照常工作。
				if converted, ok := event.LLM(); ok {
					if !yield(converted, nil) {
						return
					}
					if _, finished := converted.(llm.Finished); finished {
						return
					}
				}
			}
			if readErr != nil {
				yield(nil, ended(ctx, llm.IncompleteStream{}))
				return
			}
		}
	}
}

func eventError(event Event) error {
	body := ErrorBody{}
	if event.Code != nil {
		body.Code = *event.Code
	}
	if event.Message != nil {
		body.Message = *event.Message
	}
	if body.Code == CodeCancelled {
		return context.Canceled
	}
	return &ServiceError{Code: body.Code, Message: body.Message}
}

// ended：读取中途结束时的归类。调用方自己取消时给出 ctx 的错误；否则（EOF、连接被关掉、内容不是约定的格式）给出 fallback。
func ended(ctx context.Context, fallback error) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	return fallback
}

// send 发出请求并返回响应（头部已经读到）。连不上、连接中断是瞬时的网络错误。
func (c *Client) send(ctx context.Context, method, path string, body any) (*http.Response, error) {
	var reader io.Reader
	if body != nil {
		data, err := json.Marshal(body)
		if err != nil {
			return nil, &llm.CallError{Kind: llm.KindBadRequest, Err: err}
		}
		reader = bytes.NewReader(data)
	}
	request, err := http.NewRequestWithContext(ctx, method, "http://"+c.endpoint.hostHeader()+path, reader)
	if err != nil {
		return nil, &llm.CallError{Kind: llm.KindBadRequest, Err: err}
	}
	request.Header.Set("Authorization", "Bearer "+c.token)
	if body != nil {
		request.Header.Set("Content-Type", "application/json")
	}
	response, err := c.http.Do(request)
	if err != nil {
		if cause := ctx.Err(); cause != nil {
			return nil, cause
		}
		// 不带上底层错误的文字（里面有地址，但不会有内容）；类型留给 errors.Is / errors.As。
		return nil, &llm.CallError{Kind: llm.KindNetwork, Err: err}
	}
	return response, nil
}

// failure 把一个失败的响应读成错误。对应 InferenceServiceClient.failure。
func (c *Client) failure(ctx context.Context, response *http.Response) error {
	data, err := io.ReadAll(io.LimitReader(response.Body, 1<<20))
	if err != nil {
		return ended(ctx, &llm.CallError{Kind: llm.KindNetwork, Err: err})
	}
	var decoded ErrorResponse
	if json.Unmarshal(data, &decoded) == nil && decoded.Error.Code != "" {
		return &ServiceError{Code: decoded.Error.Code, Message: decoded.Error.Message}
	}
	if response.StatusCode == http.StatusUnauthorized {
		return &ServiceError{Code: CodeUnauthorized}
	}
	return &ServiceError{Code: "http_" + strconv.Itoa(response.StatusCode)}
}

// call 是不流式的调用：结果一次返回。out 为 nil 时不读结果。
func (c *Client) call(ctx context.Context, method, path string, body, out any) error {
	response, err := c.send(ctx, method, path, body)
	if err != nil {
		return err
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return c.failure(ctx, response)
	}
	data, err := io.ReadAll(response.Body)
	if err != nil {
		return ended(ctx, &llm.CallError{Kind: llm.KindNetwork, Err: err})
	}
	if out == nil {
		return nil
	}
	if err := json.Unmarshal(data, out); err != nil {
		return &llm.CallError{Kind: llm.KindInvalidResponse}
	}
	return nil
}

// Model 是经推理服务使用本地模型的 llm.Model：与进程内的模型同一个契约，调用方（原生循环、助手）
// 不需要知道模型在哪个进程里。对应 RemoteChatModel。
type Model struct {
	client     *Client
	modelTag   string
	priority   Priority
	identifier string
}

// NewModel 创建模型。priority 为空时是 interactive（与 Swift 的缺省相同）；记忆生成这类后台工作用 PriorityBackground。
func NewModel(client *Client, modelTag string, priority Priority) *Model {
	if priority == "" {
		priority = PriorityInteractive
	}
	// 与 MLXModelProvider.identifier(for:) 相同：活动记录里的 provider 字段不因换了调用方式而变。
	name := modelTag
	if parts := strings.FieldsFunc(modelTag, func(r rune) bool { return r == '/' }); len(parts) > 0 {
		name = parts[len(parts)-1]
	}
	return &Model{client: client, modelTag: modelTag, priority: priority, identifier: "mlx:" + name}
}

func (m *Model) Identifier() string { return m.identifier }

// SendsDataOffDevice 按地址判断：Unix socket 与回环地址为 false，其他地址为 true。
// Swift 的 RemoteChatModel 允许调用方覆盖这个判断；这里不提供：把一个远端地址标成"本机"会绕过外发闸门。
func (m *Model) SendsDataOffDevice() bool { return !m.client.endpoint.IsOnDevice() }

// SupportsImages：目录中的模型全部是视觉语言模型。
func (*Model) SupportsImages() bool { return true }
func (*Model) SupportsTools() bool  { return true }

// ModelTag 返回模型标签。
func (m *Model) ModelTag() string { return m.modelTag }

// Priority 返回这个模型发出的请求的优先级。
func (m *Model) Priority() Priority { return m.priority }

// Stream 实现 llm.Model。
func (m *Model) Stream(ctx context.Context, request llm.Request) iter.Seq2[llm.Event, error] {
	return m.client.Chat(ctx, m.modelTag, m.priority, request)
}

// Prepare 实现 llm.Model：失败时什么都不做（预热只是优化）。
func (m *Model) Prepare(ctx context.Context, request llm.Request) {
	_ = m.client.Prepare(ctx, m.modelTag, m.priority, request)
}

// Reset 实现 llm.Model：失败时什么都不做。
func (m *Model) Reset(ctx context.Context) {
	_ = m.client.Reset(ctx, m.modelTag)
}
