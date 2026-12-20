package mcpserver

import (
	"encoding/json"

	"github.com/modelcontextprotocol/go-sdk/mcp"
)

// 工具清单：名称、标题、说明、参数 schema、注解与 Swift 逐字一致（外部 Agent 的配置与提示词依赖它们）。
// 对应 AmaiMCPServer.swift:106-181（五个工具）与 AmaiMCPServer+Database.swift:28-45（get_evidence）；
// 只移植主数据库来源（`tools(for: .database)`），Markdown 来源的旧路径不移植。
// testdata/spec/mcp/tools.json 是 Swift 的 `amai-mcp` 实际列出的清单，测试逐值比较。

const (
	serverName  = "amai"
	serverTitle = "Amai Memory"
	// 对应 AmaiMCPServer.makeServer 的 instructions（AmaiMCPServer.swift:86-90）。
	serverInstructions = "Read-only access to the user's Amai memory: long-term memory categories, a searchable history and daily activity timelines.\n" +
		"Timeline entries and most memory entries are inferred by a model from screen activity and may be inaccurate. Each memory entry lists its source dates; use get_timeline on those dates to see the underlying activity.\n" +
		"Only the categories the user enabled are available."
)

// maxSearchLimit 是 limit 参数的上限（MemoryAPI.maxSearchLimit）。
const maxSearchLimit = 50

type toolDefinition struct {
	name, title, description, schema string
}

var toolDefinitions = []toolDefinition{
	{
		name:        "search_memory",
		title:       "Search memory",
		description: "Search the user's enabled Amai memory (long-term categories and, if enabled, daily records). Returns the best-matching entries, most relevant first, with category, section, content, date, source dates and a relevance score.",
		schema:      `{"type":"object","properties":{"query":{"type":"string","description":"Keywords or a short question. Entries matching more of the words rank higher; Chinese and Japanese text is supported."},"limit":{"type":"integer","minimum":1,"maximum":50,"default":10}},"required":["query"]}`,
	},
	{
		name:        "get_timeline",
		title:       "Get daily timeline",
		description: "The user's activity timeline for one day (time ranges, titles, summaries, confidence) and the end-of-day summary if it exists. Requires the daily category to be enabled.",
		schema:      `{"type":"object","properties":{"date":{"type":"string","description":"YYYY-MM-DD in the user's local time zone, or today / yesterday."}},"required":["date"]}`,
	},
	{
		name:        "get_memory",
		title:       "Get long-term memory",
		description: "Read one long-term memory category: entries grouped by section, with source dates, plus the user's own notes. Pass topic to read a single section (for example a project name or Plans); the response lists available topics.",
		// enum 是 MemoryCategory.documents（没有 social）；处理时接受的是主数据库的全部分区（含 social），与 Swift 相同。
		schema: `{"type":"object","properties":{"category":{"type":"string","enum":["general","work","health","finance","goals"]},"topic":{"type":"string","description":"Optional section name within the category."}},"required":["category"]}`,
	},
	{
		name:        "search_observations",
		title:       "Search screen observations",
		description: "Search what was on the user's screen (recognized text with app and window title), by keywords, time range, app or window title. Identical content seen repeatedly is merged into one result with first/last time and a count. Only content this client has been granted is returned; results marked partial contain content that was withheld. Screen text is raw and unverified.",
		schema:      `{"type":"object","properties":{"query":{"type":"string","description":"Keywords. Chinese and Japanese match as contiguous text; English matches whole words."},"from":{"type":"string","description":"Start time, ISO 8601 with time zone."},"to":{"type":"string","description":"End time, ISO 8601 with time zone."},"app":{"type":"string","description":"Part of an app name."},"window_title":{"type":"string","description":"Part of a window title."},"limit":{"type":"integer","minimum":1,"maximum":50,"default":20}}}`,
	},
	{
		name:        "get_observation",
		title:       "Get one screen observation",
		description: "Read one screen observation in full: time, app, window title, the recognized text as content blocks (each with a stable id) and, for window observations, the text read from the app's accessibility tree (ax_blocks, which can include parts not visible on screen). Only blocks this client has been granted are returned.",
		schema:      `{"type":"object","properties":{"id":{"type":"string","description":"The id from search_observations."}},"required":["id"]}`,
	},
	{
		name:        "get_evidence",
		title:       "Get the evidence behind a memory or activity",
		description: "List what a memory entry or a timeline activity was derived from: activities (read them with get_timeline) and screen observations (read them with get_observation). Only evidence this client has been granted is listed.",
		schema:      `{"type":"object","properties":{"kind":{"type":"string","enum":["memory","activity"]},"id":{"type":"string","description":"The id from search_memory, get_memory or get_timeline."}},"required":["kind","id"]}`,
	},
}

// mcpTools 是 tools/list 的结果，顺序与 Swift 相同（SDK 自己的列表按名称排序，所以不经它列出）。
// 注解：readOnlyHint、idempotentHint 为真，openWorldHint 为假；Swift 没有给 destructiveHint，这里也不给。
func mcpTools() []*mcp.Tool {
	closedWorld := false
	tools := make([]*mcp.Tool, 0, len(toolDefinitions))
	for _, d := range toolDefinitions {
		tools = append(tools, &mcp.Tool{
			Name:        d.name,
			Title:       d.title,
			Description: d.description,
			InputSchema: json.RawMessage(d.schema),
			Annotations: &mcp.ToolAnnotations{ReadOnlyHint: true, IdempotentHint: true, OpenWorldHint: &closedWorld},
		})
	}
	return tools
}
