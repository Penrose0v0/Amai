package domain

import "fmt"

// ErrorKind 是存储层错误的类别。与 AmaiStore 的 StoreError 各分支一一对应。
type ErrorKind int

const (
	// KindUnusable：数据库打不开或迁移失败。原文件原样保留，不删除重建：这里是不可重建的主数据。
	KindUnusable ErrorKind = iota + 1
	// KindAccessDenied：主体没有授权记录（或没有给出主体）。
	KindAccessDenied
	// KindInvalidGrant：授权超出允许的范围（把 L3 / L4 授予下游 Agent、未经确认把 L2 授予下游 Agent、给用户本人设授权）。
	KindInvalidGrant
	// KindResidueNotCleared：用户删除之后，被删内容在文件里的残留没能清掉。数据行已经删除，但删除不算完成。
	KindResidueNotCleared
	// KindUserProtected：这条活动或记忆由用户创建、修改或确认过，非用户的写入不能改写它。
	KindUserProtected
	// KindNotFound：要修改的记录不存在。
	KindNotFound
	// KindLinkTargetMissing：来源关联指向的活动、感知数据或内容块不存在。
	KindLinkTargetMissing
	// KindInvalidWrite：写入不合法。说明里只有字段名与标识，没有内容。
	KindInvalidWrite
)

// Error 是存储层返回的带类别的错误。字段只含标识、范围与原因，不含内容，可以写进日志或原样回给模型。
//
// 用 errors.Is(err, domain.ErrAccessDenied) 判断类别；用 errors.As 取出字段。
type Error struct {
	Kind ErrorKind
	// Principal、Scope：KindAccessDenied。
	Principal string
	Scope     string
	// RecordKind、ID：KindNotFound、KindLinkTargetMissing、KindUserProtected（只有 ID）。
	RecordKind string
	ID         string
	// Reason：其余类别的说明。
	Reason string
	// Cause 是底层原因（驱动的错误等）。不进入 Error() 的文字：底层错误的文字可能带 SQL 片段。
	Cause error
}

// 各类别的哨兵值，只用于 errors.Is 的比较。
var (
	ErrUnusable          = &Error{Kind: KindUnusable}
	ErrAccessDenied      = &Error{Kind: KindAccessDenied}
	ErrInvalidGrant      = &Error{Kind: KindInvalidGrant}
	ErrResidueNotCleared = &Error{Kind: KindResidueNotCleared}
	ErrUserProtected     = &Error{Kind: KindUserProtected}
	ErrNotFound          = &Error{Kind: KindNotFound}
	ErrLinkTargetMissing = &Error{Kind: KindLinkTargetMissing}
	ErrInvalidWrite      = &Error{Kind: KindInvalidWrite}
)

func (e *Error) Error() string {
	switch e.Kind {
	case KindUnusable:
		return "store unusable: " + e.Reason
	case KindAccessDenied:
		return fmt.Sprintf("access denied: %s has no grant for %s", e.Principal, e.Scope)
	case KindInvalidGrant:
		return "invalid grant: " + e.Reason
	case KindResidueNotCleared:
		return "erased content could not be cleared from the files"
	case KindUserProtected:
		return fmt.Sprintf("%s is protected: %s", e.ID, e.Reason)
	case KindNotFound:
		return fmt.Sprintf("%s %s not found", e.RecordKind, e.ID)
	case KindLinkTargetMissing:
		return fmt.Sprintf("link target %s %s is missing", e.RecordKind, e.ID)
	case KindInvalidWrite:
		return "invalid write: " + e.Reason
	default:
		return "store error"
	}
}

// Is 让 errors.Is 按类别匹配。
func (e *Error) Is(target error) bool {
	t, ok := target.(*Error)
	return ok && t.Kind == e.Kind
}

// Unwrap 返回底层原因。
func (e *Error) Unwrap() error { return e.Cause }

// Unusable 构造"数据库不可用"。reason 是简短的种类（missing、schema、open 等）。
func Unusable(reason string, cause error) *Error {
	return &Error{Kind: KindUnusable, Reason: reason, Cause: cause}
}

// AccessDenied 构造"没有授权"。
func AccessDenied(principal Principal, scope string) *Error {
	return &Error{Kind: KindAccessDenied, Principal: principal.Identifier(), Scope: scope}
}

// InvalidGrant 构造"授权超出允许的范围"。
func InvalidGrant(reason string) *Error { return &Error{Kind: KindInvalidGrant, Reason: reason} }

// ResidueNotCleared 构造"残留没能清掉"。
func ResidueNotCleared() *Error { return &Error{Kind: KindResidueNotCleared} }

// UserProtected 构造"用户修改保护"。
func UserProtected(id, reason string) *Error {
	return &Error{Kind: KindUserProtected, ID: id, Reason: reason}
}

// NotFound 构造"记录不存在"。
func NotFound(kind, id string) *Error { return &Error{Kind: KindNotFound, RecordKind: kind, ID: id} }

// LinkTargetMissing 构造"来源关联的终点不存在"。
func LinkTargetMissing(kind, id string) *Error {
	return &Error{Kind: KindLinkTargetMissing, RecordKind: kind, ID: id}
}

// InvalidWrite 构造"写入不合法"。
func InvalidWrite(reason string) *Error { return &Error{Kind: KindInvalidWrite, Reason: reason} }
