package memorygen

import (
	"context"
	"strconv"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// MARK: - 证据

// resolvedEvidence 对应 ResolvedEvidence（MemoryWriter.swift:478-493）。
type resolvedEvidence struct {
	links []store.LinkWrite
	// 被引用的原文：照抄判定用。
	sourceTexts []string
	// 证据涉及的应用，按出现顺序。
	bundleIDs []string
	// 被引用的内容块里还没有等级的。
	unclassifiedBlocks []int64
	activities         []store.ActivityRecord
	// 引用了屏幕内容（内容块或感知数据）。
	citesScreen bool
	// 引用的内容块里，在所在的感知数据中是输入框里的草稿（尚未发送 / 提交）的个数（辅助功能给出了输入框时才认得出）。
	draftBlocks int
}

func (e *resolvedEvidence) isEmpty() bool { return len(e.links) == 0 }

func (e *resolvedEvidence) addBundle(bundle *string) {
	if bundle != nil && !containsString(e.bundleIDs, *bundle) {
		e.bundleIDs = append(e.bundleIDs, *bundle)
	}
}

// targets 是关联的终点（人物的来源证据用）。
func (e *resolvedEvidence) targets() []store.EvidenceTarget {
	targets := make([]store.EvidenceTarget, len(e.links))
	for i, link := range e.links {
		targets[i] = link.Target
	}
	return targets
}

func missingEvidence(ref EvidenceRef) *WriteRejection {
	return reject("evidence_not_found", "证据 "+ref.Label()+" 不存在，或者你无权读取它。只引用你在这次运行里通过读取工具看到的标识。")
}

// resolveEvidence 解析并核对模型给出的证据。**带着访问主体去读**：不存在与无权读取得到同一句话。
// 对应 resolveEvidence（MemoryWriter.swift:502-581）。
//
//   - 感知数据（`o:`）：这个主体读得到；其中有它读不到的内容时不能整条引用（改为引用具体的内容块）。
//     整条引用会让派生数据继承整条的等级，包括模型没有看到的部分。
//   - 内容块（`b:`）：必须先在这次运行里被确认过在哪条感知数据里（见 RunEvidenceIndex），并且此刻仍然读得到。
//     同时给出了它所在的感知数据时，那条感知数据只用来定位，关联只落在内容块上。
//   - 活动（`a:`）：这个主体读得到。活动不能引用活动（存储层只允许 记忆 → 活动）。
func (w *Writer) resolveEvidence(
	ctx context.Context, raws []string, principal domain.Principal, citingActivities bool,
) (*resolvedEvidence, error) {
	var refs []EvidenceRef
	for position, raw := range raws {
		ref, ok := ParseEvidenceRef(raw)
		if !ok {
			return nil, reject(
				"invalid_evidence_ref",
				"evidence 的第 "+strconv.Itoa(position+1)+" 项不是合法的证据标识。写成 b:数字（内容块）、o:标识（感知数据）或 a:标识（活动记录），标识原样取自读取工具的结果。",
			)
		}
		duplicate := false
		for _, known := range refs {
			if known == ref {
				duplicate = true
				break
			}
		}
		if !duplicate {
			refs = append(refs, ref)
		}
	}

	details := map[string]*store.ObservationDetail{}
	resolved := &resolvedEvidence{}
	var citedObservations []string
	for _, ref := range refs {
		if ref.Kind != EvidenceObservation {
			continue
		}
		detail, err := w.loadObservation(ctx, ref.ID, principal, details)
		if err != nil {
			return nil, err
		}
		if detail == nil {
			return nil, missingEvidence(ref)
		}
		citedObservations = append(citedObservations, detail.ID)
	}

	anchoring := map[string]bool{}
	for _, ref := range refs {
		if ref.Kind != EvidenceBlock {
			continue
		}
		id := ref.Block
		observationID, located := w.evidence.ObservationContaining(id)
		if !located {
			return nil, reject(
				"evidence_unverified",
				"无法确认内容块 b:"+strconv.FormatInt(id, 10)+"：它不在这次运行已经核对过的感知数据里。把它所在的那条感知数据（get_observation 时用的 o:… 标识）一起写进 evidence。",
			)
		}
		detail, err := w.loadObservation(ctx, observationID, principal, details)
		if err != nil {
			return nil, err
		}
		var block *store.ObservationBlock
		if detail != nil {
			block = findBlock(detail, id)
		}
		if block == nil {
			return nil, missingEvidence(ref)
		}
		anchoring[detail.ID] = true
		resolved.links = append(resolved.links, store.KeyLink(store.BlockTarget(id)))
		resolved.sourceTexts = append(resolved.sourceTexts, block.Text)
		if block.PrivacyLevel == nil {
			resolved.unclassifiedBlocks = append(resolved.unclassifiedBlocks, id)
		}
		if isDraftBlock(block, detail) {
			resolved.draftBlocks++
		}
		resolved.addBundle(detail.BundleID)
		resolved.citesScreen = true
	}

	for _, id := range citedObservations {
		detail := details[id]
		if detail == nil {
			continue
		}
		resolved.addBundle(detail.BundleID)
		// 已经引用了其中的内容块：这条感知数据只是定位用的。
		if anchoring[id] {
			continue
		}
		if detail.IsPartial {
			return nil, reject(
				"evidence_partially_hidden",
				"感知数据 o:"+id+" 里有你无权读取的内容，不能整条引用。改为引用其中你读到的具体内容块（b:…），并保留 o:"+id+" 用来定位。",
			)
		}
		resolved.links = append(resolved.links, store.KeyLink(store.ObservationTarget(id)))
		for i := range detail.Blocks {
			resolved.sourceTexts = append(resolved.sourceTexts, detail.Blocks[i].Text)
		}
		for i := range detail.AXBlocks {
			resolved.sourceTexts = append(resolved.sourceTexts, detail.AXBlocks[i].Text)
		}
		resolved.citesScreen = true
	}

	for _, ref := range refs {
		if ref.Kind != EvidenceActivity {
			continue
		}
		if !citingActivities {
			return nil, reject("evidence_kind_not_allowed", "活动记录不能引用另一条活动记录。活动的证据只能是内容块（b:…）或感知数据（o:…）。")
		}
		activity, err := w.database.Activity(ctx, principal, ref.ID)
		if err != nil {
			return nil, err
		}
		if activity == nil {
			return nil, missingEvidence(ref)
		}
		if IsPlaceholderActivity(activity) {
			return nil, reject(
				"evidence_kind_not_allowed",
				"[a:"+activity.ID+"] 是没有模型时自动生成的占位记录，不是证据。引用它背后的感知数据（o:…）或内容块（b:…）。",
			)
		}
		resolved.links = append(resolved.links, store.KeyLink(store.ActivityTarget(activity.ID)))
		resolved.activities = append(resolved.activities, *activity)
	}
	return resolved, nil
}

// findBlock 在一条感知数据的可见内容块（文字识别的在前，辅助功能的在后）里找一个内容块。
func findBlock(detail *store.ObservationDetail, id int64) *store.ObservationBlock {
	for i := range detail.Blocks {
		if detail.Blocks[i].ID == id {
			return &detail.Blocks[i]
		}
	}
	for i := range detail.AXBlocks {
		if detail.AXBlocks[i].ID == id {
			return &detail.AXBlocks[i]
		}
	}
	return nil
}

// loadObservation 带着访问主体读一条感知数据（一次写入里同一条只读一次），并把其中可见的内容块记到 RunEvidenceIndex。
// 读不到时返回 nil。对应 loadObservation（MemoryWriter.swift:584-594）。
func (w *Writer) loadObservation(
	ctx context.Context, id string, principal domain.Principal, details map[string]*store.ObservationDetail,
) (*store.ObservationDetail, error) {
	if known := details[id]; known != nil {
		return known, nil
	}
	detail, err := w.database.Observation(ctx, principal, id)
	if err != nil || detail == nil {
		return nil, err
	}
	// 模型可以写短标识（唯一前缀）：按它写的与完整标识都记下，之后按完整标识找得到。
	details[id] = detail
	details[detail.ID] = detail
	w.evidence.Note(detail)
	return detail, nil
}
