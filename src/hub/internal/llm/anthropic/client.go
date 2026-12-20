// Package anthropic 是 Anthropic Messages API 的对话客户端：`stream: true` 的 SSE、工具调用、提示缓存。
//
// 对应 Sources/AmaiCloud/AnthropicClient.swift 与 AnthropicChat.swift。只实现流式对话（llm.Model）；
// Swift 的非流式 `generate`（CloudTextClient）在应用里只剩"测试连接"一处使用，没有移植。
//
//   - 思考由模型自适应决定，用 `output_config.effort` 控制深度；不发送 `temperature`（当前模型拒绝采样参数）；
//   - 请求顶层的 `cache_control` 让服务端在最后一个可缓存块上自动设缓存点：消息只追加不改写，
//     所以每一轮都能命中上一轮的前缀；
//   - 思考块（含签名）必须原样带回，否则工具调用的下一轮会被拒绝：整条 assistant 消息的内容块
//     通过 llm.ProviderState 交给调用方保存，下次请求时原样发送。
//
// 手写 net/http，不用官方 SDK（docs/host-client-architecture.md §6.8）。
package anthropic

import (
	"context"
	"iter"
	"net/http"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm/cloudhttp"
)

const (
	// DefaultModel 对应 AnthropicClient.defaultModel。
	DefaultModel = "claude-opus-5-5"
	// DefaultEffort 是 Swift 初始化器里 effort 的缺省值。
	DefaultEffort = "high"
	// DefaultBaseURL 对应 AnthropicClient 初始化器里 baseURL 的缺省值。
	DefaultBaseURL = "https://api.anthropic.com"
	// APIVersion 是 `anthropic-version` 请求头。
	APIVersion = "2023-06-01"
)

// Efforts 是 `output_config.effort` 的可选值。对应 AnthropicClient.efforts。
var Efforts = []string{"low", "medium", "high", "xhigh", "max"}

// Config 配置客户端。Go 没有默认参数：Model 与 Effort 为空就是"没有"，不会被换成缺省值
// （Swift 的缺省值只在调用方省略参数时生效；需要时用 DefaultModel / DefaultEffort）。
type Config struct {
	APIKey string
	Model  string
	// 空字符串表示不发送 `output_config`。
	Effort string
	// 空字符串时用 DefaultBaseURL。
	BaseURL string
	// nil 时用不带总超时的共享客户端。
	HTTPClient *http.Client
	// 连接上多久没有数据就放弃；0 时为 300 秒。
	IdleTimeout time.Duration
}

// Client 实现 llm.Model。可以并发使用：没有可变状态。
type Client struct {
	apiKey    string
	model     string
	effort    string
	baseURL   string
	transport cloudhttp.Transport
}

// New 创建客户端。Key 或模型缺失时客户端在调用时报错。
func New(config Config) *Client {
	baseURL := config.BaseURL
	if baseURL == "" {
		baseURL = DefaultBaseURL
	}
	return &Client{
		apiKey: config.APIKey, model: config.Model, effort: config.Effort, baseURL: baseURL,
		transport: cloudhttp.Transport{Client: config.HTTPClient, IdleTimeout: config.IdleTimeout},
	}
}

func (c *Client) Identifier() string     { return "anthropic:" + c.model }
func (*Client) SendsDataOffDevice() bool { return true }
func (*Client) SupportsImages() bool     { return true }
func (*Client) SupportsTools() bool      { return true }

// Prepare 实现 llm.Model：云端没有可以提前做的事。
func (*Client) Prepare(context.Context, llm.Request) {}

// Reset 实现 llm.Model：没有与会话绑定的状态。
func (*Client) Reset(context.Context) {}

// Stream 实现 llm.Model。对应 AnthropicClient.stream。
//
// 与 Swift 的一处差别（契约不同）：Swift 把流中断之前服务端报告过的用量附在错误上（CloudError.interrupted），
// 这里在用量变化时发出 llm.UsageUpdate，执行器据此把失败的调用计入用量。
func (c *Client) Stream(ctx context.Context, request llm.Request) iter.Seq2[llm.Event, error] {
	return func(yield func(llm.Event, error) bool) {
		if c.apiKey == "" {
			yield(nil, &llm.CallError{Kind: llm.KindMissingAPIKey})
			return
		}
		if c.model == "" {
			yield(nil, &llm.CallError{Kind: llm.KindMissingModel})
			return
		}
		body, err := cloudhttp.Marshal(chatBody(request, c.model, c.effort))
		if err != nil {
			yield(nil, &llm.CallError{Kind: llm.KindBadRequest, Err: err})
			return
		}
		httpRequest, err := cloudhttp.NewRequest(ctx, cloudhttp.JoinURL(c.baseURL, "v1/messages"), body, map[string]string{
			"content-type":      "application/json",
			"x-api-key":         c.apiKey,
			"anthropic-version": APIVersion,
		})
		if err != nil {
			yield(nil, &llm.CallError{Kind: llm.KindBadRequest, Err: err})
			return
		}

		var parser streamParser
		err = c.transport.SSE(ctx, httpRequest, cloudhttp.StandardError, func(data string) error {
			events, err := parser.consume(data)
			for _, event := range events {
				if !yield(event, nil) {
					return cloudhttp.ErrStopped
				}
			}
			return err
		})
		switch {
		case err == cloudhttp.ErrStopped:
		case err != nil:
			yield(nil, err)
		case !parser.finished:
			// 连接关闭时还没有收到 `message_stop`：流是中途断的。
			yield(nil, &llm.CallError{Kind: llm.KindStreamInterrupted})
		}
	}
}
