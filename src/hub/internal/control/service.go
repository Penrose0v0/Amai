package control

import (
	"context"
	"errors"
	"net/http"
	"slices"
	"strings"
	"time"

	"connectrpc.com/connect"

	amaiv1 "github.com/Penrose0v0/Amai/src/hub/gen/amai/v1"
	"github.com/Penrose0v0/Amai/src/hub/gen/amai/v1/amaiv1connect"
	"github.com/Penrose0v0/Amai/src/hub/internal/auth"
	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// service 是 amai.v1.DeviceControlService 的 Connect 处理器。调用方由 transport 的认证放进 context。
type service struct{ c *Controller }

var _ amaiv1connect.DeviceControlServiceHandler = service{}

// Register 把服务挂到 mux 上。options 由 transport 给出（拦截器、读写上限）。
func (c *Controller) Register(mux *http.ServeMux, options ...connect.HandlerOption) {
	mux.Handle(amaiv1connect.NewDeviceControlServiceHandler(service{c}, options...))
}

func caller(ctx context.Context, role string) (string, error) {
	who, ok := auth.CallerFrom(ctx)
	if !ok {
		return "", connect.NewError(connect.CodeUnauthenticated, errors.New("unauthenticated"))
	}
	if !who.Device.HasRole(role) {
		return "", connect.NewError(connect.CodePermissionDenied, errors.New("permission denied"))
	}
	return who.Device.ID, nil
}

var errHubClosing = connect.NewError(connect.CodeUnavailable, errors.New("the hub is shutting down"))

func (s service) Attach(ctx context.Context, req *connect.Request[amaiv1.AttachRequest], stream *connect.ServerStream[amaiv1.AttachResponse]) error {
	device, err := caller(ctx, auth.RoleSensor)
	if err != nil {
		return err
	}
	var capabilities []domain.DeviceCapability
	for _, value := range req.Msg.GetCapabilities() {
		// 不认识的（更新的设备报告的）不算。
		if capability := capabilityFromProto(value); capability != "" && !slices.Contains(capabilities, capability) {
			capabilities = append(capabilities, capability)
		}
	}
	n := s.c.attach(device, capabilities, req.Msg.GetShell())
	defer s.c.detach(n)
	s.c.log.Info("device attached", "device", device, "capabilities", len(capabilities))
	defer s.c.log.Info("device detached", "device", device)

	keepAlive := &amaiv1.AttachResponse{Event: &amaiv1.AttachResponse_KeepAlive{KeepAlive: &amaiv1.AttachKeepAlive{}}}
	event := keepAlive
	ticker := time.NewTicker(s.c.opts.KeepAlive)
	defer ticker.Stop()
	for {
		if err := stream.Send(event); err != nil {
			return err
		}
		select {
		case event = <-n.events:
		case <-ticker.C:
			event = keepAlive
		case <-n.gone:
			return connect.NewError(connect.CodeAborted, errors.New("the device attached again"))
		case <-s.c.closed:
			return errHubClosing
		case <-ctx.Done():
			return ctx.Err()
		}
	}
}

func (s service) Complete(ctx context.Context, req *connect.Request[amaiv1.CompleteRequest]) (*connect.Response[amaiv1.CompleteResponse], error) {
	device, err := caller(ctx, auth.RoleSensor)
	if err != nil {
		return nil, err
	}
	if !s.c.complete(device, req.Msg) {
		return nil, connect.NewError(connect.CodeNotFound, errors.New("nobody is waiting for this operation"))
	}
	return connect.NewResponse(&amaiv1.CompleteResponse{}), nil
}

func (s service) GetDeviceControl(ctx context.Context, _ *connect.Request[amaiv1.GetDeviceControlRequest]) (*connect.Response[amaiv1.GetDeviceControlResponse], error) {
	if _, err := caller(ctx, auth.RoleOwner); err != nil {
		return nil, err
	}
	grants, err := s.c.opts.Store.DeviceGrants(ctx)
	if err != nil {
		return nil, connect.NewError(connect.CodeUnavailable, errors.New("the grants cannot be read"))
	}
	out := &amaiv1.GetDeviceControlResponse{Attached: s.c.attached()}
	for _, g := range grants {
		mode := amaiv1.DeviceGrantMode_DEVICE_GRANT_MODE_ASK
		switch g.Mode {
		case domain.DeviceAllow:
			mode = amaiv1.DeviceGrantMode_DEVICE_GRANT_MODE_ALLOW
		case domain.DeviceAgent:
			mode = amaiv1.DeviceGrantMode_DEVICE_GRANT_MODE_AGENT
		}
		out.Grants = append(out.Grants, &amaiv1.DeviceGrant{
			Principal: g.Principal, DeviceId: g.DeviceID, Capability: capabilityToProto(g.Capability), Mode: mode,
		})
	}
	return connect.NewResponse(out), nil
}

func (s service) SetDeviceGrant(ctx context.Context, req *connect.Request[amaiv1.SetDeviceGrantRequest]) (*connect.Response[amaiv1.SetDeviceGrantResponse], error) {
	who, err := caller(ctx, auth.RoleOwner)
	if err != nil {
		return nil, err
	}
	g := req.Msg.GetGrant()
	name, external := strings.CutPrefix(g.GetPrincipal(), "external:")
	if !external || name == "" {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("the principal must be external:<name>"))
	}
	var mode domain.DeviceGrantMode
	switch g.GetMode() {
	case amaiv1.DeviceGrantMode_DEVICE_GRANT_MODE_UNSPECIFIED:
	case amaiv1.DeviceGrantMode_DEVICE_GRANT_MODE_ASK:
		mode = domain.DeviceAsk
	case amaiv1.DeviceGrantMode_DEVICE_GRANT_MODE_ALLOW:
		mode = domain.DeviceAllow
	case amaiv1.DeviceGrantMode_DEVICE_GRANT_MODE_AGENT:
		mode = domain.DeviceAgent
	default:
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("unknown grant mode"))
	}
	principal, capability := domain.External(name), capabilityFromProto(g.GetCapability())
	err = s.c.opts.Store.SetDeviceGrant(ctx, principal, g.GetDeviceId(), capability, mode, s.c.now())
	switch {
	case errors.Is(err, domain.ErrInvalidGrant):
		return nil, connect.NewError(connect.CodeInvalidArgument, err)
	case errors.Is(err, domain.ErrNotFound):
		return nil, connect.NewError(connect.CodeNotFound, errors.New("no such device"))
	case err != nil:
		return nil, connect.NewError(connect.CodeUnavailable, errors.New("the grant could not be saved"))
	}
	s.c.granted(permission{principal.Identifier(), g.GetDeviceId(), capability}, mode)
	s.c.log.Info("device grant changed", "by", who, "principal", principal.Identifier(), "device", g.GetDeviceId(),
		"capability", string(capability), "mode", string(mode))
	return connect.NewResponse(&amaiv1.SetDeviceGrantResponse{}), nil
}

func (s service) WatchApprovals(ctx context.Context, _ *connect.Request[amaiv1.WatchApprovalsRequest], stream *connect.ServerStream[amaiv1.WatchApprovalsResponse]) error {
	if _, err := caller(ctx, auth.RoleOwner); err != nil {
		return err
	}
	w := s.c.watch()
	defer s.c.unwatch(w)
	ticker := time.NewTicker(s.c.opts.KeepAlive)
	defer ticker.Stop()
	for {
		if err := stream.Send(s.c.waiting()); err != nil {
			return err
		}
		select {
		case <-w.changed:
		case <-ticker.C:
		case <-s.c.closed:
			return errHubClosing
		case <-ctx.Done():
			return ctx.Err()
		}
	}
}

func (s service) DecideApproval(ctx context.Context, req *connect.Request[amaiv1.DecideApprovalRequest]) (*connect.Response[amaiv1.DecideApprovalResponse], error) {
	who, err := caller(ctx, auth.RoleOwner)
	if err != nil {
		return nil, err
	}
	switch err := s.c.decide(req.Msg.GetApprovalId(), req.Msg.GetDecision()); err {
	case nil:
	case errNoApproval:
		return nil, connect.NewError(connect.CodeNotFound, errors.New("the request is already settled"))
	default:
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("this can only be approved one operation at a time"))
	}
	s.c.log.Info("device approval decided", "by", who, "decision", req.Msg.GetDecision().String())
	return connect.NewResponse(&amaiv1.DecideApprovalResponse{}), nil
}
