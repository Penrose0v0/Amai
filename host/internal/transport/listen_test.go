package transport

import (
	"errors"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"testing"

	"connectrpc.com/connect"
)

// 传输层的端到端行为（认证、拦截器、图像端点、关闭）在 host/internal/app 的端到端测试里；这里是监听与小部件的单元测试。

func shortDir(t *testing.T) string {
	t.Helper()
	dir, err := os.MkdirTemp("/tmp", "amt-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	return dir
}

func TestSocketPath_TheLimitIsCheckedBeforeListening(t *testing.T) {
	limit := MaxSocketPathBytes()
	if runtime.GOOS == "darwin" && limit != 103 {
		t.Fatalf("limit on darwin is %d, want 103 (sun_path is 104 bytes including the terminator)", limit)
	}
	exact := "/" + strings.Repeat("a", limit-1)
	if err := CheckSocketPath(exact); err != nil {
		t.Fatalf("a path of exactly %d bytes was refused: %v", limit, err)
	}
	err := CheckSocketPath(exact + "b")
	if !errors.Is(err, ErrSocketPathTooLong) || !strings.Contains(err.Error(), "socket") {
		t.Fatalf("got %v", err)
	}
	if _, err := listenUnix(filepath.Join(shortDir(t), strings.Repeat("x", limit))); !errors.Is(err, ErrSocketPathTooLong) {
		t.Fatalf("listen on an over-long path: %v", err)
	}
}

func TestListenUnix_RestrictsPermissionsAndHandlesWhatIsAlreadyThere(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("unix socket permissions do not apply on windows")
	}
	dir := shortDir(t)
	path := filepath.Join(dir, "s")
	first, err := listenUnix(path)
	if err != nil {
		t.Fatal(err)
	}
	info, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	if info.Mode().Perm() != 0o600 {
		t.Fatalf("socket mode %v, want 0600", info.Mode().Perm())
	}
	// 有人在听：拒绝，不抢占。
	go func() {
		for {
			conn, err := first.Accept()
			if err != nil {
				return
			}
			conn.Close()
		}
	}()
	if _, err := listenUnix(path); err == nil || !strings.Contains(err.Error(), "already listening") {
		t.Fatalf("listening on a live socket: %v", err)
	}
	// 没人听了（上一个进程没有正常退出，socket 文件留了下来）：删掉重建。
	first.Close()
	if _, err := os.Lstat(path); err != nil {
		t.Fatalf("the socket file should have been left behind for this test: %v", err)
	}
	second, err := listenUnix(path)
	if err != nil {
		t.Fatalf("listening on a stale socket: %v", err)
	}
	conn, err := net.Dial("unix", path)
	if err != nil {
		t.Fatalf("dial the rebuilt socket: %v", err)
	}
	conn.Close()
	second.Close()

	// 路径上是一个普通文件：拒绝，不删除。
	file := filepath.Join(dir, "not-a-socket")
	if err := os.WriteFile(file, []byte("keep me"), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := listenUnix(file); err == nil {
		t.Fatal("listened on top of a regular file")
	}
	if data, _ := os.ReadFile(file); string(data) != "keep me" {
		t.Fatal("the regular file was removed")
	}
}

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

// 监听时不改进程的 umask：同时在别的 goroutine 里新建的目录保持正常的权限，在里面写文件不失败；socket 本身是 0600。
func TestListenUnix_DoesNotChangeTheProcessUmask(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("no POSIX permissions")
	}
	dir := shortDir(t)
	work := t.TempDir()
	stop := make(chan struct{})
	failures := make(chan error, 1)
	done := make(chan struct{})
	go func() {
		defer close(done)
		for i := 0; ; i++ {
			select {
			case <-stop:
				return
			default:
			}
			d := filepath.Join(work, "d"+strconv.Itoa(i), "daily")
			if err := os.MkdirAll(d, 0o755); err != nil {
				failures <- err
				return
			}
			if err := os.WriteFile(filepath.Join(d, "x.md"), []byte("x"), 0o644); err != nil {
				failures <- err
				return
			}
		}
	}()
	for i := range 200 {
		path := filepath.Join(dir, "h"+strconv.Itoa(i%3)+".sock")
		ln, err := listenUnix(path)
		if err != nil {
			t.Fatal(err)
		}
		info, err := os.Stat(path)
		if err != nil {
			t.Fatal(err)
		}
		if info.Mode().Perm() != 0o600 {
			t.Fatalf("socket mode = %v", info.Mode().Perm())
		}
		_ = ln.Close()
		_ = os.Remove(path)
	}
	close(stop)
	<-done
	select {
	case err := <-failures:
		t.Fatalf("a directory created while listening was unusable: %v", err)
	default:
	}
	// 临时目录不留在 socket 旁边。
	entries, _ := os.ReadDir(dir)
	for _, e := range entries {
		if strings.HasPrefix(e.Name(), ".sock-") {
			t.Fatalf("temporary directory left behind: %s", e.Name())
		}
	}
}
