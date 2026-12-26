package memorygen

import (
	"context"
	"strconv"

	"github.com/Penrose0v0/Amai/src/hub/internal/overview"
	"github.com/Penrose0v0/Amai/src/hub/internal/toolloop"
)

// `get_perception_overview`：一段时间的非模型概览。对应 OverviewTools（OverviewTools.swift:10-66）。
//
// 让模型先看到"这段时间大致做了什么、在哪些窗口、新出现了哪些内容"，再按线索去读细节，而不是逐条翻感知数据。
// 概览按访问主体过滤（存储层负责）；给出的内容块与它所在的感知数据记入这次运行的证据索引，之后可以直接引用 `b:…`。

// overviewDefaultCharacters 是概览的长度上限（字符），再受单条工具结果的上限约束（OverviewTools.swift:12）。
const overviewDefaultCharacters = 6000

// overviewMaxSpanSeconds：一次最多看 7 天（OverviewTools.swift:43）。
const overviewMaxSpanSeconds = 7 * 86_400

const getPerceptionOverviewDescription = "一段时间的概览：按时间分段，每段给出主要的应用与窗口、活动 / 空闲 / 被隐私设置跳过 / 没有数据的时长，" +
	"以及这一段新出现的文字摘录（每行以 b:数字 开头；标〔输入框〕的是输入框里尚未发送的草稿）和可以用 get_observation 读全文的感知数据（o:标识）。" +
	"一段里有几个窗口时按窗口分组：先是「窗口 应用「标题」 观测 o:…」，下面是这个窗口的摘录。" +
	"「空闲」只表示没有键盘和鼠标输入：可能是离开了，也可能在看视频、阅读、开会，看这一段有没有新出现的内容。「后台」是没有焦点但看得见的窗口。" +
	"有几台设备的数据时按设备分开写，同一时刻几台设备可以各在做各的事。" +
	"b:数字 与 o:标识 就是证据的写法，引用时原样照抄。" +
	"先用它了解这段时间，再按线索读细节。只包含你有权读取的内容。"

var getPerceptionOverviewParameters = `{"type":"object","properties":{
  "from":{"type":"string","maxLength":40,"description":"开始时间。` + timeDescription + `"},
  "to":{"type":"string","maxLength":40,"description":"结束时间。` + timeDescription + `"},
  "max_characters":{"type":"integer","minimum":800,"maximum":20000,"description":"概览的长度上限，默认 ` + strconv.Itoa(overviewDefaultCharacters) + `。"}
},"required":["from","to"]}`

func newGetPerceptionOverviewTool(environment ToolEnvironment) (toolloop.Tool, error) {
	location := toolLocation(environment)
	return toolloop.NewTool(
		"get_perception_overview", getPerceptionOverviewDescription, getPerceptionOverviewParameters, toolloop.AccessRead,
		func(ctx context.Context, arguments toolloop.Arguments, tool toolloop.ToolContext) (toolloop.Output, error) {
			// 这里失败时回的是参数说明里的短提示（timeDescription），不是完整的格式说明：照 Swift（OverviewTools.swift:36-41）。
			fromText, _ := arguments.String("from")
			from, ok := ParseToolTime(fromText, location, false)
			if _, present := arguments.String("from"); !present || !ok {
				return toolloop.FailureOutput("from 不是可识别的时间。"+timeDescription, "invalid_time", nil), nil
			}
			toText, _ := arguments.String("to")
			to, ok := ParseToolTime(toText, location, true)
			if _, present := arguments.String("to"); !present || !ok {
				return toolloop.FailureOutput("to 不是可识别的时间。"+timeDescription, "invalid_time", nil), nil
			}
			if !to.After(from) {
				return toolloop.FailureOutput("to 必须晚于 from。", "invalid_time_range", nil), nil
			}
			if to.Sub(from).Seconds() > overviewMaxSpanSeconds {
				return toolloop.FailureOutput("一次最多看 7 天。把范围缩小后再试。", "invalid_time_range", nil), nil
			}
			limit := min(intArgument(arguments, "max_characters", overviewDefaultCharacters), tool.ResultCharacterBudget-200)
			result, err := environment.Store.PerceptionOverview(
				ctx, storePrincipal(tool.Principal), from, to, overview.Characters(limit),
			)
			if isAccessDenied(err) {
				return toolloop.FailureOutput("当前没有读取感知数据的授权。", "access_denied", nil), nil
			}
			if err != nil {
				return toolloop.Output{}, err
			}
			var shown []int64
			for i := range result.Segments {
				for _, excerpt := range result.Segments[i].AllExcerpts() {
					if environment.Evidence != nil {
						environment.Evidence.NoteBlock(excerpt.BlockID, excerpt.ObservationID)
					}
					shown = append(shown, excerpt.BlockID)
				}
			}
			// 只分类给出的摘录（与它们所在窗口的应用、标题），不分类这段时间的全部内容。
			if environment.ReadClassifier != nil {
				environment.ReadClassifier.NoteRead(nil, shown)
			}
			return toolloop.TextOutput(result.Render(location), nil), nil
		},
	)
}
