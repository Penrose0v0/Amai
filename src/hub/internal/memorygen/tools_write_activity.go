package memorygen

import (
	"context"
	"strconv"

	"github.com/Penrose0v0/Amai/src/hub/internal/store"
	"github.com/Penrose0v0/Amai/src/hub/internal/toolloop"
)

// 写入类工具只负责把参数变成写入意图，校验与写入都在 Writer。名称、说明与参数 schema 与 Swift 逐字节相同
// （它们进入 toolsDigest）。schema 用原始字符串写：行首的两个空格是 Swift 多行字符串去掉缩进之后剩下的。

// stringsArgument 对应 `arguments.strings(key) ?? []`。
func stringsArgument(arguments toolloop.Arguments, key string) []string {
	values, _ := arguments.Strings(key)
	return values
}

// stringArgument 对应 `arguments.string(key) ?? ""`。
func stringArgument(arguments toolloop.Arguments, key string) string {
	value, _ := arguments.String(key)
	return value
}

// optionalStringArgument 对应 `arguments.string(key)`。
func optionalStringArgument(arguments toolloop.Arguments, key string) *string {
	if value, ok := arguments.String(key); ok {
		return &value
	}
	return nil
}

// levelArgument 对应 `arguments.int("privacy_level") ?? -1`。
func levelArgument(arguments toolloop.Arguments, key string) int {
	return clampLevel(arguments.Int(key))
}

// clampLevel 把 JSON 里的整数变成等级参数：没有给时是 -1；超出 int 能表示的范围时也是 -1（同样会被拒绝）。
func clampLevel(value int64, ok bool) int {
	if !ok || value < -1 || value > 1_000_000 {
		return -1
	}
	return int(value)
}

// newUpsertActivityTool 对应 ActivityTools 的 upsert_activity（ActivityTools.swift:99-132）。
func newUpsertActivityTool(environment ToolEnvironment) (toolloop.Tool, error) {
	writer := environment.Writer
	location := toolLocation(environment)
	return toolloop.NewTool(
		"upsert_activity",
		"新建或更新一条活动记录。写之前先用 search_activities 看这段时间是否已有记录：同一件事在延续，就在 id 里给出它的标识来更新（标识不变）；"+
			"不给 id 表示新建。更新时要给出完整的新内容（时间范围、标题、摘要），不是只给变化的部分。"+
			"新建必须有证据。时间范围要落在本次运行的时间段附近。同时进行的不同的事各写一条，时间照实写，可以重叠；"+
			"与之前的运行或用户写下的活动重叠时，确认不是同一件事，并在 alongside 里列出它们。"+
			"用户修改过的活动只接受时间范围的延长与新的证据。被拒绝时会说明原因与怎么改。",
		`{"type":"object","required":["start","end","title","privacy_level"],"properties":{
  "id":{"type":"string","minLength":1,"maxLength":64,"description":"要更新的活动的标识（[a:…] 中的部分）。新建时不要给。"},
  "start":{"type":"string","maxLength":40,"description":"开始时间。`+timeDescription+`"},
  "end":{"type":"string","maxLength":40,"description":"结束时间。`+timeDescription+`"},
  "title":{"type":"string","minLength":1,"maxLength":400,"description":"一句话说明在做什么，具体到项目、文档、对象。最多 `+strconv.Itoa(environment.Policy.MaxActivityTitleLength)+` 个字符。"},
  "summary":{"type":"string","maxLength":4000,"description":"做了什么、涉及什么、得到什么结果；保留名称、数字、期限。最多 `+strconv.Itoa(environment.Policy.MaxActivitySummaryLength)+` 个字符。不要照抄屏幕文字。"},
  "status":{"type":"string","enum":["open","closed"],"description":"open：到本次运行结束时还在继续，下一次运行可以延续它。closed：已经结束（新建时的默认值）。"},
  "alongside":{"type":"array","maxItems":10,"items":{"type":"string","minLength":3,"maxLength":70},"description":"与这条活动同时进行、但确实是另一件事的已有活动的标识（a:…）。"},
  `+privacyLevelProperty+`,
  `+evidenceProperty("内容块 b:…、感知数据 o:…")+`
}}`,
		toolloop.AccessWrite,
		func(ctx context.Context, arguments toolloop.Arguments, tool toolloop.ToolContext) (toolloop.Output, error) {
			draft := ActivityDraft{
				ID:    optionalStringArgument(arguments, "id"),
				Title: stringArgument(arguments, "title"), Summary: stringArgument(arguments, "summary"),
				PrivacyLevel: levelArgument(arguments, "privacy_level"),
				Evidence:     stringsArgument(arguments, "evidence"),
				Alongside:    stringsArgument(arguments, "alongside"),
			}
			// 认不出的时间留给 Writer 拒绝：每一次被拒绝的写入都要进审计。
			if text, ok := arguments.String("start"); ok {
				if start, ok := ParseToolTime(text, location, false); ok {
					draft.Start = &start
				}
			}
			if text, ok := arguments.String("end"); ok {
				if end, ok := ParseToolTime(text, location, true); ok {
					draft.End = &end
				}
			}
			if status, ok := arguments.String("status"); ok {
				if status == string(store.ActivityOpen) || status == string(store.ActivityClosed) {
					draft.Status = store.ActivityStatus(status)
				}
			}
			outcome, err := writer.UpsertActivity(ctx, draft, storePrincipal(tool.Principal))
			if err != nil {
				return toolloop.Output{}, err
			}
			return outcome.ToolOutput(), nil
		},
	)
}
