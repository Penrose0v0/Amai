package memorygen

import (
	"context"
	"strconv"
	"strings"

	"github.com/Penrose0v0/Amai/src/hub/internal/toolloop"
)

// 长期记忆的写入工具：create_memory、update_memory、merge_memories、retire_memory。
// 对应 MemoryTools.writeTools（MemoryTools.swift:278-391）。
//
// 写入工具只把参数变成写入意图交给 Writer；模型在参数里给不出写入者与访问主体，
// 等级只能在 L0–L3 里声明，并且不会低于证据的等级（存储层取高）。

// sectionGuide 是各分区可用的小节，写进工具说明。对应 MemoryTools.sectionGuide（MemoryTools.swift:15-22）。
func sectionGuide(language Language) string {
	parts := make([]string, len(MemoryCategories))
	for i, category := range MemoryCategories {
		if names := SectionNames(category, language); names != nil {
			parts[i] = category + "：" + strings.Join(names, "、")
		} else {
			parts[i] = category + "：项目或研究方向的名称（已有的项目沿用原来的名称）"
		}
	}
	return strings.Join(parts, "；")
}

// factProperties 对应 MemoryTools.factProperties（MemoryTools.swift:24-30）。
const factProperties = `"subject":{"type":"string","enum":["self","third_party","unclear"],"description":"说的是谁（unclear 会被拒绝）。"},
"amount":{"type":"string","maxLength":40,"description":"finance 提到金额时：数值。"},
"currency":{"type":"string","maxLength":8,"description":"币种代码，如 JPY。"},
"date":{"type":"string","maxLength":10,"description":"YYYY-MM-DD。"},
"date_type":{"type":"string","enum":["transaction","as_of"],"description":"交易日或截至日。"}`

// memoryFacts 对应 MemoryTools.facts（MemoryTools.swift:32-37）。
func memoryFacts(arguments toolloop.Arguments) MemoryFacts {
	return MemoryFacts{
		Subject: optionalStringArgument(arguments, "subject"), Amount: optionalStringArgument(arguments, "amount"),
		Currency: optionalStringArgument(arguments, "currency"), Date: optionalStringArgument(arguments, "date"),
		DateType: optionalStringArgument(arguments, "date_type"),
	}
}

// newCreateMemoryTool 对应 create_memory（MemoryTools.swift:283-324）。
func newCreateMemoryTool(environment ToolEnvironment) (toolloop.Tool, error) {
	writer := environment.Writer
	limit := strconv.Itoa(environment.Policy.MaxMemoryTextLength)
	return toolloop.NewTool(
		"create_memory",
		"新建一条长期记忆。写之前先用 search_memories 看是否已有同样或相关的条目：有就更新或合并，没有才新建。"+
			"一条记忆只说一件事，是整理后的陈述，不是屏幕文字的副本；必须有证据。"+
			"各分区的小节——"+sectionGuide(environment.Language)+"。"+
			"social 不记录对他人性格、动机、情绪、关系好坏的判断。finance 提到金额时填 amount、currency、date、date_type。"+
			"记忆涉及已有档案的人时，在 people 里列出他们的标识，新建后立即关联（规则同 link_person_memory）。"+
			"已有相同的记忆时不会新建，证据并入已有的那条。被拒绝时会说明原因与怎么改。",
		`{"type":"object","required":["category","section","text","privacy_level","evidence"],"properties":{
  "category":{"type":"string","enum":[`+memoryCategoryEnum()+`]},
  "section":{"type":"string","minLength":1,"maxLength":200,"description":"小节名（见工具说明）；work 填项目名。"},
  "text":{"type":"string","minLength":1,"maxLength":2000,"description":"记忆的文字，一句话说清一件事。最多 `+limit+` 个字符。"},
  `+privacyLevelProperty+`,
  `+evidenceProperty("内容块 b:…、感知数据 o:…、活动记录 a:…")+`,
  "people":{"type":"array","maxItems":6,"items":{"type":"string","minLength":1,"maxLength":64},"description":"这条记忆涉及的人物（p:…），只列已有档案、你确定是同一个人的。"},
  `+factProperties+`
}}`,
		toolloop.AccessWrite,
		func(ctx context.Context, arguments toolloop.Arguments, tool toolloop.ToolContext) (toolloop.Output, error) {
			principal := storePrincipal(tool.Principal)
			draft := MemoryDraft{
				Category: stringArgument(arguments, "category"), Section: stringArgument(arguments, "section"),
				Text: stringArgument(arguments, "text"), PrivacyLevel: levelArgument(arguments, "privacy_level"),
				Evidence: stringsArgument(arguments, "evidence"), Facts: memoryFacts(arguments),
			}
			outcome, err := writer.CreateMemory(ctx, draft, principal)
			if err != nil {
				return toolloop.Output{}, err
			}
			// 记忆写好之后再关联人物：各是一次独立的、单独审计的写入；关联被拒绝不影响已经写下的记忆。
			people := stringsArgument(arguments, "people")
			if !outcome.IsAccepted() || outcome.Target.ID == "" || len(people) == 0 {
				return outcome.ToolOutput(), nil
			}
			notes := []string{outcome.Message}
			for _, person := range people {
				linked, err := writer.LinkPerson(ctx, person, []string{outcome.Target.ID}, principal)
				if err != nil {
					return toolloop.Output{}, err
				}
				if linked.IsAccepted() {
					notes = append(notes, linked.Message)
				} else {
					notes = append(notes, "没有关联到 "+person+"："+linked.Rejection.Message)
				}
			}
			target := outcome.Target
			return toolloop.TextOutput(strings.Join(notes, "\n"), &target), nil
		},
	)
}

// newUpdateMemoryTool 对应 update_memory（MemoryTools.swift:325-350）。
func newUpdateMemoryTool(environment ToolEnvironment) (toolloop.Tool, error) {
	writer := environment.Writer
	limit := strconv.Itoa(environment.Policy.MaxMemoryTextLength)
	return toolloop.NewTool(
		"update_memory",
		"修改一条已有的长期记忆：改写文字、换小节，或者只补充证据。没有给出的部分保持不变；修改前的版本会保留。"+
			"改写文字时必须给出支持新说法的证据，并在文字里写明变化（例如\"原计划 X，11 月 20 日改为 Y\"）。"+
			"用户创建、修改或确认过的记忆不能改写——只能补充证据（只给 id、privacy_level 与 evidence）。",
		`{"type":"object","required":["id","privacy_level"],"properties":{
  "id":{"type":"string","minLength":1,"maxLength":64,"description":"记忆的标识（m-…）。"},
  "text":{"type":"string","minLength":1,"maxLength":2000,"description":"新的文字。最多 `+limit+` 个字符。不改文字时不要给。"},
  "section":{"type":"string","minLength":1,"maxLength":200,"description":"移到这个小节。不换小节时不要给。"},
  `+privacyLevelProperty+`,
  `+evidenceProperty("内容块 b:…、感知数据 o:…、活动记录 a:…")+`,
  `+factProperties+`
}}`,
		toolloop.AccessWrite,
		func(ctx context.Context, arguments toolloop.Arguments, tool toolloop.ToolContext) (toolloop.Output, error) {
			draft := MemoryRevisionDraft{
				ID: writeMemoryID(stringArgument(arguments, "id")), Text: optionalStringArgument(arguments, "text"),
				Section:      optionalStringArgument(arguments, "section"),
				PrivacyLevel: levelArgument(arguments, "privacy_level"), Evidence: stringsArgument(arguments, "evidence"),
				Facts: memoryFacts(arguments),
			}
			outcome, err := writer.UpdateMemory(ctx, draft, storePrincipal(tool.Principal))
			if err != nil {
				return toolloop.Output{}, err
			}
			return outcome.ToolOutput(), nil
		},
	)
}

// newMergeMemoriesTool 对应 merge_memories（MemoryTools.swift:351-370）。
func newMergeMemoriesTool(environment ToolEnvironment) (toolloop.Tool, error) {
	writer := environment.Writer
	return toolloop.NewTool(
		"merge_memories",
		"合并说同一件事的几条记忆：保留 keep，把 merge 里的并入它（证据合在一起，被并入的不再单独出现）。"+
			"只能合并同一分区、同一小节里的记忆；保留的那条文字不变，需要改写时之后再调用 update_memory。"+
			"用户创建、修改或确认过的记忆不能参与合并。一次运行里撤下与合并掉的记忆数量有上限。",
		`{"type":"object","required":["keep","merge"],"properties":{
  "keep":{"type":"string","minLength":1,"maxLength":64,"description":"保留的那条记忆的标识。"},
  "merge":{"type":"array","minItems":1,"maxItems":10,"items":{"type":"string","minLength":1,"maxLength":64},"description":"并入 keep 的记忆的标识。"}
}}`,
		toolloop.AccessWrite,
		func(ctx context.Context, arguments toolloop.Arguments, tool toolloop.ToolContext) (toolloop.Output, error) {
			raws := stringsArgument(arguments, "merge")
			merging := make([]string, len(raws))
			for i, raw := range raws {
				merging[i] = writeMemoryID(raw)
			}
			outcome, err := writer.MergeMemories(ctx, writeMemoryID(stringArgument(arguments, "keep")), merging, storePrincipal(tool.Principal))
			if err != nil {
				return toolloop.Output{}, err
			}
			return outcome.ToolOutput(), nil
		},
	)
}

// newRetireMemoryTool 对应 retire_memory（MemoryTools.swift:371-389）。
func newRetireMemoryTool(environment ToolEnvironment) (toolloop.Tool, error) {
	writer := environment.Writer
	return toolloop.NewTool(
		"retire_memory",
		"撤下一条已经不成立的长期记忆（内容与历史保留，用户可以恢复）。必须给出说明它不再成立的证据。"+
			"只是有了新进展时应当用 update_memory 更新，而不是撤下。用户创建、修改或确认过的记忆不能撤下。"+
			"一次运行里撤下与合并掉的记忆数量有上限。",
		`{"type":"object","required":["id","evidence"],"properties":{
  "id":{"type":"string","minLength":1,"maxLength":64,"description":"记忆的标识（m-…）。"},
  `+evidenceProperty("内容块 b:…、感知数据 o:…、活动记录 a:…")+`
}}`,
		toolloop.AccessWrite,
		func(ctx context.Context, arguments toolloop.Arguments, tool toolloop.ToolContext) (toolloop.Output, error) {
			outcome, err := writer.RetireMemory(
				ctx, writeMemoryID(stringArgument(arguments, "id")), stringsArgument(arguments, "evidence"), storePrincipal(tool.Principal),
			)
			if err != nil {
				return toolloop.Output{}, err
			}
			return outcome.ToolOutput(), nil
		},
	)
}

// newClassifyContentTool 是给感知数据定级的工具。对应 ClassificationTools（MemoryTools.swift:418-450）。
func newClassifyContentTool(environment ToolEnvironment) (toolloop.Tool, error) {
	writer := environment.Writer
	limit := strconv.Itoa(environment.Policy.MaxClassificationsPerCall)
	return toolloop.NewTool(
		"classify_content",
		"给你读到的感知数据定隐私等级（0–3，见系统说明）。"+
			"ref 是内容块（b:数字），或一条感知数据（o:标识，表示它的应用与窗口标题）。"+
			"只能给你读到过的内容定级：内容块要是这次运行里用 get_observation 读到过的，或者在同一次调用里连同它所在的感知数据一起给出。"+
			"已有的等级不低于你给的、或由用户设定时保持原样。一次最多 "+limit+" 项。",
		`{"type":"object","required":["items"],"properties":{
  "items":{"type":"array","minItems":1,"maxItems":`+limit+`,"items":{"type":"object","required":["ref","level"],"properties":{
    "ref":{"type":"string","minLength":3,"maxLength":70,"description":"b:数字 或 o:标识。"},
    "level":{"type":"integer","minimum":0,"maximum":3,"description":"0–3，含义见工具说明。"}
  }}}
}}`,
		toolloop.AccessWrite,
		func(ctx context.Context, arguments toolloop.Arguments, tool toolloop.ToolContext) (toolloop.Output, error) {
			var items []ClassificationItem
			if value, ok := arguments.Get("items"); ok {
				values, _ := value.ArrayValue()
				for _, entry := range values {
					fields, _ := entry.ObjectValue()
					ref, _ := fields["ref"].StringValue()
					items = append(items, ClassificationItem{Ref: ref, Level: clampLevel(fields["level"].IntValue())})
				}
			}
			outcome, err := writer.Classify(ctx, items, storePrincipal(tool.Principal))
			if err != nil {
				return toolloop.Output{}, err
			}
			return outcome.ToolOutput(), nil
		},
	)
}
