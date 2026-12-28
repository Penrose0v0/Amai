// Package assistant 只有一半在产品里：DatabaseSource，对外 MCP 的各个客户端检索个人记忆的来源（internal/app/recall.go）。
//
// 另一半是 0.5.0 及之前内置助手的对话循环：检索的编排、提示词组装、模型调用、会话状态（types.go 起头的说明）。
// 助手改由 Amai Agent 执行之后（ADR-0030）产品不再用它，只编译进测试构建（构建标签 amai_testcontrol），
// 给 Benchmark 的 QA 作答（internal/testcontrol），分数因此仍能与之前的版本比较。
package assistant

import (
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/retrieval"
)

// DayRange 是一段时间（含两端）。
type DayRange struct {
	From time.Time
	To   time.Time
}

// RecallHitKind 是检索结果的种类。
type RecallHitKind string

const (
	HitMemory   RecallHitKind = "memory"
	HitActivity RecallHitKind = "activity"
)

// RecallHit 是一条检索结果。对应 RecallHit。
type RecallHit struct {
	Kind RecallHitKind
	// ID 是主数据库里的标识。
	ID       string
	Category retrieval.Category
	// File 是记忆目录布局下对应的路径（界面据此打开来源），例如 `work.md`、`daily/2026-11-28.md`。
	File    string
	Section string
	Content string
	// Date 是内容对应的日期（YYYY-MM-DD）：活动为当天，长期记忆为最近的来源日期；没有时为空。
	Date    string
	Sources []string
	Score   float64
	// PrivacyLevel 是隐私等级（L0–L3）；未分类时为 nil。
	PrivacyLevel *domain.PrivacyLevel
	// Evidence 是这条记忆的依据（来源关联）：依据的活动的日期、时间与标题，最多几条。
	Evidence []string
}
