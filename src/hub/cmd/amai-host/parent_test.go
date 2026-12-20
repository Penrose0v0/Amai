package main

import (
	"bufio"
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/app"
)

func TestWatchParent_ClosesWhenTheParentChanges(t *testing.T) {
	var current atomic.Int64
	current.Store(4242)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	gone := watchParent(ctx, 4242, time.Millisecond, func() int { return int(current.Load()) })
	select {
	case <-gone:
		t.Fatal("closed while the parent is still there")
	case <-time.After(30 * time.Millisecond):
	}
	current.Store(1)
	select {
	case <-gone:
	case <-time.After(10 * time.Second):
		t.Fatal("not closed after the parent changed")
	}
}

func TestWatchParent_AlreadyOrphanedClosesAtOnce(t *testing.T) {
	gone := watchParent(context.Background(), 1, time.Hour, func() int { return 1 })
	select {
	case <-gone:
	default:
		t.Fatal("a process that started orphaned should exit")
	}
}

func TestWatchParent_StopsWithTheContextWithoutClosing(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	gone := watchParent(ctx, 4242, time.Millisecond, func() int { return 4242 })
	cancel()
	select {
	case <-gone:
		t.Fatal("closed on cancellation; only a missing parent closes it")
	case <-time.After(30 * time.Millisecond):
	}
}

// 真实进程：一个中间的 shell 起 Host 后被 SIGKILL（模拟测试进程被杀，来不及结束子进程）。
// 带 --exit-with-parent 的 Host 随之退出；不带的（对照，也是按需启动与 App 监管的 Host 的行为）继续运行。
func TestProcess_ExitWithParentAfterTheParentIsKilled(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("signals and unix sockets")
	}
	for _, tc := range []struct {
		name     string
		flag     bool
		wantExit bool
	}{{"with the flag", true, true}, {"without the flag", false, false}} {
		t.Run(tc.name, func(t *testing.T) {
			env := newProcessEnv(t)
			args := []string{env.binary, "serve", "--data-dir", env.dataDir, "--socket", env.socket, "--log-level", "info"}
			if tc.flag {
				args = append(args, "--exit-with-parent")
			}
			// sh 在后台起 Host、打印它的进程号，然后一直等。
			script := `"$@" 2>"$AMAI_TEST_LOG" & echo $!; wait`
			log := filepath.Join(t.TempDir(), "host.log")
			shell := exec.Command("/bin/sh", append([]string{"-c", script, "sh"}, args...)...)
			shell.Env = append(env.environ(), "AMAI_TEST_LOG="+log)
			stdout, err := shell.StdoutPipe()
			if err != nil {
				t.Fatal(err)
			}
			if err := shell.Start(); err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() { _ = shell.Process.Kill(); _ = shell.Wait() })
			line, err := bufio.NewReader(stdout).ReadString('\n')
			if err != nil {
				t.Fatalf("read the host pid: %v", err)
			}
			pid, err := strconv.Atoi(strings.TrimSpace(line))
			if err != nil {
				t.Fatalf("host pid %q: %v", line, err)
			}
			t.Cleanup(func() { _ = syscall.Kill(pid, syscall.SIGKILL) })
			deadline := time.Now().Add(30 * time.Second)
			for {
				if info, err := app.ReadRuntimeInfo(env.dataDir); err == nil && info.PID == pid {
					break
				}
				if time.Now().After(deadline) {
					logs, _ := os.ReadFile(log)
					t.Fatalf("amai-host did not start:\n%s", logs)
				}
				time.Sleep(10 * time.Millisecond)
			}

			if err := shell.Process.Kill(); err != nil {
				t.Fatal(err)
			}
			_ = shell.Wait()

			alive := func() bool { return syscall.Kill(pid, 0) == nil }
			if tc.wantExit {
				deadline = time.Now().Add(30 * time.Second)
				for alive() && time.Now().Before(deadline) {
					time.Sleep(20 * time.Millisecond)
				}
			}
			logs, _ := os.ReadFile(log)
			if tc.wantExit {
				if alive() {
					t.Fatalf("the host is still running after its parent was killed:\n%s", logs)
				}
				if !strings.Contains(string(logs), "the parent process exited") || !strings.Contains(string(logs), `"msg":"host stopped"`) {
					t.Fatalf("the host did not shut down through the parent watch:\n%s", logs)
				}
				return
			}
			// 对照：多等几个检查间隔，仍在运行。
			time.Sleep(4 * parentWatchInterval)
			if !alive() {
				t.Fatalf("a host without the flag exited with its parent:\n%s", logs)
			}
		})
	}
}
