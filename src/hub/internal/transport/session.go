package transport

import (
	"context"
	"errors"
	"math"

	"connectrpc.com/connect"
	"google.golang.org/protobuf/types/known/timestamppb"

	amaiv1 "github.com/Penrose0v0/Amai/src/hub/gen/amai/v1"
	"github.com/Penrose0v0/Amai/src/hub/gen/amai/v1/amaiv1connect"
	"github.com/Penrose0v0/Amai/src/hub/internal/auth"
)

// sessionService 实现 amai.v1.SessionService：薄层，解码 → 调用认证服务 → 编码。
type sessionService struct{ server *Server }

var _ amaiv1connect.SessionServiceHandler = (*sessionService)(nil)

// Hello 是版本与能力握手。不需要令牌；请求里 Client 声明的版本与能力只用来协商，不构成任何身份或权限。
func (s *sessionService) Hello(_ context.Context, _ *connect.Request[amaiv1.HelloRequest]) (*connect.Response[amaiv1.HelloResponse], error) {
	info := s.server.cfg.Hello
	return connect.NewResponse(&amaiv1.HelloResponse{
		ProtocolVersion:          ProtocolVersion,
		MinClientProtocolVersion: MinClientProtocolVersion,
		HostVersion:              info.HostVersion,
		Capabilities:             append([]string(nil), info.Capabilities...),
		HostTime:                 timestamppb.New(s.server.now()),
		MinRedactionVersion:      int32(info.MinRedactionVersion),
		L4RulesVersion:           info.L4RulesVersion,
	}), nil
}

// Pair 用一次性配对码登记一台新设备。
func (s *sessionService) Pair(ctx context.Context, req *connect.Request[amaiv1.PairRequest]) (*connect.Response[amaiv1.PairResponse], error) {
	msg := req.Msg
	device, err := s.server.cfg.Auth.Pair(ctx, msg.GetPairingCode(), msg.GetDevicePublicKey(), msg.GetDeviceName(), msg.GetPlatform())
	if err != nil {
		return nil, authError(err)
	}
	return connect.NewResponse(&amaiv1.PairResponse{DeviceId: device.ID, Roles: device.Roles}), nil
}

// CreateChallenge 取一个一次性的 nonce。
func (s *sessionService) CreateChallenge(_ context.Context, req *connect.Request[amaiv1.CreateChallengeRequest]) (*connect.Response[amaiv1.CreateChallengeResponse], error) {
	nonce, err := s.server.cfg.Auth.CreateChallenge(req.Msg.GetDeviceId())
	if err != nil {
		return nil, authError(err)
	}
	return connect.NewResponse(&amaiv1.CreateChallengeResponse{Nonce: nonce}), nil
}

// Login 用设备密钥对 nonce 的签名换取短期访问令牌。
func (s *sessionService) Login(ctx context.Context, req *connect.Request[amaiv1.LoginRequest]) (*connect.Response[amaiv1.LoginResponse], error) {
	msg := req.Msg
	token, ttl, err := s.server.cfg.Auth.Login(ctx, msg.GetDeviceId(), msg.GetNonce(), msg.GetSignature())
	if err != nil {
		return nil, authError(err)
	}
	return connect.NewResponse(&amaiv1.LoginResponse{AccessToken: token, ExpiresInSeconds: int64(ttl.Seconds())}), nil
}

// ReportRuntimeHints 接收同机 Client 上报的运行时提示。提示描述的是 Host 所在机器的状态（电源、用户是否在用助手），
// 所以只接受经本机 Unix socket 连接、与 Host 同一用户的设备（与本地令牌相同的同机判定，取不到对端凭据时拒绝）；
// 经 TLS 连接的设备即使已配对也拒绝——它的电源与 Host 做不做重活无关。
func (s *sessionService) ReportRuntimeHints(
	ctx context.Context, req *connect.Request[amaiv1.ReportRuntimeHintsRequest],
) (*connect.Response[amaiv1.ReportRuntimeHintsResponse], error) {
	if _, ok := auth.CallerFrom(ctx); !ok {
		return nil, connect.NewError(connect.CodeUnauthenticated, errors.New("unauthenticated"))
	}
	if !auth.PeerFrom(ctx).SameUser() {
		return nil, connect.NewError(connect.CodePermissionDenied, errors.New("runtime hints are accepted only from a client on the host's machine"))
	}
	if s.server.cfg.RuntimeHints == nil {
		return nil, connect.NewError(connect.CodeUnimplemented, errors.New("this host does not use runtime hints"))
	}
	validFor, err := s.server.cfg.RuntimeHints(ctx, req.Msg)
	if err != nil {
		return nil, connect.NewError(connect.CodeInternal, errors.New("internal error"))
	}
	return connect.NewResponse(&amaiv1.ReportRuntimeHintsResponse{
		ValidForSeconds: int32(min(validFor.Seconds(), math.MaxInt32)),
	}), nil
}
