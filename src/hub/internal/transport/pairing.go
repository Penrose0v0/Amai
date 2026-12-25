package transport

import (
	"context"
	"errors"
	"slices"
	"time"

	"connectrpc.com/connect"
	"google.golang.org/protobuf/types/known/timestamppb"

	amaiv1 "github.com/Penrose0v0/Amai/src/hub/gen/amai/v1"
	"github.com/Penrose0v0/Amai/src/hub/gen/amai/v1/amaiv1connect"
	"github.com/Penrose0v0/Amai/src/hub/internal/auth"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// pairingService 实现 amai.v1.PairingService（ADR-0027）：薄层，规则都在认证服务里。
type pairingService struct{ server *Server }

var _ amaiv1connect.PairingServiceHandler = (*pairingService)(nil)

func pairingError(err error) *connect.Error {
	switch {
	case errors.Is(err, auth.ErrPairingBusy):
		return connect.NewError(connect.CodeResourceExhausted, errors.New("too many pairing requests; retry later"))
	case errors.Is(err, auth.ErrPairingClosed):
		return connect.NewError(connect.CodeFailedPrecondition, errors.New("the pairing request is closed"))
	}
	return authError(err)
}

// owner 确认调用方有 owner 角色。
func owner(ctx context.Context) (auth.Caller, *connect.Error) {
	caller, ok := auth.CallerFrom(ctx)
	if !ok {
		return caller, authError(auth.ErrUnauthenticated)
	}
	if !caller.Device.HasRole(auth.RoleOwner) {
		return caller, authError(auth.ErrPermissionDenied)
	}
	return caller, nil
}

func pairingState(state auth.PairingState) amaiv1.PairingState {
	switch state {
	case auth.PairingPending:
		return amaiv1.PairingState_PAIRING_STATE_PENDING
	case auth.PairingApproved:
		return amaiv1.PairingState_PAIRING_STATE_APPROVED
	case auth.PairingCompleted:
		return amaiv1.PairingState_PAIRING_STATE_COMPLETED
	case auth.PairingDenied:
		return amaiv1.PairingState_PAIRING_STATE_DENIED
	case auth.PairingFailed:
		return amaiv1.PairingState_PAIRING_STATE_FAILED
	default:
		return amaiv1.PairingState_PAIRING_STATE_EXPIRED
	}
}

func (s *pairingService) RequestPairing(_ context.Context, req *connect.Request[amaiv1.RequestPairingRequest]) (*connect.Response[amaiv1.RequestPairingResponse], error) {
	if s.server.cfg.Identity == nil {
		return nil, connect.NewError(connect.CodeFailedPrecondition, errors.New("this hub does not accept other devices"))
	}
	msg := req.Msg
	offer, err := s.server.cfg.Auth.RequestPairing(
		s.server.cfg.Identity.Fingerprint, msg.GetDevicePublicKey(), msg.GetDeviceNonce(), msg.GetDeviceName(), msg.GetPlatform(),
	)
	if err != nil {
		return nil, pairingError(err)
	}
	return connect.NewResponse(&amaiv1.RequestPairingResponse{
		RequestId: offer.RequestID, HubNonce: offer.HubNonce, HubName: s.server.cfg.Auth.HubName(), ExpiresInSeconds: seconds(offer.ExpiresIn),
	}), nil
}

func (s *pairingService) GetPairingRequest(_ context.Context, req *connect.Request[amaiv1.GetPairingRequestRequest]) (*connect.Response[amaiv1.GetPairingRequestResponse], error) {
	return connect.NewResponse(&amaiv1.GetPairingRequestResponse{State: pairingState(s.server.cfg.Auth.PairingState(req.Msg.GetRequestId()))}), nil
}

func (s *pairingService) CompletePairing(ctx context.Context, req *connect.Request[amaiv1.CompletePairingRequest]) (*connect.Response[amaiv1.CompletePairingResponse], error) {
	result, err := s.server.cfg.Auth.CompletePairing(ctx, req.Msg.GetRequestId(), req.Msg.GetDeviceProof())
	if err != nil {
		return nil, pairingError(err)
	}
	if !result.Accepted {
		s.server.log.Info("pairing proof rejected", "attempts_left", result.AttemptsLeft)
		return connect.NewResponse(&amaiv1.CompletePairingResponse{AttemptsLeft: int32(result.AttemptsLeft)}), nil
	}
	s.server.log.Info("device paired", "device", result.Device.ID)
	return connect.NewResponse(&amaiv1.CompletePairingResponse{
		Accepted: true, DeviceId: result.Device.ID, Roles: result.Device.Roles, HubProof: result.HubProof,
	}), nil
}

func (s *pairingService) ListPairingRequests(ctx context.Context, _ *connect.Request[amaiv1.ListPairingRequestsRequest]) (*connect.Response[amaiv1.ListPairingRequestsResponse], error) {
	if _, err := owner(ctx); err != nil {
		return nil, err
	}
	out := &amaiv1.ListPairingRequestsResponse{}
	for _, r := range s.server.cfg.Auth.PairingRequests() {
		out.Requests = append(out.Requests, &amaiv1.PairingRequest{
			RequestId: r.ID, DeviceName: r.Name, Platform: r.Platform, State: pairingState(r.State),
			RequestedAt: timestamppb.New(r.RequestedAt), ExpiresAt: timestamppb.New(r.ExpiresAt),
		})
	}
	return connect.NewResponse(out), nil
}

func (s *pairingService) ApprovePairingRequest(ctx context.Context, req *connect.Request[amaiv1.ApprovePairingRequestRequest]) (*connect.Response[amaiv1.ApprovePairingRequestResponse], error) {
	caller, denied := owner(ctx)
	if denied != nil {
		return nil, denied
	}
	code, expiresIn, err := s.server.cfg.Auth.ApprovePairing(caller.Device.ID, req.Msg.GetRequestId())
	if err != nil {
		return nil, pairingError(err)
	}
	s.server.log.Info("pairing request approved", "by", caller.Device.ID)
	return connect.NewResponse(&amaiv1.ApprovePairingRequestResponse{Code: code, ExpiresInSeconds: seconds(expiresIn)}), nil
}

func (s *pairingService) DenyPairingRequest(ctx context.Context, req *connect.Request[amaiv1.DenyPairingRequestRequest]) (*connect.Response[amaiv1.DenyPairingRequestResponse], error) {
	caller, denied := owner(ctx)
	if denied != nil {
		return nil, denied
	}
	if err := s.server.cfg.Auth.DenyPairing(req.Msg.GetRequestId()); err != nil {
		return nil, pairingError(err)
	}
	s.server.log.Info("pairing request denied", "by", caller.Device.ID)
	return connect.NewResponse(&amaiv1.DenyPairingRequestResponse{}), nil
}

func (s *pairingService) registered(ctx context.Context) ([]store.Device, *connect.Error) {
	devices, err := s.server.cfg.Auth.Registered(ctx)
	if err != nil {
		return nil, connect.NewError(connect.CodeUnavailable, errors.New("the device list cannot be read"))
	}
	return devices, nil
}

func (s *pairingService) ListDevices(ctx context.Context, _ *connect.Request[amaiv1.ListDevicesRequest]) (*connect.Response[amaiv1.ListDevicesResponse], error) {
	caller, denied := owner(ctx)
	if denied != nil {
		return nil, denied
	}
	devices, failed := s.registered(ctx)
	if failed != nil {
		return nil, failed
	}
	out := &amaiv1.ListDevicesResponse{}
	for _, d := range devices {
		out.Devices = append(out.Devices, &amaiv1.Device{
			Id: d.ID, Name: d.Name, Platform: d.Platform, Roles: d.Roles, PairedAt: timestamppb.New(d.CreatedAt),
			LastSeenAt: timestamp(d.LastSeenAt), RevokedAt: timestamp(d.RevokedAt),
			IsCaller: d.ID == caller.Device.ID, IsHub: d.ID == store.LocalDeviceID,
		})
	}
	return connect.NewResponse(out), nil
}

func (s *pairingService) RevokeDevice(ctx context.Context, req *connect.Request[amaiv1.RevokeDeviceRequest]) (*connect.Response[amaiv1.RevokeDeviceResponse], error) {
	caller, denied := owner(ctx)
	if denied != nil {
		return nil, denied
	}
	id := req.Msg.GetDeviceId()
	if id == store.LocalDeviceID {
		// Hub 本机的命令行就是这台设备：吊销之后再也没有办法在 Hub 上恢复管理。
		return nil, connect.NewError(connect.CodeFailedPrecondition, errors.New("the hub's own identity cannot be revoked"))
	}
	devices, failed := s.registered(ctx)
	if failed != nil {
		return nil, failed
	}
	i := slices.IndexFunc(devices, func(d store.Device) bool { return d.ID == id })
	if i < 0 {
		return nil, connect.NewError(connect.CodeNotFound, errors.New("no such device"))
	}
	if err := s.server.cfg.Auth.Revoke(ctx, id); err != nil {
		return nil, connect.NewError(connect.CodeUnavailable, errors.New("the device could not be revoked"))
	}
	s.server.log.Info("device revoked", "device", id, "by", caller.Device.ID)
	return connect.NewResponse(&amaiv1.RevokeDeviceResponse{AlreadyRevoked: devices[i].RevokedAt != nil}), nil
}

func timestamp(t *time.Time) *timestamppb.Timestamp {
	if t == nil {
		return nil
	}
	return timestamppb.New(*t)
}

func seconds(d time.Duration) int32 { return int32(d / time.Second) }
