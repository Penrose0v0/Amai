package cloudhttp

import (
	"bufio"
	"bytes"
	"context"
	"errors"
	"io"
	"log/slog"
	"math"
	"net/http"
	"strconv"
	"strings"
	"sync/atomic"
	"time"
	"unicode"

	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
)

// DefaultIdleTimeout 是连接上多久没有任何数据就放弃。对应各客户端的 `timeout`（URLRequest.timeoutInterval = 300）：
// 那是空闲超时，不是一次调用的总时长上限——总时长由调用方的 ctx 管。
const DefaultIdleTimeout = 300 * time.Second

// 非 2xx 响应的正文最多读这么多（只为了取出错误说明）。
const maxErrorBodyBytes = 1 << 20

// ErrStopped 由 onData 返回，表示调用方不再需要后面的事件（停止了迭代）。SSE 原样返回它。
var ErrStopped = errors.New("cloudhttp: iteration stopped")

// ErrIdleTimeout 是空闲超时的底层原因（包在 KindNetwork 的 llm.CallError 里）。
var ErrIdleTimeout = errors.New("cloudhttp: idle timeout")

// Detail 是服务端错误响应里的说明文字（`error.message`，截断过）。它挂在 llm.CallError.Err 上供界面取用
// （MessageOf），不出现在任何 Error() 与日志里：服务端可能在说明里回显请求的内容。
type Detail struct{ Message string }

func (*Detail) Error() string { return "cloudhttp: server detail withheld" }

// LogValue 不输出内容。
func (*Detail) LogValue() slog.Value { return slog.StringValue("[content]") }

// MessageOf 取出错误里带的服务端说明；没有时为空字符串。
func MessageOf(err error) string {
	var detail *Detail
	if errors.As(err, &detail) {
		return detail.Message
	}
	return ""
}

func detail(message string) error {
	if message == "" {
		return nil
	}
	return &Detail{Message: message}
}

// CallError 构造一个带服务端说明的 llm.CallError。
func CallError(kind llm.ErrorKind, status int, message string) *llm.CallError {
	return &llm.CallError{Kind: kind, StatusCode: status, Err: detail(message)}
}

// ErrorMessage 取错误响应正文里的 `error.message`，截断到 200 个字符。对应 HTTPTransport.errorMessage。
func ErrorMessage(body []byte) string {
	object, ok := ParseObject(string(body))
	if !ok {
		return ""
	}
	if inner, ok := Object(object, "error"); ok {
		if message, ok := String(inner, "message"); ok {
			return Prefix(message, 200)
		}
	}
	return ""
}

// StandardError 把一个失败的 HTTP 响应归类。对应 HTTPTransport.standardError：
// 401/403 → unauthorized；429 → rate_limited；408 与 5xx → server（可重试）；其余 → bad_request。
//
// 与 llm.ErrorForStatus 的映射一致（408 与 5xx 同样可重试，对齐 Swift 侧 Q2 修复）；这里另外保留各家接口的错误信息。
func StandardError(status int, body []byte) *llm.CallError {
	message := ErrorMessage(body)
	switch {
	case status == http.StatusUnauthorized || status == http.StatusForbidden:
		return CallError(llm.KindUnauthorized, status, message)
	case status == http.StatusTooManyRequests:
		return &llm.CallError{Kind: llm.KindRateLimited, StatusCode: status}
	case status == http.StatusRequestTimeout || (status >= 500 && status <= 599):
		return &llm.CallError{Kind: llm.KindServer, StatusCode: status}
	default:
		if message == "" {
			message = "HTTP " + strconv.Itoa(status)
		}
		return CallError(llm.KindBadRequest, status, message)
	}
}

// WithRetryAfter 把 Retry-After 头给出的等待时间记到错误上。只有限流与服务端错误带这个信息。
// 对应 CloudError.withRetryAfter。
func WithRetryAfter(err *llm.CallError, header string, now time.Time) *llm.CallError {
	if err.Kind != llm.KindRateLimited && err.Kind != llm.KindServer {
		return err
	}
	if wait, ok := ParseRetryAfter(header, now); ok {
		err.RetryAfter = wait
	}
	return err
}

// ParseRetryAfter 对应 RetryAfter.seconds：非负的秒数（接受小数，有的服务这样给；不接受符号、指数与 inf / nan），
// 或一个 HTTP 日期（已经过去的日期得到 0）。无法解析时返回 false。testdata/spec/llm/retry-after.jsonl 是参照。
func ParseRetryAfter(header string, now time.Time) (time.Duration, bool) {
	value := strings.TrimFunc(header, isSwiftWhitespace)
	if value == "" {
		return 0, false
	}
	if strings.Trim(value, "0123456789.") == "" {
		if strings.Count(value, ".") > 1 {
			return 0, false
		}
		seconds, err := strconv.ParseFloat(value, 64)
		if err != nil || math.IsInf(seconds, 0) || math.IsNaN(seconds) {
			return 0, false
		}
		// 封顶，避免换算成 Duration 时溢出；真正的上限由调用方决定。
		return time.Duration(math.Min(seconds, 365*24*3600) * float64(time.Second)), true
	}
	if at, err := http.ParseTime(value); err == nil {
		return max(0, at.Sub(now)), true
	}
	return 0, false
}

// CharacterSet.whitespaces：空格类（Zs）与制表符，不含换行。
func isSwiftWhitespace(r rune) bool { return r == '\t' || unicode.Is(unicode.Zs, r) }

// Transport 发出流式请求。零值可用。
type Transport struct {
	// nil 时用一个不带总超时、不跟随重定向的共享客户端（NewHTTPClient）。
	Client *http.Client
	// 0 时用 DefaultIdleTimeout。
	IdleTimeout time.Duration
	// nil 时用 time.Now（解析 Retry-After 的日期）。
	Now func() time.Time
}

// NewHTTPClient 给出云端客户端缺省使用的 HTTP 客户端：没有总超时（空闲超时与取消由调用方管），不跟随重定向。
//
// 不跟随重定向：这些接口正常情况下不会重定向；跟随的话，请求头里的 API Key（`x-api-key` 不在标准库
// 跨域时会去掉的那几个头里）与正文里的令牌、对话内容会被原样发到另一个地址。3xx 响应按失败的状态码处理。
// Swift 的 URLSession 缺省跟随重定向，这里有意不照搬。
func NewHTTPClient() *http.Client {
	return &http.Client{CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
}

var sharedClient = NewHTTPClient()

func (t Transport) client() *http.Client {
	if t.Client != nil {
		return t.Client
	}
	return sharedClient
}

func (t Transport) now() time.Time {
	if t.Now != nil {
		return t.Now()
	}
	return time.Now()
}

func (t Transport) idleTimeout() time.Duration {
	if t.IdleTimeout > 0 {
		return t.IdleTimeout
	}
	return DefaultIdleTimeout
}

// 空闲看门狗：隔了 timeout 没有任何进展就取消请求。
type watchdog struct {
	timer   *time.Timer
	timeout time.Duration
	fired   atomic.Bool
}

func newWatchdog(timeout time.Duration, cancel context.CancelFunc) *watchdog {
	w := &watchdog{timeout: timeout}
	w.timer = time.AfterFunc(timeout, func() {
		w.fired.Store(true)
		cancel()
	})
	return w
}

func (w *watchdog) progress() { w.timer.Reset(w.timeout) }

type watchedBody struct {
	body io.Reader
	w    *watchdog
}

func (b watchedBody) Read(p []byte) (int, error) {
	n, err := b.body.Read(p)
	if n > 0 {
		b.w.progress()
	}
	return n, err
}

// failure 把传输层的失败归类。调用方自己取消（或它的截止时间到了）时原样返回 ctx 的错误；
// 其余都是瞬时的网络错误：收到响应之前是 network，收到响应之后是 stream_interrupted。
func failure(parent context.Context, w *watchdog, kind llm.ErrorKind, err error) error {
	if cause := parent.Err(); cause != nil {
		return cause
	}
	if w.fired.Load() {
		return &llm.CallError{Kind: llm.KindNetwork, Err: ErrIdleTimeout}
	}
	return &llm.CallError{Kind: kind, Err: err}
}

// SSE 发出请求并逐条读取 Server-Sent Events，把每个 `data:` 行的内容交给 onData。对应 SSE.events。
//
//   - 非 2xx：读完响应体交给 mapError，并把 Retry-After 头记到错误上。
//   - 这一层不重试：它不知道已经产出的内容有没有被用掉。错误实现 llm.Transient，由调用方在重放安全的地方重试。
//   - 响应体读到结尾时返回 nil。流有没有收到结束标记由各 Provider 的解析器判断：
//     连接被干净地关闭不代表这一轮完整。
//   - onData 返回的错误原样返回，读取随之停止。
//
// 每个 `data:` 行就是一条事件（与 Swift 相同：不按空行分隔，不支持多行 data）；`event:` 等其他字段没有用到。
// 与 Swift 的一处差别：这里只按 LF / CRLF 切行。URLSession 的 `bytes.lines` 还把 U+2028 等当作换行，
// JSON 字符串里未转义的这类字符会把一条事件切成两半而被丢掉；这里不照搬。
func (t Transport) SSE(
	ctx context.Context, request *http.Request,
	mapError func(status int, body []byte) *llm.CallError, onData func(data string) error,
) error {
	watched, cancel := context.WithCancel(ctx)
	defer cancel()
	w := newWatchdog(t.idleTimeout(), cancel)
	defer w.timer.Stop()

	response, err := t.client().Do(request.WithContext(watched))
	if err != nil {
		return failure(ctx, w, llm.KindNetwork, err)
	}
	defer response.Body.Close()
	w.progress()
	body := watchedBody{body: response.Body, w: w}

	if response.StatusCode < 200 || response.StatusCode > 299 {
		data, err := io.ReadAll(io.LimitReader(body, maxErrorBodyBytes))
		if err != nil {
			return failure(ctx, w, llm.KindNetwork, err)
		}
		return WithRetryAfter(mapError(response.StatusCode, data), response.Header.Get("Retry-After"), t.now())
	}

	reader := bufio.NewReaderSize(body, 64*1024)
	for {
		line, err := reader.ReadBytes('\n')
		// 末尾没有换行的半行也按一行处理（与 `bytes.lines` 相同）；它若是被截断的事件，JSON 解析会失败而被忽略。
		if data, ok := dataLine(line); ok {
			if err := onData(data); err != nil {
				return err
			}
		}
		if err == io.EOF {
			return nil
		}
		if err != nil {
			return failure(ctx, w, llm.KindStreamInterrupted, err)
		}
	}
}

func dataLine(line []byte) (string, bool) {
	line = bytes.TrimRight(line, "\r\n")
	if !bytes.HasPrefix(line, []byte("data:")) {
		return "", false
	}
	return strings.TrimFunc(string(line[len("data:"):]), isSwiftWhitespace), true
}

// NewRequest 构造一个带 JSON 正文的 POST 请求。
func NewRequest(ctx context.Context, url string, body []byte, headers map[string]string) (*http.Request, error) {
	request, err := http.NewRequestWithContext(ctx, http.MethodPost, url, bytes.NewReader(body))
	if err != nil {
		return nil, err
	}
	for name, value := range headers {
		request.Header.Set(name, value)
	}
	return request, nil
}

// JoinURL 对应 URL.appendingPathComponent：在 base 的路径后面接一段路径。
func JoinURL(base, path string) string {
	return strings.TrimRight(base, "/") + "/" + strings.TrimLeft(path, "/")
}
