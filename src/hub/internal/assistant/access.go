package assistant

import (
	"context"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// 下游主体的访问授权：每个范围（六个记忆主题、活动记录、屏幕历史）一个等级上限，没有上限即禁止访问。
// 以授权表为准；读取时由存储层按主体执行——未分类、L3、L4 的内容读不到，上限最高 L2。

// AccessStore 是读授权用到的存储接口。*store.Store 满足它。
type AccessStore interface {
	Grants(ctx context.Context) ([]store.AccessGrant, error)
}

var _ AccessStore = (*store.Store)(nil)

// ReadAccessFor 从授权表读出某个下游主体（对外 MCP 的客户端）现在的访问授权。
func ReadAccessFor(ctx context.Context, database AccessStore, reader domain.Principal) (domain.AssistantAccess, error) {
	grants, err := database.Grants(ctx)
	if err != nil {
		return domain.AssistantAccess{}, err
	}
	ceilings := map[domain.AccessScope]domain.PrivacyLevel{}
	principal := reader.Identifier()
	for _, grant := range grants {
		if grant.Principal != principal {
			continue
		}
		if scope, ok := domain.ParseAccessScope(grant.Scope); ok {
			ceilings[scope] = grant.MaxLevel
		}
	}
	return domain.NewAssistantAccess(ceilings), nil
}
