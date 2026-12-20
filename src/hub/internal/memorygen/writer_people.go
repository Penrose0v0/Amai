package memorygen

import (
	"context"
	"errors"
	"sort"
	"strconv"
	"strings"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
	"github.com/Penrose0v0/Amai/src/hub/internal/toolloop"
)

// 人物档案的写入（ADR-0016）：新建、修改、关联记忆、解除关联、提出合并建议。对应 MemoryWriter+People.swift。
//
// 这里校验的是"能不能写"，不是"是不是同一个人"——身份由模型结合上下文判断，代码只保证三件事不会悄悄发生：
//   - 同名的档案已经存在时，不表态就新建（possible_duplicate：必须明确说是不同的人）；
//   - 为只在内容里出现的人建档案（not_a_contact）；
//   - 合并（Agent 只能提出建议，由用户确认）。

// PersonDraft 是新建人物的意图。对应 PersonDraft（MemoryWriter+People.swift:14-44）。
type PersonDraft struct {
	Name    string
	Aliases []string
	// 与用户的关系（"导师""同事""妹妹"）。
	Relationship string
	// 这个人与用户是怎样联系起来的：interaction | relationship | content_only。
	Connection string
	// 其余属性（organization、role、location、note）。
	Attributes   map[string]string
	PrivacyLevel int
	Evidence     []string
	// 新建之后立即关联的记忆（同时也是这份档案的依据）。
	Memories []string
	// 同名的已有档案里，模型确认"不是同一个人"的那些。
	DistinctFrom []string
}

// PersonRevisionDraft 是修改人物的意图。没有给出的部分保持不变。对应 PersonRevisionDraft（MemoryWriter+People.swift:47-67）。
type PersonRevisionDraft struct {
	ID         string
	Name       *string
	AddAliases []string
	// 要写入或覆盖的属性（relationship、organization、role、location、note）。
	Attributes   map[string]string
	PrivacyLevel int
	Evidence     []string
}

// personAttributeKeys 是模型可以写的属性键，按工具参数的顺序。其余的键只有用户能在界面上加。
// 对应 personAttributeKeys（MemoryWriter+People.swift:71-73）。
var personAttributeKeys = []string{
	store.PersonAttributeRelationship, store.PersonAttributeOrganization, store.PersonAttributeRole,
	store.PersonAttributeLocation, store.PersonAttributeNote,
}

// MARK: - 新建

// CreatePerson 对应 createPerson（MemoryWriter+People.swift:77-154）。
func (w *Writer) CreatePerson(ctx context.Context, draft PersonDraft, principal domain.Principal) (WriteOutcome, error) {
	target := toolloop.WriteTarget{Kind: "person", Operation: "create"}
	return w.perform(ctx, target, func(ctx context.Context) (commitFunc, error) {
		level, err := w.declaredLevel(draft.PrivacyLevel)
		if err != nil {
			return nil, err
		}
		switch draft.Connection {
		case "interaction", "relationship":
		case "content_only":
			return nil, reject(
				"not_a_contact",
				"不为只在网页、新闻、文章、视频或公开帖子里出现的人建档案。人物档案只记与用户有实际关系或交流的人。相关的记忆照常保留，不需要关联人物。",
			)
		default:
			return nil, reject("invalid_connection", "connection 必须是 interaction、relationship、content_only 之一。")
		}
		name, err := w.checkedText(draft.Name, "name", w.policy.MaxPersonNameLength, false)
		if err != nil {
			return nil, err
		}
		if len(draft.Aliases) > w.policy.MaxPersonAliasesPerCall {
			return nil, reject("too_many_aliases", "一次最多给 "+strconv.Itoa(w.policy.MaxPersonAliasesPerCall)+" 个别名。")
		}
		aliases := make([]string, 0, len(draft.Aliases))
		for _, raw := range draft.Aliases {
			alias, err := w.checkedText(raw, "aliases", w.policy.MaxPersonNameLength, false)
			if err != nil {
				return nil, err
			}
			aliases = append(aliases, alias)
		}
		attributes, err := w.checkedPersonAttributes(draft.Attributes)
		if err != nil {
			return nil, err
		}
		relationship, err := w.checkedText(draft.Relationship, "relationship", w.policy.MaxPersonAttributeLength, false)
		if err != nil {
			return nil, err
		}
		if err := checkNoJudgement(relationship, "relationship"); err != nil {
			return nil, err
		}
		attributes[store.PersonAttributeRelationship] = relationship

		cited, err := w.resolveEvidence(ctx, draft.Evidence, principal, true)
		if err != nil {
			return nil, err
		}
		if err := checkNoDrafts(cited); err != nil {
			return nil, err
		}
		var memories []string
		for _, raw := range draft.Memories {
			memory, err := w.linkableMemory(ctx, raw, principal)
			if err != nil {
				return nil, err
			}
			if !containsString(memories, memory.ID) {
				memories = append(memories, memory.ID)
			}
		}
		if cited.isEmpty() && len(memories) == 0 {
			return nil, reject(
				"missing_evidence",
				"新建人物必须有依据：在 evidence 里列出内容块（b:…）、感知数据（o:…）或活动记录（a:…），或者在 memories 里列出提到这个人的记忆（m-…）。",
			)
		}
		if w.newPeople >= w.policy.MaxNewPeoplePerRun {
			return nil, reject(
				"too_many_new_people",
				"这次运行新建的人物已经到上限（"+strconv.Itoa(w.policy.MaxNewPeoplePerRun)+" 个）。其余的留给之后的运行；已有档案的人可以继续关联。",
			)
		}
		// 同名（或同别名）的已有档案：不表态就不能新建。是不是同一个人由模型判断，这里只要求它判断过。
		acknowledged := map[string]bool{}
		for _, raw := range draft.DistinctFrom {
			acknowledged[writePersonID(raw)] = true
		}
		found, err := w.database.PeopleNamed(ctx, principal, append([]string{name}, aliases...))
		if err != nil {
			return nil, err
		}
		var namesakes []string
		for i := range found {
			if !acknowledged[found[i].ID] {
				namesakes = append(namesakes, writePersonSummary(&found[i]))
			}
		}
		if len(namesakes) > 0 {
			if len(namesakes) > 6 {
				namesakes = namesakes[:6]
			}
			return nil, reject(
				"possible_duplicate",
				"已经有同名或同别名的人物档案："+strings.Join(namesakes, "；")+"。名字相同不等于同一个人，请先判断：是同一个人——不要新建，用 link_person_memory 把记忆关联到已有的档案（需要补充称呼时用 update_person）；确定是不同的人——在 distinct_from 里列出这些档案的标识后重试；判断不了——不要新建，也不要关联，这条记忆照常保留。",
			)
		}
		write := store.PersonWrite{DisplayName: name, Aliases: aliases, Attributes: attributes, Privacy: floorPrivacy(level)}
		author := w.author()
		sources := cited.targets()
		linked := memories
		return func(ctx context.Context) (committed, error) {
			person, err := w.database.CreatePerson(ctx, write, sources, linked, author, w.now())
			if err != nil {
				return committed{}, translatingPerson(err)
			}
			note := ""
			if len(linked) > 0 {
				note = "已关联 " + strconv.Itoa(len(linked)) + " 条记忆。"
			}
			return committed{
				target:  toolloop.WriteTarget{Kind: "person", ID: person.ID, Operation: "create"},
				message: "已新建人物 [p:" + person.ID + "]（" + person.DisplayName + "）。" + note + personLevelNote(level, person.PrivacyLevel),
				effects: []effect{{kind: effectPersonCreated}},
			}, nil
		}, nil
	})
}

// MARK: - 修改

// UpdatePerson 对应 updatePerson（MemoryWriter+People.swift:158-210）。
func (w *Writer) UpdatePerson(ctx context.Context, draft PersonRevisionDraft, principal domain.Principal) (WriteOutcome, error) {
	target := toolloop.WriteTarget{Kind: "person", ID: draft.ID, Operation: "update"}
	return w.perform(ctx, target, func(ctx context.Context) (commitFunc, error) {
		record, err := w.writablePerson(ctx, draft.ID, principal)
		if err != nil {
			return nil, err
		}
		level, err := w.declaredLevel(draft.PrivacyLevel)
		if err != nil {
			return nil, err
		}
		var name *string
		if draft.Name != nil {
			checked, err := w.checkedText(*draft.Name, "name", w.policy.MaxPersonNameLength, false)
			if err != nil {
				return nil, err
			}
			name = &checked
		}
		if len(draft.AddAliases) > w.policy.MaxPersonAliasesPerCall {
			return nil, reject("too_many_aliases", "一次最多加 "+strconv.Itoa(w.policy.MaxPersonAliasesPerCall)+" 个别名。")
		}
		known := map[string]bool{}
		for _, existing := range record.Names() {
			known[store.PersonNameKey(existing)] = true
		}
		// 先全部检查，再去掉已有的称呼（Swift：map 之后 filter）。
		checkedAliases := make([]string, 0, len(draft.AddAliases))
		for _, raw := range draft.AddAliases {
			alias, err := w.checkedText(raw, "add_aliases", w.policy.MaxPersonNameLength, false)
			if err != nil {
				return nil, err
			}
			checkedAliases = append(checkedAliases, alias)
		}
		var addAliases []string
		for _, alias := range checkedAliases {
			if !known[store.PersonNameKey(alias)] {
				addAliases = append(addAliases, alias)
			}
		}
		attributes, err := w.checkedPersonAttributes(draft.Attributes)
		if err != nil {
			return nil, err
		}
		for key, value := range attributes {
			if current, ok := record.Attributes[key]; ok && swiftEqual(current, value) {
				delete(attributes, key)
			}
		}
		if relationship, ok := attributes[store.PersonAttributeRelationship]; ok {
			if err := checkNoJudgement(relationship, "relationship"); err != nil {
				return nil, err
			}
		}
		nameChanged := name != nil && !swiftEqual(*name, record.DisplayName)
		contentChanged := nameChanged || len(addAliases) > 0 || len(attributes) > 0
		cited, err := w.resolveEvidence(ctx, draft.Evidence, principal, true)
		if err != nil {
			return nil, err
		}
		if !contentChanged && cited.isEmpty() {
			return nil, reject("nothing_to_change", "这次调用没有改动任何内容，也没有给出新的证据。")
		}
		if contentChanged {
			if record.IsUserProtected() {
				return nil, reject("user_protected", personProtectedMessage(record.ID))
			}
			if cited.isEmpty() {
				return nil, reject(
					"missing_evidence",
					"修改人物档案必须给出依据：在 evidence 里列出支持这次修改的内容块（b:…）、感知数据（o:…）或活动记录（a:…）。",
				)
			}
			if err := checkNoDrafts(cited); err != nil {
				return nil, err
			}
		}
		change := store.PersonChange{AddAliases: addAliases, MergeAttributes: attributes, Floor: store.Floor(level)}
		if nameChanged {
			change.DisplayName = name
		}
		author := w.author()
		sources := cited.targets()
		id := record.ID
		return func(ctx context.Context) (committed, error) {
			changed, err := w.database.UpdatePerson(ctx, id, change, sources, author, w.now())
			if err != nil {
				return committed{}, translatingPerson(err)
			}
			note := "它的实际等级高于你可以读取的范围，之后你读不到它。"
			if stored, err := w.database.Person(ctx, principal, id); err == nil && stored != nil {
				note = personLevelNote(level, stored.PrivacyLevel)
			}
			if changed {
				return committed{
					target:  toolloop.WriteTarget{Kind: "person", ID: id, Operation: "update"},
					message: "已更新人物 [p:" + id + "]。" + note,
				}, nil
			}
			return committed{
				target:  toolloop.WriteTarget{Kind: "person", ID: id, Operation: "link"},
				message: "已为人物 [p:" + id + "] 补充依据，档案内容没有变化。",
			}, nil
		}, nil
	})
}

// MARK: - 关联

// LinkPerson 把若干条记忆关联到一个人。用户解除过的关联跳过并说明；其余的任何一条不合格时整次不写。
// 对应 linkPerson（MemoryWriter+People.swift:215-255）。
func (w *Writer) LinkPerson(ctx context.Context, rawPerson string, rawMemories []string, principal domain.Principal) (WriteOutcome, error) {
	target := toolloop.WriteTarget{Kind: "person", ID: rawPerson, Operation: "link"}
	return w.perform(ctx, target, func(ctx context.Context) (commitFunc, error) {
		person, err := w.writablePerson(ctx, rawPerson, principal)
		if err != nil {
			return nil, err
		}
		if len(rawMemories) == 0 {
			return nil, reject("nothing_to_change", "memory_ids 是空的。")
		}
		var memories []string
		for _, raw := range rawMemories {
			memory, err := w.linkableMemory(ctx, raw, principal)
			if err != nil {
				return nil, err
			}
			if !containsString(memories, memory.ID) {
				memories = append(memories, memory.ID)
			}
		}
		author := w.author()
		personID, displayName := person.ID, person.DisplayName
		return func(ctx context.Context) (committed, error) {
			linked, already := 0, 0
			var refused []string
			for _, memory := range memories {
				outcome, err := w.database.LinkPersonMemory(ctx, personID, memory, author, w.now())
				switch {
				case errors.Is(err, domain.ErrUserProtected):
					refused = append(refused, "["+memory+"]")
				case err != nil:
					return committed{}, err
				case outcome == store.PersonLinked:
					linked++
				default:
					already++
				}
			}
			if linked == 0 && already == 0 {
				return committed{}, reject(
					"user_protected",
					"用户亲手解除了这些记忆与 [p:"+personID+"] 的关联，你不能再把它们关联到这个人。不要重试，也不要换一种方式关联。",
				)
			}
			message := "已把 " + strconv.Itoa(linked) + " 条记忆关联到 [p:" + personID + "]（" + displayName + "）。"
			if already > 0 {
				message += "另有 " + strconv.Itoa(already) + " 条之前已经关联。"
			}
			if len(refused) > 0 {
				message += "没有关联的：" + strings.Join(refused, "、") + "——用户亲手解除过它们与这个人的关联，不要重试。"
			}
			return committed{target: toolloop.WriteTarget{Kind: "person", ID: personID, Operation: "link"}, message: message}, nil
		}, nil
	})
}

// UnlinkPerson 对应 unlinkPerson（MemoryWriter+People.swift:257-283）。
func (w *Writer) UnlinkPerson(ctx context.Context, rawPerson, rawMemory string, principal domain.Principal) (WriteOutcome, error) {
	target := toolloop.WriteTarget{Kind: "person", ID: rawPerson, Operation: "unlink"}
	return w.perform(ctx, target, func(ctx context.Context) (commitFunc, error) {
		person, err := w.writablePerson(ctx, rawPerson, principal)
		if err != nil {
			return nil, err
		}
		memory, err := w.database.Memory(ctx, principal, rawMemory)
		if err != nil {
			return nil, err
		}
		if memory == nil {
			return nil, reject("not_found", "没有这条记忆，或者你无权读取它。")
		}
		author := w.author()
		personID, displayName, memoryID := person.ID, person.DisplayName, memory.ID
		return func(ctx context.Context) (committed, error) {
			removed, err := w.database.UnlinkPersonMemory(ctx, personID, memoryID, author, w.now())
			if errors.Is(err, domain.ErrUserProtected) {
				return committed{}, reject(
					"user_protected", "["+memoryID+"] 与 [p:"+personID+"] 的关联是用户亲手建立的，你不能解除它。不要重试。",
				)
			}
			if err != nil {
				return committed{}, err
			}
			if !removed {
				return committed{}, reject("not_linked", "["+memoryID+"] 本来就没有关联到 [p:"+personID+"]。")
			}
			return committed{
				target:  toolloop.WriteTarget{Kind: "person", ID: personID, Operation: "unlink"},
				message: "已解除 [" + memoryID + "] 与 [p:" + personID + "]（" + displayName + "）的关联。记忆本身没有变化。",
			}, nil
		}, nil
	})
}

// MARK: - 合并建议

// ProposeMerge 提出把一份档案并入另一份。**不合并**：记下建议，等用户在界面上确认。
// 对应 proposeMerge（MemoryWriter+People.swift:288-318）。
func (w *Writer) ProposeMerge(ctx context.Context, rawKeep, rawMerge, rawReason string, principal domain.Principal) (WriteOutcome, error) {
	target := toolloop.WriteTarget{Kind: "person", ID: rawKeep, Operation: "propose_merge"}
	return w.perform(ctx, target, func(ctx context.Context) (commitFunc, error) {
		keep, err := w.writablePerson(ctx, rawKeep, principal)
		if err != nil {
			return nil, err
		}
		merge, err := w.writablePerson(ctx, rawMerge, principal)
		if err != nil {
			return nil, err
		}
		if keep.ID == merge.ID {
			return nil, reject("same_person", "keep 与 merge 是同一份档案。")
		}
		reason, err := w.checkedText(rawReason, "reason", w.policy.MaxMergeReasonLength, false)
		if err != nil {
			return nil, err
		}
		author := w.author()
		keepID, mergeID := keep.ID, merge.ID
		return func(ctx context.Context) (committed, error) {
			_, err := w.database.ProposePersonMerge(ctx, keepID, mergeID, &reason, author, w.now())
			if errors.Is(err, domain.ErrUserProtected) {
				return committed{}, reject(
					"user_protected",
					"用户已经判断 [p:"+keepID+"] 与 [p:"+mergeID+"] 不是同一个人。不要再提出合并，也不要把一方的记忆关联到另一方。",
				)
			}
			if err != nil {
				return committed{}, err
			}
			return committed{
				target:  toolloop.WriteTarget{Kind: "person", ID: keepID, Operation: "propose_merge"},
				message: "已记下合并建议（[p:" + mergeID + "] → [p:" + keepID + "]），等用户确认。在用户确认之前这两份档案保持独立：不要把一方的记忆改关联到另一方，新的记忆关联到你认为正确的那一份即可。",
			}, nil
		}, nil
	})
}

// MARK: - 校验

// writablePerson 带着访问主体读一份档案：读不到的不能修改；被并入别的档案时指出去向。
// 对应 writablePerson（MemoryWriter+People.swift:323-332）。
func (w *Writer) writablePerson(ctx context.Context, raw string, principal domain.Principal) (*store.PersonRecord, error) {
	id := writePersonID(raw)
	var record *store.PersonRecord
	if _, isUUID := normalizeUUID(id); isUUID {
		found, err := w.database.Person(ctx, principal, id)
		if err != nil {
			return nil, err
		}
		record = found
	}
	if record == nil {
		return nil, reject("not_found", "没有这个人物，或者你无权读取它。使用 search_person 结果里的标识（p:…）。")
	}
	if !strings.EqualFold(record.ID, id) {
		return nil, reject("merged", "这份档案已经并入 [p:"+record.ID+"]。请对 [p:"+record.ID+"] 操作。")
	}
	return record, nil
}

// linkableMemory 是可以关联到人物的记忆：这个主体读得到、仍然有效。被合并掉的换成保留的那条。
// 对应 linkableMemory（MemoryWriter+People.swift:335-344）。
func (w *Writer) linkableMemory(ctx context.Context, raw string, principal domain.Principal) (*store.MemoryRecord, error) {
	id := writeMemoryID(raw)
	record, err := w.database.Memory(ctx, principal, id)
	if err != nil {
		return nil, err
	}
	if record == nil {
		return nil, reject("not_found", "没有记忆 ["+id+"]，或者你无权读取它。使用 search_memories 结果里的标识。")
	}
	if record.Status != store.MemoryActive {
		return nil, reject("not_active", "记忆 ["+record.ID+"] 已经被撤下，不能再关联人物。")
	}
	return record, nil
}

// checkedPersonAttributes 对应 checkedPersonAttributes（MemoryWriter+People.swift:346-357）。
//
// Swift 按字典的遍历顺序逐个检查（顺序不确定）：有几个属性同时不合格时，拒绝的是哪一个并不固定。
// 这里按固定的顺序——模型可以写的五个键按工具参数的顺序在前，其余的键按字典序——结果是确定的。
func (w *Writer) checkedPersonAttributes(raw map[string]string) (map[string]string, error) {
	keys := make([]string, 0, len(raw))
	for _, key := range personAttributeKeys {
		if _, ok := raw[key]; ok {
			keys = append(keys, key)
		}
	}
	var others []string
	for key := range raw {
		if !containsString(personAttributeKeys, key) {
			others = append(others, key)
		}
	}
	sort.Strings(others)
	keys = append(keys, others...)

	attributes := map[string]string{}
	for _, key := range keys {
		value := raw[key]
		if FlattenText(value) == "" {
			continue
		}
		if !containsString(personAttributeKeys, key) {
			return nil, reject("invalid_attribute", "人物档案只接受这些属性：relationship、organization、role、location、note。")
		}
		text, err := w.checkedText(value, key, w.policy.MaxPersonAttributeLength, false)
		if err != nil {
			return nil, err
		}
		if key == store.PersonAttributeNote {
			if err := checkNoJudgement(text, key); err != nil {
				return nil, err
			}
		}
		attributes[key] = text
	}
	return attributes, nil
}

// checkNoJudgement：与 social 分区相同——档案里不写对他人性格、动机、情绪、关系好坏的判断。
// 对应 checkNoJudgement（MemoryWriter+People.swift:360-367）。
func checkNoJudgement(text, field string) error {
	if len(SocialJudgements(text)) == 0 {
		return nil
	}
	return reject(
		"social_inference",
		field+" 里有对他人性格、动机、情绪或关系好坏的判断。人物档案只写有明确依据的身份信息：这个人是谁、与用户是什么关系、在哪里任职。",
	)
}

// personProtectedMessage 对应 personProtectedMessage（MemoryWriter+People.swift:369-374）。
func personProtectedMessage(id string) string {
	return "人物 [p:" + id + "] 的档案是用户亲手建的或改过的，你不能改写它。不要重试。仍然可以用 link_person_memory 给它关联记忆；只想补充依据时，调用 update_person 并且只给 id、privacy_level 与 evidence。"
}

// personLevelNote 对应 personLevelNote（MemoryWriter+People.swift:376-381）。
func personLevelNote(declared domain.PrivacyLevel, stored *domain.PrivacyLevel) string {
	if stored == nil {
		return ""
	}
	if *stored == declared {
		return "等级 L" + levelDigit(*stored) + "。"
	}
	if *stored > declared {
		return "实际生效的等级是 L" + levelDigit(*stored) + "，高于你声明的 L" + levelDigit(declared) + "：依据或原有内容的等级更高。"
	}
	return "等级保持 L" + levelDigit(*stored) + "。"
}

// translatingPerson 把存储层的拒绝变成给模型的说明（人物版）。对应 translatingPerson（MemoryWriter+People.swift:384-401）。
func translatingPerson(err error) error {
	var storeError *domain.Error
	if err == nil || !errors.As(err, &storeError) {
		return err
	}
	switch storeError.Kind {
	case domain.KindUserProtected:
		if storeError.ID == "" {
			return reject(
				"user_deleted", "用户删除过这个名字的人物档案，你不能再用这个名字新建。不要重试；相关的记忆照常保留，不需要关联人物。",
			)
		}
		return reject("user_protected", personProtectedMessage(storeError.ID))
	case domain.KindLinkTargetMissing:
		return reject("evidence_not_found", "引用的证据（"+storeError.RecordKind+"）已经不存在，可能刚被删除。去掉它，或换成仍然存在的证据。")
	case domain.KindNotFound:
		return reject("not_found", "要操作的对象（"+storeError.RecordKind+"）已经不存在。")
	case domain.KindInvalidWrite:
		return reject("store_rejected", "存储层拒绝了这次写入："+storeError.Reason+"。")
	default:
		return err
	}
}

// MARK: - 标识与显示（工具与 Writer 共用）
//
// 下面三个函数在 Swift 里属于读写工具共用的 PersonTools / MemoryTools。读取工具的任务也会移植它们；
// 整合时合并成一份（这里的名字带 write 前缀，避免重名）。

// writeMemoryID：模型常把方括号一起抄过来。标识原样交给存储层查询（参数化查询，写错的只会查不到）。
// 对应 MemoryTools.memoryID（MemoryTools.swift:396-400）。
func writeMemoryID(raw string) string {
	id := trimWhitespace(raw)
	if hasCharacterPrefix(id, "[") && hasCharacterSuffix(id, "]") && CharacterCount(id) >= 2 {
		id = dropCharacters(id, 1, 1)
	}
	return id
}

// writePersonID：模型常把方括号与前缀一起抄过来——`[p:UUID]`、`p:UUID`、`P: UUID` 都认。
// 对应 PersonTools.personID（PersonTools.swift:250-256）。
func writePersonID(raw string) string {
	id := trimWhitespace(raw)
	if hasCharacterPrefix(id, "[") && hasCharacterSuffix(id, "]") && CharacterCount(id) >= 2 {
		id = trimWhitespace(dropCharacters(id, 1, 1))
	}
	id = strings.ReplaceAll(id, "：", ":")
	if hasCharacterPrefix(swiftLowercased(id), "p:") {
		id = trimWhitespace(dropCharacters(id, 2, 0))
	}
	if uuid, ok := normalizeUUID(id); ok {
		return uuid
	}
	return id
}

// writePersonSummary 是一个人的一行：标识、名称、别名、关系、等级，以及用户是否动过这份档案。
// 对应 PersonTools.summary（PersonTools.swift:259-271）。
func writePersonSummary(person *store.PersonRecord) string {
	parts := []string{"[p:" + person.ID + "] " + person.DisplayName}
	if len(person.Aliases) > 0 {
		parts = append(parts, "别名："+strings.Join(person.Aliases, "、"))
	}
	if relationship, ok := person.Attributes[store.PersonAttributeRelationship]; ok {
		parts = append(parts, "关系："+relationship)
	}
	if organization, ok := person.Attributes[store.PersonAttributeOrganization]; ok {
		parts = append(parts, organization)
	}
	parts = append(parts, levelText(person.PrivacyLevel))
	if person.Origin == domain.AuthorUser().StorageValue() {
		parts = append(parts, "用户创建")
	} else if person.UserEditedAt != nil {
		parts = append(parts, "用户修改过")
	}
	return strings.Join(parts, " · ")
}
