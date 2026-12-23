package privacy

import (
	"context"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// StoreDerived 把 *store.Store 接成 DerivedStore。本包的目标类型与存储层的不同（存储层的目标类型字段不导出，
// 只能经构造函数得到），这里逐个转换。
//
// 读取未分类的派生数据用 Amai 自己的身份（用户本人）：这是 Hub 内部的按需分类流程，与 Swift 里这个接口
// 不带访问主体的语义相同；存储层拒绝下游主体读取未分类内容的规则不受影响。
func StoreDerived(s *store.Store) DerivedStore { return storeDerived{s} }

type storeDerived struct{ s *store.Store }

func toStoreTarget(t DerivedTarget) store.DerivedClassificationTarget {
	switch t.Kind {
	case DerivedMemory:
		return store.ClassifyMemory(t.ID)
	case DerivedActivity:
		return store.ClassifyActivity(t.ID)
	default:
		return store.ClassifyNote(t.ID)
	}
}

func (d storeDerived) UnclassifiedDerived(ctx context.Context, targets []DerivedTarget) ([]DerivedItem, error) {
	converted := make([]store.DerivedClassificationTarget, 0, len(targets))
	for _, target := range targets {
		converted = append(converted, toStoreTarget(target))
	}
	items, err := d.s.UnclassifiedDerived(ctx, domain.Owner(), converted)
	if err != nil {
		return nil, err
	}
	out := make([]DerivedItem, 0, len(items))
	for _, item := range items {
		out = append(out, DerivedItem{
			Target:  DerivedTarget{Kind: DerivedKind(item.Target.Kind()), ID: item.Target.ID()},
			Text:    item.Text,
			Context: item.Context,
		})
	}
	return out, nil
}

func (d storeDerived) ApplyDerivedClassification(ctx context.Context, levels map[DerivedTarget]domain.PrivacyLevel, basis domain.PrivacyBasis) (int, error) {
	converted := make(map[store.DerivedClassificationTarget]domain.PrivacyLevel, len(levels))
	for target, level := range levels {
		converted[toStoreTarget(target)] = level
	}
	return d.s.ApplyDerivedClassification(ctx, converted, basis)
}

func (d storeDerived) DerivedMissingTopics(ctx context.Context, principal domain.Principal, targets []DerivedTarget) ([]DerivedItem, error) {
	need, err := d.s.TopicNeed(ctx, principal, domain.ScopeActivity)
	if err != nil || !need.Any() {
		return nil, err
	}
	converted := make([]store.DerivedClassificationTarget, 0, len(targets))
	for _, target := range targets {
		converted = append(converted, toStoreTarget(target))
	}
	items, err := d.s.DerivedMissingTopics(ctx, domain.Owner(), converted, need)
	if err != nil {
		return nil, err
	}
	out := make([]DerivedItem, 0, len(items))
	for _, item := range items {
		out = append(out, DerivedItem{
			Target:  DerivedTarget{Kind: DerivedKind(item.Target.Kind()), ID: item.Target.ID()},
			Context: item.Context, Title: item.Title, Sentences: item.Sentences,
		})
	}
	return out, nil
}

func (d storeDerived) ApplyDerivedTopics(ctx context.Context, item DerivedItem, topics []domain.Topics) (bool, error) {
	if len(topics) != 1+len(item.Sentences) {
		return false, domain.InvalidWrite("topics do not match the sentences")
	}
	return d.s.ApplyDerivedTopics(ctx, store.TopicItem{
		Target: toStoreTarget(item.Target), Context: item.Context, Title: item.Title, Sentences: item.Sentences,
	}, topics[0], topics[1:])
}
