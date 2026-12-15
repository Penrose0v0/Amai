package privacy

import (
	"context"

	"github.com/Penrose0v0/Amai/host/internal/domain"
)

// 派生数据（记忆、活动、笔记）的按需分类所需的存储接口。
//
// 存储层的这一部分（Swift 的 AmaiDatabase+OnDemandPrivacy.swift 里 unclassifiedDerived / applyDerivedClassification）
// 还没有移植到 internal/store，所以这里先定义本包需要的最小接口与数据类型，测试里用替身实现。
// store 合入对应的方法之后，把下面三个类型改成 store 里同名类型的别名即可（接口随之被 *store.Store 满足）。

// DerivedKind 是派生数据的种类，取值即表名。
type DerivedKind string

const (
	DerivedMemory   DerivedKind = "memory"
	DerivedActivity DerivedKind = "activity"
	DerivedNote     DerivedKind = "note"
)

// DerivedTarget 是需要按需分类的一条派生数据。可比较，可作 map 的键。对应 DerivedClassificationTarget。
type DerivedTarget struct {
	Kind DerivedKind
	ID   string
}

// Key 是去重用的键：`memory:<id>`、`activity:<id>`、`note:<id>`。
func (t DerivedTarget) Key() string { return string(t.Kind) + ":" + t.ID }

// DerivedItem 是交给分类器的派生数据：正文与它所在的位置。对应 DerivedClassificationItem。
type DerivedItem struct {
	Target DerivedTarget
	Text   string
	// 分组与上下文：同一组放进同一个"窗口"给模型看。存储层给出的写法是
	// `memory · <分区>[ / <小节>]`、`activity · <日期>`、`note · <范围>`（它们会进提示词，必须与 Swift 逐字节一致）。
	Context string
}

// DerivedStore 是派生数据一侧的存储接口。
type DerivedStore interface {
	// UnclassifiedDerived 返回这些派生数据里还没有分类的（等级为空、不是用户设定的），顺序与 targets 相同。
	// 不经访问主体：只给按需分类流程用。
	UnclassifiedDerived(ctx context.Context, targets []DerivedTarget) ([]DerivedItem, error)
	// ApplyDerivedClassification 写回按需分类的结果，返回写入的条数。记忆与活动按模型声明的等级处理
	// （只升不降、不低于关键证据、用户设定的不动）；笔记只在仍未分类、且不是用户设定时写入，依据是 basis。
	ApplyDerivedClassification(ctx context.Context, levels map[DerivedTarget]domain.PrivacyLevel, basis domain.PrivacyBasis) (int, error)
}

// derivedWindowAppName 是派生数据分类时那个"窗口"的应用名。它进入提示词，与 Swift 逐字节一致
// （PrivacyClassificationService.swift:180）。
const derivedWindowAppName = "Amai memory (notes Amai keeps about the user)"
