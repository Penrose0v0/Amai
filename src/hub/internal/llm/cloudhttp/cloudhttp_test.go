package cloudhttp_test

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"log/slog"
	"math"
	"strings"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm/cloudhttp"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm/internal/clienttest"
)

// 对应 TransientFailureTests.swift 的 statusMapping（standardError 的部分），外加 testdata/spec/llm/status.jsonl 的全部状态码。
func TestStandardErrorMatchesSwift(t *testing.T) {
	type statusCase struct {
		In struct {
			Status int    `json:"status"`
			Body   string `json:"body"`
		} `json:"in"`
		Out map[string]struct {
			Category  string `json:"category"`
			Transient bool   `json:"transient"`
		} `json:"out"`
	}
	for _, c := range clienttest.Vectors[statusCase](t, "status.jsonl") {
		err := cloudhttp.StandardError(c.In.Status, []byte(c.In.Body))
		want := c.Out["standard"]
		if got := clienttest.Category(err); got != want.Category {
			t.Errorf("%d %q: category %s, want %s", c.In.Status, c.In.Body, got, want.Category)
		}
		if got := llm.ClassifyRetry(err).Retryable; got != want.Transient {
			t.Errorf("%d %q: retryable %v, want %v", c.In.Status, c.In.Body, got, want.Transient)
		}
	}
	// "HTTP status mapping: 408, 429 and 5xx are transient; 400, 401, 403, 404 are not"
	if err := cloudhttp.StandardError(408, nil); err.Kind != llm.KindServer || err.StatusCode != 408 {
		t.Errorf("408: %v", err)
	}
	if err := cloudhttp.StandardError(429, nil); err.Kind != llm.KindRateLimited {
		t.Errorf("429: %v", err)
	}
	for _, status := range []int{500, 502, 503, 504, 529} {
		if err := cloudhttp.StandardError(status, nil); err.Kind != llm.KindServer || err.StatusCode != status {
			t.Errorf("%d: %v", status, err)
		}
	}
	for _, status := range []int{400, 401, 403, 404, 413, 422} {
		if llm.ClassifyRetry(cloudhttp.StandardError(status, nil)).Retryable {
			t.Errorf("%d is retryable", status)
		}
	}
	// 说明文字取自 error.message；没有时用状态码。
	if got := cloudhttp.MessageOf(cloudhttp.StandardError(401, []byte(`{"error":{"message":"invalid x-api-key"}}`))); got != "invalid x-api-key" {
		t.Errorf("401 message %q", got)
	}
	if got := cloudhttp.MessageOf(cloudhttp.StandardError(404, []byte(`{}`))); got != "HTTP 404" {
		t.Errorf("404 message %q", got)
	}
	long := strings.Repeat("长", 300)
	if got := cloudhttp.MessageOf(cloudhttp.StandardError(400, []byte(`{"error":{"message":"`+long+`"}}`))); got != strings.Repeat("长", 200) {
		t.Errorf("the message was not cut to 200 characters: %d bytes", len(got))
	}
}

// 对应 "network errors, rate limits and server errors are transient" 与
// "auth, bad requests, refusals, truncation, plan limits and local failures are not transient"。
func TestErrorKindsAreClassifiedLikeSwift(t *testing.T) {
	transient := []*llm.CallError{
		{Kind: llm.KindNetwork}, {Kind: llm.KindStreamInterrupted}, {Kind: llm.KindRateLimited},
		{Kind: llm.KindRateLimited, RetryAfter: 3 * time.Second},
		{Kind: llm.KindServer, StatusCode: 408}, {Kind: llm.KindServer, StatusCode: 500}, {Kind: llm.KindServer, StatusCode: 502},
		{Kind: llm.KindServer, StatusCode: 503, RetryAfter: 9 * time.Second}, {Kind: llm.KindServer, StatusCode: 504},
		{Kind: llm.KindServer, StatusCode: 529},
	}
	for _, err := range transient {
		if retry := llm.ClassifyRetry(err); !retry.Retryable || retry.After != err.RetryAfter {
			t.Errorf("%v: %+v", err, retry)
		}
	}
	permanent := []llm.ErrorKind{
		llm.KindMissingAPIKey, llm.KindMissingModel, llm.KindUnauthorized, llm.KindBadRequest, llm.KindRefusal, llm.KindTruncated,
		llm.KindInvalidResponse, llm.KindUsageLimit, llm.KindPlanNotEligible, llm.KindSignInRequired, llm.KindOther,
	}
	for _, kind := range permanent {
		// 不是瞬时失败时，即使带了等待时间也不给出。
		if retry := llm.ClassifyRetry(&llm.CallError{Kind: kind, RetryAfter: time.Second}); retry != (llm.Retry{}) {
			t.Errorf("%s: %+v", kind, retry)
		}
	}
}

// 对应 "the category never carries the error's message"：错误的文字（进入运行记录与日志的部分）不带服务端的说明。
func TestErrorTextNeverCarriesTheServerMessage(t *testing.T) {
	const secret = "CANARY-私人内容"
	var logs bytes.Buffer
	logger := slog.New(slog.NewTextHandler(&logs, &slog.HandlerOptions{Level: slog.LevelDebug}))
	for _, kind := range []llm.ErrorKind{
		llm.KindUnauthorized, llm.KindBadRequest, llm.KindNetwork, llm.KindRefusal, llm.KindUsageLimit,
		llm.KindPlanNotEligible, llm.KindSignInRequired,
	} {
		err := cloudhttp.CallError(kind, 400, secret)
		if cloudhttp.MessageOf(err) != secret {
			t.Errorf("%s: the message is not retrievable", kind)
		}
		text := err.Error() + fmt.Sprintf(" %v %+v %s", err, err, errors.Unwrap(err))
		if strings.Contains(text, "CANARY") {
			t.Errorf("%s: the error text carries the message: %s", kind, text)
		}
		logger.Info("call failed", "error", err, "detail", errors.Unwrap(err))
	}
	if strings.Contains(logs.String(), "CANARY") {
		t.Errorf("the logs carry the message:\n%s", logs.String())
	}
}

// 对应 "Retry-After is recorded on rate limits and server errors only"。
func TestRetryAfterAttachment(t *testing.T) {
	now := time.Date(2026, 12, 15, 10, 0, 0, 0, time.UTC)
	if err := cloudhttp.WithRetryAfter(&llm.CallError{Kind: llm.KindRateLimited}, "7", now); err.RetryAfter != 7*time.Second {
		t.Errorf("rate limited: %v", err.RetryAfter)
	}
	if err := cloudhttp.WithRetryAfter(&llm.CallError{Kind: llm.KindServer, StatusCode: 503}, "7", now); err.RetryAfter != 7*time.Second {
		t.Errorf("503: %v", err.RetryAfter)
	}
	if err := cloudhttp.WithRetryAfter(&llm.CallError{Kind: llm.KindRateLimited, RetryAfter: 2 * time.Second}, "", now); err.RetryAfter != 2*time.Second {
		t.Errorf("no header: %v", err.RetryAfter)
	}
	for _, kind := range []llm.ErrorKind{llm.KindBadRequest, llm.KindUnauthorized} {
		if err := cloudhttp.WithRetryAfter(&llm.CallError{Kind: kind}, "7", now); err.RetryAfter != 0 {
			t.Errorf("%s carries a wait", kind)
		}
	}
}

func TestParseRetryAfterMatchesSwift(t *testing.T) {
	now := time.Unix(1_797_328_800, 0)
	type retryCase struct {
		In  string   `json:"in"`
		Out *float64 `json:"out"`
	}
	for _, c := range clienttest.Vectors[retryCase](t, "retry-after.jsonl") {
		wait, ok := cloudhttp.ParseRetryAfter(c.In, now)
		switch {
		case c.Out == nil && ok:
			t.Errorf("%q: parsed as %v, Swift rejects it", c.In, wait)
		case c.Out != nil && !ok:
			t.Errorf("%q: rejected, Swift gives %v s", c.In, *c.Out)
		case c.Out != nil && math.Abs(wait.Seconds()-*c.Out) > 1e-6:
			t.Errorf("%q: %v, want %v s", c.In, wait, *c.Out)
		}
	}
}

func sse(t *testing.T, transport cloudhttp.Transport, ctx context.Context, url string) ([]string, error) {
	t.Helper()
	request, err := cloudhttp.NewRequest(ctx, url, []byte(`{}`), map[string]string{"content-type": "application/json"})
	if err != nil {
		t.Fatal(err)
	}
	var data []string
	err = transport.SSE(ctx, request, cloudhttp.StandardError, func(line string) error {
		data = append(data, line)
		return nil
	})
	return data, err
}

func TestSSEReadsTheSameEventsHoweverTheBytesAreSplit(t *testing.T) {
	// 行尾有 LF 也有 CRLF；有 event:、注释与无关的行；data: 后面可以没有空格；最后一行没有换行。
	body := "event: a\ndata: {\"n\":1}\n\n: comment\r\ndata:{\"n\":2}\r\n\r\nid: 7\ndata:   spaced \t\n\ndata: 行 内\ndata: [DONE]"
	want := []string{`{"n":1}`, `{"n":2}`, "spaced", "行 内", "[DONE]"}
	for _, byteAtATime := range []bool{false, true} {
		server := clienttest.NewServer(t, clienttest.Response{Body: body, ByteAtATime: byteAtATime})
		got, err := sse(t, cloudhttp.Transport{}, context.Background(), server.URL)
		if err != nil {
			t.Fatalf("byteAtATime=%v: %v", byteAtATime, err)
		}
		if strings.Join(got, "|") != strings.Join(want, "|") {
			t.Errorf("byteAtATime=%v: %q, want %q", byteAtATime, got, want)
		}
	}
}

func TestSSEFailures(t *testing.T) {
	t.Run("a non-2xx response is mapped, with Retry-After", func(t *testing.T) {
		server := clienttest.NewServer(t, clienttest.Response{Status: 503, Body: "{}", Header: map[string]string{"Retry-After": "9"}})
		_, err := sse(t, cloudhttp.Transport{}, context.Background(), server.URL)
		var call *llm.CallError
		if !errors.As(err, &call) || call.Kind != llm.KindServer || call.StatusCode != 503 || call.RetryAfter != 9*time.Second {
			t.Errorf("%v", err)
		}
	})
	t.Run("a connection cut mid-body is a stream interruption; what arrived first is delivered", func(t *testing.T) {
		server := clienttest.NewServer(t, clienttest.Response{Body: "data: one\n\ndata: tw", Abort: true})
		data, err := sse(t, cloudhttp.Transport{}, context.Background(), server.URL)
		var call *llm.CallError
		if !errors.As(err, &call) || call.Kind != llm.KindStreamInterrupted || !llm.ClassifyRetry(err).Retryable {
			t.Errorf("%v", err)
		}
		if len(data) == 0 || data[0] != "one" {
			t.Errorf("%q", data)
		}
	})
	t.Run("a connection that cannot be made is a transient network error", func(t *testing.T) {
		server := clienttest.NewServer(t)
		url := server.URL
		server.Close()
		_, err := sse(t, cloudhttp.Transport{}, context.Background(), url)
		var call *llm.CallError
		if !errors.As(err, &call) || call.Kind != llm.KindNetwork || !llm.ClassifyRetry(err).Retryable {
			t.Errorf("%v", err)
		}
	})
	t.Run("a silent connection is given up on after the idle timeout", func(t *testing.T) {
		server := clienttest.NewServer(t, clienttest.Response{Body: "data: one\n\n", Hold: true})
		start := time.Now()
		data, err := sse(t, cloudhttp.Transport{IdleTimeout: 50 * time.Millisecond}, context.Background(), server.URL)
		var call *llm.CallError
		if !errors.As(err, &call) || call.Kind != llm.KindNetwork || !errors.Is(err, cloudhttp.ErrIdleTimeout) {
			t.Errorf("%v", err)
		}
		if len(data) != 1 || time.Since(start) > 5*time.Second {
			t.Errorf("%q after %v", data, time.Since(start))
		}
	})
	t.Run("cancelling the context ends the read with the context's error and closes the connection", func(t *testing.T) {
		server := clienttest.NewServer(t, clienttest.Response{Body: "data: one\n\n", Hold: true})
		ctx, cancel := context.WithCancel(context.Background())
		request, _ := cloudhttp.NewRequest(ctx, server.URL, []byte(`{}`), nil)
		err := cloudhttp.Transport{}.SSE(ctx, request, cloudhttp.StandardError, func(string) error {
			cancel()
			return nil
		})
		if !errors.Is(err, context.Canceled) || llm.ClassifyRetry(err).Retryable {
			t.Errorf("%v", err)
		}
		select {
		case <-server.Disconnected:
		case <-time.After(5 * time.Second):
			t.Error("the server did not see the connection close")
		}
	})
	t.Run("a redirect is not followed: the request and its credentials go nowhere else", func(t *testing.T) {
		elsewhere := clienttest.NewServer(t, clienttest.Response{Body: "data: leaked\n\n"})
		server := clienttest.NewServer(t, clienttest.Response{Status: 307, Header: map[string]string{"Location": elsewhere.URL + "/v1/messages"}})
		request, _ := cloudhttp.NewRequest(context.Background(), server.URL, []byte(`{"secret":true}`), map[string]string{"x-api-key": "sk-test"})
		var data []string
		err := cloudhttp.Transport{}.SSE(context.Background(), request, cloudhttp.StandardError, func(line string) error {
			data = append(data, line)
			return nil
		})
		var call *llm.CallError
		if !errors.As(err, &call) || call.Kind != llm.KindBadRequest || call.StatusCode != 307 || len(data) != 0 {
			t.Errorf("%v %q", err, data)
		}
		if len(elsewhere.Requests()) != 0 {
			t.Error("the request was sent to the redirect target")
		}
	})
	t.Run("an error from the callback stops the read and is returned as is", func(t *testing.T) {
		server := clienttest.NewServer(t, clienttest.Response{Body: "data: one\n\ndata: two\n\n"})
		request, _ := cloudhttp.NewRequest(context.Background(), server.URL, []byte(`{}`), nil)
		seen := 0
		err := cloudhttp.Transport{}.SSE(context.Background(), request, cloudhttp.StandardError, func(string) error {
			seen++
			return cloudhttp.ErrStopped
		})
		if err != cloudhttp.ErrStopped || seen != 1 {
			t.Errorf("%v after %d events", err, seen)
		}
	})
}

func TestJSONHelpers(t *testing.T) {
	if _, ok := cloudhttp.ParseObject(`[1]`); ok {
		t.Error("an array parsed as an object")
	}
	for _, fragment := range []string{`"x"`, `1`, `null`, `true`, ``, `{} {}`, `{"a":1} x`} {
		if _, ok := cloudhttp.ParseTopLevel(fragment); ok {
			t.Errorf("%q parsed", fragment)
		}
	}
	object, _ := cloudhttp.ParseObject(`{"i":5,"f":5.0,"e":1e2,"d":1.5,"s":"x","b":true}`)
	for _, key := range []string{"i", "f", "e"} {
		if _, ok := cloudhttp.Int(object, key); !ok {
			t.Errorf("%s is not an integer", key)
		}
	}
	for _, key := range []string{"d", "s", "b", "missing"} {
		if _, ok := cloudhttp.Int(object, key); ok {
			t.Errorf("%s is an integer", key)
		}
	}
	if got := cloudhttp.JSONString(map[string]any{"b": []any{nil, true, 1.5}, "a": "x/y"}); got != `{"a":"x\/y","b":[null,true,1.5]}` {
		t.Error(got)
	}
	if got := cloudhttp.JSONString(map[string]any{"bad": math.NaN()}); got != "{}" {
		t.Error(got)
	}
	if got := cloudhttp.JoinURL("https://example.test/v1/", "/chat/completions"); got != "https://example.test/v1/chat/completions" {
		t.Error(got)
	}
	if got := cloudhttp.Prefix("汉字abc", 3); got != "汉字a" {
		t.Error(got)
	}
}
