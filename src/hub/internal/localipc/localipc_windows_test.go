package localipc

import (
	"context"
	"errors"
	"runtime"
	"strings"
	"testing"
	"time"

	"github.com/Microsoft/go-winio"
	"golang.org/x/sys/windows"
)

func TestCheck_AcceptsOnlyPipeNames(t *testing.T) {
	for _, address := range []string{`\\.\pipe\amai`, `\\.\PIPE\amai-hub-0123`, pipePrefix + strings.Repeat("a", 256-len(pipePrefix))} {
		if err := Check(address); err != nil {
			t.Errorf("%q: %v", address, err)
		}
	}
	for _, address := range []string{
		"", "amai", `C:\Users\x\host.sock`, pipePrefix, `\\server\pipe\amai`, `\\.\pipe\a\b`, pipePrefix + strings.Repeat("a", 257-len(pipePrefix)),
	} {
		if err := Check(address); !errors.Is(err, ErrInvalidAddress) {
			t.Errorf("%q: %v", address, err)
		}
	}
}

// 数据目录的路径在 Windows 上不分大小写：写法不同的同一个目录是同一个端点。
func TestDefault_IgnoresTheCaseOfTheDataDirectory(t *testing.T) {
	if a, b := Default(`C:\Users\Amai\Data`), Default(`c:\users\amai\data\`); a != b {
		t.Errorf("%q != %q", a, b)
	}
}

func TestListen_DoesNotTakeOverALiveEndpoint(t *testing.T) {
	address := Default(shortDir(t))
	first, err := Listen(address)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := Listen(address); err == nil || !strings.Contains(err.Error(), "already listening") {
		t.Errorf("a second listener got %v", err)
	}
	if err := first.Close(); err != nil {
		t.Fatal(err)
	}
	second, err := Listen(address)
	if err != nil {
		t.Fatalf("the endpoint is not free after closing: %v", err)
	}
	_ = second.Close()
}

// 管道的属主是当前用户（以管理员身份运行时也是，不是 Administrators 组），访问控制表里只有这一个用户。
func TestListen_OnlyTheCurrentUserIsAllowed(t *testing.T) {
	address := Default(shortDir(t))
	ln, err := Listen(address)
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	accept(t, ln)
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	conn, err := Dial(ctx, address)
	if err != nil {
		t.Fatal(err)
	}
	descriptor, err := windows.GetSecurityInfo(windows.Handle(conn.(interface{ Fd() uintptr }).Fd()), windows.SE_KERNEL_OBJECT,
		windows.OWNER_SECURITY_INFORMATION|windows.DACL_SECURITY_INFORMATION)
	if err != nil {
		t.Fatal(err)
	}
	user := CurrentUser()
	if got, want := descriptor.String(), "O:"+user+"D:P(A;;FA;;;"+user+")"; got != want {
		t.Errorf("security descriptor %s, want %s", got, want)
	}
	echo(t, conn)

	// 令牌里没有这个用户的进程打不开它。
	peers := accept(t, ln)
	if err := asAnonymous(t, func() error {
		_, err := winio.DialPipeContext(ctx, address)
		return err
	}); !errors.Is(err, windows.ERROR_ACCESS_DENIED) {
		t.Errorf("an anonymous client got %v, want access denied", err)
	}
	// 经网络来的连接一律拒绝，即使是同一个用户。
	remote, stop := context.WithTimeout(ctx, 2*time.Second)
	defer stop()
	if conn, err := winio.DialPipeContext(remote, strings.Replace(address, `\\.\`, `\\127.0.0.1\`, 1)); err == nil {
		_ = conn.Close()
		t.Error("a connection over the network was accepted")
	}
	select {
	case <-peers:
		t.Error("the server saw a refused connection")
	default:
	}
}

// 名字被别人抢先占用：不是当前用户建的管道，客户端不与它说话。
func TestDial_RefusesAPipeOfAnotherOwner(t *testing.T) {
	address := Default(shortDir(t))
	ln, err := winio.ListenPipe(address, &winio.PipeConfig{SecurityDescriptor: "O:BAD:P(A;;GA;;;WD)"})
	if err != nil {
		t.Skipf("only an elevated process can create a pipe owned by Administrators: %v", err)
	}
	defer ln.Close()
	accept(t, ln)
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	if _, err := Dial(ctx, address); !errors.Is(err, ErrNotOwned) {
		t.Errorf("got %v, want ErrNotOwned", err)
	}
}

// asAnonymous 以匿名登录的令牌运行 body。
func asAnonymous(t *testing.T, body func() error) error {
	t.Helper()
	result := make(chan error, 1)
	go func() {
		// 模拟是线程的属性：独占线程，恢复不了时让它随 goroutine 结束。
		runtime.LockOSThread()
		impersonate := windows.NewLazySystemDLL("advapi32.dll").NewProc("ImpersonateAnonymousToken")
		if ok, _, err := impersonate.Call(uintptr(windows.CurrentThread())); ok == 0 {
			result <- err
			return
		}
		err := body()
		if windows.RevertToSelf() == nil {
			runtime.UnlockOSThread()
		}
		result <- err
	}()
	return <-result
}
