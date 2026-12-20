package memorygen

import (
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/store"
	"github.com/Penrose0v0/Amai/src/hub/internal/toolloop"
)

// ToolEnvironment 是一次运行里各组工具共用的东西：同一个数据库、同一份读取记录、同一个 Writer。
// 对应 GenerationToolEnvironment（GenerationTools.swift:7-33）。
type ToolEnvironment struct {
	Store *store.Store
	// 这次运行读到过什么等级的内容（只用于运行记录的统计）。
	Ledger *RunReadLedger
	// 这次运行确认过位置的内容块（引用证据与定级时用）。
	Evidence *RunEvidenceIndex
	Writer   *Writer
	// 工具里的"本地时间"与"一天"按它算。
	Location *time.Location
	Language Language
	Policy   Policy
	// 读到的未分类感知数据交给谁分类；nil 表示这次运行不自动分类，由模型用 classify_content 定级。
	ReadClassifier *RunReadClassifier
}

// toolBuilders 是工具目录，按模型看到的顺序（GenerationTools.standardGroups，GenerationTools.swift:42-49；
// 各组内部的顺序见各自的 make）。顺序是契约的一部分：模型看到的顺序与 toolsDigest 都依赖它。
var toolBuilders = []func(ToolEnvironment) (toolloop.Tool, error){
	// OverviewTools
	newGetPerceptionOverviewTool,
	// ObservationTools
	newSearchObservationsTool,
	newGetObservationTool,
	// ActivityTools
	newSearchActivitiesTool,
	newGetActivityTool,
	newUpsertActivityTool,
	// MemoryTools
	newSearchMemoriesTool,
	newGetMemoryTool,
	newGetMemoryEvidenceTool,
	newCreateMemoryTool,
	newUpdateMemoryTool,
	newMergeMemoriesTool,
	newRetireMemoryTool,
	// PersonTools
	newSearchPersonTool,
	newGetPersonTool,
	newCreatePersonTool,
	newUpdatePersonTool,
	newLinkPersonMemoryTool,
	newUnlinkPersonMemoryTool,
	newMergePersonTool,
	// ClassificationTools
	newClassifyContentTool,
}

// IdentificationToolNames 是"识别人物"运行可以用的工具：读记忆与证据、读写人物。没有写活动与写记忆的工具。
// 对应 PersonTools.identificationToolNames（PersonTools.swift:13-16）。
var IdentificationToolNames = map[string]bool{
	"search_memories": true, "get_memory": true, "get_memory_evidence": true,
	"search_observations": true, "get_observation": true,
	"search_person": true, "get_person": true, "create_person": true, "update_person": true,
	"link_person_memory": true, "unlink_person_memory": true, "merge_person": true,
}

// NewCatalog 建一次运行的工具目录。only 非 nil 时只保留这些名字的工具（"识别人物"运行）。
// 对应 GenerationTools.catalog（GenerationTools.swift:60-67）。返回的错误是 agent.DefinitionError（编程错误）。
func NewCatalog(environment ToolEnvironment, only map[string]bool) (toolloop.Catalog, error) {
	tools := make([]toolloop.Tool, 0, len(toolBuilders))
	for _, build := range toolBuilders {
		tool, err := build(environment)
		if err != nil {
			return toolloop.Catalog{}, err
		}
		if only != nil && !only[tool.Name()] {
			continue
		}
		tools = append(tools, tool)
	}
	return toolloop.NewCatalog(tools...)
}
