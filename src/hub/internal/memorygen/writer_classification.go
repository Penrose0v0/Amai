package memorygen

import (
	"context"
	"sort"
	"strconv"
	"strings"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
	"github.com/Penrose0v0/Amai/src/hub/internal/toolloop"
)

// 把模型的分级结果回写到感知数据（2026-11-27 确认的分工：本地规则只负责检出绝不外发的内容，
// L0–L3 的语义分级由记忆生成的模型来做；内容块入库时没有 L0–L3 等级是常态）。
// 对应 MemoryWriter+Classification.swift。

// contextChange 是一条感知数据的窗口元数据要改成的等级，以及这个主体看得到哪些字段。
type contextChange struct {
	observationID string
	level         domain.PrivacyLevel
	app           bool
	title         bool
}

// Classify 给内容块（`b:…`）与感知数据的窗口元数据（`o:…`：应用与窗口标题）定级。
// 对应 classify（MemoryWriter+Classification.swift:17-136）。
//
//   - 只能给这次运行的访问主体**读得到**的内容定级：内容块要先被确认过在哪条感知数据里（与引用证据相同的规则），
//     窗口元数据只改这个主体看得到的字段。存储层的定级接口不带访问主体，所以这一步在这里核对。
//   - 用户设定过的等级不覆盖（存储层默认不覆盖用户的选择）；被保留的数量会告诉模型。
//   - 依据写成 `auto:llm:<模型标识>`，之后可以按模型重新分级。
//   - 格式不对（等级不在 0–3、标识写错）整次调用拒绝；个别条目读不到时，其余的照常生效，并逐条说明。
func (w *Writer) Classify(ctx context.Context, items []ClassificationItem, principal domain.Principal) (WriteOutcome, error) {
	target := toolloop.WriteTarget{Kind: "classification", Operation: "classify"}
	return w.perform(ctx, target, func(ctx context.Context) (commitFunc, error) {
		if len(items) == 0 {
			return nil, reject("classification_empty", "items 不能为空。")
		}
		if len(items) > w.policy.MaxClassificationsPerCall {
			return nil, reject("too_many_items", "一次最多给 "+strconv.Itoa(w.policy.MaxClassificationsPerCall)+" 项定级；其余的分几次调用。")
		}
		type parsedItem struct {
			ref   EvidenceRef
			level domain.PrivacyLevel
		}
		parsed := make([]parsedItem, 0, len(items))
		for position, item := range items {
			level, err := w.declaredLevel(item.Level)
			if err != nil {
				return nil, err
			}
			ref, ok := ParseEvidenceRef(item.Ref)
			if !ok {
				return nil, reject(
					"invalid_evidence_ref",
					"items 的第 "+strconv.Itoa(position+1)+" 项的 ref 不是合法的标识。写成 b:数字（内容块）或 o:标识（一条感知数据的应用与窗口标题）。",
				)
			}
			if ref.Kind == EvidenceActivity {
				return nil, reject(
					"evidence_kind_not_allowed",
					"classify_content 只给感知数据定级。活动与记忆的等级在写入它们时用 privacy_level 给出。",
				)
			}
			parsed = append(parsed, parsedItem{ref: ref, level: level})
		}

		details := map[string]*store.ObservationDetail{}

		// 同一项出现多次时取较高的等级。
		blockLevels := map[int64]domain.PrivacyLevel{}
		contexts := map[string]contextChange{}
		var problems []string
		var firstFailure *WriteRejection

		fail := func(ref EvidenceRef, code, reason string) {
			problems = append(problems, ref.Label()+"："+reason)
			if firstFailure == nil {
				firstFailure = reject(code, ref.Label()+"："+reason)
			}
		}

		// 先处理感知数据：读取它们的同时也确认了其中内容块的位置。
		for _, item := range parsed {
			if item.ref.Kind != EvidenceObservation {
				continue
			}
			detail, err := w.loadObservation(ctx, item.ref.ID, principal, details)
			if err != nil {
				return nil, err
			}
			if detail == nil {
				fail(item.ref, "evidence_not_found", "不存在，或者你无权读取")
				continue
			}
			app := detail.AppName != nil || detail.BundleID != nil
			title := detail.WindowTitle != nil
			if !app && !title {
				fail(item.ref, "evidence_not_found", "它的应用与窗口标题你都读不到，不能定级")
				continue
			}
			level := item.level
			if previous, ok := contexts[detail.ID]; ok && previous.level > level {
				level = previous.level
			}
			contexts[detail.ID] = contextChange{observationID: detail.ID, level: level, app: app, title: title}
		}
		for _, item := range parsed {
			if item.ref.Kind != EvidenceBlock {
				continue
			}
			id := item.ref.Block
			observationID, located := w.evidence.ObservationContaining(id)
			if !located {
				fail(item.ref, "evidence_unverified", "无法确认它在哪条感知数据里。先在同一次调用里给出那条感知数据（o:…），或在写入时把它作为证据引用过")
				continue
			}
			detail, err := w.loadObservation(ctx, observationID, principal, details)
			if err != nil {
				return nil, err
			}
			if detail == nil || findBlock(detail, id) == nil {
				fail(item.ref, "evidence_not_found", "不存在，或者你无权读取")
				continue
			}
			level := item.level
			if previous, ok := blockLevels[id]; ok && previous > level {
				level = previous
			}
			blockLevels[id] = level
		}

		if len(blockLevels) == 0 && len(contexts) == 0 {
			if firstFailure != nil {
				return nil, firstFailure
			}
			return nil, reject("classification_empty", "没有可以定级的内容。")
		}

		basis := domain.BasisModel(w.run.Model)
		// 按等级分组，组内按内容块标识排序；各组按等级从低到高写入。
		blockGroups := map[domain.PrivacyLevel][]int64{}
		for id, level := range blockLevels {
			blockGroups[level] = append(blockGroups[level], id)
		}
		levels := make([]domain.PrivacyLevel, 0, len(blockGroups))
		for level, ids := range blockGroups {
			sort.Slice(ids, func(i, j int) bool { return ids[i] < ids[j] })
			levels = append(levels, level)
		}
		sort.Slice(levels, func(i, j int) bool { return levels[i] < levels[j] })
		contextChanges := make([]contextChange, 0, len(contexts))
		for _, change := range contexts {
			contextChanges = append(contextChanges, change)
		}
		sort.Slice(contextChanges, func(i, j int) bool { return contextChanges[i].observationID < contextChanges[j].observationID })
		unresolved := problems
		return func(ctx context.Context) (committed, error) {
			changedBlocks, changedContexts, kept := 0, 0, 0
			// 零值：不覆盖用户的选择（Swift 的 preservingUserChoice: true）。
			options := store.PrivacyWriteOptions{}
			for _, level := range levels {
				ids := blockGroups[level]
				assigned := level
				changed, err := w.database.SetBlockPrivacy(ctx, ids, &assigned, basis, options)
				if err != nil {
					return committed{}, translating(err)
				}
				changedBlocks += changed
				kept += len(ids) - changed
			}
			for _, change := range contextChanges {
				touched, skipped := false, false
				for _, field := range []store.ContextField{store.ContextApp, store.ContextTitle} {
					if (field == store.ContextApp && !change.app) || (field == store.ContextTitle && !change.title) {
						continue
					}
					assigned := change.level
					changed, err := w.database.SetContextPrivacy(ctx, change.observationID, field, &assigned, basis, options)
					if err != nil {
						return committed{}, translating(err)
					}
					if changed {
						touched = true
					} else {
						skipped = true
					}
				}
				if touched {
					changedContexts++
				}
				if skipped {
					kept++
				}
			}
			message := "已定级：" + strconv.Itoa(changedBlocks) + " 个内容块，" + strconv.Itoa(changedContexts) + " 条感知数据的应用与窗口标题。"
			if kept > 0 {
				message += " " + strconv.Itoa(kept) + " 项保持原样：已有的等级不低于你给的、或由用户设定（只能首次定级或调高，调低由用户操作）。"
			}
			if len(unresolved) > 0 {
				shown := unresolved
				if len(shown) > 10 {
					shown = shown[:10]
				}
				message += " 没有处理的：" + strings.Join(shown, "；")
				if len(unresolved) > 10 {
					message += " 等 " + strconv.Itoa(len(unresolved)) + " 项。"
				} else {
					message += "。"
				}
			}
			return committed{target: toolloop.WriteTarget{Kind: "classification", Operation: "classify"}, message: message}, nil
		}, nil
	})
}
