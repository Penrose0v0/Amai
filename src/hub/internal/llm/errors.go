package llm

import (
	"context"
	"errors"
	"io"
	"net"
	"net/http"
	"strconv"
	"strings"
	"time"
)

// "瞬时失败"的分类（docs/host-client-architecture.md §12.2 的 Q2）。
//
// Swift 的现状：错误类型定义在各 Provider 的模块里，执行器的默认判定只认 URLError，而云端客户端抛的是
// CloudError，所以流式调用上 429、5xx、网络抖动都不重试。Go 侧从一开始就把分类放在契约里：
// 模型实现返回的错误实现 Transient，执行器的默认判定（ClassifyRetry）只看这个接口，不认具体类型。

// Transient 由模型调用的错误实现，说明这次失败是否值得把同一份请求再发一次。
type Transient interface {
	error
	// Transient 报告是否可重试，以及服务端建议的等待时间（Retry-After；没有建议时为 0）。
	Transient() (retryable bool, retryAfter time.Duration)
}

// Retry 是 ClassifyRetry 的结论。
type Retry struct {
	Retryable bool
	// 服务端建议的等待时间；没有建议时为 0。调用方应当遵守它，并自己设上限。
	After time.Duration
}

// ClassifyRetry 判断模型调用返回的错误是否是瞬时失败。
//
// 可重试的：实现了 Transient 并自称可重试的错误（网络错误、429、5xx、流在结束之前中断）；
// 标准库的网络层错误（net.Error，含超时）与连接被对端提前关闭（io.ErrUnexpectedEOF）。
// context.Canceled 永远不可重试：那是调用方自己取消的。其余一律不可重试。
func ClassifyRetry(err error) Retry {
	if err == nil || errors.Is(err, context.Canceled) {
		return Retry{}
	}
	var transient Transient
	if errors.As(err, &transient) {
		retryable, after := transient.Transient()
		if !retryable {
			return Retry{}
		}
		return Retry{Retryable: true, After: max(0, after)}
	}
	if errors.Is(err, io.ErrUnexpectedEOF) {
		return Retry{Retryable: true}
	}
	var network net.Error
	if errors.As(err, &network) {
		return Retry{Retryable: true}
	}
	return Retry{}
}

// IncompleteStream 表示流在 Finished 之前就关闭了，而且没有给出错误。按瞬时失败处理。
// 对应 NativeLoopExecutor.IncompleteStream。
type IncompleteStream struct{}

func (IncompleteStream) Error() string { return "llm: stream ended before it finished" }

// Transient 实现 Transient。
func (IncompleteStream) Transient() (bool, time.Duration) { return true, 0 }

// ErrorKind 是模型调用失败的类别。只是类别，不含任何内容。
type ErrorKind string

const (
	// 可重试的类别。
	KindNetwork           ErrorKind = "network"
	KindRateLimited       ErrorKind = "rate_limited"       // HTTP 429
	KindServer            ErrorKind = "server"             // HTTP 5xx
	KindStreamInterrupted ErrorKind = "stream_interrupted" // 连接在流结束之前断开

	// 不可重试的类别。
	KindUnauthorized    ErrorKind = "unauthorized"
	KindBadRequest      ErrorKind = "bad_request"
	KindRefusal         ErrorKind = "refusal"   // 安全策略拒绝
	KindTruncated       ErrorKind = "truncated" // 输出达到上限被截断
	KindInvalidResponse ErrorKind = "invalid_response"
	KindUsageLimit      ErrorKind = "usage_limit" // 订阅额度用尽
	KindMissingAPIKey   ErrorKind = "missing_api_key"
	KindMissingModel    ErrorKind = "missing_model"
	KindPlanNotEligible ErrorKind = "plan_not_eligible" // 订阅套餐不符合使用条件
	KindSignInRequired  ErrorKind = "sign_in_required"  // 需要（重新）登录
	KindOther           ErrorKind = "other"
)

// CallError 是模型实现返回的错误的通用形状（Swift 的 CloudError 的对应物）。
// Error() 只给出类别与状态码：底层原因可能带有请求或响应的内容，不进入日志与运行记录。
type CallError struct {
	Kind ErrorKind
	// HTTP 状态码；不是 HTTP 错误时为 0。
	StatusCode int
	// 服务端建议的等待时间（Retry-After）；没有时为 0。
	RetryAfter time.Duration
	// 底层原因。只用于 errors.Is / errors.As，不出现在 Error() 里。
	Err error
}

func (e *CallError) Error() string {
	if e.StatusCode != 0 {
		return "llm: " + string(e.Kind) + " (status " + strconv.Itoa(e.StatusCode) + ")"
	}
	return "llm: " + string(e.Kind)
}

func (e *CallError) Unwrap() error { return e.Err }

// Transient 实现 Transient：网络错误、429、5xx、流中断可重试。
func (e *CallError) Transient() (bool, time.Duration) {
	switch e.Kind {
	case KindNetwork, KindRateLimited, KindServer, KindStreamInterrupted:
		return true, e.RetryAfter
	default:
		return false, 0
	}
}

// ErrorForStatus 把一个失败的 HTTP 响应归类。retryAfter 是 Retry-After 头的原文（可以为空）。
func ErrorForStatus(status int, retryAfter string, now time.Time) *CallError {
	e := &CallError{StatusCode: status, Kind: KindOther}
	switch {
	case status == http.StatusTooManyRequests:
		e.Kind = KindRateLimited
	// 408（请求超时）与 5xx 同样是服务端一侧的暂时失败，可重试。与 Swift 侧 Q2 修复后的映射一致
	//（Sources/AmaiCloud/CloudTextClient.swift：408 映射为 .server(408)）。
	case status == http.StatusRequestTimeout, status >= 500 && status <= 599:
		e.Kind = KindServer
	case status == http.StatusUnauthorized || status == http.StatusForbidden:
		e.Kind = KindUnauthorized
	case status >= 400 && status <= 499:
		e.Kind = KindBadRequest
	}
	if wait, ok := ParseRetryAfter(retryAfter, now); ok {
		e.RetryAfter = wait
	}
	return e
}

// ParseRetryAfter 解析 Retry-After 头：非负的秒数，或一个 HTTP 日期（RFC 9110 §10.2.3）。
// 已经过去的日期得到 0。无法解析时返回 false。
func ParseRetryAfter(value string, now time.Time) (time.Duration, bool) {
	value = strings.TrimSpace(value)
	if value == "" {
		return 0, false
	}
	if seconds, err := strconv.ParseInt(value, 10, 64); err == nil {
		if seconds < 0 {
			return 0, false
		}
		// 封顶，避免乘法溢出；真正的上限由调用方决定。
		return time.Duration(min(seconds, 365*24*3600)) * time.Second, true
	}
	if at, err := http.ParseTime(value); err == nil {
		return max(0, at.Sub(now)), true
	}
	return 0, false
}
