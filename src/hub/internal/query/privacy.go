package query

import (
	"context"
	"strings"

	"connectrpc.com/connect"

	amaiv1 "github.com/Penrose0v0/Amai/src/hub/gen/amai/v1"
	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// privacyService 对应 PrivacySettingsEnvironment。全部方法只有 owner 能调用。
type privacyService struct{ *server }

// downstreamPrincipal 解析授权表里的下游主体（external:<名称>、assistant）。用户本人、本机引擎与云端引擎不在这里授权。
func downstreamPrincipal(identifier string) (domain.Principal, error) {
	if identifier == "assistant" {
		return domain.Assistant(), nil
	}
	if name, ok := strings.CutPrefix(identifier, "external:"); ok && name != "" {
		return domain.External(name), nil
	}
	return domain.Principal{}, invalid("principal must be external:<name> or assistant")
}

func grantScope(value string) (domain.AccessScope, error) {
	scope, ok := domain.ParseAccessScope(value)
	if !ok || scope == domain.ScopeEngine {
		return domain.AccessScope{}, invalid("scope must be observation, activity or memory:<category>")
	}
	return scope, nil
}

func (s privacyService) ListGrants(
	ctx context.Context, _ *connect.Request[amaiv1.ListGrantsRequest],
) (*connect.Response[amaiv1.ListGrantsResponse], error) {
	if err := s.owner(ctx); err != nil {
		return nil, err
	}
	grants, err := s.store.Grants(ctx)
	if err != nil {
		return nil, s.fail("ListGrants", err)
	}
	out := &amaiv1.ListGrantsResponse{}
	for _, g := range grants {
		out.Grants = append(out.Grants, grantToProto(g))
	}
	return connectResponse(out), nil
}

func (s privacyService) SetGrant(
	ctx context.Context, req *connect.Request[amaiv1.SetGrantRequest],
) (*connect.Response[amaiv1.SetGrantResponse], error) {
	if err := s.owner(ctx); err != nil {
		return nil, err
	}
	principal, err := downstreamPrincipal(req.Msg.GetPrincipal())
	if err != nil {
		return nil, err
	}
	scope, err := grantScope(req.Msg.GetScope())
	if err != nil {
		return nil, err
	}
	level, err := requireLevel(req.Msg.GetMaxLevel(), "max_level")
	if err != nil {
		return nil, err
	}
	options := store.GrantOptions{SensitiveConfirmed: req.Msg.GetSensitiveConfirmed(), AllowsImages: req.Msg.GetAllowsImages()}
	if err := s.store.SetGrant(ctx, principal, scope, level, options, s.now()); err != nil {
		return nil, s.fail("SetGrant", err)
	}
	return connectResponse(&amaiv1.SetGrantResponse{}), nil
}

func (s privacyService) RemoveGrant(
	ctx context.Context, req *connect.Request[amaiv1.RemoveGrantRequest],
) (*connect.Response[amaiv1.RemoveGrantResponse], error) {
	if err := s.owner(ctx); err != nil {
		return nil, err
	}
	principal, err := downstreamPrincipal(req.Msg.GetPrincipal())
	if err != nil {
		return nil, err
	}
	scope, err := grantScope(req.Msg.GetScope())
	if err != nil {
		return nil, err
	}
	if err := s.store.RemoveGrant(ctx, principal, scope); err != nil {
		return nil, s.fail("RemoveGrant", err)
	}
	return connectResponse(&amaiv1.RemoveGrantResponse{}), nil
}

func (s privacyService) GetStatistics(
	ctx context.Context, _ *connect.Request[amaiv1.GetStatisticsRequest],
) (*connect.Response[amaiv1.GetStatisticsResponse], error) {
	if err := s.owner(ctx); err != nil {
		return nil, err
	}
	stats, err := s.store.Statistics(ctx)
	if err != nil {
		return nil, s.fail("GetStatistics", err)
	}
	images, err := s.store.ImageStatistics(ctx)
	if err != nil {
		return nil, s.fail("GetStatistics", err)
	}
	derived, err := s.store.DerivedStatistics(ctx)
	if err != nil {
		return nil, s.fail("GetStatistics", err)
	}
	return connectResponse(statisticsToProto(stats, images, derived)), nil
}

func (s privacyService) GetRetention(
	ctx context.Context, _ *connect.Request[amaiv1.GetRetentionRequest],
) (*connect.Response[amaiv1.GetRetentionResponse], error) {
	if err := s.owner(ctx); err != nil {
		return nil, err
	}
	snap, err := s.store.Settings(ctx)
	if err != nil {
		return nil, s.fail("GetRetention", err)
	}
	return connectResponse(&amaiv1.GetRetentionResponse{
		TextRetentionDays: int32Ptr(snap.Settings.TextRetentionDays), StoresImages: snap.Settings.StoresImages,
		ImageRetentionDays: int32Ptr(snap.Settings.ImageRetentionDays), SettingsVersion: snap.Version,
	}), nil
}

func (s privacyService) SetRetention(
	ctx context.Context, req *connect.Request[amaiv1.SetRetentionRequest],
) (*connect.Response[amaiv1.SetRetentionResponse], error) {
	if err := s.owner(ctx); err != nil {
		return nil, err
	}
	days := intFrom32(req.Msg.TextRetentionDays)
	snap, err := s.store.UpdateSettings(ctx, req.Msg.GetSettingsVersion(), func(h *store.HubSettings) error {
		h.TextRetentionDays = days
		return nil
	}, s.now())
	if err != nil {
		return nil, s.fail("SetRetention", err)
	}
	if err := s.afterSettingsSaved(ctx, snap); err != nil {
		return nil, err
	}
	return connectResponse(&amaiv1.SetRetentionResponse{SettingsVersion: snap.Version}), nil
}

// SyncAssistantGrants 整体替换内置助手的授权（对应 AmaiDatabase.syncAssistantGrants）。范围只能是助手的范围
// （六个记忆分区、活动、屏幕历史），等级只能是 L0–L2；同一个范围不能出现两次。写入在存储层的一个事务里完成。
func (s privacyService) SyncAssistantGrants(
	ctx context.Context, req *connect.Request[amaiv1.SyncAssistantGrantsRequest],
) (*connect.Response[amaiv1.SyncAssistantGrantsResponse], error) {
	if err := s.owner(ctx); err != nil {
		return nil, err
	}
	allowed := map[domain.AccessScope]bool{}
	for _, scope := range domain.AssistantScopes() {
		allowed[scope] = true
	}
	ceilings := map[domain.AccessScope]domain.PrivacyLevel{}
	for _, c := range req.Msg.GetCeilings() {
		scope, ok := domain.ParseAccessScope(c.GetScope())
		if !ok || !allowed[scope] {
			return nil, invalid("scope must be observation, activity or memory:<category>")
		}
		if _, dup := ceilings[scope]; dup {
			return nil, invalid("scope " + c.GetScope() + " appears more than once")
		}
		level, err := requireLevel(c.GetMaxLevel(), "max_level")
		if err != nil {
			return nil, err
		}
		if level > domain.Sensitive {
			return nil, invalid("max_level must be L0, L1 or L2 for the assistant")
		}
		ceilings[scope] = level
	}
	access, applied := domain.NewAssistantAccess(ceilings), true
	var err error
	if req.Msg.GetOnlyIfUnset() {
		applied, err = s.store.InitAssistantGrants(ctx, access, s.now())
	} else {
		err = s.store.SyncAssistantGrants(ctx, access, s.now())
	}
	if err != nil {
		return nil, s.fail("SyncAssistantGrants", err)
	}
	return connectResponse(&amaiv1.SyncAssistantGrantsResponse{Applied: applied}), nil
}
