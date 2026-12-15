package transport

import (
	"context"

	"connectrpc.com/connect"
	"google.golang.org/protobuf/types/known/timestamppb"

	amaiv1 "github.com/Penrose0v0/Amai/host/gen/amai/v1"
	"github.com/Penrose0v0/Amai/host/gen/amai/v1/amaiv1connect"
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
