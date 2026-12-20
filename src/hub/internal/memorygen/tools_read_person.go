package memorygen

import (
	"context"
	"math"
	"strconv"
	"strings"

	"github.com/Penrose0v0/Amai/src/hub/internal/store"
	"github.com/Penrose0v0/Amai/src/hub/internal/toolloop"
)

// 人物的读取工具（ADR-0016）：`search_person`、`get_person`。对应 PersonTools.readTools（PersonTools.swift:39-120）
// 与显示用的 linkedPeopleNote（PersonTools.swift:274-277）。
// 人物档案是身份记录：名称、别名、与用户的关系、所在机构。关于这个人的事仍然是长期记忆，经关联挂到人物上。

const searchPersonDescription = "检索人物档案：按名字、别名、称呼，或关系、机构里的词。不给 query 时列出最近有变化的。" +
	"每个人以 [p:标识] 开头，后面是名称、别名、与用户的关系、隐私等级，以及档案是否由用户创建或修改过。" +
	"名字相同的可能是不同的人：结果里可能有几个同名的档案，用 get_person 看各自关联的记忆再判断。"

const searchPersonParameters = `{"type":"object","properties":{
  "query":{"type":"string","maxLength":120,"description":"名字、称呼或其他要找的词，空格分隔。"},
  "match":{"type":"string","enum":["all","any"],"description":"多个词之间取交集（all，默认）还是并集（any）。"},
  "limit":{"type":"integer","minimum":1,"maximum":50,"description":"最多返回多少个，默认 20。"},
  "offset":{"type":"integer","minimum":0,"maximum":10000,"description":"跳过前多少个（翻页）。"}
}}`

const getPersonDescription = "读取一份人物档案：名称、别名、属性，以及关联到这个人的记忆（各自的标识、分区与文字）。只列出你有权读取的记忆。"

const getPersonParameters = `{"type":"object","required":["id"],"properties":{
  "id":{"type":"string","minLength":1,"maxLength":64,"description":"人物的标识（search_person 结果里方括号中的部分，形如 p:…）。"},
  "offset":{"type":"integer","minimum":0,"maximum":10000,"description":"从第几条关联的记忆开始，默认 0。"}
}}`

func newSearchPersonTool(environment ToolEnvironment) (toolloop.Tool, error) {
	return toolloop.NewTool(
		"search_person", searchPersonDescription, searchPersonParameters, toolloop.AccessRead,
		func(ctx context.Context, arguments toolloop.Arguments, tool toolloop.ToolContext) (toolloop.Output, error) {
			query := store.NewPersonQuery()
			query.Keywords, _ = arguments.String("query")
			query.Match = matchArgument(arguments)
			query.Limit = intArgument(arguments, "limit", 20)
			query.Offset = intArgument(arguments, "offset", 0)
			people, err := environment.Store.SearchPeople(ctx, storePrincipal(tool.Principal), query)
			if isAccessDenied(err) {
				return toolloop.FailureOutput("当前没有读取人物档案的授权。", "access_denied", nil), nil
			}
			if err != nil {
				return toolloop.Output{}, err
			}
			if len(people) == 0 {
				return toolloop.TextOutput("没有符合条件的人物。", nil), nil
			}
			entries := make([]string, len(people))
			for i := range people {
				entries[i] = writePersonSummary(&people[i])
			}
			text, shown := page(entries, query.Offset, query.Limit, tool.ResultCharacterBudget)
			var disclosure store.Disclosure
			for i := range people[:shown] {
				disclosure.Include(people[i].PrivacyLevel)
			}
			recordRead(environment, disclosure)
			return toolloop.TextOutput(text, nil), nil
		},
	)
}

func newGetPersonTool(environment ToolEnvironment) (toolloop.Tool, error) {
	return toolloop.NewTool(
		"get_person", getPersonDescription, getPersonParameters, toolloop.AccessRead,
		func(ctx context.Context, arguments toolloop.Arguments, tool toolloop.ToolContext) (toolloop.Output, error) {
			principal := storePrincipal(tool.Principal)
			raw, _ := arguments.String("id")
			id := writePersonID(raw)
			// 不是 UUID 的标识不去查（PersonTools.swift:93）。
			var person *store.PersonRecord
			var memories []store.MemoryRecord
			if _, isUUID := normalizeUUID(id); isUUID {
				var err error
				person, err = environment.Store.Person(ctx, principal, id)
				if err == nil && person != nil {
					memories, _, err = environment.Store.MemoriesOfPerson(ctx, principal, person.ID)
				}
				if isAccessDenied(err) {
					return toolloop.FailureOutput("当前没有读取人物档案的授权。", "access_denied", nil), nil
				}
				if err != nil {
					return toolloop.Output{}, err
				}
			}
			if person == nil {
				return toolloop.FailureOutput("没有这个人物，或者你无权读取它。", "not_found", nil), nil
			}
			disclosure := levelDisclosure(person.PrivacyLevel)
			body := writePersonSummary(person)
			// `person.id.caseInsensitiveCompare(id) != .orderedSame`：标识是 ASCII 的 UUID。
			if !strings.EqualFold(person.ID, id) {
				body += "\n（你给的标识已经并入这一份。）"
			}
			extra := make(map[string]string, len(person.Attributes))
			for key, value := range person.Attributes {
				if key != store.PersonAttributeRelationship {
					extra[key] = value
				}
			}
			if len(extra) > 0 {
				body += "\n属性：" + sortedFields(extra)
			}
			var active []store.MemoryRecord
			for i := range memories {
				if memories[i].Status == store.MemoryActive {
					active = append(active, memories[i])
				}
			}
			if len(active) == 0 {
				body += "\n还没有关联的记忆。"
			} else {
				offset := min(intArgument(arguments, "offset", 0), len(active))
				rest := active[offset:]
				entries := make([]string, len(rest))
				for i := range rest {
					entries[i] = memoryHeader(&rest[i]) + "\n  " + excerpt(rest[i].Text, 200)
				}
				text, shown := page(entries, offset, math.MaxInt, tool.ResultCharacterBudget-CharacterCount(body))
				for i := range rest[:shown] {
					disclosure.Include(rest[i].PrivacyLevel)
				}
				body += "\n关联的记忆（共 " + strconv.Itoa(len(active)) + " 条）：\n" + text
			}
			recordRead(environment, disclosure)
			return toolloop.TextOutput(body, nil), nil
		},
	)
}

// 一个人的一行（PersonTools.summary）用 writer_people.go 的 writePersonSummary：写入的拒绝说明里列出的同名档案与这里同一种写法。

// linkedPeopleNote 是记忆抬头后面附的人物：` · 人物：名称[p:标识]、…`。没有关联时为空（PersonTools.swift:274-277）。
func linkedPeopleNote(people []store.PersonRecord) string {
	if len(people) == 0 {
		return ""
	}
	names := make([]string, len(people))
	for i := range people {
		names[i] = people[i].DisplayName + "[p:" + people[i].ID + "]"
	}
	return " · 人物：" + strings.Join(names, "、")
}
