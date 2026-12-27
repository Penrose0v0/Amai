// Package transport 是 Hub 对外的传输层：本机通道（internal/localipc）与 TLS 的监听、Connect 处理器与拦截器、
// 会话服务（握手、配对、挑战、登录）、图像上传端点，以及给本机命令行用的管理端点
// （docs/host-client-architecture.md §6.1–§6.3、§7.6；E19 的实测结论）。
//
// 这是唯一把认证结果变成设备与访问主体的地方：拦截器从连接与请求头得出调用方，放进 context；
// 之后的处理器只从 context 里取，不读请求体里的任何身份声明。
//
// 日志只有方法名、设备标识、耗时、结果类别与字节数。绝不记录请求或响应的内容。
package transport

import (
	"context"
	"crypto/tls"
	"errors"
	"fmt"
	"log/slog"
	"net"
	"net/http"
	"slices"
	"sync"
	"time"

	"connectrpc.com/connect"

	amaiv1 "github.com/Penrose0v0/Amai/src/hub/gen/amai/v1"
	"github.com/Penrose0v0/Amai/src/hub/gen/amai/v1/amaiv1connect"
	"github.com/Penrose0v0/Amai/src/hub/internal/auth"
	"github.com/Penrose0v0/Amai/src/hub/internal/localipc"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

const (
	// ProtocolVersion 是这个 Hub 说的协议版本；MinClientProtocolVersion 是它接受的最低 Node 协议版本。
	ProtocolVersion          = 1
	MinClientProtocolVersion = 1
	// ProtocolVersionHeader：Node 在每个请求上声明自己的协议版本（Hello 除外：它本身就是用来协商版本的）。
	ProtocolVersionHeader = "Amai-Protocol-Version"

	// DefaultMaxRequestBytes：一个 RPC 请求体的上限。
	DefaultMaxRequestBytes = 8 << 20
	// DefaultMaxBlobBytes：一张上传图像的上限（与图像编解码的上限相同）。
	DefaultMaxBlobBytes = 32 << 20
	// DefaultPerDeviceConcurrency：每台设备同时在处理的请求数上限。
	DefaultPerDeviceConcurrency = 4
	// DefaultAnonymousConcurrency：没有认证的请求（握手、配对、挑战、登录）同时在处理的总数上限。
	DefaultAnonymousConcurrency = 32
	// standingConcurrency：每台设备一直开着的流的上限。平常是两条；断线后重连时，旧的还没有被发现断开。
	standingConcurrency = 8
)

// BlobStore 是图像上传端点用到的存储接口（*store.Store 满足它）。
type BlobStore interface {
	StageImage(ctx context.Context, sha256Hex, contentType string, data []byte) (store.StagedImage, error)
	HasStagedImage(sha256Hex, contentType string) bool
}

// HelloInfo 是握手响应里 Hub 一侧的信息。
type HelloInfo struct {
	HostVersion         string
	Capabilities        []string
	MinRedactionVersion int
	L4RulesVersion      string
}

// Config 是传输层的配置。
type Config struct {
	// SocketPath：本机通道的端点（internal/localipc）；为空时不开。TCPAddr：TLS 的监听地址（如 "127.0.0.1:47800"）；为空时不开。
	// 两者至少开一个。
	SocketPath string
	TCPAddr    string
	// Identity：TLS 用的 Hub 身份；开 TCP 时必需。
	Identity *auth.HubIdentity
	// AdvertisedAddresses：配对信息里给设备的地址候选；为空时用实际的监听地址。
	AdvertisedAddresses []string

	Auth   *auth.Service
	Blobs  BlobStore
	Ingest amaiv1connect.IngestServiceHandler
	Hello  HelloInfo
	// Status 返回不含内容的诊断状态（doctor 用）；为 nil 时管理端点报告不可用。
	Status func(ctx context.Context) (any, error)
	// Register 在内置的处理器之外再挂上别的服务（查询服务、旧对话记录、更多的管理端点）。options 带着与内置服务
	// 相同的拦截器（认证、协议版本、并发上限、日志）与上限；普通 HTTP 端点用 Server.Authenticated 或 Server.Admin
	// 套上同样的门槛。为 nil 时不挂。
	Register func(mux *http.ServeMux, s *Server, options connect.HandlerOption) error
	// RuntimeHints 接收同机 Node 上报的运行时提示（SessionService.ReportRuntimeHints），返回提示的有效期。
	// 传输层先确认调用方已认证、经本机通道连接并且与 Hub 是同一用户；为 nil 时这个方法返回 UNIMPLEMENTED。
	RuntimeHints func(ctx context.Context, report *amaiv1.ReportRuntimeHintsRequest) (validFor time.Duration, err error)

	Logger *slog.Logger
	Now    func() time.Time
	// ConnState 为 nil 以外时接到 http.Server.ConnState（按需启动的 Hub 用它判断是否空闲）。
	ConnState func(net.Conn, http.ConnState)

	MaxRequestBytes      int
	MaxBlobBytes         int64
	PerDeviceConcurrency int
	AnonymousConcurrency int
}

// Server 是启动后的传输层。
type Server struct {
	cfg     Config
	log     *slog.Logger
	now     func() time.Time
	handler http.Handler
	limits  *limiter
	// standing 是一直开着的流（standingProcedures）的并发上限。
	standing *limiter

	mu        sync.Mutex
	localLn   net.Listener
	tcpLn     net.Listener
	servers   []*http.Server
	serveErrs chan error
	started   bool
	stopping  bool
	// streams 结束时，开着的流随之结束：订阅变更的流会一直开着，关闭时等不到它自己结束。
	streams    context.Context
	endStreams context.CancelFunc
	// tcpServer 服务 tcpLn；tcpRequested 是要求监听的地址（端口可以是 0），与实际的地址不一定相同。
	tcpServer    *http.Server
	tcpRequested string
}

// New 装配处理器。不开始监听。
func New(cfg Config) (*Server, error) {
	if cfg.Auth == nil || cfg.Blobs == nil || cfg.Ingest == nil {
		return nil, errors.New("transport: auth, blob store and ingest service are required")
	}
	if cfg.SocketPath == "" && cfg.TCPAddr == "" {
		return nil, errors.New("transport: neither a local endpoint nor a TCP address is configured")
	}
	if cfg.TCPAddr != "" && cfg.Identity == nil {
		return nil, errors.New("transport: a hub identity is required to listen on TCP")
	}
	if cfg.Logger == nil {
		cfg.Logger = slog.Default()
	}
	if cfg.Now == nil {
		cfg.Now = time.Now
	}
	if cfg.MaxRequestBytes <= 0 {
		cfg.MaxRequestBytes = DefaultMaxRequestBytes
	}
	if cfg.MaxBlobBytes <= 0 {
		cfg.MaxBlobBytes = DefaultMaxBlobBytes
	}
	if cfg.PerDeviceConcurrency <= 0 {
		cfg.PerDeviceConcurrency = DefaultPerDeviceConcurrency
	}
	if cfg.AnonymousConcurrency <= 0 {
		cfg.AnonymousConcurrency = DefaultAnonymousConcurrency
	}
	s := &Server{
		cfg: cfg, log: cfg.Logger, now: cfg.Now,
		limits: newLimiter(cfg.PerDeviceConcurrency, cfg.AnonymousConcurrency), standing: newLimiter(standingConcurrency, 0),
	}
	s.streams, s.endStreams = context.WithCancel(context.Background())
	handler, err := s.routes()
	if err != nil {
		return nil, err
	}
	s.handler = handler
	return s, nil
}

// Handler 返回装配好的 HTTP 处理器（测试用）。
func (s *Server) Handler() http.Handler { return s.handler }

func (s *Server) routes() (http.Handler, error) {
	options := connect.WithHandlerOptions(
		connect.WithInterceptors(&interceptor{server: s}),
		connect.WithReadMaxBytes(s.cfg.MaxRequestBytes),
		// 拦截器之外的 panic（编解码等）也不让进程崩溃；值不进日志（可能带内容）。
		connect.WithRecover(func(_ context.Context, spec connect.Spec, _ http.Header, _ any) error {
			s.log.Error("rpc panic", "method", spec.Procedure)
			return connect.NewError(connect.CodeInternal, errors.New("internal error"))
		}),
	)
	mux := http.NewServeMux()
	mux.Handle(amaiv1connect.NewSessionServiceHandler(&sessionService{server: s}, options))
	mux.Handle(amaiv1connect.NewPairingServiceHandler(&pairingService{server: s}, options))
	mux.Handle(amaiv1connect.NewIngestServiceHandler(s.cfg.Ingest, options))
	mux.Handle("PUT /v1/blobs/{sha256}", s.guard("PUT /v1/blobs", auth.RoleSensor, s.putBlob))
	mux.Handle("HEAD /v1/blobs/{sha256}", s.guard("HEAD /v1/blobs", auth.RoleSensor, s.headBlob))
	mux.Handle("POST /v1/admin/pairing-codes", s.guard("POST /v1/admin/pairing-codes", auth.RoleOwner, s.createPairingCode))
	mux.Handle("POST /v1/admin/devices/{id}/roles", s.guard("POST /v1/admin/devices/roles", auth.RoleOwner, s.grantDeviceRoles))
	mux.Handle("GET /v1/admin/status", s.guard("GET /v1/admin/status", auth.RoleOwner, s.status))
	if s.cfg.Register != nil {
		if err := s.cfg.Register(mux, s, options); err != nil {
			return nil, fmt.Errorf("transport: register: %w", err)
		}
	}
	return mux, nil
}

// Listen 打开配置的监听。任何一个打不开都返回错误，并关掉已经打开的。
func (s *Server) Listen() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.cfg.SocketPath != "" {
		ln, err := localipc.Listen(s.cfg.SocketPath)
		if err != nil {
			return err
		}
		s.localLn = ln
	}
	if s.cfg.TCPAddr != "" {
		ln, err := net.Listen("tcp", s.cfg.TCPAddr)
		if err != nil {
			if s.localLn != nil {
				_ = s.localLn.Close()
				localipc.Remove(s.cfg.SocketPath)
				s.localLn = nil
			}
			return fmt.Errorf("transport: listen on %s: %w", s.cfg.TCPAddr, err)
		}
		s.tcpLn = ln
		s.tcpRequested = s.cfg.TCPAddr
	}
	return nil
}

// SetTCP 在运行中改变 TLS 的监听地址；addr 为空时停止监听，已有的网络连接随之断开。本机 socket 不受影响。
// 新的地址打不开时返回错误，这时不监听网络（原来的已经关掉）。地址没有变时什么都不做。
func (s *Server) SetTCP(addr string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if !s.started || s.stopping {
		return errors.New("transport: not running")
	}
	if addr != "" && s.cfg.Identity == nil {
		return errors.New("transport: a hub identity is required to listen on TCP")
	}
	if addr == s.tcpRequested && (addr == "" || s.tcpLn != nil) {
		return nil
	}
	if s.tcpServer != nil {
		_ = s.tcpServer.Close()
	}
	s.tcpServer, s.tcpLn, s.tcpRequested = nil, nil, ""
	if addr == "" {
		return nil
	}
	ln, err := net.Listen("tcp", addr)
	if err != nil {
		return fmt.Errorf("transport: listen on %s: %w", addr, err)
	}
	s.tcpLn, s.tcpRequested = ln, addr
	server := s.newTLSServer()
	s.tcpServer = server
	go func() {
		// 运行中打开的监听出错时只是不再接受网络连接，不影响本机的服务：清掉它，下一次 SetTCP 会重新打开。
		if err := serveResult(server.ServeTLS(ln, "", "")); err != nil {
			s.log.Error("the network listener stopped")
			s.mu.Lock()
			if s.tcpServer == server {
				s.tcpServer, s.tcpLn, s.tcpRequested = nil, nil, ""
			}
			s.mu.Unlock()
		}
	}()
	return nil
}

func (s *Server) newTLSServer() *http.Server {
	server := s.newHTTPServer()
	server.TLSConfig = &tls.Config{
		MinVersion:   tls.VersionTLS13,
		Certificates: []tls.Certificate{s.cfg.Identity.Certificate},
		NextProtos:   []string{"h2", "http/1.1"},
	}
	return server
}

// SocketPath 返回本机通道的端点；没有开时为空。
func (s *Server) SocketPath() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.localLn == nil {
		return ""
	}
	return s.cfg.SocketPath
}

// TCPAddr 返回 TLS 实际监听的地址（配置里端口为 0 时是系统分配的端口）；没有开时为空。
func (s *Server) TCPAddr() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.tcpLn == nil {
		return ""
	}
	return s.tcpLn.Addr().String()
}

// Addresses 返回配对信息里给设备的地址候选。
func (s *Server) Addresses() []string {
	if len(s.cfg.AdvertisedAddresses) > 0 {
		return append([]string(nil), s.cfg.AdvertisedAddresses...)
	}
	if addr := s.TCPAddr(); addr != "" {
		return []string{addr}
	}
	return nil
}

func (s *Server) newHTTPServer() *http.Server {
	return &http.Server{
		Handler:           s.handler,
		ReadHeaderTimeout: 10 * time.Second,
		ReadTimeout:       5 * time.Minute,
		IdleTimeout:       2 * time.Minute,
		MaxHeaderBytes:    64 << 10,
		// 对端信息在建立连接时取一次，随连接的 context 传给每个请求。
		ConnContext: func(ctx context.Context, conn net.Conn) context.Context {
			if tlsConn, ok := conn.(*tls.Conn); ok {
				conn = tlsConn.NetConn()
			}
			return auth.WithPeer(ctx, auth.PeerOf(conn))
		},
		// 标准库的服务器日志（握手失败等）不含请求内容，但格式不受控：只留类别。
		ErrorLog:  slog.NewLogLogger(discardHandler{}, slog.LevelDebug),
		ConnState: s.cfg.ConnState,
	}
}

// Start 开始在已经打开的监听上服务。立即返回；监听出错（不是正常关闭）时错误从 Wait 返回。
func (s *Server) Start() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.started {
		return errors.New("transport: already started")
	}
	if s.localLn == nil && s.tcpLn == nil {
		return errors.New("transport: Listen was not called")
	}
	s.started = true
	s.serveErrs = make(chan error, 2)
	if s.localLn != nil {
		server := s.newHTTPServer()
		// 本机通道上是明文：HTTP/1.1，以及不加密的 HTTP/2（给会说 h2c 的客户端）。
		protocols := new(http.Protocols)
		protocols.SetHTTP1(true)
		protocols.SetUnencryptedHTTP2(true)
		server.Protocols = protocols
		s.servers = append(s.servers, server)
		ln := s.localLn
		go func() { s.serveErrs <- serveResult(server.Serve(ln)) }()
	}
	if s.tcpLn != nil {
		server := s.newTLSServer()
		s.tcpServer = server
		s.servers = append(s.servers, server)
		ln := s.tcpLn
		go func() { s.serveErrs <- serveResult(server.ServeTLS(ln, "", "")) }()
	}
	return nil
}

func serveResult(err error) error {
	if errors.Is(err, http.ErrServerClosed) {
		return nil
	}
	return err
}

// Wait 等到某个监听停止服务。正常关闭返回 nil。
func (s *Server) Wait() error {
	s.mu.Lock()
	errs, n := s.serveErrs, len(s.servers)
	s.mu.Unlock()
	var first error
	for i := 0; i < n; i++ {
		if err := <-errs; err != nil && first == nil {
			first = err
		}
	}
	return first
}

// Shutdown 优雅关闭：停止接收新连接，结束开着的流，等在途的请求做完；ctx 到期时强行关闭剩下的连接。最后删掉 socket 文件
// （有的话）。
func (s *Server) Shutdown(ctx context.Context) error {
	s.endStreams()
	s.mu.Lock()
	s.stopping = true
	servers := append([]*http.Server(nil), s.servers...)
	if s.tcpServer != nil && !slices.Contains(servers, s.tcpServer) {
		servers = append(servers, s.tcpServer)
	}
	localLn, tcpLn, started := s.localLn, s.tcpLn, s.started
	s.mu.Unlock()
	var errs []error
	if !started {
		// 打开了监听但还没开始服务。
		for _, ln := range []net.Listener{localLn, tcpLn} {
			if ln != nil {
				_ = ln.Close()
			}
		}
	}
	var wg sync.WaitGroup
	results := make([]error, len(servers))
	for i, server := range servers {
		wg.Add(1)
		go func() {
			defer wg.Done()
			if err := server.Shutdown(ctx); err != nil {
				_ = server.Close()
				results[i] = err
			}
		}()
	}
	wg.Wait()
	errs = append(errs, results...)
	if localLn != nil {
		localipc.Remove(s.cfg.SocketPath)
	}
	return errors.Join(errs...)
}

// discardHandler 丢弃一切（标准库服务器的内部日志）。
type discardHandler struct{}

func (discardHandler) Enabled(context.Context, slog.Level) bool  { return false }
func (discardHandler) Handle(context.Context, slog.Record) error { return nil }
func (d discardHandler) WithAttrs([]slog.Attr) slog.Handler      { return d }
func (d discardHandler) WithGroup(string) slog.Handler           { return d }
