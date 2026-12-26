package store

import (
	"context"
	"database/sql"
)

// 这个文件是感知数据一侧留给**派生数据**（活动、记忆、来源关联、人物、等级继承）与**图像**的接入点。
// 那两部分由别的任务实现，同在本包里（只有本包能拿到连接），接入方式是在 Open 之后把 Store.derived / Store.blobs
// 换成真正的实现。默认实现什么都不做：没有派生数据时，感知数据一侧的行为完整且自洽。
//
// 所有带 tx 的方法都在调用方的写事务里执行：与感知数据的改动同时提交或同时回滚，
// 不留"证据已调高、派生数据还是旧等级"或"感知数据已删、关联还指向它"的窗口（不变式 12、16、46）。

// privacyChange 是来源里发生了等级变化的东西。对应 AmaiDatabase+DerivedPrivacy.swift 的 PrivacyChange。
type privacyChange struct {
	kind privacyChangeKind
	// blockID：changedBlock。
	blockID int64
	// id：其余几种的感知数据或活动标识。
	id string
}

type privacyChangeKind int

const (
	// changedBlock：一个内容块的等级变了。
	changedBlock privacyChangeKind = iota + 1
	// changedObservationContext：一条感知数据所在上下文的字段（应用、窗口标题）的等级变了：同一上下文的所有感知数据都受影响。
	changedObservationContext
	// changedObservation：一条感知数据的各内容块与上下文字段都变了。
	changedObservation
	// changedActivity：一条活动的等级变了（由派生数据一侧自己使用）。
	changedActivity
)

// sourceLossState 是来源关联失效后的状态（link.state、person_source.state 的取值）。
type sourceLossState string

const (
	// sourceDeleted：用户主动删除。全部关键证据都被删除的派生数据要一并删除。
	sourceDeleted sourceLossState = "source_deleted"
	// sourceExpired：保留期到期。派生数据全部保留，失去的证据的等级并进它们的下限。
	sourceExpired sourceLossState = "source_expired"
)

// derivedHooks 是派生数据逻辑接入感知数据事务的接口。
type derivedHooks interface {
	// propagatePrivacy 把感知数据的等级变化传播给由它们派生的活动与记忆。
	// 对应 AmaiDatabase+DerivedPrivacy.swift 的 propagatePrivacy(from:in:)。
	// 调用位置：SetBlockPrivacy / SetContextPrivacy / SetObservationPrivacy / ApplyCloudCheck / ReusePrivacyClassifications
	// 的事务末尾（propagating 为 false 时不调用）。
	propagatePrivacy(tx *sql.Tx, changes []privacyChange) error

	// beginSourceLoss 开始一次"来源失效"的记账。对应 AmaiDatabase+DerivedLifecycle.swift 的 SourceLoss。
	// 每次删除（用户删除、到期清理、墓碑重放）调用一次，返回的对象在同一个事务里使用。
	beginSourceLoss(tx *sql.Tx, state sourceLossState) sourceLoss
}

// sourceLoss 记下一次删除里哪些派生数据失去了来源。
type sourceLoss interface {
	// invalidateLinks 把指向即将删除的终点的来源关联改状态。**必须在删除终点之前调用**：失去的证据的等级那时才算得出来。
	// toKind 是 observation 或 block；where 是加在 link.to_id 上的条件（例如 "to_id IN (SELECT id FROM observation WHERE …)"）。
	invalidateLinks(toKind, where string, args ...any) error

	// finishUserErase 在感知数据删完之后调用（用户删除与墓碑重放）：删除时间范围完全落在 [start, end] 里的活动、
	// （device 不为空时只删证据全部来自这次删除的）、清理失去全部关键证据的派生数据（迭代到不动点）。preview 非 nil 时把将被删除与保留的条目记进去。
	// 对应 eraseCaptures 的后半段与 removeUnsupportedDerivedData。
	finishUserErase(device string, start, end float64, preview *ErasePreview) (DerivedErasure, error)

	// finishExpiry 在到期清理之后调用：派生数据全部保留。对应 derivedErasure(afterExpiry:)。
	finishExpiry() (DerivedErasure, error)
}

// blobHooks 是图像部分的接入接口。图像的行随感知数据在事务里删除（基线 schema 的四个触发器），文件在提交之后删。
type blobHooks interface {
	// removeTrashedFiles 删除待删清单（blob_trash）里的图像文件，返回没能删掉的个数。
	// 对应 AmaiDatabase+ImageLifecycle.swift 的 removeTrashedImageFiles。用户删除时没删掉的文件算作残留。
	removeTrashedFiles(ctx context.Context) (residue int, err error)
	// removeUnreferencedUploads 删除已上传、还没有被任何批次引用的图像，返回没能删掉的个数。只在用户删除之后调用：
	// 这些文件不带时间，可能正是被删除的那段时间的画面（Swift 里没有这一步：那里图像不会先于感知数据到达）。
	removeUnreferencedUploads(ctx context.Context) (residue int, err error)
}

// noDerivedData 是没有接入派生数据时的实现。
type noDerivedData struct{}

func (noDerivedData) propagatePrivacy(*sql.Tx, []privacyChange) error { return nil }

func (noDerivedData) beginSourceLoss(*sql.Tx, sourceLossState) sourceLoss { return noSourceLoss{} }

type noSourceLoss struct{}

func (noSourceLoss) invalidateLinks(string, string, ...any) error { return nil }

func (noSourceLoss) finishUserErase(string, float64, float64, *ErasePreview) (DerivedErasure, error) {
	return DerivedErasure{}, nil
}

func (noSourceLoss) finishExpiry() (DerivedErasure, error) { return DerivedErasure{}, nil }

type noBlobs struct{}

func (noBlobs) removeTrashedFiles(context.Context) (int, error) { return 0, nil }

func (noBlobs) removeUnreferencedUploads(context.Context) (int, error) { return 0, nil }
