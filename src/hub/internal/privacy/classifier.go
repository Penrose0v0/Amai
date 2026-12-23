// Package privacy 是 L0–L3 隐私分类：分类标准（p6）与提示词、分类器契约与基于 llm.Model 的实现、
// 按记忆模型配置选择分类器的工厂，以及按需分类的服务（Hub 里唯一的一个实例）。
//
// 对应 Swift 的 Sources/AmaiPrivacy 与 Sources/AmaiCore/PrivacyTopicExamples.swift。
//
// 分类器只做一件事：给一批窗口里的内容块与元数据字段各给一个 L0–L3 等级。它是普通的结构化输出调用——
// 没有 Agent 循环、没有工具、不要求思考过程。L4 的内容在这之前就已经被挡掉（不进入批次）。
//
// 分类失败时不做任何写入、不做任何放行：条目保持未分类，而未分类的内容对下游不可见（由存储层强制）。
// 模型给出的等级只能是首次分类或升级，用户设定的等级不被覆盖，L4 不动——这些同样由存储层的写入规则保证。
//
// 日志（log/slog）只有数量、结果与错误种类，不含任何内容。
package privacy

import (
	"context"
	"errors"
	"fmt"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// Window 是交给分类器的一个窗口：上下文元数据、需要分类的字段，以及按出现顺序排列的内容块。由存储层读出。
type Window = store.PrivacyClassificationWindow

// Block 是窗口里的一个内容块。
type Block = store.PrivacyClassificationBlock

// Batch 是一次分类的输入：一个或几个窗口。对应 PrivacyClassificationBatch。
type Batch struct {
	Windows []Window
}

// PendingCount 是需要分类的条目总数。
func (b Batch) PendingCount() int {
	total := 0
	for _, window := range b.Windows {
		total += window.PendingCount()
	}
	return total
}

// Targets 是这一批里需要分类的全部目标。分类结果里不在这个集合中的一律丢弃。
func (b Batch) Targets() map[Target]bool {
	set := map[Target]bool{}
	for _, window := range b.Windows {
		if window.NeedsApp {
			set[AppTarget(window.ContextID)] = true
		}
		if window.NeedsTitle {
			set[TitleTarget(window.ContextID)] = true
		}
		for _, id := range window.PendingBlockIDs() {
			set[BlockTarget(id)] = true
		}
	}
	return set
}

// TargetKind 是分类对象的种类。
type TargetKind int

const (
	// TargetBlock：一个内容块（ID 是块的标识）。
	TargetBlock TargetKind = iota
	// TargetApp：一个上下文的应用字段，"用了这个应用"（ID 是上下文的标识）。
	TargetApp
	// TargetTitle：一个上下文的窗口标题（ID 是上下文的标识）。
	TargetTitle
)

// Target 是分类的对象：一个内容块，或一个上下文的应用 / 标题字段。可比较，可作 map 的键。对应 PrivacyTarget。
type Target struct {
	Kind TargetKind
	ID   int64
}

func BlockTarget(id int64) Target        { return Target{Kind: TargetBlock, ID: id} }
func AppTarget(contextID int64) Target   { return Target{Kind: TargetApp, ID: contextID} }
func TitleTarget(contextID int64) Target { return Target{Kind: TargetTitle, ID: contextID} }

// Reason 是可选的理由代码。只是一组固定的词，不含内容；不写进数据库，只用于评测与调试统计。对应 PrivacyReason。
type Reason string

const (
	ReasonPublic         Reason = "public"
	ReasonInterface      Reason = "ui"
	ReasonWork           Reason = "work"
	ReasonPersonal       Reason = "personal"
	ReasonHealth         Reason = "health"
	ReasonFinance        Reason = "finance"
	ReasonIdentity       Reason = "identity"
	ReasonPrivateMessage Reason = "private_message"
	ReasonIntimate       Reason = "intimate"
	ReasonLegal          Reason = "legal"
	ReasonLocation       Reason = "location"
	ReasonFamily         Reason = "family"
	ReasonOther          Reason = "other"
)

// Reasons 是全部理由代码，顺序固定（它出现在编号格式的提示词里）。
var Reasons = []Reason{
	ReasonPublic, ReasonInterface, ReasonWork, ReasonPersonal, ReasonHealth, ReasonFinance, ReasonIdentity,
	ReasonPrivateMessage, ReasonIntimate, ReasonLegal, ReasonLocation, ReasonFamily, ReasonOther,
}

func parseReason(raw string) (Reason, bool) {
	for _, reason := range Reasons {
		if string(reason) == raw {
			return reason, true
		}
	}
	return "", false
}

// Result 是一批的分类结果。对应 PrivacyClassificationResult。
type Result struct {
	// 只含批次之内的目标。
	Levels map[Target]domain.PrivacyLevel
	// Topics：判定出类别的条目。没有出现的保持未判定；模型给了等级、却没有给出合格的类别时整批都没有。
	Topics map[Target]domain.Topics
	// TopicsError 是类别不合格的原因（等级仍然有效）。
	TopicsError error
	Reasons     map[Target]Reason
	// 模型输出里被丢弃的条目数：标识不在批次之内（含只作为上下文给出的行）、等级不合法、格式不对。
	Discarded int
	// 模型报告的用量；没有报告时为 nil。
	Usage *llm.Usage
}

func newResult() Result {
	return Result{Levels: map[Target]domain.PrivacyLevel{}, Topics: map[Target]domain.Topics{}, Reasons: map[Target]Reason{}}
}

// ErrorKind 是分类失败的种类，也是写进重试表与事件记录的值。
type ErrorKind string

const (
	// 模型的输出不是约定的 JSON。这一批按失败处理，之后重试。
	KindUnparseable ErrorKind = "unparseable"
	// 按顺序输出时，等级数组的长度不等于条目数（可能错位）。整批拒绝。
	KindLengthMismatch ErrorKind = "length_mismatch"
	// 输出里有不在允许范围里的值。整批拒绝。
	KindInvalidValue ErrorKind = "invalid_value"
	// 超时。
	KindTimedOut ErrorKind = "timeout"
	// 模型调用本身失败（加载、网络、进程退出等）。
	KindModel ErrorKind = "model_error"
)

// Error 是分类失败。对应 PrivacyClassificationError。可以用 errors.Is 与下面的几个值比较（只比较种类）。
type Error struct {
	Kind ErrorKind
	// 仅 KindModel：底层错误的类型名。只有类型名，不含内容。
	ModelErrorType string
}

func (e *Error) Error() string {
	if e.ModelErrorType != "" {
		return "privacy: " + string(e.Kind) + " (" + e.ModelErrorType + ")"
	}
	return "privacy: " + string(e.Kind)
}

// Is 只比较种类。
func (e *Error) Is(target error) bool {
	other, ok := target.(*Error)
	return ok && other.Kind == e.Kind
}

var (
	ErrUnparseable    = &Error{Kind: KindUnparseable}
	ErrLengthMismatch = &Error{Kind: KindLengthMismatch}
	ErrInvalidValue   = &Error{Kind: KindInvalidValue}
	ErrTimedOut       = &Error{Kind: KindTimedOut}
	ErrModel          = &Error{Kind: KindModel}
)

// errorKindName 是记进事件的失败种类：分类错误的种类，其余是错误的类型名。
func errorKindName(err error) string {
	var classification *Error
	if errors.As(err, &classification) {
		return string(classification.Kind)
	}
	return fmt.Sprintf("%T", err)
}

// Classifier 是 L0–L3 分类器。对应 PrivacyClassifying。实现必须可以并发使用。
type Classifier interface {
	// Identifier 写进分类依据：`auto:llm:<identifier>`。换模型或换提示词时应改变，旧结果据此可以被识别、重新分类。
	Identifier() string
	// Classify 失败时返回错误（整批失败、之后重试）。结果里缺少的目标保持未分类。
	// ctx 取消时应当尽快返回 ctx.Err()。
	Classify(ctx context.Context, batch Batch) (Result, error)
}

// complete 调用一次模型，收齐文本与用量。模型的错误只保留类型名。
func complete(ctx context.Context, model llm.Model, request llm.Request) (string, *llm.Usage, error) {
	var text []byte
	var usage *llm.Usage
	for event, err := range model.Stream(ctx, request) {
		if err != nil {
			if ctxErr := ctx.Err(); ctxErr != nil {
				return "", nil, ctxErr
			}
			var classification *Error
			if errors.As(err, &classification) {
				return "", nil, err
			}
			return "", nil, &Error{Kind: KindModel, ModelErrorType: fmt.Sprintf("%T", err)}
		}
		switch e := event.(type) {
		case llm.TextDelta:
			text = append(text, e.Text...)
		case llm.Finished:
			u := e.Usage
			usage = &u
		}
	}
	if err := ctx.Err(); err != nil {
		return "", nil, err
	}
	return string(text), usage, nil
}
