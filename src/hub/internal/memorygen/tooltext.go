package memorygen

import (
	"fmt"
	"strings"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
	"github.com/Penrose0v0/Amai/src/hub/internal/toolloop"
)

// 各工具共用的文字与参数片段。对应 ToolText（GenerationTools.swift:71-149）与 ObservationTools 的时间格式
// （ObservationTools.swift:12-42）。等级含义与例子（levelMeaning、levelExamples）只在系统提示里用，放在 prompts.go。

// levelText 对应 ToolText.level：`L2`，没有等级时是"未分级"。
func levelText(level *domain.PrivacyLevel) string {
	if level == nil {
		return "未分级"
	}
	return fmt.Sprintf("L%d", int(*level))
}

// levelDisclosure 对应 ToolText.disclosure：一条活动或记忆的等级算作一次披露。
func levelDisclosure(level *domain.PrivacyLevel) store.Disclosure {
	var disclosure store.Disclosure
	disclosure.Include(level)
	return disclosure
}

// excerpt 对应 ToolText.excerpt：超过上限（字符）时截断并标出，全文用对应的 get_ 工具读取。
func excerpt(text string, limit int) string {
	if CharacterCount(text) > limit {
		return characterPrefix(text, limit) + "…"
	}
	return text
}

// timeFormatHint 是时间写错时回给模型的完整格式（GenerationTools.swift:90）。
const timeFormatHint = "请写本地时间 YYYY-MM-DD HH:MM:SS（也接受 YYYY-MM-DD）。"

// timeDescription 是参数说明里的最短提示（ObservationTools.swift:42）。
const timeDescription = "本地时间。"

// privacyLevelProperty 是写入工具的 `privacy_level` 参数（GenerationTools.swift:107-109）。
const privacyLevelProperty = `"privacy_level":{"type":"integer","minimum":0,"maximum":3,"description":"隐私等级 0–3（见系统说明）。"}`

// evidenceProperty 是写入工具的 `evidence` 参数（GenerationTools.swift:112-116）。
func evidenceProperty(kinds string) string {
	return `"evidence":{"type":"array","maxItems":40,"items":{"type":"string","minLength":3,"maxLength":70},"description":"证据标识：` + kinds + `（写法见系统说明）。"}`
}

// toolTime 取时间范围的一端。没有给这个参数时返回 (nil, nil)；写错时返回给模型的失败说明。
// 对应 ToolText.time（GenerationTools.swift:120-126）。
func toolTime(arguments toolloop.Arguments, key string, location *time.Location, upperBound bool) (*time.Time, *toolloop.Output) {
	text, ok := arguments.String(key)
	if !ok {
		return nil, nil
	}
	t, ok := ParseToolTime(text, location, upperBound)
	if !ok {
		failure := toolloop.FailureOutput(key+" 不是可识别的时间。"+timeFormatHint, "invalid_time", nil)
		return nil, &failure
	}
	return &t, nil
}

// page 把若干条目排进结果：在条目的边界上停，并告诉模型怎么继续。返回文本与实际列出的条数。
// 对应 ToolText.page（GenerationTools.swift:133-148）。长度按字符（字形簇）计。
func page(entries []string, offset, limit, budget int) (text string, shown int) {
	var lines []string
	used := 0
	for _, entry := range entries {
		count := CharacterCount(entry)
		if used+count > budget-120 && len(lines) > 0 {
			break
		}
		lines = append(lines, entry)
		used += count + 1
	}
	shown = len(lines)
	if shown < len(entries) {
		lines = append(lines, fmt.Sprintf("（还有结果没有列出：用 offset=%d 继续。）", offset+shown))
	} else if len(entries) == limit {
		lines = append(lines, fmt.Sprintf("（可能还有更多：用 offset=%d 继续。）", offset+shown))
	}
	return strings.Join(lines, "\n"), shown
}

// storePrincipal 把宿主给的访问主体换成存储层的类型：类别只由执行器是否外发决定（agent.PrincipalOf）。
func storePrincipal(principal toolloop.Principal) domain.Principal {
	if principal.SendsDataOffDevice() {
		return domain.CloudEngine(principal.Name())
	}
	return domain.OnDevice(principal.Name())
}
