package memorygen

import (
	"context"
	"strconv"
	"strings"

	"github.com/Penrose0v0/Amai/src/hub/internal/store"
	"github.com/Penrose0v0/Amai/src/hub/internal/toolloop"
)

// 读取感知数据的工具：`search_observations`、`get_observation`。对应 ObservationTools.make（ObservationTools.swift:45-194）。

const searchObservationsDescription = "检索屏幕感知数据（屏幕上出现过的文字、当时的应用与窗口）。可以按关键词、时间范围、应用、窗口标题任意组合。" +
	"同一份内容连续出现多次时合并成一条，给出首次与末次时间和出现次数（这段时间画面一直是它）；隔了几分钟以上再出现是另一条。" +
	"没有给时间范围时检索全部历史，结果从新到旧。" +
	"每条结果以 [o:标识] 开头，用 get_observation 可以读到全文。结果只包含你有权读取的内容。"

const searchObservationsParameters = `{"type":"object","properties":{
  "keywords":{"type":"string","maxLength":200,"description":"要找的词，空格分隔。中文、日文按原文里连续出现的片段匹配；英文按整词匹配。"},
  "match":{"type":"string","enum":["all","any"],"description":"多个词之间取交集（all，默认）还是并集（any）。"},
  "from":{"type":"string","maxLength":40,"description":"开始时间。` + timeDescription + `"},
  "to":{"type":"string","maxLength":40,"description":"结束时间。` + timeDescription + `"},
  "app":{"type":"string","maxLength":100,"description":"应用名的一部分。"},
  "window_title":{"type":"string","maxLength":200,"description":"窗口标题的一部分。"},
  "limit":{"type":"integer","minimum":1,"maximum":50,"description":"最多返回多少条，默认 20。"},
  "offset":{"type":"integer","minimum":0,"maximum":10000,"description":"跳过前多少条（翻页）。"}
}}`

const getObservationDescription = "读取一条感知数据的全部内容：时间、应用、窗口标题，以及屏幕上的文字（一行一个内容块，每行以 [b:标识] 开头）。" +
	"引用证据时使用这些标识。内容很长时用 offset 分段读取。只返回你有权读取的内容块。" +
	"\"最近输入\"是这次采集时距上次键盘、键鼠输入的时间：比与上一次采集的间隔还长，说明期间新出现的文字不是在这台 Mac 上键入的" +
	"（别人发来、程序或 AI 输出、另一台设备同步）。"

const getObservationParameters = `{"type":"object","required":["id"],"properties":{
  "id":{"type":"string","minLength":1,"maxLength":64,"description":"感知数据的标识（概览、search_observations 结果里 o:… 中的部分）。"},
  "offset":{"type":"integer","minimum":0,"maximum":100000,"description":"从第几个内容块开始，默认 0。"}
}}`

func newSearchObservationsTool(environment ToolEnvironment) (toolloop.Tool, error) {
	location := toolLocation(environment)
	return toolloop.NewTool(
		"search_observations", searchObservationsDescription, searchObservationsParameters, toolloop.AccessRead,
		func(ctx context.Context, arguments toolloop.Arguments, tool toolloop.ToolContext) (toolloop.Output, error) {
			query := store.NewObservationQuery()
			query.Keywords, _ = arguments.String("keywords")
			query.Match = matchArgument(arguments)
			query.AppName, _ = arguments.String("app")
			query.WindowTitle, _ = arguments.String("window_title")
			query.Limit = intArgument(arguments, "limit", 20)
			query.Offset = intArgument(arguments, "offset", 0)
			for _, key := range []string{"from", "to"} {
				text, present := arguments.String(key)
				if !present {
					continue
				}
				date, ok := ParseToolTime(text, location, key == "to")
				if !ok {
					// 这里回的是参数说明里的短提示，不是 timeFormatHint：照 Swift（ObservationTools.swift:82）。
					return toolloop.FailureOutput(key+" 不是可识别的时间。"+timeDescription, "invalid_time", nil), nil
				}
				if key == "from" {
					query.From = &date
				} else {
					query.To = &date
				}
			}
			hits, err := environment.Store.SearchObservations(ctx, storePrincipal(tool.Principal), query)
			if isAccessDenied(err) {
				return toolloop.FailureOutput("当前没有读取感知数据的授权。", "access_denied", nil), nil
			}
			if err != nil {
				return toolloop.Output{}, err
			}
			if len(hits) == 0 {
				return toolloop.TextOutput("没有符合条件的感知数据。", nil), nil
			}
			// 与概览相同的短标识（读取时与完整标识等价）。取不到时写完整标识。
			ids := make([]string, len(hits))
			for i := range hits {
				ids[i] = hits[i].ID
			}
			labels, err := environment.Store.ShortObservationIDs(ctx, ids)
			if err != nil {
				labels = nil
			}
			var disclosure store.Disclosure
			var lines, listed []string
			used, shown := 0, 0
			for i := range hits {
				hit := &hits[i]
				span := FormatToolTime(hit.LastSeen, location)
				if hit.Count > 1 {
					span = FormatToolTime(hit.FirstSeen, location) + " – " + FormatToolTime(hit.LastSeen, location) +
						"（" + strconv.Itoa(hit.Count) + " 次）"
				}
				label, ok := labels[hit.ID]
				if !ok {
					label = hit.ID
				}
				entry := "[o:" + label + "] " + span
				if hit.AppName != nil {
					entry += " · " + *hit.AppName
				}
				if hit.WindowTitle != nil {
					entry += " · " + *hit.WindowTitle
				}
				if hit.IsPartial {
					entry += " · 部分内容无权读取"
				}
				if hit.Excerpt != "" {
					entry += "\n  " + hit.Excerpt
				}
				// 结果太长时在条目的边界上停，并告诉模型怎么继续；不把一条截成两半。
				count := CharacterCount(entry)
				if used+count > tool.ResultCharacterBudget-120 && shown > 0 {
					break
				}
				lines = append(lines, entry)
				used += count + 1
				shown++
				listed = append(listed, hit.ID)
				disclosure.Merge(hit.Disclosure)
			}
			recordRead(environment, disclosure)
			if environment.ReadClassifier != nil {
				environment.ReadClassifier.NoteRead(listed, nil)
			}
			if shown < len(hits) {
				lines = append(lines, "（还有结果没有列出：用 offset="+strconv.Itoa(query.Offset+shown)+" 继续。）")
			} else if len(hits) == query.Limit {
				lines = append(lines, "（可能还有更多：用 offset="+strconv.Itoa(query.Offset+shown)+" 继续。）")
			}
			return toolloop.TextOutput(strings.Join(lines, "\n"), nil), nil
		},
	)
}

func newGetObservationTool(environment ToolEnvironment) (toolloop.Tool, error) {
	location := toolLocation(environment)
	return toolloop.NewTool(
		"get_observation", getObservationDescription, getObservationParameters, toolloop.AccessRead,
		func(ctx context.Context, arguments toolloop.Arguments, tool toolloop.ToolContext) (toolloop.Output, error) {
			id, present := arguments.String("id")
			if !present {
				return toolloop.FailureOutput("缺少 id。", "invalid_arguments", nil), nil
			}
			// 模型常把方括号里的前缀一起抄过来。
			if hasCharacterPrefix(id, "o:") {
				id = id[2:]
			}
			detail, err := environment.Store.Observation(ctx, storePrincipal(tool.Principal), id)
			if isAccessDenied(err) {
				return toolloop.FailureOutput("当前没有读取感知数据的授权。", "access_denied", nil), nil
			}
			if err != nil {
				return toolloop.Output{}, err
			}
			if detail == nil {
				// 不存在与无权读取对模型不可区分：两者给同一句话。
				return toolloop.FailureOutput("没有这条感知数据，或者你无权读取它。", "not_found", nil), nil
			}
			header := "时间：" + FormatToolTime(detail.WallTime, location)
			if detail.AppName != nil {
				header += "\n应用：" + *detail.AppName
			}
			if detail.WindowTitle != nil {
				header += "\n窗口：" + *detail.WindowTitle
			}
			if detail.Scope == "window" {
				if detail.IsFocused {
					header += "（前台窗口）"
				} else {
					header += "（后台窗口）"
				}
			}
			header += "\n触发：" + detail.TriggerKind
			if input, ok := attributionInput(detail.KeyIdleSeconds, detail.IdleSeconds); ok {
				header += "\n最近输入：" + input
			}
			if detail.IsFocused && detail.AXFocus != nil {
				header += "\n焦点：" + attributionFocus(detail.AXFocus, detail.AXBlocks)
			}
			if detail.IsPartial {
				header += "\n注意：这条数据里有你无权读取的内容，下面不是全部。"
			}
			// 文字识别的行在前，辅助功能读到的节点在后，统一编号分页。辅助功能的内容比屏幕上看得到的多（含折叠、滚出视野的部分）。
			// 标记对全部内容块先算一遍（图例是否出现不随分页变化）。
			type marked struct {
				mark  string
				block *store.ObservationBlock
			}
			marks := newAttributionMarks(detail)
			all := make([]marked, 0, len(detail.Blocks)+len(detail.AXBlocks))
			for i := range detail.Blocks {
				all = append(all, marked{marks.ocr(&detail.Blocks[i]), &detail.Blocks[i]})
			}
			for i := range detail.AXBlocks {
				all = append(all, marked{marks.ax(&detail.AXBlocks[i]), &detail.AXBlocks[i]})
			}
			offset := min(intArgument(arguments, "offset", 0), len(all))
			var lines []string
			used := CharacterCount(header)
			for _, item := range all[offset:] {
				line := "[b:" + strconv.FormatInt(item.block.ID, 10) + "] " + item.mark + item.block.Text
				count := CharacterCount(line)
				if used+count > tool.ResultCharacterBudget-120 && len(lines) > 0 {
					break
				}
				lines = append(lines, line)
				used += count + 1
			}
			// 按整条数据对这个主体可见的全部内容计（应用、标题、所有可见的内容块），即使这一页只返回了其中一段：
			// 分页读取不应让水位比一次读完更低。
			recordRead(environment, detail.Disclosure)
			if environment.Evidence != nil {
				environment.Evidence.Note(detail)
			}
			if environment.ReadClassifier != nil {
				environment.ReadClassifier.NoteRead([]string{detail.ID}, nil)
			}
			body := header
			if len(all) == 0 {
				body += "\n（没有可读的文字：" + detail.OCRState + "）"
			} else {
				note := ""
				if len(detail.AXBlocks) > 0 {
					note = "；标 〔AX〕 的是辅助功能读到的界面文字，可能包括屏幕上看不到的部分"
				}
				if marks.used {
					note += "；" + attributionLegend
				}
				body += "\n文字（第 " + strconv.Itoa(offset+1) + "–" + strconv.Itoa(offset+len(lines)) + " 块，共 " +
					strconv.Itoa(len(all)) + " 块" + note + "）：\n" + strings.Join(lines, "\n")
				if offset+len(lines) < len(all) {
					body += "\n（后面还有：用 offset=" + strconv.Itoa(offset+len(lines)) + " 继续。）"
				}
			}
			return toolloop.TextOutput(body, nil), nil
		},
	)
}
