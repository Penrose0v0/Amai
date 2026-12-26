package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/app"
	"github.com/Penrose0v0/Amai/src/hub/internal/dirlock"
	"github.com/Penrose0v0/Amai/src/hub/internal/files"
	"github.com/Penrose0v0/Amai/src/hub/internal/localipc"
)

// 按需启动的 Hub（`amai-hub mcp --start-hub`）：App 没有运行时，对外 MCP 的转发进程自己把 Hub 起来。
//
//   - 起来的是 `amai-hub serve --memory-generation=off --exit-when-idle <时长>`：只服务读取，不运行记忆生成（记忆生成只在
//     App 的 Hub 里跑，不会两边各跑一份）；没有连接、持续给定的时长之后自行退出。
//   - 互斥靠数据目录的锁（internal/dirlock，进程死亡时系统释放）：同时有几个转发进程在起 Hub 时，只有一个
//     serve 拿到锁，其余以退出码 3 结束，转发进程照样等到 socket 可以连接、连上拿到锁的那一个。App 的监管者在启动自己的
//     Hub 之前让按需启动的 Hub 退出（运行信息里 on_demand；SIGTERM，或管理端点 /v1/admin/shutdown），等锁放开之后才打开数据库。
//   - 之前先跑一次 `adoption run`（已由 Hub 持有时什么都不做；App 从来没有以开关打开运行过时由它接管）。拿不到锁
//     （有 Hub 在跑）时跳过。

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
		case "--start-hub":
			opts.enabled = true
		case "--hub-socket":
			opts.socket, err = take()
		case "--hub-config":
			opts.config, err = take()
		case "--swift-root":
			opts.swiftRoot, err = take()
		case "--hub-log":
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

// hubStarter 把 Hub 起来（只在连不上时），同一个转发进程里串行。
type hubStarter struct {
	opts   onDemandOptions
	self   string
	stderr io.Writer
	mu     sync.Mutex
}

func reachable(socket string) bool {
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	conn, err := localipc.Dial(ctx, socket)
	if err != nil {
		return false
	}
	_ = conn.Close()
	return true
}

// heldByOther：别的进程持有这个文件的锁（App 的监管者用它声明自己在运行）。试着拿一下就放开；路径为空时为 false。
func heldByOther(path string) bool {
	if path == "" {
		return false
	}
	unlock, err := dirlock.Acquire(path)
	if err != nil {
		return errors.Is(err, dirlock.ErrHeld)
	}
	unlock()
	return false
}

// ensure 返回 Hub 的对外 MCP 端点；Hub 不在时把它起来，等到它可以连接（至多 timeout）。
func (s *hubStarter) ensure(ctx context.Context, timeout time.Duration) (string, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	deadline := time.Now().Add(timeout)
	// App 正在运行（它的监管者持有锁）：它的 Hub 由它来起，这里只等。
	if !reachable(s.opts.socket) && !heldByOther(s.opts.appLock) {
		if err := s.launch(ctx); err != nil {
			return "", err
		}
	}
	for {
		if reachable(s.opts.socket) {
			if info, err := app.ReadRuntimeInfo(s.opts.dataDir); err == nil && processAlive(info.PID) {
				if info.MCP == "" {
					return "", errors.New("the hub does not serve MCP (it is switched off)")
				}
				return info.MCP, nil
			}
		}
		if time.Now().After(deadline) {
			// Hub 仍在后台继续升级，客户端下一次请求时再连。
			if status, err := app.ReadStartupStatus(s.opts.dataDir); err == nil && processAlive(status.PID) {
				return "", fmt.Errorf("the hub is upgrading its database (%d%%); try again in a minute", status.Percent)
			}
			return "", errors.New("the hub did not become ready")
		}
		select {
		case <-ctx.Done():
			return "", ctx.Err()
		case <-time.After(100 * time.Millisecond):
		}
	}
}

func (s *hubStarter) launch(ctx context.Context) error {
	if err := files.EnsurePrivateDirectory(s.opts.dataDir); err != nil {
		return err
	}
	if err := localipc.PrepareDirectory(s.opts.socket); err != nil {
		return err
	}
	if s.opts.config != "" {
		if _, err := os.Stat(s.opts.config); errors.Is(err, os.ErrNotExist) {
			_ = os.MkdirAll(filepath.Dir(s.opts.config), 0o700)
			_ = os.WriteFile(s.opts.config, []byte("# amai-hub 的启动配置（App 或按需启动 Hub 时用）。\n"), 0o600)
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
	// 接管（已由 Hub 持有时立即返回）。拿不到锁（退出码 3）说明已经有 Hub 或接管在进行：不再起新的，等它就绪。
	adoption := []string{"adoption", "run", "--data-dir", s.opts.dataDir, "--json"}
	if s.opts.swiftRoot != "" {
		adoption = append(adoption, "--swift-root", s.opts.swiftRoot)
	}
	adopt := exec.CommandContext(ctx, s.self, adoption...)
	adopt.Stdout, adopt.Stderr = io.Discard, logFile
	withoutWindow(adopt)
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
	// 自己的会话：转发进程（随外部客户端）退出时 Hub 不跟着收到信号；它按空闲时长自己退出。
	detach(cmd)
	if err := cmd.Start(); err != nil {
		return err
	}
	// 不等它结束；在后台收尸，不留僵尸进程。拿不到锁（另一个转发进程或 App 先起来了）时它以退出码 3 结束，ensure 照样连那一个。
	go func() { _ = cmd.Wait() }()
	fmt.Fprintf(s.stderr, "amai-hub mcp: started an on-demand hub (%s)\n", time.Now().Format(time.RFC3339))
	return nil
}
