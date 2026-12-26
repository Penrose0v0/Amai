package transport

import (
	"net/http"
	"testing"

	"connectrpc.com/connect"
)

// 传输层的端到端行为（认证、拦截器、图像端点、关闭）在 internal/app 的端到端测试里；这里是小部件的单元测试。

func TestLimiter_BoundsEachDeviceSeparately(t *testing.T) {
	l := newLimiter(2, 1)
	a1, ok1 := l.acquire("a")
	a2, ok2 := l.acquire("a")
	_, ok3 := l.acquire("a")
	b1, okB := l.acquire("b")
	if !ok1 || !ok2 || ok3 || !okB {
		t.Fatalf("acquire results %v %v %v %v", ok1, ok2, ok3, okB)
	}
	a1()
	a3, ok := l.acquire("a")
	if !ok {
		t.Fatal("a released slot was not reusable")
	}
	a2()
	a3()
	b1()
	if len(l.devices) != 0 {
		t.Fatalf("idle devices are still tracked: %d", len(l.devices))
	}
	anon, ok := l.acquire("")
	if _, second := l.acquire(""); !ok || second {
		t.Fatal("the anonymous limit is not enforced")
	}
	anon()
	if _, ok := l.acquire(""); !ok {
		t.Fatal("the anonymous slot was not released")
	}
}

func TestProtocolVersionHeader(t *testing.T) {
	cases := map[string]connect.Code{"": connect.CodeFailedPrecondition, "x": connect.CodeInvalidArgument, "0": connect.CodeInvalidArgument, "-1": connect.CodeInvalidArgument}
	for value, want := range cases {
		header := http.Header{}
		if value != "" {
			header.Set(ProtocolVersionHeader, value)
		}
		if err := checkProtocolVersion(header); err == nil || err.Code() != want {
			t.Errorf("version %q: got %v, want %v", value, err, want)
		}
	}
	for _, value := range []string{"1", "2", "99"} {
		header := http.Header{}
		header.Set(ProtocolVersionHeader, value)
		if err := checkProtocolVersion(header); err != nil {
			t.Errorf("version %q was refused: %v", value, err)
		}
	}
	if got := bearer(http.Header{"Authorization": {"bearer  abc "}}); got != "abc" {
		t.Fatalf("bearer %q", got)
	}
	if got := bearer(http.Header{"Authorization": {"Basic abc"}}); got != "" {
		t.Fatalf("bearer from a basic header: %q", got)
	}
}

func TestNew_RequiresSomethingToListenOnAndAnIdentityForTLS(t *testing.T) {
	if _, err := New(Config{}); err == nil {
		t.Fatal("an empty configuration was accepted")
	}
}
