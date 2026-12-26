package main

import (
	"context"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"syscall"
	"testing"

	"github.com/Penrose0v0/Amai/src/hub/internal/adopt"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// 升级中途被杀，进程级（docs/host-client-architecture.md §8.3 阶段 5 的验收 ①）：带 amai_faultinject 标签的构建在每个检查点
// 真的 kill -9 自己。之后 serve 拒绝启动、`adoption status` 报告待恢复、`adoption recover` 回到接管前（基线数据逐表相同、
// 没有 Hub 留下的文件），再 `adoption run` 完成接管。正式构建没有这个注入点（TestProductionBinaryHasNoFaultInjection）。

var ctxBg = context.Background()

var (
	faultOnce   sync.Once
	faultBinary string
	faultErr    error
	faultOut    []byte
)

func faultInjectionBinary(t *testing.T) string {
	t.Helper()
	if _, err := exec.LookPath("go"); err != nil {
		t.Skip("the go tool is not on PATH")
	}
	faultOnce.Do(func() {
		dir, err := os.MkdirTemp("", "amai-hub-fault-")
		if err != nil {
			faultErr = err
			return
		}
		faultBinary = filepath.Join(dir, "amai-hub")
		faultOut, faultErr = exec.Command("go", "build", "-tags", "amai_faultinject", "-o", faultBinary, ".").CombinedOutput()
	})
	if faultErr != nil {
		t.Fatalf("build: %v\n%s", faultErr, faultOut)
	}
	return faultBinary
}

func TestProcess_AdoptionKilledAtEveryCheckpointRecovers(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("signals")
	}
	if testing.Short() {
		t.Skip("builds a binary and runs it once per checkpoint")
	}
	binary := faultInjectionBinary(t)
	for _, checkpoint := range adopt.Checkpoints {
		t.Run(checkpoint, func(t *testing.T) {
			env := newProcessEnv(t)
			if err := os.MkdirAll(env.dataDir, 0o700); err != nil {
				t.Fatal(err)
			}
			fixture, err := os.Open(filepath.Join("..", "..", "internal", "store", "testdata", "grdb-attribution-window.sqlite.gz"))
			if err != nil {
				t.Fatal(err)
			}
			gunzip(t, fixture, filepath.Join(env.dataDir, store.DatabaseFileName))
			fixture.Close()
			original, err := store.BaselineFingerprints(ctxBg, filepath.Join(env.dataDir, store.DatabaseFileName), false)
			if err != nil {
				t.Fatal(err)
			}
			command := func(kill string, args ...string) (string, int, bool) {
				cmd := exec.Command(binary, append(args, "--data-dir", env.dataDir)...)
				cmd.Env = append(env.environ(), "AMAI_ADOPT_KILL_AT="+kill)
				out, err := cmd.CombinedOutput()
				var exit *exec.ExitError
				if errors.As(err, &exit) {
					status := exit.Sys().(syscall.WaitStatus)
					return string(out), exit.ExitCode(), status.Signaled() && status.Signal() == syscall.SIGKILL
				}
				if err != nil {
					t.Fatal(err)
				}
				return string(out), 0, false
			}

			out, _, killed := command(checkpoint, "adoption", "run")
			if !killed {
				t.Fatalf("the process was not killed at %s:\n%s", checkpoint, out)
			}
			if checkpoint == "commit.done" {
				if out, code, _ := command("", "adoption", "status"); code != 0 || !strings.Contains(out, "host") {
					t.Fatalf("status after a kill past the commit point: %d\n%s", code, out)
				}
				return
			}
			if checkpoint != "preflight" {
				// serve 拒绝启动（退出码 2），数据库不动。
				cmd := exec.Command(env.binaryOr(binary), "serve", "--data-dir", env.dataDir, "--socket", env.socket)
				cmd.Env = env.environ()
				serveOut, err := cmd.CombinedOutput()
				var exit *exec.ExitError
				if !errors.As(err, &exit) || exit.ExitCode() != 2 {
					t.Fatalf("serve during a pending adoption: %v\n%s", err, serveOut)
				}
				if out, code, _ := command("", "adoption", "status"); code != 1 || !strings.Contains(out, "recover") {
					t.Fatalf("status: %d\n%s", code, out)
				}
				if out, code, _ := command("", "adoption", "recover"); code != 0 || !strings.Contains(out, "已恢复") {
					t.Fatalf("recover: %d\n%s", code, out)
				}
			}
			if l, _ := store.InspectLineage(ctxBg, env.dataDir); l != store.LineageSwift {
				t.Fatalf("lineage %v after recovery", l)
			}
			now, err := store.BaselineFingerprints(ctxBg, filepath.Join(env.dataDir, store.DatabaseFileName), false)
			if err != nil {
				t.Fatal(err)
			}
			for table, want := range original {
				if now[table] != want {
					t.Fatalf("%s differs from before the adoption", table)
				}
			}
			if _, err := os.Stat(filepath.Join(env.dataDir, "tombstones.journal")); err == nil {
				t.Fatal("the tombstone journal created by the interrupted adoption was left behind")
			}
			if out, code, _ := command("", "adoption", "run", "--json"); code != 0 || !strings.Contains(out, `"outcome": "adopted"`) {
				t.Fatalf("adopt after recovery: %d\n%s", code, out)
			}
		})
	}
}

// binaryOr：serve 用正式构建（竞态检测开着的那一份）；拿不到时用给出的。
func (e processEnv) binaryOr(fallback string) string {
	if e.binary != "" {
		return e.binary
	}
	return fallback
}

// 正式构建里没有接管的故障注入（与测试控制服务一样，在打包脚本里也检查）。
func TestProductionBinaryHasNoFaultInjection(t *testing.T) {
	out, err := exec.Command(hubBinary(t), "version").CombinedOutput()
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(out), "fault injection") {
		t.Fatalf("the production build reports fault injection:\n%s", out)
	}
	fault, err := exec.Command(faultInjectionBinary(t), "version").CombinedOutput()
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(fault), "fault injection") {
		t.Fatal("the fault-injection build does not say so; the check above proves nothing")
	}
}

// App 带 --json 调用接管，按退出码区分原因（HubSupervisor.runAdoption）：两种输出方式的退出码相同。
func TestProcess_AdoptionExitCodesDoNotDependOnTheOutputFormat(t *testing.T) {
	if testing.Short() {
		t.Skip("builds a binary")
	}
	env := newProcessEnv(t)
	root := t.TempDir()
	memory := filepath.Join(root, "memory")
	if err := os.MkdirAll(memory, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(memory, "work.md"), []byte("# 工作\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	for _, format := range [][]string{nil, {"--json"}} {
		out, errOut, code := env.cli(t, append([]string{"adoption", "run", "--swift-root", root, "--memory-dir", memory}, format...)...)
		if code != exitLegacyData {
			t.Fatalf("legacy data %v: exit %d\n%s\n%s", format, code, out, errOut)
		}
	}
	// 另一个 Hub 正在运行。
	running := newProcessEnv(t)
	hub := running.start(t)
	defer hub.stop()
	for _, format := range [][]string{nil, {"--json"}} {
		out, errOut, code := running.cli(t, append([]string{"adoption", "run", "--swift-root", t.TempDir()}, format...)...)
		if code != exitLockHeld {
			t.Fatalf("in use %v: exit %d\n%s\n%s", format, code, out, errOut)
		}
	}
}
