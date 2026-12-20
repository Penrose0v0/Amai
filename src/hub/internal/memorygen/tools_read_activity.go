package memorygen

import (
	"context"
	"strings"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/store"
	"github.com/Penrose0v0/Amai/src/hub/internal/toolloop"
)

// 活动记录的读取工具：`search_activities`、`get_activity`。对应 ActivityTools.make 的前两个工具
// （ActivityTools.swift:18-98）与显示用的 header / origin（ActivityTools.swift:143-164）。
// 读取与感知数据的工具同样的做法：带着这次运行的访问主体去查，把披露内容的等级记到 RunReadLedger。

const searchActivitiesDescription = "检索活动记录（用户在什么时间做了什么）。可以按时间范围、关键词任意组合；结果从新到旧。" +
	"每条以 [a:标识] 开头，后面是起止时间、状态（\"进行中\"的可以继续延续）、隐私等级，以及它是否由用户创建或修改过。" +
	"摘要较长时只显示开头，全文用 get_activity 读取。结果只包含你有权读取的活动。"

const searchActivitiesParameters = `{"type":"object","properties":{
  "from":{"type":"string","maxLength":40,"description":"开始时间：返回与这个时间范围有重叠的活动。` + timeDescription + `"},
  "to":{"type":"string","maxLength":40,"description":"结束时间。` + timeDescription + `"},
  "keywords":{"type":"string","maxLength":200,"description":"在标题与摘要里找的词，空格分隔。"},
  "match":{"type":"string","enum":["all","any"],"description":"多个词之间取交集（all，默认）还是并集（any）。"},
  "limit":{"type":"integer","minimum":1,"maximum":50,"description":"最多返回多少条，默认 20。"},
  "offset":{"type":"integer","minimum":0,"maximum":10000,"description":"跳过前多少条（翻页）。"}
}}`

const getActivityDescription = "读取一条活动记录的全部内容：起止时间、标题、摘要、分类、状态、涉及的应用、隐私等级。它的证据用 get_memory_evidence 查看。"

const getActivityParameters = `{"type":"object","required":["id"],"properties":{
  "id":{"type":"string","minLength":1,"maxLength":64,"description":"活动的标识（[a:…] 中的部分）。"}
}}`

func newSearchActivitiesTool(environment ToolEnvironment) (toolloop.Tool, error) {
	location := toolLocation(environment)
	return toolloop.NewTool(
		"search_activities", searchActivitiesDescription, searchActivitiesParameters, toolloop.AccessRead,
		func(ctx context.Context, arguments toolloop.Arguments, tool toolloop.ToolContext) (toolloop.Output, error) {
			query := store.NewActivityQuery()
			query.Keywords, _ = arguments.String("keywords")
			query.Match = matchArgument(arguments)
			query.Limit = intArgument(arguments, "limit", 20)
			query.Offset = intArgument(arguments, "offset", 0)
			from, failure := toolTime(arguments, "from", location, false)
			if failure != nil {
				return *failure, nil
			}
			query.From = from
			to, failure := toolTime(arguments, "to", location, true)
			if failure != nil {
				return *failure, nil
			}
			query.To = to
			records, err := environment.Store.SearchActivities(ctx, storePrincipal(tool.Principal), query)
			if isAccessDenied(err) {
				return toolloop.FailureOutput("当前没有读取活动记录的授权。", "access_denied", nil), nil
			}
			if err != nil {
				return toolloop.Output{}, err
			}
			if len(records) == 0 {
				return toolloop.TextOutput("没有符合条件的活动记录。", nil), nil
			}
			entries := make([]string, len(records))
			for i := range records {
				record := &records[i]
				entry := activityHeader(record, location) + "\n  " + record.Title
				if record.Summary != "" {
					entry += "\n  " + excerpt(record.Summary, 160)
				}
				entries[i] = entry
			}
			text, shown := page(entries, query.Offset, query.Limit, tool.ResultCharacterBudget)
			var disclosure store.Disclosure
			for i := range records[:shown] {
				disclosure.Include(records[i].PrivacyLevel)
			}
			recordRead(environment, disclosure)
			return toolloop.TextOutput(text, nil), nil
		},
	)
}

func newGetActivityTool(environment ToolEnvironment) (toolloop.Tool, error) {
	location := toolLocation(environment)
	return toolloop.NewTool(
		"get_activity", getActivityDescription, getActivityParameters, toolloop.AccessRead,
		func(ctx context.Context, arguments toolloop.Arguments, tool toolloop.ToolContext) (toolloop.Output, error) {
			raw, present := arguments.String("id")
			id, ok := toolActivityID(raw, present)
			if !ok {
				return toolloop.FailureOutput("没有这条活动，或者你无权读取它。", "not_found", nil), nil
			}
			record, err := environment.Store.Activity(ctx, storePrincipal(tool.Principal), id)
			if isAccessDenied(err) {
				return toolloop.FailureOutput("当前没有读取活动记录的授权。", "access_denied", nil), nil
			}
			if err != nil {
				return toolloop.Output{}, err
			}
			if record == nil {
				// 不存在与无权读取对模型不可区分。
				return toolloop.FailureOutput("没有这条活动，或者你无权读取它。", "not_found", nil), nil
			}
			recordRead(environment, levelDisclosure(record.PrivacyLevel))
			body := activityHeader(record, location)
			body += "\n标题：" + record.Title
			if record.Summary == "" {
				body += "\n摘要：（无）"
			} else {
				body += "\n摘要：" + record.Summary
			}
			if len(record.Apps) > 0 {
				body += "\n应用：" + strings.Join(record.Apps, "、")
			}
			body += "\n来源：" + activityOriginText(record.Origin)
			return toolloop.TextOutput(body, nil), nil
		},
	)
}

// activityHeader 是一条活动的抬头：标识、时间、状态、等级，以及用户是否动过它（ActivityTools.swift:144-156）。
func activityHeader(record *store.ActivityRecord, location *time.Location) string {
	status := "已结束"
	if record.Status == store.ActivityOpen {
		status = "进行中"
	}
	parts := []string{
		"[a:" + record.ID + "] " + FormatToolTime(record.Start, location) + " – " + FormatToolTime(record.End, location),
		status,
		levelText(record.PrivacyLevel),
	}
	if record.Origin == userOrigin {
		parts = append(parts, "用户创建")
	} else if record.UserEditedAt != nil {
		parts = append(parts, "用户修改过")
	}
	return strings.Join(parts, " · ")
}

// activityOriginText 是来源的说明。origin 是 Amai 自己写的固定取值，不含内容（ActivityTools.swift:159-164）。
func activityOriginText(origin string) string {
	if origin == userOrigin {
		return "用户创建"
	}
	if strings.HasPrefix(origin, "agent:") {
		return "记忆整理程序"
	}
	if origin == importOrigin {
		return "从旧数据导入"
	}
	return origin
}
