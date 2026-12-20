package assistant

import (
	"context"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/retrieval"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// 助手的访问授权（设置 → 助手）：每个范围（六个记忆主题、活动记录、屏幕历史）一个等级上限，没有上限即禁止访问。
//
// Swift 里设置文件是源、启动与保存时同步进授权表（AppModel.syncAssistantAccess）；Host 里**以授权表为准**，
// 设置界面经这里读写它。读取时由存储层按主体 assistant 执行——未分类、L3、L4 的内容读不到，上限最高 L2。

// AccessStore 是读写助手授权用到的存储接口。*store.Store 满足它。
type AccessStore interface {
	Grants(ctx context.Context) ([]store.AccessGrant, error)
	SyncAssistantGrants(ctx context.Context, access domain.AssistantAccess, now time.Time) error
}

var _ AccessStore = (*store.Store)(nil)

// ReadAccess 从授权表读出助手现在的访问授权。
func ReadAccess(ctx context.Context, database AccessStore) (domain.AssistantAccess, error) {
	return ReadAccessFor(ctx, database, domain.Assistant())
}

// ReadAccessFor 从授权表读出某个下游主体（助手、对外 MCP 的客户端）现在的访问授权。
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

// WriteAccess 让授权表里助手的授权与 access 一致：没有出现的范围撤销，其余按上限写入（L2 记为已确认，图像不授权）。
// 保存之后装配方应当重新创建 Service：哪些范围参与检索、system 提示词里有没有记忆都随授权变化。
func WriteAccess(ctx context.Context, database AccessStore, access domain.AssistantAccess, now time.Time) error {
	return database.SyncAssistantGrants(ctx, access, now)
}

// NewDatabaseSourceFromGrants 按授权表里助手现在的授权创建主数据库来源：有授权的记忆主题与活动记录参与检索，
// 屏幕历史有授权时检索屏幕文字。对应 AssistantController.rebuild 里构造 DatabaseMemorySource 的部分。
func NewDatabaseSourceFromGrants(
	ctx context.Context, database *store.Store, index *retrieval.Index, options DatabaseSourceOptions,
) (*DatabaseSource, error) {
	access, err := ReadAccess(ctx, database)
	if err != nil {
		return nil, err
	}
	_, screenHistory := access.Ceiling(domain.ScopeObservation)
	return NewDatabaseSource(database, index, RecallCategories(access), screenHistory, options), nil
}
