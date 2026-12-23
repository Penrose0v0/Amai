package mcpserver

import (
	"context"
	"slices"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// addEvidenceDays 给返回里的记忆条目补上由证据推出的来源日期（store.EvidenceDays），
// 并入 sources 里已有的（导入的记忆自带日期，与原来一样照给）。检索结果另有 date：最近的一天。
//
// 只在返回这一步补：检索与排序用的仍是记忆自己的 source_days，结果不变。
func (s *Server) addEvidenceDays(ctx context.Context, principal domain.Principal, memories []object, setDate bool) error {
	ids := make([]string, len(memories))
	for i, memory := range memories {
		ids[i] = memory["id"].(string)
	}
	days, err := s.store.EvidenceDays(ctx, principal, ids, s.location)
	if err != nil {
		return err
	}
	for i, memory := range memories {
		derived := days[ids[i]]
		if len(derived) == 0 {
			continue
		}
		sources := slices.Concat(memory["sources"].([]string), derived)
		slices.Sort(sources)
		sources = slices.Compact(sources)
		memory["sources"] = sources
		if setDate {
			memory["date"] = sources[len(sources)-1]
		}
	}
	return nil
}
