//go:build unix

package localipc

import (
	"errors"
	"net"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"testing"
)

func TestSocketPath_TheLimitIsCheckedBeforeListening(t *testing.T) {
	limit := maxPathBytes()
	if runtime.GOOS == "darwin" && limit != 103 {
		t.Fatalf("limit on darwin is %d, want 103 (sun_path is 104 bytes including the terminator)", limit)
	}
	exact := "/" + strings.Repeat("a", limit-1)
	if err := Check(exact); err != nil {
		t.Fatalf("a path of exactly %d bytes was refused: %v", limit, err)
	}
	err := Check(exact + "b")
	if !errors.Is(err, ErrInvalidAddress) || !strings.Contains(err.Error(), "socket") {
		t.Fatalf("got %v", err)
	}
	if _, err := Listen(filepath.Join(shortDir(t), strings.Repeat("x", limit))); !errors.Is(err, ErrInvalidAddress) {
		t.Fatalf("listen on an over-long path: %v", err)
	}
}

func TestListen_RestrictsPermissionsAndHandlesWhatIsAlreadyThere(t *testing.T) {
	dir := shortDir(t)
	path := filepath.Join(dir, "s")
	first, err := Listen(path)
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
	if _, err := Listen(path); err == nil || !strings.Contains(err.Error(), "already listening") {
		t.Fatalf("listening on a live socket: %v", err)
	}
	// 没人听了（上一个进程没有正常退出，socket 文件留了下来）：删掉重建。
	first.Close()
	if _, err := os.Lstat(path); err != nil {
		t.Fatalf("the socket file should have been left behind for this test: %v", err)
	}
	second, err := Listen(path)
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
	if _, err := Listen(file); err == nil {
		t.Fatal("listened on top of a regular file")
	}
	if data, _ := os.ReadFile(file); string(data) != "keep me" {
		t.Fatal("the regular file was removed")
	}
}

// 监听时不改进程的 umask：同时在别的 goroutine 里新建的目录保持正常的权限，在里面写文件不失败；socket 本身是 0600。
func TestListen_DoesNotChangeTheProcessUmask(t *testing.T) {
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
		ln, err := Listen(path)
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
