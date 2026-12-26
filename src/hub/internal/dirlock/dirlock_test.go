package dirlock

import (
	"bufio"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestAcquire_IsExclusiveUntilReleased(t *testing.T) {
	path := filepath.Join(t.TempDir(), FileName)
	unlock, err := Acquire(path)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := Acquire(path); !errors.Is(err, ErrHeld) {
		t.Fatalf("a second holder got %v, want ErrHeld", err)
	}
	unlock()
	unlock, err = Acquire(path)
	if err != nil {
		t.Fatalf("not released: %v", err)
	}
	unlock()
}

const holderEnv = "AMAI_DIRLOCK_TEST_HOLDER"

// 持有锁的进程被强行结束之后由系统放开锁：Hub 崩溃之后不需要手工清理就能再启动。
func TestAcquire_IsReleasedWhenTheHolderIsKilled(t *testing.T) {
	if path := os.Getenv(holderEnv); path != "" {
		if _, err := Acquire(path); err != nil {
			fmt.Println("failed:", err)
			os.Exit(1)
		}
		fmt.Println("held")
		time.Sleep(time.Minute)
		return
	}
	path := filepath.Join(t.TempDir(), FileName)
	holder := exec.Command(os.Args[0], "-test.run=^"+t.Name()+"$")
	holder.Env = append(os.Environ(), holderEnv+"="+path)
	stdout, err := holder.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := holder.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = holder.Process.Kill(); _ = holder.Wait() })
	if line, err := bufio.NewReader(stdout).ReadString('\n'); err != nil || strings.TrimSpace(line) != "held" {
		t.Fatalf("the holder said %q, %v", line, err)
	}
	if _, err := Acquire(path); !errors.Is(err, ErrHeld) {
		t.Fatalf("got %v while another process holds the lock, want ErrHeld", err)
	}
	if err := holder.Process.Kill(); err != nil {
		t.Fatal(err)
	}
	_ = holder.Wait()
	deadline := time.Now().Add(10 * time.Second)
	for {
		unlock, err := Acquire(path)
		if err == nil {
			unlock()
			return
		}
		if !errors.Is(err, ErrHeld) || time.Now().After(deadline) {
			t.Fatalf("the lock of a killed process was not released: %v", err)
		}
		time.Sleep(10 * time.Millisecond)
	}
}
