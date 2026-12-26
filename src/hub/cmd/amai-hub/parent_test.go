package main

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/app"
)

func present() bool { return true }

func TestWatchParent_ReleasesWhenTheParentIsGone(t *testing.T) {
	var alive atomic.Bool
	alive.Store(true)
	ctx, release := context.WithCancelCause(context.Background())
	defer release(nil)
	watchParent(ctx, nil, alive.Load, time.Millisecond, release)
	select {
	case <-ctx.Done():
		t.Fatal("released while the parent is still there")
	case <-time.After(30 * time.Millisecond):
	}
	alive.Store(false)
	select {
	case <-ctx.Done():
	case <-time.After(10 * time.Second):
		t.Fatal("not released after the parent exited")
	}
	if !errors.Is(context.Cause(ctx), errParentExited) {
		t.Fatalf("cause %v", context.Cause(ctx))
	}
}

// 不等第一个检查间隔：在本进程开始检查之前父进程就退出了。
func TestWatchParent_AlreadyOrphanedReleasesAtOnce(t *testing.T) {
	ctx, release := context.WithCancelCause(context.Background())
	defer release(nil)
	watchParent(ctx, nil, func() bool { return false }, time.Hour, release)
	select {
	case <-ctx.Done():
	case <-time.After(10 * time.Second):
		t.Fatal("a process that started orphaned should exit")
	}
}

func TestWatchParent_ReleasesWhenTheStandardInputIsClosed(t *testing.T) {
	reader, writer := io.Pipe()
	ctx, release := context.WithCancelCause(context.Background())
	defer release(nil)
	watchParent(ctx, reader, present, time.Hour, release)
	if _, err := writer.Write([]byte("whatever")); err != nil {
		t.Fatal(err)
	}
	select {
	case <-ctx.Done():
		t.Fatal("released while the standard input is open")
	case <-time.After(30 * time.Millisecond):
	}
	_ = writer.Close()
	select {
	case <-ctx.Done():
	case <-time.After(10 * time.Second):
		t.Fatal("not released after the standard input was closed")
	}
	if !errors.Is(context.Cause(ctx), errParentLetGo) {
		t.Fatalf("cause %v", context.Cause(ctx))
	}
}

// 空设备与文件一读就到结尾，不能当成父进程关掉了标准输入。
func TestParentPipe_OnlyPipesCount(t *testing.T) {
	reader, writer, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	defer reader.Close()
	defer writer.Close()
	if parentPipe(reader) == nil {
		t.Error("a pipe was ignored")
	}
	null, err := os.Open(os.DevNull)
	if err != nil {
		t.Fatal(err)
	}
	defer null.Close()
	file, err := os.Create(filepath.Join(t.TempDir(), "input"))
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	for _, f := range []*os.File{null, file, nil} {
		if got := parentPipe(f); got != nil {
			t.Errorf("%v was taken for a pipe", got)
		}
	}
}

// 父进程要 Hub 退出时关掉给它的标准输入：优雅退出，不是被结束。
func TestProcess_ExitWithParentWhenTheStandardInputIsClosed(t *testing.T) {
	env := newProcessEnv(t)
	hub := env.start(t)
	if err := hub.stdin.Close(); err != nil {
		t.Fatal(err)
	}
	if exit := hub.wait("the standard input was closed"); exit != 0 {
		t.Fatalf("exit code %d:\n%s", exit, hub.stderr.String())
	}
	if logs := hub.stderr.String(); !strings.Contains(logs, errParentLetGo.Error()) || !strings.Contains(logs, `"msg":"hub stopped"`) {
		t.Fatalf("the hub did not shut down through the parent watch:\n%s", logs)
	}
}

// `amai-hub stop`：运行中的 Hub 优雅退出，命令返回时数据目录已经放开；没有 Hub 在运行时失败。
func TestProcess_StopCommand(t *testing.T) {
	env := newProcessEnv(t)
	hub := env.start(t)
	if stdout, stderr, exit := env.cli(t, "stop"); exit != 0 || stdout == "" {
		t.Fatalf("stop: exit %d %q %s\n%s", exit, stdout, stderr, hub.stderr.String())
	}
	if exit := hub.wait("the stop command"); exit != 0 {
		t.Fatalf("exit code %d:\n%s", exit, hub.stderr.String())
	}
	if logs := hub.stderr.String(); !strings.Contains(logs, `"msg":"hub stopped"`) {
		t.Fatalf("not a graceful exit:\n%s", logs)
	}
	if _, stderr, exit := env.cli(t, "stop"); exit != 1 || stderr == "" {
		t.Fatalf("stop without a hub: exit %d %s", exit, stderr)
	}
}

// 真实进程：启动 Hub 的进程被强行结束（模拟测试进程被杀，来不及结束子进程），它给 Hub 的标准输入是空设备。
// 带 --exit-with-parent 的 Hub 随之退出；不带的（对照，也是按需启动与 App 监管的 Hub 的行为）继续运行。
func TestProcess_ExitWithParentAfterTheParentIsKilled(t *testing.T) {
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
			log := filepath.Join(t.TempDir(), "host.log")
			parent := exec.Command(os.Args[0])
			parent.Env = append(env.environ(), hubParentEnv+"="+strings.Join(args, "\n"), "AMAI_TEST_LOG="+log)
			stdout, err := parent.StdoutPipe()
			if err != nil {
				t.Fatal(err)
			}
			if err := parent.Start(); err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() { _ = parent.Process.Kill(); _ = parent.Wait() })
			line, err := bufio.NewReader(stdout).ReadString('\n')
			if err != nil {
				t.Fatalf("read the hub pid: %v", err)
			}
			pid, err := strconv.Atoi(strings.TrimSpace(line))
			if err != nil {
				t.Fatalf("hub pid %q: %v", line, err)
			}
			t.Cleanup(func() {
				if process, err := os.FindProcess(pid); err == nil {
					_ = process.Kill()
				}
				for deadline := time.Now().Add(10 * time.Second); processAlive(pid) && time.Now().Before(deadline); {
					time.Sleep(10 * time.Millisecond) // 它还开着数据目录里的文件：在那之前删不掉
				}
			})
			deadline := time.Now().Add(30 * time.Second)
			for {
				if info, err := app.ReadRuntimeInfo(env.dataDir); err == nil && info.PID == pid {
					break
				}
				if time.Now().After(deadline) {
					logs, _ := os.ReadFile(log)
					t.Fatalf("amai-hub did not start:\n%s", logs)
				}
				time.Sleep(10 * time.Millisecond)
			}

			if err := parent.Process.Kill(); err != nil {
				t.Fatal(err)
			}
			_ = parent.Wait()

			if tc.wantExit {
				deadline = time.Now().Add(30 * time.Second)
				for processAlive(pid) && time.Now().Before(deadline) {
					time.Sleep(20 * time.Millisecond)
				}
			}
			logs, _ := os.ReadFile(log)
			if tc.wantExit {
				if processAlive(pid) {
					t.Fatalf("the hub is still running after its parent was killed:\n%s", logs)
				}
				if !strings.Contains(string(logs), errParentExited.Error()) || !strings.Contains(string(logs), `"msg":"hub stopped"`) {
					t.Fatalf("the hub did not shut down through the parent watch:\n%s", logs)
				}
				return
			}
			// 对照：多等几个检查间隔，仍在运行。
			time.Sleep(4 * parentWatchInterval)
			if !processAlive(pid) {
				t.Fatalf("a hub without the flag exited with its parent:\n%s", logs)
			}
		})
	}
}

// hubParentEnv 让测试程序自己充当启动 Hub 的那个进程（TestMain）：取值是 Hub 的命令行，每行一个参数。
const hubParentEnv = "AMAI_TEST_HUB_PARENT"

// runHubParent 起 Hub，打印它的进程号，然后一直等到被结束。
func runHubParent(command string) {
	args := strings.Split(command, "\n")
	log, err := os.Create(os.Getenv("AMAI_TEST_LOG"))
	if err != nil {
		fmt.Println(err)
		os.Exit(1)
	}
	hub := exec.Command(args[0], args[1:]...)
	hub.Stderr = log
	if err := hub.Start(); err != nil {
		fmt.Println(err)
		os.Exit(1)
	}
	fmt.Println(hub.Process.Pid)
	time.Sleep(2 * time.Minute)
}
