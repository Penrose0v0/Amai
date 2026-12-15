package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/Penrose0v0/Amai/host/internal/app"
)

// 按需启动的 Host（`amai-host mcp --start-host`）：App 没有运行时，对外 MCP 的转发进程自己把 Host 起来。
//
//   - 起来的是 `amai-host serve --memory-generation=off --exit-when-idle <时长>`：只服务读取，不运行记忆生成（记忆生成只在
//     App 的 Host 里跑，不会两边各跑一份）；没有连接、持续给定的时长之后自行退出。
//   - 互斥靠数据目录的锁（`<数据目录>/host.lock` 的 flock，进程死亡时内核释放）：同时有几个转发进程在起 Host 时，只有一个
//     serve 拿到锁，其余以退出码 3 结束，转发进程照样等到 socket 可以连接、连上拿到锁的那一个。App 的监管者在启动自己的
//     Host 之前让按需启动的 Host 退出（运行信息里 on_demand），等锁放开之后才打开数据库。
//   - 之前先跑一次 `adoption run`（已由 Host 持有时什么都不做；App 从来没有以开关打开运行过时由它接管）。拿不到锁
//     （有 Host 在跑）时跳过。

type onDemandOptions struct {
	enabled   bool
	dataDir   string
	socket    string
	config    string
	swiftRoot string
	logFile   string
	appLock   string
	idle      time.Duration
}

// splitOnDemandArgs 取出按需启动的参数，剩下的交给转发（ForwardOptionsFromArgs）。
func splitOnDemandArgs(args []string) (onDemandOptions, []string, error) {
	opts := onDemandOptions{idle: 10 * time.Minute}
	var rest []string
	for i := 0; i < len(args); i++ {
		name, value, hasValue := strings.Cut(args[i], "=")
		take := func() (string, error) {
			if hasValue {
				return value, nil
			}
			if i+1 >= len(args) {
				return "", fmt.Errorf("%s needs a value", name)
			}
			i++
			return args[i], nil
		}
		var err error
		switch name {
		case "--start-host":
			opts.enabled = true
		case "--host-socket":
			opts.socket, err = take()
		case "--host-config":
			opts.config, err = take()
		case "--swift-root":
			opts.swiftRoot, err = take()
		case "--host-log":
			opts.logFile, err = take()
		case "--app-lock":
			opts.appLock, err = take()
		case "--idle-exit":
			var text string
			if text, err = take(); err == nil {
				opts.idle, err = time.ParseDuration(text)
			}
		default:
			rest = append(rest, args[i])
		}
		if err != nil {
			return opts, nil, err
		}
	}
	return opts, rest, nil
}

// hostStarter 把 Host 起来（只在连不上时），同一个转发进程里串行。
type hostStarter struct {
	opts   onDemandOptions
	self   string
	stderr io.Writer
	mu     sync.Mutex
}

func reachable(socket string) bool {
	conn, err := net.DialTimeout("unix", socket, time.Second)
	if err != nil {
		return false
	}
	_ = conn.Close()
	return true
}

// ensure 返回 Host 的对外 MCP 端点；Host 不在时把它起来，等到它可以连接（至多 timeout）。
func (s *hostStarter) ensure(ctx context.Context, timeout time.Duration) (string, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	deadline := time.Now().Add(timeout)
	// App 正在运行（它的监管者持有锁）：它的 Host 由它来起，这里只等。
	if !reachable(s.opts.socket) && !heldByOther(s.opts.appLock) {
		if err := s.launch(ctx); err != nil {
			return "", err
		}
	}
	for {
		if reachable(s.opts.socket) {
			if info, err := app.ReadRuntimeInfo(s.opts.dataDir); err == nil && processAlive(info.PID) {
				if info.MCP == "" {
					return "", errors.New("the host does not serve MCP (it is switched off)")
				}
				return info.MCP, nil
			}
		}
		if time.Now().After(deadline) {
			return "", errors.New("the host did not become ready")
		}
		select {
		case <-ctx.Done():
			return "", ctx.Err()
		case <-time.After(100 * time.Millisecond):
		}
	}
}

func processAlive(pid int) bool {
	return pid > 0 && syscall.Kill(pid, 0) == nil
}

func (s *hostStarter) launch(ctx context.Context) error {
	if err := os.MkdirAll(s.opts.dataDir, 0o700); err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(s.opts.socket), 0o700); err != nil {
		return err
	}
	if s.opts.config != "" {
		if _, err := os.Stat(s.opts.config); errors.Is(err, os.ErrNotExist) {
			_ = os.MkdirAll(filepath.Dir(s.opts.config), 0o700)
			_ = os.WriteFile(s.opts.config, []byte("# amai-host 的启动配置（App 或按需启动 Host 时用）。\n"), 0o600)
		}
	}
	logFile := io.Discard
	var closer io.Closer
	if s.opts.logFile != "" {
		_ = os.MkdirAll(filepath.Dir(s.opts.logFile), 0o700)
		if f, err := os.OpenFile(s.opts.logFile, os.O_WRONLY|os.O_CREATE|os.O_APPEND, 0o600); err == nil {
			logFile, closer = f, f
		}
	}
	if closer != nil {
		defer closer.Close()
	}
	// 接管（已由 Host 持有时立即返回）。拿不到锁（退出码 3）说明已经有 Host 或接管在进行：不再起新的，等它就绪。
	adoption := []string{"adoption", "run", "--data-dir", s.opts.dataDir, "--json"}
	if s.opts.swiftRoot != "" {
		adoption = append(adoption, "--swift-root", s.opts.swiftRoot)
	}
	adopt := exec.CommandContext(ctx, s.self, adoption...)
	adopt.Stdout, adopt.Stderr = io.Discard, logFile
	if err := adopt.Run(); err != nil {
		var exit *exec.ExitError
		if errors.As(err, &exit) && exit.ExitCode() == exitLockHeld {
			return nil
		}
		return fmt.Errorf("adoption: %w", err)
	}
	serve := []string{
		"serve", "--data-dir", s.opts.dataDir, "--socket", s.opts.socket, "--listen", "off",
		"--memory-generation=off", "--exit-when-idle", s.opts.idle.String(),
	}
	if s.opts.config != "" {
		serve = append(serve, "--config", s.opts.config)
	}
	cmd := exec.Command(s.self, serve...)
	cmd.Stdin, cmd.Stdout, cmd.Stderr = nil, nil, logFile
	// 自己的会话：转发进程（随外部客户端）退出时 Host 不跟着收到信号；它按空闲时长自己退出。
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	if err := cmd.Start(); err != nil {
		return err
	}
	// 不等它结束；在后台收尸，不留僵尸进程。拿不到锁（另一个转发进程或 App 先起来了）时它以退出码 3 结束，ensure 照样连那一个。
	go func() { _ = cmd.Wait() }()
	fmt.Fprintf(s.stderr, "amai-host mcp: started an on-demand host (%s)\n", time.Now().Format(time.RFC3339))
	return nil
}

// heldByOther：别的进程持有这个文件的 flock（App 的监管者在运行）。试着拿一下就放开；路径为空时为 false。
func heldByOther(path string) bool {
	if path == "" {
		return false
	}
	f, err := os.OpenFile(path, os.O_RDWR|os.O_CREATE, 0o600)
	if err != nil {
		return false
	}
	defer f.Close()
	if err := syscall.Flock(int(f.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		return errors.Is(err, syscall.EWOULDBLOCK)
	}
	_ = syscall.Flock(int(f.Fd()), syscall.LOCK_UN)
	return false
}
