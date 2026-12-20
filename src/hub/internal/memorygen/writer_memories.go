package memorygen

import (
	"context"
	"strconv"
	"strings"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
	"github.com/Penrose0v0/Amai/src/hub/internal/textrules"
	"github.com/Penrose0v0/Amai/src/hub/internal/toolloop"
)

// 长期记忆的四种写入：新建、修改、合并、撤下。对应 MemoryWriter+Memories.swift。

// MARK: - 新建

// CreateMemory 对应 createMemory（MemoryWriter+Memories.swift:11-82）。
func (w *Writer) CreateMemory(ctx context.Context, draft MemoryDraft, principal domain.Principal) (WriteOutcome, error) {
	target := toolloop.WriteTarget{Kind: "memory", Operation: "create"}
	return w.perform(ctx, target, func(ctx context.Context) (commitFunc, error) {
		category, err := w.writableCategory(ctx, draft.Category, principal)
		if err != nil {
			return nil, err
		}
		level, err := w.declaredLevel(draft.PrivacyLevel)
		if err != nil {
			return nil, err
		}
		text, err := w.checkedText(draft.Text, "text", w.policy.MaxMemoryTextLength, false)
		if err != nil {
			return nil, err
		}

		cited, err := w.resolveEvidence(ctx, draft.Evidence, principal, true)
		if err != nil {
			return nil, err
		}
		if cited.isEmpty() {
			return nil, reject("missing_evidence", "每条记忆都必须有证据：在 evidence 里列出支持它的内容块（b:…）、感知数据（o:…）或活动记录（a:…）。没有证据的内容不要写。")
		}
		if err := checkNoDrafts(cited); err != nil {
			return nil, err
		}
		section, err := w.resolveSection(ctx, draft.Section, category, principal)
		if err != nil {
			return nil, err
		}
		if err := w.checkCategoryRules(text, category, section, draft.Facts, true); err != nil {
			return nil, err
		}
		attributes := map[string]string{}
		if category == "finance" {
			text, attributes, err = w.financeEntry(text, draft.Facts)
			if err != nil {
				return nil, err
			}
		}
		if err := w.checkNotCopied(text, "text", cited.sourceTexts); err != nil {
			return nil, err
		}

		author := w.author()
		hint := w.classificationHint(cited.unclassifiedBlocks)
		links := cited.links

		kind, existing, err := w.findDuplicate(ctx, text, category, "", principal)
		if err != nil {
			return nil, err
		}
		switch kind {
		case duplicateSameText:
			// 规范化后与已有的一条相同：只并入证据，不新建（旧实现的"add(合并来源)"）。受用户修改保护的记忆也可以补充证据。
			existingID := existing.ID
			return func(ctx context.Context) (committed, error) {
				if _, err := w.database.AddLinks(ctx, store.MemoryRef(existingID), links, author, w.now()); err != nil {
					return committed{}, translating(err)
				}
				return committed{
					target:  toolloop.WriteTarget{Kind: "memory", ID: existingID, Operation: "link"},
					message: "已有一条相同的记忆 [" + existingID + "]：没有新建，你给出的证据已并入它。" + hint,
				}, nil
			}, nil
		case duplicateNearlySame:
			return nil, reject(
				"near_duplicate",
				"同一分区里的 ["+existing.ID+"] 与这条内容几乎相同。有新的信息就用 update_memory 更新它；没有就不必再写。",
			)
		case duplicateElsewhere:
			return nil, reject(
				"duplicate_in_other_category",
				"这条内容已经记在 "+existing.Category+" 分区（["+existing.ID+"]）。同一件事只记在一个分区，不要重复写入。",
			)
		}
		if err := w.checkSectionCapacity(ctx, category, section, principal); err != nil {
			return nil, err
		}

		sectionName := section.name
		write := store.MemoryWrite{
			Category: category, Section: &sectionName, Text: text, Attributes: attributes, Privacy: floorPrivacy(level),
		}
		isWork := category == "work"
		return func(ctx context.Context) (committed, error) {
			creation, err := w.database.CreateMemory(ctx, write, links, author, w.now())
			if err != nil {
				return committed{}, translating(err)
			}
			note := w.memoryLevelNote(ctx, creation.ID, level, principal)
			if creation.AlreadyExisted {
				return committed{
					target:  toolloop.WriteTarget{Kind: "memory", ID: creation.ID, Operation: "link"},
					message: "已有一条相同的记忆 [" + creation.ID + "]：没有新建，你给出的证据已并入它。" + hint,
				}, nil
			}
			result := committed{
				target:  toolloop.WriteTarget{Kind: "memory", ID: creation.ID, Operation: "create"},
				message: "已新建记忆 [" + creation.ID + "]（" + category + " / " + sectionName + "）。" + note + hint,
			}
			if isWork {
				result.effects = []effect{{kind: effectWorkProject, name: sectionName}}
			}
			return result, nil
		}, nil
	})
}

// memoryLevelNote 带着访问主体读回一条记忆实际生效的等级，给出说明。读不到（或读取出错）即"之后你读不到它"。
func (w *Writer) memoryLevelNote(ctx context.Context, id string, declared domain.PrivacyLevel, principal domain.Principal) string {
	stored, err := w.database.Memory(ctx, principal, id)
	if err != nil || stored == nil {
		return levelNote(declared, false, nil)
	}
	return levelNote(declared, true, stored.PrivacyLevel)
}

// MARK: - 修改

// UpdateMemory 对应 updateMemory（MemoryWriter+Memories.swift:86-179）。
func (w *Writer) UpdateMemory(ctx context.Context, draft MemoryRevisionDraft, principal domain.Principal) (WriteOutcome, error) {
	target := toolloop.WriteTarget{Kind: "memory", ID: draft.ID, Operation: "update"}
	return w.perform(ctx, target, func(ctx context.Context) (commitFunc, error) {
		record, err := w.writableMemory(ctx, draft.ID, principal)
		if err != nil {
			return nil, err
		}
		category := record.Category
		level, err := w.declaredLevel(draft.PrivacyLevel)
		if err != nil {
			return nil, err
		}

		text := record.Text
		if draft.Text != nil {
			if text, err = w.checkedText(*draft.Text, "text", w.policy.MaxMemoryTextLength, false); err != nil {
				return nil, err
			}
		}
		recordSection := deref(record.Section)
		section := resolvedSection{name: recordSection, variants: []string{recordSection}}
		for _, candidate := range SectionsFor(category) {
			if candidate.Matches(recordSection) {
				section.key = candidate.Key
				break
			}
		}
		sectionChanged := false
		if draft.Section != nil {
			if section, err = w.resolveSection(ctx, *draft.Section, category, principal); err != nil {
				return nil, err
			}
			sectionChanged = record.Section == nil || !swiftEqual(section.name, *record.Section)
		}
		cited, err := w.resolveEvidence(ctx, draft.Evidence, principal, true)
		if err != nil {
			return nil, err
		}

		attributes := record.Attributes
		textChanged := !swiftEqual(text, record.Text)
		if category == "finance" && (textChanged || draft.Facts.hasFinanceFields()) {
			annotated, fields, err := w.financeEntry(text, draft.Facts)
			if err != nil {
				return nil, err
			}
			text = annotated
			// 出处：`CategoryUpdater.apply` 的 update 分支——保留原有字段，新给出的覆盖同名的。
			attributes = make(map[string]string, len(record.Attributes)+len(fields))
			for key, value := range record.Attributes {
				attributes[key] = value
			}
			for key, value := range fields {
				attributes[key] = value
			}
			textChanged = !swiftEqual(text, record.Text)
		}
		attributesChanged := !sameAttributes(attributes, record.Attributes)
		contentChanged := textChanged || sectionChanged || attributesChanged

		if !contentChanged && cited.isEmpty() {
			return nil, reject("nothing_to_change", "这次调用没有改动任何内容，也没有给出新的证据。")
		}
		if contentChanged {
			// 存储层同样会拒绝；在这里先拦下，是为了在任何其他检查之前给出最有用的说明。只补充证据不受此限。
			if record.IsUserProtected() {
				return nil, reject("user_protected", userProtectedMessage(record.ID))
			}
			if textChanged && cited.isEmpty() {
				// 出处：docs/memory.md §5.3——update 必须引用可采纳的依据。
				return nil, reject("missing_evidence", "改写一条记忆必须给出支持新说法的证据：在 evidence 里列出内容块（b:…）、感知数据（o:…）或活动记录（a:…）。")
			}
			if textChanged || sectionChanged {
				// 只换小节、没有改文字时，不再要求重新证明"本人原话"，但诊断措辞与小节的对应关系仍要成立。
				if err := w.checkCategoryRules(text, category, section, draft.Facts, textChanged); err != nil {
					return nil, err
				}
			}
			if textChanged {
				if err := checkNoDrafts(cited); err != nil {
					return nil, err
				}
				if err := w.checkNotCopied(text, "text", cited.sourceTexts); err != nil {
					return nil, err
				}
				kind, other, err := w.findDuplicate(ctx, text, category, record.ID, principal)
				if err != nil {
					return nil, err
				}
				switch kind {
				case duplicateSameText, duplicateNearlySame:
					return nil, reject(
						"near_duplicate",
						"改写后的文字与同一分区里的 ["+other.ID+"] 几乎相同。两条说的是同一件事时用 merge_memories 合并，不要改成重复的两条。",
					)
				case duplicateElsewhere:
					return nil, reject(
						"duplicate_in_other_category",
						"改写后的内容已经记在 "+other.Category+" 分区（["+other.ID+"]）。同一件事只记在一个分区。",
					)
				}
			}
			if sectionChanged {
				if err := w.checkSectionCapacity(ctx, category, section, principal); err != nil {
					return nil, err
				}
			}
		}

		change := store.MemoryChange{Floor: store.Floor(level)}
		if textChanged {
			newText := text
			change.Text = &newText
		}
		sectionName := section.name
		if sectionChanged {
			change.MoveSection = true
			change.Section = &sectionName
		}
		if attributesChanged {
			if attributes == nil {
				attributes = map[string]string{}
			}
			change.Attributes = attributes
		}
		author := w.author()
		id := record.ID
		links := cited.links
		hint := w.classificationHint(cited.unclassifiedBlocks)
		movedToProject := sectionChanged && category == "work"
		return func(ctx context.Context) (committed, error) {
			changed, err := w.database.UpdateMemory(ctx, id, change, links, author, w.now())
			if err != nil {
				return committed{}, translating(err)
			}
			note := w.memoryLevelNote(ctx, id, level, principal)
			result := committed{target: toolloop.WriteTarget{Kind: "memory", ID: id, Operation: "link"}}
			if changed {
				result.target.Operation = "update"
				result.message = "已更新记忆 [" + id + "]，修改前的版本已保留。" + note + hint
			} else {
				result.message = "已为记忆 [" + id + "] 补充证据，内容没有改动。" + note + hint
			}
			if movedToProject {
				result.effects = []effect{{kind: effectWorkProject, name: sectionName}}
			}
			return result, nil
		}, nil
	})
}

// sameAttributes 按内容比较两份结构化字段（nil 与空的相同；值按 Swift 的字符串相等比较）。
func sameAttributes(a, b map[string]string) bool {
	if len(a) != len(b) {
		return false
	}
	for key, value := range a {
		other, ok := b[key]
		if !ok || !swiftEqual(value, other) {
			return false
		}
	}
	return true
}

// MARK: - 合并

// MergeMemories 合并：保留 keeping，把 merging 并入它（证据并入，被并入的条目标记为已合并）。
// 合并不改保留的那条的文字，所以旧实现"合并后的文字不能超出原条目内容"的检查在这里不需要：
// 要改写时另外调用 update_memory，那一次照常校验并要求证据。
// 对应 mergeMemories（MemoryWriter+Memories.swift:186-218）。
func (w *Writer) MergeMemories(ctx context.Context, keeping string, merging []string, principal domain.Principal) (WriteOutcome, error) {
	target := toolloop.WriteTarget{Kind: "memory", ID: keeping, Operation: "merge"}
	return w.perform(ctx, target, func(ctx context.Context) (commitFunc, error) {
		valid := len(merging) > 0
		for i, id := range merging {
			if swiftEqual(id, keeping) {
				valid = false
			}
			for _, earlier := range merging[:i] {
				if swiftEqual(id, earlier) {
					valid = false
				}
			}
		}
		if !valid {
			return nil, reject("merge_invalid", "合并需要一条保留的记忆（keep）和至少一条并入它的其他记忆（merge），标识不能重复。")
		}
		kept, err := w.writableMemory(ctx, keeping, principal)
		if err != nil {
			return nil, err
		}
		others := make([]*store.MemoryRecord, 0, len(merging))
		for _, id := range merging {
			other, err := w.writableMemory(ctx, id, principal)
			if err != nil {
				return nil, err
			}
			others = append(others, other)
		}
		for _, record := range append([]*store.MemoryRecord{kept}, others...) {
			if record.IsUserProtected() {
				return nil, reject("user_protected", userProtectedMessage(record.ID))
			}
		}
		// 出处：`CategoryUpdater.apply` 的 merge 分支——只合并同一小节的条目（分区不同自然也不行）。
		for _, other := range others {
			if other.Category != kept.Category || !sameOptionalString(other.Section, kept.Section) {
				return nil, reject("merge_different_section", "只能合并同一分区、同一小节里的记忆。")
			}
		}
		if err := w.checkRemoval(ctx, kept.Category, len(others)); err != nil {
			return nil, err
		}

		author := w.author()
		keptID := kept.ID
		otherIDs := make([]string, len(others))
		labels := make([]string, len(others))
		for i, other := range others {
			otherIDs[i] = other.ID
			labels[i] = "[" + other.ID + "]"
		}
		category := kept.Category
		return func(ctx context.Context) (committed, error) {
			if err := w.database.MergeMemories(ctx, keptID, otherIDs, author, w.now()); err != nil {
				return committed{}, translating(err)
			}
			return committed{
				target:  toolloop.WriteTarget{Kind: "memory", ID: keptID, Operation: "merge"},
				message: "已把 " + strings.Join(labels, "、") + " 并入 [" + keptID + "]：证据已合在一起，保留的那条文字没有变。需要改写文字时再调用 update_memory。",
				effects: []effect{{kind: effectRemoved, category: category, count: len(otherIDs)}},
			}, nil
		}, nil
	})
}

func sameOptionalString(a, b *string) bool {
	if a == nil || b == nil {
		return a == nil && b == nil
	}
	return swiftEqual(*a, *b)
}

// MARK: - 撤下

// RetireMemory 撤下一条已经不成立的记忆。必须给出证据（出处：docs/memory.md §5.3——retire 必须引用可采纳的依据）；
// 证据作为来源关联留在被撤下的那条上，之后可以回看为什么撤下。
// 旧实现还要求写明原因并记入"变更记录"；新库的历史版本里没有放原因的地方，所以这里不要求。
// 对应 retireMemory（MemoryWriter+Memories.swift:225-254）。
func (w *Writer) RetireMemory(ctx context.Context, id string, evidence []string, principal domain.Principal) (WriteOutcome, error) {
	target := toolloop.WriteTarget{Kind: "memory", ID: id, Operation: "retire"}
	return w.perform(ctx, target, func(ctx context.Context) (commitFunc, error) {
		record, err := w.writableMemory(ctx, id, principal)
		if err != nil {
			return nil, err
		}
		if record.IsUserProtected() {
			return nil, reject("user_protected", userProtectedMessage(record.ID))
		}
		cited, err := w.resolveEvidence(ctx, evidence, principal, true)
		if err != nil {
			return nil, err
		}
		if cited.isEmpty() {
			return nil, reject("missing_evidence", "撤下一条记忆必须给出说明它已经不成立的证据：在 evidence 里列出内容块（b:…）、感知数据（o:…）或活动记录（a:…）。")
		}
		if err := w.checkRemoval(ctx, record.Category, 1); err != nil {
			return nil, err
		}

		author := w.author()
		memoryID := record.ID
		category := record.Category
		links := cited.links
		return func(ctx context.Context) (committed, error) {
			if _, err := w.database.AddLinks(ctx, store.MemoryRef(memoryID), links, author, w.now()); err != nil {
				return committed{}, translating(err)
			}
			if _, err := w.database.RetireMemory(ctx, memoryID, author, w.now()); err != nil {
				return committed{}, translating(err)
			}
			return committed{
				target:  toolloop.WriteTarget{Kind: "memory", ID: memoryID, Operation: "retire"},
				message: "已撤下记忆 [" + memoryID + "]。它的内容与历史仍然保留，用户可以恢复。",
				effects: []effect{{kind: effectRemoved, category: category, count: 1}},
			}, nil
		}, nil
	})
}

// MARK: - 对象与分区

// writableCategory：分区必须是六个之一，并且这个主体在该分区有读取的授权——读不到的分区不能写。
// 对应 writableCategory（MemoryWriter+Memories.swift:259-269）。
func (w *Writer) writableCategory(ctx context.Context, raw string, principal domain.Principal) (string, error) {
	if !containsString(MemoryCategories, raw) {
		return "", reject("unknown_category", "category 必须是以下之一："+strings.Join(MemoryCategories, "、")+"。")
	}
	probe := store.NewMemoryQuery()
	probe.Categories = []string{raw}
	probe.Limit = 1
	// 没有授权时返回 domain.ErrAccessDenied，由 perform 变成拒绝。
	if _, err := w.database.SearchMemories(ctx, principal, probe); err != nil {
		return "", err
	}
	return raw, nil
}

// writableMemory 是要修改的记忆：这个主体读得到、没有被合并掉、仍然有效。
// 对应 writableMemory（MemoryWriter+Memories.swift:272-283）。
func (w *Writer) writableMemory(ctx context.Context, raw string, principal domain.Principal) (*store.MemoryRecord, error) {
	record, err := w.database.Memory(ctx, principal, raw)
	if err != nil {
		return nil, err
	}
	if record == nil {
		return nil, reject("not_found", "没有这条记忆，或者你无权读取它。使用 search_memories 结果里的标识。")
	}
	if !swiftEqual(record.ID, raw) {
		return nil, reject("merged", "这条记忆已经并入 ["+record.ID+"]。请对 ["+record.ID+"] 操作。")
	}
	if record.Status != store.MemoryActive {
		return nil, reject("not_active", "记忆 ["+record.ID+"] 已经被撤下，不能再修改、合并或撤下。")
	}
	return record, nil
}

// MARK: - 小节

// resolvedSection 对应 ResolvedSection（MemoryWriter+Memories.swift:287-294）。
type resolvedSection struct {
	// 写入的小节名（推荐小节为当前记忆语言的名称，Work 为项目名）。
	name string
	// 推荐小节的键；Work 的项目为空。
	key string
	// 同一个小节的全部写法（三种语言），计数时都算。
	variants []string
}

// resolveSection：General / Goals / Social / Health / Finance 必须是推荐小节之一（任一语言的名称或键都认，
// 写入当前语言的名称）；Work 按项目分节，名称与已有项目规范化后相同时并入已有项目，否则在本次运行的上限内新建。
// 出处：`CategoryUpdater.validSection`、`resolveProject`、`matchProject`。
// 旧实现的项目有稳定 ID、别名与改名操作，新库的小节只是一个名字，这三样没有搬过来。
// 对应 resolveSection（MemoryWriter+Memories.swift:300-327）。
func (w *Writer) resolveSection(ctx context.Context, raw, category string, principal domain.Principal) (resolvedSection, error) {
	if list := SectionsFor(category); list != nil {
		for _, candidate := range list {
			if candidate.Matches(raw) {
				return resolvedSection{name: candidate.Name(w.language), key: candidate.Key, variants: candidate.AllNames()}, nil
			}
		}
		return resolvedSection{}, reject("unknown_section", category+" 分区的 section 必须是以下之一："+strings.Join(SectionNames(category, w.language), "、")+"。")
	}
	name := CleanSectionName(FlattenText(raw))
	key := projectKey(name)
	if key == "" || CharacterCount(name) > w.policy.MaxProjectNameLength || HasForbiddenCharacters(name) ||
		isHistorySectionName(name) || ContainsSecret(name) {
		return resolvedSection{}, reject(
			"invalid_project_name",
			"work 分区的 section 填项目或研究方向的名称：不能为空，最多 "+strconv.Itoa(w.policy.MaxProjectNameLength)+" 个字符。已有的项目沿用 search_memories 结果里的名称。",
		)
	}
	projects, err := w.knownWorkProjects(ctx, principal)
	if err != nil {
		return resolvedSection{}, err
	}
	if existing, ok := projects[key]; ok {
		return resolvedSection{name: existing, variants: []string{existing}}, nil
	}
	if len(w.newProjects) >= w.policy.MaxNewProjectsPerRun {
		return resolvedSection{}, reject(
			"too_many_new_projects",
			"这次运行已经新建了 "+strconv.Itoa(w.policy.MaxNewProjectsPerRun)+" 个项目，不能再新建。把这条内容归到已有的项目下，或留到下一次运行。",
		)
	}
	return resolvedSection{name: name, variants: []string{name}}, nil
}

func isHistorySectionName(name string) bool {
	for known := range historySectionNames {
		if swiftEqual(known, name) {
			return true
		}
	}
	return false
}

// knownWorkProjects 是已有的 Work 项目（有效记忆里出现过的小节名）。一次运行读一次，之后随自己的写入更新。
// 对应 knownWorkProjects（MemoryWriter+Memories.swift:330-349）。
func (w *Writer) knownWorkProjects(ctx context.Context, principal domain.Principal) (map[string]string, error) {
	if w.workProjects != nil {
		return w.workProjects, nil
	}
	projects := map[string]string{}
	query := store.NewMemoryQuery()
	query.Categories = []string{"work"}
	query.Limit = 500
	// 上限：项目数 × 每个项目的条目上限远小于它；数据异常时不无限读下去。
	for query.Offset < 20_000 {
		page, err := w.database.SearchMemories(ctx, principal, query)
		if err != nil {
			return nil, err
		}
		for i := range page {
			if page[i].Section == nil {
				continue
			}
			key := projectKey(*page[i].Section)
			if _, known := projects[key]; !known {
				projects[key] = *page[i].Section
			}
		}
		if len(page) < query.Limit {
			break
		}
		query.Offset += query.Limit
	}
	w.workProjects = projects
	return projects, nil
}

// checkSectionCapacity：每个小节（Work 为每个项目）的有效条目不超过上限。
// 与其他检查一样带着这次运行的访问主体去数：这个主体读不到的条目不计入（它也无从整理它们）。
// 对应 checkSectionCapacity（MemoryWriter+Memories.swift:353-368）。
func (w *Writer) checkSectionCapacity(ctx context.Context, category string, section resolvedSection, principal domain.Principal) error {
	count := 0
	for _, name := range section.variants {
		variant := name
		query := store.NewMemoryQuery()
		query.Categories = []string{category}
		query.Section = &variant
		query.Limit = w.policy.MaxItemsPerSection + 1
		found, err := w.database.SearchMemories(ctx, principal, query)
		if err != nil {
			return err
		}
		count += len(found)
	}
	if count >= w.policy.MaxItemsPerSection {
		return reject(
			"section_full",
			category+" / "+section.name+" 已经有 "+strconv.Itoa(w.policy.MaxItemsPerSection)+" 条记忆，不能再新增。先更新或合并已有的条目（update_memory、merge_memories），或撤下已经不成立的。",
		)
	}
	return nil
}

// MARK: - 分区专属规则

// checkCategoryRules：信息归属、诊断措辞、Social 不接受的判断。
// 对应 checkCategoryRules（MemoryWriter+Memories.swift:378-407）。
//
// 记忆分区与隐私等级正交（2026-11-27 确认）：Health / Finance 不再有类别级的写入限制（本人原话证据、最低等级），
// 与其他分区一样按证据、归属与时效判断。归属由模型在 subject 里声明；看不出说的是谁的内容不形成记忆。
// "用户读到的内容不是用户自己的情况"这一条代码判断不了，由提示词约束、由评测检验。
// textChanged：文字没有变（只换了小节）时为 false，不重新检查归属。
func (w *Writer) checkCategoryRules(text, category string, section resolvedSection, facts MemoryFacts, textChanged bool) error {
	if textChanged && facts.Subject != nil && *facts.Subject == "unclear" {
		return reject(
			"unclear_subject",
			"看不出这条内容说的是谁时不要写成记忆。屏幕上读到的文章、搜索结果、别人的消息说的不是用户本人；确实是用户自己的情况，把 subject 设为 self 并引用能说明这一点的证据。",
		)
	}
	if category == "health" && section.key != "diagnoses" && HasDiagnosisWording(text) {
		// 出处：`CategoryUpdater.candidate` 的 health 分支。
		diagnoses, concerns := "diagnoses", "concerns"
		for _, candidate := range healthSections {
			switch candidate.Key {
			case "diagnoses":
				diagnoses = candidate.Name(w.language)
			case "concerns":
				concerns = candidate.Name(w.language)
			}
		}
		return reject(
			"diagnosis_wording",
			"诊断性的措辞（确诊、患有……）只能出现在「"+diagnoses+"」小节，而且只记录用户明确说过的、由医生给出的诊断。健康方面的担心写成\"关注 / 担心……\"，放在「"+concerns+"」。",
		)
	}
	if category == "social" {
		if judgements := SocialJudgements(text); len(judgements) > 0 {
			kinds := make([]string, len(judgements))
			for i, judgement := range judgements {
				kinds[i] = string(judgement)
			}
			return reject(
				"social_inference",
				"social 分区不记录对他人"+strings.Join(kinds, "、")+"的判断。只写有明确依据的事实：这个人是谁、与用户是什么关系、谈了什么、约定了什么。确实是对方或用户写下的原话时，用引号引述。",
			)
		}
	}
	return nil
}

// financeEntry 是财务条目：提到金额时必须带数值、币种、日期与日期类型，写进结构化字段，并保证文字里看得到日期与币种。
// 出处：`CategoryUpdater.candidate` 的 finance 分支（docs/memory.md §4.2 第 7 条：财务数据必须带时间、币种和来源；来源即证据）。
// 对应 financeEntry（MemoryWriter+Memories.swift:411-435）。
func (w *Writer) financeEntry(text string, facts MemoryFacts) (string, map[string]string, error) {
	mentionsMoney := deref(facts.Amount) != "" || MentionsMoney(text)
	if !mentionsMoney {
		return text, map[string]string{}, nil
	}
	currency := swiftUppercased(deref(facts.Currency))
	date := deref(facts.Date)
	dateType := deref(facts.DateType)
	amount, validAmount := ParseAmount(deref(facts.Amount))
	if !validAmount || !IsCurrencyCode(currency) || !IsDateText(date) || !(dateType == "transaction" || dateType == "as_of") {
		return "", nil, reject(
			"finance_fields_required",
			"提到金额的财务条目必须同时给出 amount（数字）、currency（三个大写字母的币种代码，如 JPY、CNY、USD）、date（YYYY-MM-DD）与 date_type（transaction 表示交易发生日，as_of 表示余额或持仓的截至日）。缺任何一项都不写入。",
		)
	}
	annotated := text
	if !strings.Contains(annotated, date) {
		if dateType == "transaction" {
			annotated += w.language.Pick("（交易日 "+date+"）", " (transaction date "+date+")", "（取引日 "+date+"）")
		} else {
			annotated += w.language.Pick("（截至 "+date+"）", " (as of "+date+")", "（"+date+" 時点）")
		}
	}
	if !strings.Contains(swiftUppercased(annotated), currency) {
		annotated += "〔" + amount + " " + currency + "〕"
	}
	dateKey := "asof"
	if dateType == "transaction" {
		dateKey = "txn"
	}
	return annotated, map[string]string{"amount": amount, "cur": currency, dateKey: date}, nil
}

// MARK: - 重复

type duplicateKind int

const (
	duplicateNone duplicateKind = iota
	// 同一分区里规范化后文字相同。
	duplicateSameText
	// 同一分区里几乎相同。
	duplicateNearlySame
	// 另一个分区里几乎相同。
	duplicateElsewhere
)

// findDuplicate 是重复检查。存储层只挡逐字节相同的；这里处理规范化后相同与近似重复。
// 对应 findDuplicate（MemoryWriter+Memories.swift:453-477）。excluding 为空表示不排除任何一条。
//
// 先用全文索引取候选（文字的检索词取并集，按相关度取前若干条），再逐条算互相覆盖率——不与全部记忆逐一比较。
// 跨分区只在 Work / Goals / Social / Health / Finance 之间检查；General 是汇总，可以与各分区的内容相近。
// 候选的取法是契约的一部分：检索词取前 64 个，match = any，limit = 40。
func (w *Writer) findDuplicate(
	ctx context.Context, text, category, excluding string, principal domain.Principal,
) (duplicateKind, *store.MemoryRecord, error) {
	terms := textrules.QueryTerms(text)
	if len(terms) == 0 {
		return duplicateNone, nil, nil
	}
	query := store.NewMemoryQuery()
	if topicalCategories[category] {
		for _, candidate := range MemoryCategories {
			if topicalCategories[candidate] {
				query.Categories = append(query.Categories, candidate)
			}
		}
	} else {
		query.Categories = []string{category}
	}
	if len(terms) > 64 {
		terms = terms[:64]
	}
	query.Keywords = strings.Join(terms, " ")
	query.Match = store.MatchAny
	query.Limit = 40
	found, err := w.database.SearchMemories(ctx, principal, query)
	if err != nil {
		return duplicateNone, nil, err
	}
	candidates := make([]*store.MemoryRecord, 0, len(found))
	for i := range found {
		if excluding == "" || found[i].ID != excluding {
			candidates = append(candidates, &found[i])
		}
	}

	normalized := NormalizeText(text)
	for _, candidate := range candidates {
		if candidate.Category == category && swiftEqual(NormalizeText(candidate.Text), normalized) {
			return duplicateSameText, candidate, nil
		}
	}
	for _, candidate := range candidates {
		if candidate.Category == category && NearlySameText(text, candidate.Text, w.policy.DuplicateCoverage) {
			return duplicateNearlySame, candidate, nil
		}
	}
	for _, candidate := range candidates {
		if candidate.Category != category && NearlySameText(text, candidate.Text, w.policy.DuplicateCoverage) {
			return duplicateElsewhere, candidate, nil
		}
	}
	return duplicateNone, nil, nil
}

// MARK: - 防大量丢失

// checkRemoval：一次运行里撤下 / 合并掉的记忆数量有上限——总数的绝对上限，加上按分区的比例
// （见 Policy.MinRetainedFraction）。对应 checkRemoval（MemoryWriter+Memories.swift:482-504）。
func (w *Writer) checkRemoval(ctx context.Context, category string, count int) error {
	total := 0
	for _, removed := range w.removedByCategory {
		total += removed
	}
	if total+count > w.policy.MaxRemovalsPerRun {
		return reject(
			"too_many_removals",
			"这次运行已经撤下 / 合并了 "+strconv.Itoa(total)+" 条记忆，达到上限（"+strconv.Itoa(w.policy.MaxRemovalsPerRun)+"）。不要再撤下或合并；其余的留到之后的运行。",
		)
	}
	baseline, known := w.removalBaseline[category]
	if !known {
		statistics, err := w.database.DerivedStatistics(ctx)
		if err != nil {
			return err
		}
		baseline = statistics.ActiveMemoriesByCategory[category]
		w.removalBaseline[category] = baseline
	}
	removed := w.removedByCategory[category] + count
	if baseline >= w.policy.LossGuardMinimumItems && float64(baseline-removed) < float64(baseline)*w.policy.MinRetainedFraction {
		return reject(
			"too_many_removals",
			category+" 分区在这次运行开始时有 "+strconv.Itoa(baseline)+" 条记忆，一次运行撤下 / 合并掉的不能超过一半。这一条先保留。",
		)
	}
	return nil
}

// checkNoDrafts：长期记忆不引用输入框里的草稿——草稿可能被改掉、删掉、从没发出。E11 里增量运行的边界落在打字中途时，
// 只看到草稿的运行把它写成了用户的决定，引用的是"助手的提问 + 草稿"——草稿之外的证据只是上下文，
// 所以"还有别的证据就放行"拦不住它。引用发出之后的那条消息（列表里的内容）即可；活动记录可以照常提到草稿。
// 只有辅助功能报告了输入框时才认得出草稿；只有整屏识别的数据不受影响（那里草稿与消息无从区分）。
// 对应 checkNoDrafts（MemoryWriter+Memories.swift:512-519）。
func checkNoDrafts(cited *resolvedEvidence) error {
	if cited.draftBlocks <= 0 {
		return nil
	}
	return reject(
		"evidence_draft",
		"evidence 里有输入框里尚未发送的草稿（〔输入框〕）。草稿可能被改掉或没有发出，不能作为长期记忆的证据。改为引用发出之后的那条消息；这次运行里还没有发出的，留给之后的运行。",
	)
}
