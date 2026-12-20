package memorygen

import (
	"context"
	"sort"
	"strconv"
	"strings"

	"github.com/Penrose0v0/Amai/src/hub/internal/store"
	"github.com/Penrose0v0/Amai/src/hub/internal/toolloop"
)

// 长期记忆的读取工具：`search_memories`、`get_memory`、`get_memory_evidence`。
// 对应 MemoryTools.readTools（MemoryTools.swift:45-258）与显示用的 memoryID / header（MemoryTools.swift:396-414）。

// memoryCategoryEnum 是分区名的 JSON 枚举片段：`"general","work",…`（MemoryTools.swift:12）。
func memoryCategoryEnum() string {
	quoted := make([]string, len(MemoryCategories))
	for i, category := range MemoryCategories {
		quoted[i] = `"` + category + `"`
	}
	return strings.Join(quoted, ",")
}

const searchMemoriesDescription = "检索长期记忆。可以按关键词、分区、小节任意组合；带关键词时按相关度排序，否则按分区与小节的顺序。" +
	"每条以 [标识] 开头，后面是分区 / 小节、隐私等级，以及它是否由用户创建、修改或确认过（这样的记忆你不能改写、撤下或合并）；" +
	"已经关联了人物的，末尾列出人物与标识（p:…）。" +
	"默认只返回有效的记忆。结果只包含你有权读取的内容。"

var searchMemoriesParameters = `{"type":"object","properties":{
  "keywords":{"type":"string","maxLength":200,"description":"要找的词，空格分隔。"},
  "match":{"type":"string","enum":["all","any"],"description":"多个词之间取交集（all，默认）还是并集（any）。"},
  "categories":{"type":"array","maxItems":6,"items":{"type":"string","enum":[` + memoryCategoryEnum() + `]},"description":"只看这些分区；不给表示全部。"},
  "section":{"type":"string","maxLength":80,"description":"只看这个小节（名称要完全一致）。"},
  "include_retired":{"type":"boolean","description":"是否包括已经撤下的记忆，默认不包括。"},
  "unlinked_only":{"type":"boolean","description":"只列出还没有关联任何人物的记忆，默认否。"},
  "limit":{"type":"integer","minimum":1,"maximum":50,"description":"最多返回多少条，默认 20。"},
  "offset":{"type":"integer","minimum":0,"maximum":10000,"description":"跳过前多少条（翻页）。"}
}}`

const getMemoryDescription = "读取一条长期记忆：分区、小节、文字、结构化字段、状态、隐私等级、创建与修改时间。它的证据用 get_memory_evidence 查看。"

const getMemoryParameters = `{"type":"object","required":["id"],"properties":{
  "id":{"type":"string","minLength":1,"maxLength":64,"description":"记忆的标识（search_memories 结果里方括号中的部分，形如 m-1a2b3c4d）。"}
}}`

const getMemoryEvidenceDescription = "查看一条长期记忆或一条活动记录的证据：它引用了哪些内容块（b:…）、感知数据（o:…）、活动记录（a:…）。" +
	"只列出你有权读取的证据。来源已被删除或过期的证据会标明\"已失效\"。"

const getMemoryEvidenceParameters = `{"type":"object","required":["id"],"properties":{
  "id":{"type":"string","minLength":1,"maxLength":64,"description":"记忆的标识（m-…），或活动的标识（a:…）。"},
  "offset":{"type":"integer","minimum":0,"maximum":10000,"description":"从第几条证据开始，默认 0。"}
}}`

// evidencePageSize 是一页最多列出的证据条数：每条都可能要读一次它指向的对象（MemoryTools.swift:274）。
const evidencePageSize = 20

func newSearchMemoriesTool(environment ToolEnvironment) (toolloop.Tool, error) {
	return toolloop.NewTool(
		"search_memories", searchMemoriesDescription, searchMemoriesParameters, toolloop.AccessRead,
		func(ctx context.Context, arguments toolloop.Arguments, tool toolloop.ToolContext) (toolloop.Output, error) {
			principal := storePrincipal(tool.Principal)
			query := store.NewMemoryQuery()
			query.Keywords, _ = arguments.String("keywords")
			query.Match = matchArgument(arguments)
			query.Categories, _ = arguments.Strings("categories")
			if section, ok := arguments.String("section"); ok {
				query.Section = &section
			}
			if boolArgument(arguments, "include_retired") {
				query.Statuses = []store.MemoryStatus{store.MemoryActive, store.MemoryRetired}
			}
			query.Limit = intArgument(arguments, "limit", 20)
			query.Offset = intArgument(arguments, "offset", 0)
			records, err := environment.Store.SearchMemories(ctx, principal, query)
			if isAccessDenied(err) {
				return toolloop.FailureOutput("当前没有读取长期记忆的授权。", "access_denied", nil), nil
			}
			if err != nil {
				return toolloop.Output{}, err
			}
			if len(records) == 0 {
				return toolloop.TextOutput("没有符合条件的记忆。", nil), nil
			}
			// 关联的人物：没有读取人物档案的授权时不显示，不影响记忆的检索（Swift 的 `try?`：任何错误都按没有处理）。
			ids := make([]string, len(records))
			for i := range records {
				ids[i] = records[i].ID
			}
			people, err := environment.Store.PeopleLinkedTo(ctx, principal, ids)
			if err != nil {
				people = nil
			}
			entry := func(record *store.MemoryRecord) string {
				return memoryHeader(record) + linkedPeopleNote(people[record.ID]) + "\n  " + record.Text
			}
			var disclosure store.Disclosure
			disclose := func(record *store.MemoryRecord) {
				disclosure.Include(record.PrivacyLevel)
				for i := range people[record.ID] {
					disclosure.Include(people[record.ID][i].PrivacyLevel)
				}
			}
			if !boolArgument(arguments, "unlinked_only") {
				entries := make([]string, len(records))
				for i := range records {
					entries[i] = entry(&records[i])
				}
				text, shown := page(entries, query.Offset, query.Limit, tool.ResultCharacterBudget)
				for i := range records[:shown] {
					disclose(&records[i])
				}
				recordRead(environment, disclosure)
				return toolloop.TextOutput(text, nil), nil
			}
			// 只列还没有关联人物的。翻页仍按没有过滤的位置算，所以这里自己排版，并告诉模型下一页从哪里开始。
			var lines []string
			used := 0
			next := query.Offset + len(records)
			for index := range records {
				record := &records[index]
				if _, linked := people[record.ID]; linked {
					continue
				}
				text := entry(record)
				count := CharacterCount(text)
				if used+count > tool.ResultCharacterBudget-160 && len(lines) > 0 {
					next = query.Offset + index
					break
				}
				lines = append(lines, text)
				used += count + 1
				disclose(record)
			}
			recordRead(environment, disclosure)
			mayHaveMore := next < query.Offset+len(records) || len(records) == query.Limit
			if len(lines) == 0 {
				lines = append(lines, "这一页的 "+strconv.Itoa(len(records))+" 条记忆都已经关联了人物。")
			} else {
				lines = append(lines, "（已经关联了人物的没有列出。）")
			}
			if mayHaveMore {
				lines = append(lines, "（后面可能还有：用 offset="+strconv.Itoa(next)+" 继续。）")
			}
			return toolloop.TextOutput(strings.Join(lines, "\n"), nil), nil
		},
	)
}

func newGetMemoryTool(environment ToolEnvironment) (toolloop.Tool, error) {
	location := toolLocation(environment)
	return toolloop.NewTool(
		"get_memory", getMemoryDescription, getMemoryParameters, toolloop.AccessRead,
		func(ctx context.Context, arguments toolloop.Arguments, tool toolloop.ToolContext) (toolloop.Output, error) {
			principal := storePrincipal(tool.Principal)
			raw, _ := arguments.String("id")
			id := writeMemoryID(raw)
			record, err := environment.Store.Memory(ctx, principal, id)
			if isAccessDenied(err) {
				return toolloop.FailureOutput("当前没有读取这个分区的授权。", "access_denied", nil), nil
			}
			if err != nil {
				return toolloop.Output{}, err
			}
			if record == nil {
				return toolloop.FailureOutput("没有这条记忆，或者你无权读取它。", "not_found", nil), nil
			}
			disclosure := levelDisclosure(record.PrivacyLevel)
			var people []store.PersonRecord
			if linked, err := environment.Store.PeopleLinkedTo(ctx, principal, []string{record.ID}); err == nil {
				people = linked[record.ID]
			}
			for i := range people {
				disclosure.Include(people[i].PrivacyLevel)
			}
			recordRead(environment, disclosure)
			body := memoryHeader(record) + linkedPeopleNote(people)
			if record.ID != id {
				body += "\n（你给的标识已经并入这一条。）"
			}
			body += "\n文字：" + record.Text
			if len(record.Attributes) > 0 {
				body += "\n字段：" + sortedFields(record.Attributes)
			}
			body += "\n创建：" + FormatToolTime(record.CreatedAt, location)
			body += "\n最近修改：" + FormatToolTime(record.UpdatedAt, location)
			return toolloop.TextOutput(body, nil), nil
		},
	)
}

func newGetMemoryEvidenceTool(environment ToolEnvironment) (toolloop.Tool, error) {
	location := toolLocation(environment)
	return toolloop.NewTool(
		"get_memory_evidence", getMemoryEvidenceDescription, getMemoryEvidenceParameters, toolloop.AccessRead,
		func(ctx context.Context, arguments toolloop.Arguments, tool toolloop.ToolContext) (toolloop.Output, error) {
			principal := storePrincipal(tool.Principal)
			text, _ := arguments.String("id")
			raw := trimWhitespace(text)
			var source store.DerivedRef
			if activity, ok := toolActivityID(raw, true); ok {
				source = store.ActivityRef(activity)
			} else {
				source = store.MemoryRef(writeMemoryID(raw))
			}
			list, err := environment.Store.Evidence(ctx, principal, source)
			if isAccessDenied(err) {
				return toolloop.FailureOutput("当前没有读取它的授权。", "access_denied", nil), nil
			}
			if err != nil {
				return toolloop.Output{}, err
			}
			if list == nil {
				return toolloop.FailureOutput("没有这条记忆或活动，或者你无权读取它。", "not_found", nil), nil
			}
			hiddenCount := 0
			if list.HiddenCount != nil {
				hiddenCount = *list.HiddenCount
			}
			if len(list.Links) == 0 {
				hidden := ""
				if hiddenCount > 0 {
					hidden = "（另有 " + strconv.Itoa(hiddenCount) + " 条你无权读取。）"
				}
				return toolloop.TextOutput("它没有可以列出的证据。"+hidden, nil), nil
			}
			offset := min(intArgument(arguments, "offset", 0), len(list.Links))
			var disclosure store.Disclosure
			var lines []string
			used := 0
			// 带着访问主体读一条被引用的感知数据（一次调用里同一条只读一次）。读不到时为 nil：
			// 不存在、无权读取，或者外部主体没有感知数据的授权，都按"不可读"显示（MemoryTools.swift:262-271）。
			observations := map[string]*store.ObservationDetail{}
			observation := func(id string) *store.ObservationDetail {
				if known, ok := observations[id]; ok {
					return known
				}
				detail, err := environment.Store.Observation(ctx, principal, id)
				if err != nil {
					detail = nil
				}
				observations[id] = detail
				if detail != nil && environment.Evidence != nil {
					environment.Evidence.Note(detail)
				}
				return detail
			}
			links := list.Links[offset:]
			links = links[:min(len(links), evidencePageSize)]
			var cited []string
			for i := range links {
				if links[i].Target.Kind() == "observation" {
					cited = append(cited, links[i].Target.StorageID())
				}
			}
			labels, err := environment.Store.ShortObservationIDs(ctx, cited)
			if err != nil {
				labels = nil
			}
			for i := range links {
				link := &links[i]
				valid := link.State == store.LinkValid
				role := "覆盖范围"
				if link.Role == store.LinkKey {
					role = "关键证据"
				}
				var line string
				switch link.Target.Kind() {
				case "block":
					id, _ := link.Target.BlockID()
					line = "[b:" + strconv.FormatInt(id, 10) + "] 内容块 · " + role
					if !valid {
						break
					}
					// 只在文字识别的内容块里找（Swift 的 `.blocks`）：引用的是辅助功能内容块时走下面"原文不在"的分支。
					var block *store.ObservationBlock
					if environment.Evidence != nil {
						if home, ok := environment.Evidence.ObservationContaining(id); ok {
							if detail := observation(home); detail != nil {
								for j := range detail.Blocks {
									if detail.Blocks[j].ID == id {
										block = &detail.Blocks[j]
										break
									}
								}
							}
						}
					}
					if block != nil {
						line += " · " + levelText(block.PrivacyLevel) + "\n  " + excerpt(block.Text, 200)
						disclosure.Include(block.PrivacyLevel)
					} else {
						line += "\n  （原文不在这次运行读过的感知数据里。）"
					}
				case "observation":
					id := link.Target.StorageID()
					label, ok := labels[id]
					if !ok {
						label = id
					}
					line = "[o:" + label + "] 感知数据 · " + role
					if !valid {
						break
					}
					if detail := observation(id); detail != nil {
						line += " · " + FormatToolTime(detail.WallTime, location)
						if detail.AppName != nil {
							line += " · " + *detail.AppName
							disclosure.Include(detail.AppPrivacyLevel)
						}
						if detail.WindowTitle != nil {
							line += " · " + *detail.WindowTitle
							disclosure.Include(detail.TitlePrivacyLevel)
						}
					}
				default:
					id := link.Target.StorageID()
					line = "[a:" + id + "] 活动 · " + role
					if !valid {
						break
					}
					if activity, err := environment.Store.Activity(ctx, principal, id); err == nil && activity != nil {
						line += " · " + FormatToolTime(activity.Start, location) + " – " + FormatToolTime(activity.End, location) +
							"\n  " + activity.Title
						disclosure.Include(activity.PrivacyLevel)
					}
				}
				switch link.State {
				case store.LinkSourceDeleted:
					line += " · 已失效（来源已被用户删除）"
				case store.LinkSourceExpired:
					line += " · 已失效（来源已过保留期限）"
				}
				count := CharacterCount(line)
				if used+count > tool.ResultCharacterBudget-160 && len(lines) > 0 {
					break
				}
				lines = append(lines, line)
				used += count + 1
			}
			recordRead(environment, disclosure)
			body := "证据（第 " + strconv.Itoa(offset+1) + "–" + strconv.Itoa(offset+len(lines)) + " 条，共 " +
				strconv.Itoa(len(list.Links)) + " 条）：\n" + strings.Join(lines, "\n")
			if offset+len(lines) < len(list.Links) {
				body += "\n（后面还有：用 offset=" + strconv.Itoa(offset+len(lines)) + " 继续。）"
			}
			if hiddenCount > 0 {
				body += "\n（另有 " + strconv.Itoa(hiddenCount) + " 条证据你无权读取。）"
			}
			return toolloop.TextOutput(body, nil), nil
		},
	)
}

// sortedFields 把结构化字段按键排序后写成 `键=值，键=值`（MemoryTools.swift:156、PersonTools.swift:105）。
func sortedFields(fields map[string]string) string {
	keys := make([]string, 0, len(fields))
	for key := range fields {
		keys = append(keys, key)
	}
	sort.Strings(keys)
	parts := make([]string, len(keys))
	for i, key := range keys {
		parts[i] = key + "=" + fields[key]
	}
	return strings.Join(parts, "，")
}

// memoryHeader 是一条记忆的抬头：标识、分区 / 小节、等级、状态，以及用户是否动过它（MemoryTools.swift:403-414）。
func memoryHeader(record *store.MemoryRecord) string {
	head := "[" + record.ID + "] " + record.Category
	if record.Section != nil {
		head += " / " + *record.Section
	}
	parts := []string{head, levelText(record.PrivacyLevel)}
	if record.Status == store.MemoryRetired {
		parts = append(parts, "已撤下")
	}
	if record.Origin == userOrigin {
		parts = append(parts, "用户创建")
	} else if record.UserEditedAt != nil {
		parts = append(parts, "用户修改过")
	} else if record.ConfirmedAt != nil {
		parts = append(parts, "用户确认过")
	}
	return strings.Join(parts, " · ")
}
