package memorygen

import (
	"context"
	"strconv"

	"github.com/Penrose0v0/Amai/src/hub/internal/store"
	"github.com/Penrose0v0/Amai/src/hub/internal/toolloop"
)

// 人物的写入工具（ADR-0016）：create_person、update_person、link_person_memory、unlink_person_memory、merge_person。
// 对应 PersonTools.writeTools（PersonTools.swift:124-245）。
//
// 人物档案是身份记录：名称、别名、与用户的关系、所在机构。关于这个人的事仍然是长期记忆，经关联挂到人物上。
// 写入工具只把参数变成写入意图交给 Writer；merge_person 只产生建议，合并由用户确认。

// personAttributeProperties 对应 PersonTools.attributeProperties（PersonTools.swift:18-23）。
const personAttributeProperties = `"organization":{"type":"string","maxLength":120,"description":"所在的机构、公司、学校。"},
"role":{"type":"string","maxLength":120,"description":"职务或身份（教授、产品经理）。"},
"location":{"type":"string","maxLength":120,"description":"所在地。"},
"note":{"type":"string","maxLength":120,"description":"区分同名的人用的一句说明（哪个项目里的、哪个场合认识的）。不写评价。"}`

// personAttributeArguments 对应 PersonTools.attributes（PersonTools.swift:25-31）。
func personAttributeArguments(arguments toolloop.Arguments) map[string]string {
	result := map[string]string{}
	for _, key := range []string{
		store.PersonAttributeOrganization, store.PersonAttributeRole, store.PersonAttributeLocation, store.PersonAttributeNote,
	} {
		if value, ok := arguments.String(key); ok {
			result[key] = value
		}
	}
	return result
}

// newCreatePersonTool 对应 create_person（PersonTools.swift:128-161）。
func newCreatePersonTool(environment ToolEnvironment) (toolloop.Tool, error) {
	writer := environment.Writer
	policy := environment.Policy
	return toolloop.NewTool(
		"create_person",
		"新建一份人物档案。**先用 search_person 查这个名字与称呼**：已经有档案的人不要再建。"+
			"只为与用户有实际关系或交流的人建档案；只在网页、新闻、文章、视频里出现的人不建（connection 如实填写）。"+
			"已有同名或同别名的档案时这次调用会被拒绝并列出它们：是同一个人就改为关联已有档案，"+
			"确定是不同的人就在 distinct_from 里列出它们再试，判断不了就不要建。"+
			"必须有依据：evidence 里的证据，或 memories 里提到这个人的记忆（会同时关联到新档案）。"+
			"档案只放稳定的身份信息；发生过的事写成记忆。不写性格、动机、情绪、关系好坏的判断。",
		`{"type":"object","required":["name","relationship","connection","privacy_level"],"properties":{
  "name":{"type":"string","minLength":1,"maxLength":120,"description":"这个人最常用的名称。"},
  "aliases":{"type":"array","maxItems":`+strconv.Itoa(policy.MaxPersonAliasesPerCall)+`,"items":{"type":"string","minLength":1,"maxLength":120},"description":"其他称呼：全名、昵称、英文名、账号名。"},
  "relationship":{"type":"string","minLength":1,"maxLength":120,"description":"与用户的关系：导师、同事、妹妹、房东、合作者……"},
  "connection":{"type":"string","enum":["interaction","relationship","content_only"],"description":"interaction：与用户直接交流过（消息、邮件、会议）；relationship：用户生活或工作中的人；content_only：只在用户看到的内容里出现（这种不建档案）。"},
  `+personAttributeProperties+`,
  `+privacyLevelProperty+`,
  `+evidenceProperty("内容块 b:…、感知数据 o:…、活动记录 a:…")+`,
  "memories":{"type":"array","maxItems":`+strconv.Itoa(policy.MaxPersonLinksPerCall)+`,"items":{"type":"string","minLength":1,"maxLength":64},"description":"提到这个人的记忆（m-…），新建后立即关联。"},
  "distinct_from":{"type":"array","maxItems":10,"items":{"type":"string","minLength":1,"maxLength":64},"description":"同名的已有档案里，你确认不是同一个人的那些（p:…）。"}
}}`,
		toolloop.AccessWrite,
		func(ctx context.Context, arguments toolloop.Arguments, tool toolloop.ToolContext) (toolloop.Output, error) {
			draft := PersonDraft{
				Name: stringArgument(arguments, "name"), Aliases: stringsArgument(arguments, "aliases"),
				Relationship: stringArgument(arguments, "relationship"), Connection: stringArgument(arguments, "connection"),
				Attributes: personAttributeArguments(arguments), PrivacyLevel: levelArgument(arguments, "privacy_level"),
				Evidence: stringsArgument(arguments, "evidence"), Memories: stringsArgument(arguments, "memories"),
				DistinctFrom: stringsArgument(arguments, "distinct_from"),
			}
			outcome, err := writer.CreatePerson(ctx, draft, storePrincipal(tool.Principal))
			if err != nil {
				return toolloop.Output{}, err
			}
			return outcome.ToolOutput(), nil
		},
	)
}

// newUpdatePersonTool 对应 update_person（PersonTools.swift:162-188）。
func newUpdatePersonTool(environment ToolEnvironment) (toolloop.Tool, error) {
	writer := environment.Writer
	policy := environment.Policy
	return toolloop.NewTool(
		"update_person",
		"修改一份人物档案：改名称、加别名、补充或更正关系与其他属性，或者只补充依据。没有给出的部分保持不变；修改前的档案会保留。"+
			"修改内容必须给出依据。用户创建或修改过的档案不能改写——只能补充依据（只给 id、privacy_level 与 evidence）。",
		`{"type":"object","required":["id","privacy_level"],"properties":{
  "id":{"type":"string","minLength":1,"maxLength":64,"description":"人物的标识（p:…）。"},
  "name":{"type":"string","minLength":1,"maxLength":120,"description":"新的名称；原来的名称自动留作别名。不改时不要给。"},
  "add_aliases":{"type":"array","maxItems":`+strconv.Itoa(policy.MaxPersonAliasesPerCall)+`,"items":{"type":"string","minLength":1,"maxLength":120},"description":"要加上的称呼。"},
  "relationship":{"type":"string","minLength":1,"maxLength":120,"description":"与用户的关系。不改时不要给。"},
  `+personAttributeProperties+`,
  `+privacyLevelProperty+`,
  `+evidenceProperty("内容块 b:…、感知数据 o:…、活动记录 a:…")+`
}}`,
		toolloop.AccessWrite,
		func(ctx context.Context, arguments toolloop.Arguments, tool toolloop.ToolContext) (toolloop.Output, error) {
			changed := personAttributeArguments(arguments)
			if relationship, ok := arguments.String("relationship"); ok {
				changed[store.PersonAttributeRelationship] = relationship
			}
			draft := PersonRevisionDraft{
				ID: writePersonID(stringArgument(arguments, "id")), Name: optionalStringArgument(arguments, "name"),
				AddAliases: stringsArgument(arguments, "add_aliases"), Attributes: changed,
				PrivacyLevel: levelArgument(arguments, "privacy_level"), Evidence: stringsArgument(arguments, "evidence"),
			}
			outcome, err := writer.UpdatePerson(ctx, draft, storePrincipal(tool.Principal))
			if err != nil {
				return toolloop.Output{}, err
			}
			return outcome.ToolOutput(), nil
		},
	)
}

// newLinkPersonMemoryTool 对应 link_person_memory（PersonTools.swift:189-207）。
func newLinkPersonMemoryTool(environment ToolEnvironment) (toolloop.Tool, error) {
	writer := environment.Writer
	policy := environment.Policy
	return toolloop.NewTool(
		"link_person_memory",
		"把记忆关联到一个人。一条记忆涉及几个人就关联几个人（分别调用）；任何分区的记忆都可以关联。"+
			"只在你确定这条记忆说的就是这个人时关联——同名不够，要结合上下文；判断不了就不关联。"+
			"用户亲手解除过的关联不能再建立。",
		`{"type":"object","required":["person_id","memory_ids"],"properties":{
  "person_id":{"type":"string","minLength":1,"maxLength":64,"description":"人物的标识（p:…）。"},
  "memory_ids":{"type":"array","minItems":1,"maxItems":`+strconv.Itoa(policy.MaxPersonLinksPerCall)+`,"items":{"type":"string","minLength":1,"maxLength":64},"description":"要关联的记忆（m-…）。"}
}}`,
		toolloop.AccessWrite,
		func(ctx context.Context, arguments toolloop.Arguments, tool toolloop.ToolContext) (toolloop.Output, error) {
			outcome, err := writer.LinkPerson(
				ctx, stringArgument(arguments, "person_id"), stringsArgument(arguments, "memory_ids"), storePrincipal(tool.Principal),
			)
			if err != nil {
				return toolloop.Output{}, err
			}
			return outcome.ToolOutput(), nil
		},
	)
}

// newUnlinkPersonMemoryTool 对应 unlink_person_memory（PersonTools.swift:208-222）。
func newUnlinkPersonMemoryTool(environment ToolEnvironment) (toolloop.Tool, error) {
	writer := environment.Writer
	return toolloop.NewTool(
		"unlink_person_memory",
		"解除一条记忆与一个人的关联（关联错了人时用）。记忆本身不变。用户亲手建立的关联不能解除。",
		`{"type":"object","required":["person_id","memory_id"],"properties":{
  "person_id":{"type":"string","minLength":1,"maxLength":64,"description":"人物的标识（p:…）。"},
  "memory_id":{"type":"string","minLength":1,"maxLength":64,"description":"记忆的标识（m-…）。"}
}}`,
		toolloop.AccessWrite,
		func(ctx context.Context, arguments toolloop.Arguments, tool toolloop.ToolContext) (toolloop.Output, error) {
			outcome, err := writer.UnlinkPerson(
				ctx, stringArgument(arguments, "person_id"), writeMemoryID(stringArgument(arguments, "memory_id")), storePrincipal(tool.Principal),
			)
			if err != nil {
				return toolloop.Output{}, err
			}
			return outcome.ToolOutput(), nil
		},
	)
}

// newMergePersonTool 对应 merge_person（PersonTools.swift:223-243）。
func newMergePersonTool(environment ToolEnvironment) (toolloop.Tool, error) {
	writer := environment.Writer
	policy := environment.Policy
	return toolloop.NewTool(
		"merge_person",
		"你认为两份档案是同一个人时，提出合并建议。**这个工具不合并**：建议交给用户确认，确认之前两份档案保持独立。"+
			"只在有具体依据时提出（同一个邮箱或账号、同一场对话里两种称呼指同一个人）；只是名字相同或相近不算依据。"+
			"用户否决过的一对不要再提。",
		`{"type":"object","required":["keep","merge","reason"],"properties":{
  "keep":{"type":"string","minLength":1,"maxLength":64,"description":"建议保留的那份档案（p:…）。"},
  "merge":{"type":"string","minLength":1,"maxLength":64,"description":"建议并入 keep 的那份档案（p:…）。"},
  "reason":{"type":"string","minLength":1,"maxLength":400,"description":"一句话说明依据，给用户看。最多 `+strconv.Itoa(policy.MaxMergeReasonLength)+` 个字符。"}
}}`,
		toolloop.AccessWrite,
		func(ctx context.Context, arguments toolloop.Arguments, tool toolloop.ToolContext) (toolloop.Output, error) {
			outcome, err := writer.ProposeMerge(
				ctx, stringArgument(arguments, "keep"), stringArgument(arguments, "merge"), stringArgument(arguments, "reason"),
				storePrincipal(tool.Principal),
			)
			if err != nil {
				return toolloop.Output{}, err
			}
			return outcome.ToolOutput(), nil
		},
	)
}
