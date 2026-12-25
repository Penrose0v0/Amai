package mcpserver

import (
	"context"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/privacy"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// evidenceBlocksPerContext：判断一条作为证据的感知数据能不能列出时，每个窗口最多分多少块。只要有一处可见就能列出，
// 不需要整屏都分好（与没有关键词的 search_observations 相同）。
const evidenceBlocksPerContext = 40

// classifyEvidence 在读取证据之前，把起点与它的证据里未分类的、要先判定类别才知道能不能交付的分好。
// 不做这一步时，没有开放全部类别的客户端读不到还没有判定类别的证据，而感知数据与活动平时没有判定（ADR-0024）。
//
// 先分起点；起点这个客户端仍然读不到时不碰它的证据。证据按层处理，没有授权的那一层不分类（反正不交付）。
// 证据的清单以用户本人的视角读出，只在 Hub 里用。读取候选出错时只记日志，调用照常继续。
func (s *Server) classifyEvidence(ctx context.Context, principal domain.Principal, source store.DerivedRef) {
	if s.classifier == nil {
		return
	}
	if err := s.classifyEvidenceCandidates(ctx, principal, source, "downstream:get_evidence"); err != nil {
		s.logger.Info("on-demand classification candidates failed", "tool", "get_evidence", "error", errorTypeName(err))
	}
}

func (s *Server) classifyEvidenceCandidates(ctx context.Context, principal domain.Principal, source store.DerivedRef, trigger string) error {
	owner := domain.Owner()
	activityGranted, err := s.store.HasAccess(ctx, principal, domain.ScopeActivity)
	if err != nil {
		return err
	}
	// 没有等级的、需要判定类别的由 ClassifyDerived 自己挑出来，已经分好的不会再分。
	switch source.Kind() {
	case "activity":
		if !activityGranted {
			return nil
		}
		s.classifier.ClassifyDerived(ctx, []privacy.DerivedTarget{{Kind: privacy.DerivedActivity, ID: source.ID()}}, trigger, principal)
	case "memory":
		memory, err := s.store.Memory(ctx, owner, source.ID())
		if err != nil || memory == nil {
			return err
		}
		granted, err := s.store.HasAccess(ctx, principal, domain.ScopeMemory(memory.Category))
		if err != nil || !granted {
			return err
		}
		s.classifier.ClassifyDerived(ctx, []privacy.DerivedTarget{{Kind: privacy.DerivedMemory, ID: memory.ID}}, trigger, principal)
	}
	if readable, err := s.store.Evidence(ctx, principal, source); err != nil || readable == nil {
		return err
	}

	list, err := s.store.Evidence(ctx, owner, source)
	if err != nil || list == nil {
		return err
	}
	var activities []privacy.DerivedTarget
	var blocks []int64
	var observations []string
	for _, link := range list.Links {
		if link.State != store.LinkValid {
			continue
		}
		switch link.Target.Kind() {
		case "activity":
			activities = append(activities, privacy.DerivedTarget{Kind: privacy.DerivedActivity, ID: link.Target.StorageID()})
		case "observation":
			observations = append(observations, link.Target.StorageID())
		case "block":
			if id, ok := link.Target.BlockID(); ok {
				blocks = append(blocks, id)
			}
		}
	}
	if activityGranted && len(activities) > 0 {
		s.classifier.ClassifyDerived(ctx, activities, trigger, principal)
	}
	if len(blocks)+len(observations) == 0 {
		return nil
	}
	observationGranted, err := s.store.HasAccess(ctx, principal, domain.ScopeObservation)
	if err != nil || !observationGranted {
		return err
	}
	// 依次做，不并发：同一个窗口正在分类时，另一个请求只等它，不会补上自己要的那几块。
	if len(blocks) > 0 {
		s.classifier.ClassifyBlocks(ctx, blocks, trigger, principal)
	}
	if len(observations) > 0 {
		s.classifier.ClassifyObservations(ctx, observations, trigger, principal, evidenceBlocksPerContext)
	}
	return nil
}
