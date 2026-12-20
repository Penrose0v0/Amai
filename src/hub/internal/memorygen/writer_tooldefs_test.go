package memorygen

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"os"
	"testing"

	"github.com/Penrose0v0/Amai/src/hub/internal/toolloop"
)

// wtWriteToolBuilders 是 11 个写入工具，按目录里的顺序。
var wtWriteToolBuilders = []func(ToolEnvironment) (toolloop.Tool, error){
	newUpsertActivityTool,
	newCreateMemoryTool, newUpdateMemoryTool, newMergeMemoriesTool, newRetireMemoryTool,
	newCreatePersonTool, newUpdatePersonTool, newLinkPersonMemoryTool, newUnlinkPersonMemoryTool, newMergePersonTool,
	newClassifyContentTool,
}

// 写入工具的名称、说明与参数 schema 进入 toolsDigest，必须与 Swift 逐字节相同。
//
// 这里钉住的摘要是 sha256(名称 + "\n" + 说明 + "\n" + schema)，取自 2026-12-15 与 Swift 源码逐字节核对过的版本：
// 核对的做法是按 Swift 的规则求值源码里的字符串字面量（多行字面量去缩进、行尾 `\` 续行、`\(…)` 插值），
// 与这里的工具定义比较，11 个工具的说明与 schema 全部相同。完整的逐字节比较由 testdata/spec/memorygen 的参照向量负责；
// 这个测试只防止之后无意中改动。设置 WT_DUMP_TOOLS=<路径> 时把定义写成 JSON，供再次核对。
func TestWriteToolDefinitionsArePinned(t *testing.T) {
	want := map[string]string{
		"upsert_activity":      "fcd186bc3cd2ed97d2b7330345bbbb9b4c859ff381688eebd873f4340da63761",
		"create_memory":        "3f1064766bc76582a1500820dade96d15e94497abfd1dc2699c15b662ce95772",
		"update_memory":        "590cc727020c309fac29f1cb0036d4a2d8b68ba5779da21abbab52876e4424a7",
		"merge_memories":       "90ac52ef7ce97b98b929611928596244a6ccd5e66f5c079f294e263da60e7b76",
		"retire_memory":        "1464cc11ec61e09bb355ec82602563ce538b88cfe381b80937347ee714a4d413",
		"create_person":        "fbc98cd69eb118da23ac4b76e13901da92457e47571b19c45d55c710018218f4",
		"update_person":        "582b74d88c6dcd5773d553a17e670c35845e0f37c61b27456dcd0eb736ed0365",
		"link_person_memory":   "97e1ac465078e967c7e212fac0cb8f765fbdec9913354ea5ebb1d9b85ab5b1ac",
		"unlink_person_memory": "3494ca6ad32eb5471396d75482c364833dc90f5454a8ef80c2879b5f1b4865ce",
		"merge_person":         "61f3ab15c004faf26d14f9e480cc1588bdafc3a32d662983539dd63bbc8740b1",
		"classify_content":     "6fa51fe5b1a8858009e2c38f269779f5f3410359ff13a9dba489dacb5b6138c4",
	}
	environment := ToolEnvironment{Language: LanguageZhHans, Policy: DefaultPolicy()}
	dump := map[string]map[string]string{}
	for _, build := range wtWriteToolBuilders {
		tool, err := build(environment)
		if err != nil {
			t.Fatalf("tool definition: %v", err)
		}
		if tool.Access() != toolloop.AccessWrite {
			t.Errorf("%s: access = %v, want write", tool.Name(), tool.Access())
		}
		sum := sha256.Sum256([]byte(tool.Name() + "\n" + tool.Description() + "\n" + tool.ParametersJSON()))
		digest := hex.EncodeToString(sum[:])
		pinned, known := want[tool.Name()]
		if !known {
			t.Errorf("unexpected tool %s", tool.Name())
		} else if digest != pinned {
			t.Errorf("%s: definition digest = %s, want %s", tool.Name(), digest, pinned)
		}
		delete(want, tool.Name())
		dump[tool.Name()] = map[string]string{"description": tool.Description(), "schema": tool.ParametersJSON()}
	}
	for name := range want {
		t.Errorf("missing tool %s", name)
	}
	if path := os.Getenv("WT_DUMP_TOOLS"); path != "" {
		raw, err := json.Marshal(dump)
		if err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, raw, 0o600); err != nil {
			t.Fatal(err)
		}
	}
}

// 小节清单随记忆语言变化；其余部分不变。
func TestSectionGuideFollowsTheMemoryLanguage(t *testing.T) {
	zh := sectionGuide(LanguageZhHans)
	if want := "general：基本信息、教育背景、个人偏好、当前状态、工作概况、健康概况、财务概况、目标概况、重要关系、其他；work：项目或研究方向的名称（已有的项目沿用原来的名称）；goals：长期目标、计划、已完成、决策；social：关系、重要交流、约定；health：基本指标、健康关注、运动与饮食、重要变化、医学诊断；finance：收入、支出、资产、投资、财务决策"; zh != want {
		t.Errorf("sectionGuide(zh) = %q", zh)
	}
	ja := sectionGuide(LanguageJa)
	if want := "goals：長期目標、計画、達成済み、決定；"; !wtContains(ja, want) {
		t.Errorf("sectionGuide(ja) = %q", ja)
	}
	tool, err := newCreateMemoryTool(ToolEnvironment{Language: LanguageEn, Policy: DefaultPolicy()})
	if err != nil {
		t.Fatal(err)
	}
	if want := "各分区的小节——" + sectionGuide(LanguageEn) + "。social 不记录"; !wtContains(tool.Description(), want) {
		t.Errorf("create_memory description does not carry the English section guide")
	}
}
