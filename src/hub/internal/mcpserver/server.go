package mcpserver

import (
	"context"
	"crypto/rand"
	"errors"
	"fmt"
	"io"
	"log"
	"log/slog"
	"net"
	"net/http"
	"slices"
	"time"

	"github.com/modelcontextprotocol/go-sdk/auth"
	"github.com/modelcontextprotocol/go-sdk/mcp"

	"github.com/Penrose0v0/Amai/src/hub/internal/assistant"
	"github.com/Penrose0v0/Amai/src/hub/internal/control"
	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/localipc"
	"github.com/Penrose0v0/Amai/src/hub/internal/privacy"
	"github.com/Penrose0v0/Amai/src/hub/internal/retrieval"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// Settings 是本包需要的设置：总开关 `mcp.enabled`。每次工具调用都重新询问，用户改设置后立即生效。
// 返回错误（设置读不出来）与返回 false 一样拒绝全部工具（fail closed）。
type Settings interface {
	MCPEnabled(ctx context.Context) (bool, error)
}

// Classifier 是按需分类。Hub 里的单一 *privacy.Service 满足它（分类结果写回主数据库；失败的内容保持未分类、不交付）。
// 对应 Swift 的 `onDemandClassification()`（AmaiMCPServer.swift:328-365）；Swift 在 amai-mcp 进程里自己建一个实例，
// 这里共用 Hub 的那一个。
type Classifier interface {
	ClassifyObservations(ctx context.Context, ids []string, trigger string, principal domain.Principal, pendingBlocksPerContext int) privacy.Outcome
	ClassifyBlocks(ctx context.Context, ids []int64, trigger string, principal domain.Principal) privacy.Outcome
	ClassifyDerived(ctx context.Context, targets []privacy.DerivedTarget, trigger string, principal domain.Principal) privacy.Outcome
	// JudgesTopics：现在能不能判定内容涉及的类别（配置状态，与内容无关）。
	JudgesTopics(ctx context.Context) bool
}

var _ Classifier = (*privacy.Service)(nil)

// RecallSource 是一个访问主体的检索来源。*assistant.DatabaseSource 满足它。
type RecallSource interface {
	// Categories 是这个主体有授权的分区（记忆主题，活动记录有授权时加上 daily）；为空表示什么都没有授权。
	Categories() retrieval.CategorySet
	SearchForRecall(ctx context.Context, query string, limit int, now time.Time, days *assistant.DayRange) ([]assistant.RecallHit, error)
}

var _ RecallSource = (*assistant.DatabaseSource)(nil)

// Options 配置对外 MCP。
type Options struct {
	// Store 是主数据库：全部读取以客户端的外部主体经它进行；令牌也在它里面。必须给出。
	Store *store.Store
	// Settings 给出总开关。为 nil 时全部工具拒绝。
	Settings Settings
	// Classifier 是按需分类；为 nil 时不分类（未分类的内容照旧不交付）。
	Classifier Classifier
	// Recall 给出调用方的检索来源：混合检索（关键词 + 向量），按调用方的访问主体同步与读取
	// （docs/project-structure-plan.md §5）。为 nil、或给不出时 search_memory 退回主数据库上的关键词检索。
	Recall func(ctx context.Context, principal domain.Principal) (RecallSource, error)
	// Devices 是设备操控（ADR-0031）。为 nil 时没有设备工具。
	Devices *control.Controller
	// Location 是用户的主时区：`today` / `yesterday` 的解析与时间线的 HH:mm 用它。nil 时用 time.Local。
	Location *time.Location
	// Now 是当前时间；nil 时用 time.Now。
	Now func() time.Time
	// Version 是 serverInfo.version（Swift 里是 App 的版本号，开发构建为 "dev"）。为空时用 "dev"。
	Version string
	// AllowedHosts 是可以接受的 `Host` 头（精确比较，例如 "127.0.0.1:52100"）。Serve 会再加上监听地址。
	AllowedHosts []string
	// AllowedOrigins 是可以接受的 `Origin` 头。缺省为空：带 Origin 的请求（来自浏览器的网页）一律拒绝。
	AllowedOrigins []string
	// IdentifierKey 用来生成交给客户端的内容块标识（blockIdentifier）。应当在重启之间保持不变；
	// 为空时用进程内的随机密钥（标识在重启后改变）。
	IdentifierKey []byte
	// Logger：只记录结构信息（工具名、状态、错误类型），不记录查询、参数、结果与令牌。nil 时用 slog.Default()。
	Logger *slog.Logger
}

// Server 是对外的只读 MCP 服务。对应 Swift 的 AmaiMCPServer（数据库来源）。
type Server struct {
	store          *store.Store
	settings       Settings
	classifier     Classifier
	recall         func(ctx context.Context, principal domain.Principal) (RecallSource, error)
	devices        *control.Controller
	location       *time.Location
	now            func() time.Time
	allowedHosts   []string
	allowedOrigins []string
	identifierKey  []byte
	logger         *slog.Logger
	mcpServer      *mcp.Server

	// ConnState 在 Serve 之前设置：接到 http.Server.ConnState（按需启动的 Hub 用它判断是否空闲）。
	ConnState func(net.Conn, http.ConnState)
}

// EndpointPath 是 Streamable HTTP 端点的路径。
const EndpointPath = "/mcp"

// New 创建服务。
func New(opts Options) (*Server, error) {
	if opts.Store == nil {
		return nil, errors.New("mcpserver: a store is required")
	}
	s := &Server{
		store: opts.Store, settings: opts.Settings, classifier: opts.Classifier, recall: opts.Recall, devices: opts.Devices, location: opts.Location, now: opts.Now,
		allowedHosts: slices.Clone(opts.AllowedHosts), allowedOrigins: slices.Clone(opts.AllowedOrigins), logger: opts.Logger,
	}
	if s.location == nil {
		s.location = time.Local
	}
	if s.now == nil {
		s.now = time.Now
	}
	if s.logger == nil {
		s.logger = slog.Default()
	}
	s.identifierKey = slices.Clone(opts.IdentifierKey)
	if len(s.identifierKey) == 0 {
		s.identifierKey = make([]byte, 32)
		_, _ = rand.Read(s.identifierKey) // crypto/rand.Read 不会失败（失败时进程终止）
	}
	version := opts.Version
	if version == "" {
		version = "dev"
	}
	s.mcpServer = s.newMCPServer(version)
	return s, nil
}

// clientKey 是 TokenInfo.Extra 里客户端名的键。
const clientKey = "amai.mcp.client"

// requestKey 是 HTTP 请求自己的 context 在 context 里的键：SDK 交给处理器的 context 不随请求结束而取消。
type requestKey struct{}

func (s *Server) newMCPServer(version string) *mcp.Server {
	server := mcp.NewServer(&mcp.Implementation{Name: serverName, Title: serverTitle, Version: version}, &mcp.ServerOptions{
		Instructions: serverInstructions,
		Capabilities: &mcp.ServerCapabilities{Tools: &mcp.ToolCapabilities{ListChanged: false}},
	})
	memoryTools := mcpTools()
	allTools := append(slices.Clone(memoryTools), deviceTools()...)
	// tools/list 与 tools/call 都在这里处理：列表保持 Swift 的顺序（SDK 按名称排序）；调用不经 SDK 的参数校验，
	// 未知的工具名是工具错误（"Unknown tool …"）而不是协议错误——这两点都与 Swift 相同。
	server.AddReceivingMiddleware(func(next mcp.MethodHandler) mcp.MethodHandler {
		return func(ctx context.Context, method string, request mcp.Request) (mcp.Result, error) {
			switch method {
			case "tools/list":
				// 得到了设备授权的客户端多出设备工具。读不出授权时只给记忆工具，总开关关闭时照常列出（调用时说明原因）。
				tools := memoryTools
				if client := clientFromExtra(request.GetExtra()); client != "" {
					devices, err := s.grantedDevices(ctx, domain.External("mcp:"+client))
					if err != nil {
						s.logger.Error("mcp device grants unreadable", "error", errorTypeName(err))
					}
					if len(devices) > 0 {
						tools = allTools
					}
				}
				// 这里绕过了 SDK 的处理器，也就绕过了它把空的 cacheScope 补成协议缺省值的那一步（Cacheable.normalize）。
				// 线上格式要求 cacheScope 是 "public" 或 "private"：空字符串会让严格校验的客户端（Claude Code 2.1.35x）
				// 拒绝整个工具列表。列表因客户端而异，所以是 "private"；TTL 0 = 每次重新取。
				return &mcp.ListToolsResult{Tools: tools, Cacheable: mcp.Cacheable{CacheScope: "private"}}, nil
			case "tools/call":
				call, ok := request.(*mcp.CallToolRequest)
				if !ok || call.Params == nil {
					break
				}
				client := clientFromExtra(call.Extra)
				if client == "" {
					// 只经 Handler 提供服务，鉴权在前；走到这里说明接线错了。fail closed。
					return failure(messageUnavailable(domain.External("mcp:"))), nil
				}
				// 客户端断开（用户中断了 Agent）时调用随之取消：不再等批准，设备上的操作也停下。
				// 无状态模式下断开后结果已经无处可送。SDK 自己只对最新的协议版本这样做。
				ctx, cancel := context.WithCancel(ctx)
				defer cancel()
				if request, ok := ctx.Value(requestKey{}).(context.Context); ok {
					defer context.AfterFunc(request, cancel)()
				}
				started := time.Now()
				result := s.call(ctx, domain.External("mcp:"+client), call.Params.Name, call.Params.Arguments, decisionOf(call.Params.Meta))
				s.logger.Debug("mcp tool call", "tool", toolLogName(call.Params.Name), "error", result.IsError,
					"ms", time.Since(started).Milliseconds())
				return result, nil
			}
			return next(ctx, method, request)
		}
	})
	return server
}

func clientFromExtra(extra *mcp.RequestExtra) string {
	if extra == nil || extra.TokenInfo == nil {
		return ""
	}
	client, _ := extra.TokenInfo.Extra[clientKey].(string)
	return client
}

// Handler 返回 Streamable HTTP 处理器（无状态模式）。挂在 EndpointPath 上。
//
// 依次校验：`Host` 必须在 AllowedHosts 里（DNS 重绑定）；带 `Origin` 的请求只有在 AllowedOrigins 里才接受；
// `Authorization: Bearer <令牌>` 必须是有效的令牌，令牌对应的客户端名决定访问主体。每个请求都查一次令牌，吊销立即生效。
// 不通过时分别是 403、403、401，响应里不带任何数据。
func (s *Server) Handler() http.Handler {
	return s.handler(append([]string{}, s.allowedHosts...))
}

// maxNetworkRequests 是经 TLS 的 MCP 请求同时进行的上限（含还没有通过认证的）。
const maxNetworkRequests = 32

// NetworkHandler 是挂在 Hub 的 TLS 监听上的端点，给别的设备上的 Agent 用（ADR-0027）。只经 TLS 提供，令牌与授权同 Handler。
//
// 不检查 `Host`：那是防 DNS 重绑定的，针对的是本机明文端口；这里的客户端按指纹固定证书、地址由用户给出（可以是任意名称），
// 而浏览器里的网页过不了自签证书，带 `Origin` 的请求也照样拒绝。
func (s *Server) NetworkHandler() http.Handler {
	next := s.handler(nil)
	slots := make(chan struct{}, maxNetworkRequests)
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.TLS == nil {
			http.NotFound(w, r)
			return
		}
		select {
		case slots <- struct{}{}:
			defer func() { <-slots }()
			next.ServeHTTP(w, r)
		default:
			w.Header().Set("Retry-After", "1")
			http.Error(w, http.StatusText(http.StatusServiceUnavailable), http.StatusServiceUnavailable)
		}
	})
}

// handler：allowedHosts 为 nil 时不检查 Host（只有 NetworkHandler 这样用）。
func (s *Server) handler(allowedHosts []string) http.Handler {
	streamable := mcp.NewStreamableHTTPHandler(func(*http.Request) *mcp.Server { return s.mcpServer }, &mcp.StreamableHTTPOptions{
		// 无状态：每个请求独立（2026-07-28 的方向）；旧版本（2025-11-25 等）的客户端照常握手，
		// SDK 为每个请求合成一个已初始化的临时会话。
		Stateless: true,
		// 主机名检查由下面的 guard 按 AllowedHosts 做（也覆盖 Unix 套接字与非回环地址）。
		DisableLocalhostProtection: true,
		// 请求只有工具参数，1 MiB 足够。
		MaxRequestBodyBytes: 1 << 20,
	})
	authenticated := auth.RequireBearerToken(s.verifyToken, &auth.RequireBearerTokenOptions{AllowMissingExpiration: true})(
		http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			streamable.ServeHTTP(w, r.WithContext(context.WithValue(r.Context(), requestKey{}, r.Context())))
		}))
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if allowedHosts != nil && !slices.Contains(allowedHosts, r.Host) {
			s.logger.Info("mcp request rejected", "reason", "host")
			http.Error(w, http.StatusText(http.StatusForbidden), http.StatusForbidden)
			return
		}
		for _, origin := range r.Header.Values("Origin") {
			if !slices.Contains(s.allowedOrigins, origin) {
				s.logger.Info("mcp request rejected", "reason", "origin")
				http.Error(w, http.StatusText(http.StatusForbidden), http.StatusForbidden)
				return
			}
		}
		authenticated.ServeHTTP(w, r)
	})
}

// errInvalidToken 不说明是哪种无效（不存在、已吊销、格式不对），免得给探测者线索。
var errInvalidToken = fmt.Errorf("%w", auth.ErrInvalidToken)

func (s *Server) verifyToken(ctx context.Context, token string, _ *http.Request) (*auth.TokenInfo, error) {
	client, ok, err := s.store.MCPTokenClient(ctx, token)
	if err != nil {
		s.logger.Error("mcp token check failed", "error", errorTypeName(err))
		return nil, errors.New("token check failed")
	}
	if !ok {
		s.logger.Info("mcp request rejected", "reason", "token")
		return nil, errInvalidToken
	}
	return &auth.TokenInfo{UserID: client, Extra: map[string]any{clientKey: client}}, nil
}

// Serve 在给定的监听器上提供服务，直到 ctx 结束（之后关闭监听器并等进行中的请求最多 5 秒）。
// 可以接受的 Host 头是 AllowedHosts 加上监听地址（TCP 时还有 localhost:<端口>）；Unix 套接字时加上 "localhost"。
// ctx 结束时返回 nil，其余情况返回监听出错的原因。
func (s *Server) Serve(ctx context.Context, listener net.Listener) error {
	hosts := append([]string{}, s.allowedHosts...)
	hosts = append(hosts, listenerHosts(listener.Addr())...)
	mux := http.NewServeMux()
	mux.Handle(EndpointPath, s.handler(hosts))
	server := &http.Server{
		Handler:           mux,
		ReadHeaderTimeout: 10 * time.Second,
		// net/http 的内部错误日志可能带出请求的片段，不要。
		ErrorLog:  log.New(io.Discard, "", 0),
		ConnState: s.ConnState,
	}
	done := make(chan error, 1)
	go func() { done <- server.Serve(listener) }()
	select {
	case err := <-done:
		return err
	case <-ctx.Done():
		shutdown, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = server.Shutdown(shutdown)
		if err := <-done; err != nil && !errors.Is(err, http.ErrServerClosed) {
			return err
		}
		return nil
	}
}

func listenerHosts(addr net.Addr) []string {
	if addr.Network() == localipc.Network {
		return []string{"localhost"}
	}
	hosts := []string{addr.String()}
	if _, port, err := net.SplitHostPort(addr.String()); err == nil {
		hosts = append(hosts, net.JoinHostPort("localhost", port))
	}
	return hosts
}
