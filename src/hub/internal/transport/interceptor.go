package transport

import (
	"context"
	"errors"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"time"

	"connectrpc.com/connect"
	"google.golang.org/protobuf/proto"

	"github.com/Penrose0v0/Amai/src/hub/gen/amai/v1/amaiv1connect"
	"github.com/Penrose0v0/Amai/src/hub/internal/auth"
	"github.com/Penrose0v0/Amai/src/hub/internal/localipc"
)

// 不需要令牌的方法：握手、配对、取挑战、登录（session.proto、pairing.proto：其余服务都需要）。
var anonymousProcedures = map[string]bool{
	amaiv1connect.SessionServiceHelloProcedure:           true,
	amaiv1connect.SessionServicePairProcedure:            true,
	amaiv1connect.SessionServiceCreateChallengeProcedure: true,
	amaiv1connect.SessionServiceLoginProcedure:           true,
	// 在新设备上发起的配对（pairing.proto）：这时它还没有身份。
	amaiv1connect.PairingServiceRequestPairingProcedure:    true,
	amaiv1connect.PairingServiceGetPairingRequestProcedure: true,
	amaiv1connect.PairingServiceCompletePairingProcedure:   true,
}

// standingProcedures 是一直开着的流：不占每台设备的并发位置（否则它们自己就占去一半），另有自己的上限。
var standingProcedures = map[string]bool{
	amaiv1connect.DeviceControlServiceAttachProcedure:         true,
	amaiv1connect.DeviceControlServiceWatchApprovalsProcedure: true,
}

// limiter 是并发上限：每台设备一个，没有认证的请求共用一个。超出时立即拒绝（可重试），不排队——
// 排队会让一台设备的积压占住连接与内存。
type limiter struct {
	perDevice int
	anonymous chan struct{}
	mu        sync.Mutex
	devices   map[string]*deviceSlots
}

type deviceSlots struct {
	inFlight int
}

func newLimiter(perDevice, anonymous int) *limiter {
	return &limiter{perDevice: perDevice, anonymous: make(chan struct{}, anonymous), devices: map[string]*deviceSlots{}}
}

// acquire 占一个位置；占不到时 ok 为 false。deviceID 为空表示没有认证的请求。
func (l *limiter) acquire(deviceID string) (release func(), ok bool) {
	if deviceID == "" {
		select {
		case l.anonymous <- struct{}{}:
			return func() { <-l.anonymous }, true
		default:
			return nil, false
		}
	}
	l.mu.Lock()
	defer l.mu.Unlock()
	slots := l.devices[deviceID]
	if slots == nil {
		slots = &deviceSlots{}
		l.devices[deviceID] = slots
	}
	if slots.inFlight >= l.perDevice {
		return nil, false
	}
	slots.inFlight++
	return func() {
		l.mu.Lock()
		slots.inFlight--
		if slots.inFlight == 0 {
			delete(l.devices, deviceID)
		}
		l.mu.Unlock()
	}, true
}

// bearer 取出 Authorization 头里的令牌。
func bearer(header http.Header) string {
	value := header.Get("Authorization")
	if len(value) > 7 && strings.EqualFold(value[:7], "Bearer ") {
		return strings.TrimSpace(value[7:])
	}
	return ""
}

// authError 把认证的错误类别映射到 Connect 的错误码。回给调用方的文字是固定的，不带细节。
func authError(err error) *connect.Error {
	switch {
	case errors.Is(err, auth.ErrUnauthenticated):
		return connect.NewError(connect.CodeUnauthenticated, errors.New("unauthenticated"))
	case errors.Is(err, auth.ErrPermissionDenied):
		return connect.NewError(connect.CodePermissionDenied, errors.New("permission denied"))
	case errors.Is(err, auth.ErrInvalidArgument):
		return connect.NewError(connect.CodeInvalidArgument, errors.New("invalid argument"))
	default:
		return connect.NewError(connect.CodeInternal, errors.New("internal error"))
	}
}

// checkProtocolVersion 检查请求头里声明的协议版本。
func checkProtocolVersion(header http.Header) *connect.Error {
	value := header.Get(ProtocolVersionHeader)
	if value == "" {
		return connect.NewError(connect.CodeFailedPrecondition, errors.New("the "+ProtocolVersionHeader+" header is required"))
	}
	version, err := strconv.Atoi(value)
	if err != nil || version < 1 {
		return connect.NewError(connect.CodeInvalidArgument, errors.New("the "+ProtocolVersionHeader+" header is not a protocol version"))
	}
	if version < MinClientProtocolVersion {
		// Node 应继续本地采集与缓冲，暂停上传并提示升级。
		return connect.NewError(connect.CodeFailedPrecondition, errors.New("the client protocol version is no longer accepted; upgrade the client"))
	}
	return nil
}

// admit 是每个请求进门时的检查，Connect 的拦截器与普通 HTTP 端点共用：
// 认证 → 协议版本 → limits 的并发上限。返回带调用方的 context 与释放并发位置的函数。
func (s *Server) admit(ctx context.Context, header http.Header, anonymous, versionExempt bool, limits *limiter) (context.Context, string, func(), *connect.Error) {
	deviceID := ""
	if !anonymous {
		caller, err := s.cfg.Auth.Authenticate(bearer(header), auth.PeerFrom(ctx))
		if err != nil {
			return ctx, "", nil, authError(err)
		}
		ctx = auth.WithCaller(ctx, caller)
		deviceID = caller.Device.ID
	}
	if !versionExempt {
		if err := checkProtocolVersion(header); err != nil {
			return ctx, deviceID, nil, err
		}
	}
	release, ok := limits.acquire(deviceID)
	if !ok {
		return ctx, deviceID, nil, connect.NewError(connect.CodeResourceExhausted, errors.New("too many concurrent requests; retry later"))
	}
	if anonymous {
		return ctx, deviceID, release, nil
	}
	// 设备在请求进行中被吊销：中止它（尤其是开着的流），不等令牌下一次被检查。
	ctx, cancel := context.WithCancelCause(ctx)
	unbind := context.AfterFunc(s.cfg.Auth.Alive(deviceID), func() { cancel(errRevoked) })
	return ctx, deviceID, func() {
		unbind()
		cancel(nil)
		release()
	}, nil
}

// errRevoked 是请求因设备被吊销而中止的原因。
var errRevoked = errors.New("transport: the device was revoked")

func revokedDuring(ctx context.Context) bool { return errors.Is(context.Cause(ctx), errRevoked) }

func transportName(ctx context.Context) string {
	if auth.PeerFrom(ctx).Local {
		return localipc.Network
	}
	return "tls"
}

// logRequest 写一条结构化日志：方法名、设备标识、耗时、结果类别、字节数。没有别的。
func (s *Server) logRequest(ctx context.Context, method, deviceID, result string, started time.Time, requestBytes, responseBytes int64) {
	s.log.LogAttrs(ctx, levelFor(result), "request",
		slogString("method", method),
		slogString("device", deviceID),
		slogString("transport", transportName(ctx)),
		slogString("result", result),
		slogInt("duration_ms", time.Since(started).Milliseconds()),
		slogInt("request_bytes", requestBytes),
		slogInt("response_bytes", responseBytes),
	)
}

// interceptor 是 Connect 的拦截器：panic 恢复 → 日志 → 认证 → 协议版本 → 每设备并发上限。
type interceptor struct{ server *Server }

func (i *interceptor) WrapUnary(next connect.UnaryFunc) connect.UnaryFunc {
	return func(ctx context.Context, req connect.AnyRequest) (response connect.AnyResponse, err error) {
		s := i.server
		started := time.Now()
		procedure := req.Spec().Procedure
		deviceID := ""
		var requestBytes, responseBytes int64
		if message, ok := req.Any().(proto.Message); ok {
			requestBytes = int64(proto.Size(message))
		}
		defer func() {
			if recovered := recover(); recovered != nil {
				// panic 的值可能带着请求里的内容：不进日志，只记发生过。
				response, err = nil, connect.NewError(connect.CodeInternal, errors.New("internal error"))
			}
			result := "ok"
			if err != nil {
				result = connect.CodeOf(err).String()
			} else if response != nil {
				if message, ok := response.Any().(proto.Message); ok {
					responseBytes = int64(proto.Size(message))
				}
			}
			s.logRequest(ctx, procedure, deviceID, result, started, requestBytes, responseBytes)
		}()

		anonymous := anonymousProcedures[procedure]
		// Hello 不检查版本头：版本不兼容的 Node 也要能问到"Hub 接受的最低版本是多少"。
		versionExempt := procedure == amaiv1connect.SessionServiceHelloProcedure
		admitted, id, release, admitErr := s.admit(ctx, req.Header(), anonymous, versionExempt, s.limits)
		deviceID = id
		if admitErr != nil {
			return nil, admitErr
		}
		defer release()
		response, err = next(admitted, req)
		if err != nil && revokedDuring(admitted) {
			return nil, authError(auth.ErrUnauthenticated)
		}
		return response, err
	}
}

func (i *interceptor) WrapStreamingClient(next connect.StreamingClientFunc) connect.StreamingClientFunc {
	return next
}

// errStopping 是流因 Hub 正在关闭而中止的原因。
var errStopping = errors.New("the hub is shutting down")

// WrapStreamingHandler：流式方法同样先过认证与版本检查；设备在流开着时被吊销，流以"没有认证"结束；Hub 关闭时以"不可用"结束。
func (i *interceptor) WrapStreamingHandler(next connect.StreamingHandlerFunc) connect.StreamingHandlerFunc {
	return func(ctx context.Context, conn connect.StreamingHandlerConn) error {
		procedure := conn.Spec().Procedure
		limits := i.server.limits
		if standingProcedures[procedure] {
			limits = i.server.standing
		}
		admitted, _, release, err := i.server.admit(ctx, conn.RequestHeader(), anonymousProcedures[procedure], false, limits)
		if err != nil {
			return err
		}
		defer release()
		admitted, cancel := context.WithCancelCause(admitted)
		defer cancel(nil)
		defer context.AfterFunc(i.server.streams, func() { cancel(errStopping) })()
		streamErr := next(admitted, conn)
		switch {
		case revokedDuring(admitted):
			return authError(auth.ErrUnauthenticated)
		case errors.Is(context.Cause(admitted), errStopping):
			return connect.NewError(connect.CodeUnavailable, errStopping)
		}
		return streamErr
	}
}
