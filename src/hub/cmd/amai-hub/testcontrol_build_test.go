package main

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

// 测试控制服务只在测试构建里存在（proto/amai/v1/testcontrol.proto）：正式构建的二进制里不能有它的任何符号——
// 不只是"没有注册"，而是代码根本没有链接进去。构建两种二进制，用 go tool nm 查符号表。
//
// 只看包路径：testcontrol 的服务实现、生成的消息类型与 connect 处理器都在 internal/testcontrol 之下。
func TestProductionBinaryHasNoTestControl(t *testing.T) {
	if testing.Short() {
		t.Skip("builds two binaries")
	}
	goTool, err := exec.LookPath("go")
	if err != nil {
		t.Skip("the go tool is not on PATH")
	}
	dir := t.TempDir()
	// 测试控制服务，以及只为 Benchmark 留在测试构建里的旧助手的对话循环（ADR-0030）。
	markers := []string{"internal/testcontrol", "TestControlService", "internal/assistant.(*Service)"}

	symbols := func(tags ...string) string {
		t.Helper()
		out := filepath.Join(dir, "amai-hub"+strings.Join(tags, "-"))
		args := []string{"build", "-o", out}
		if len(tags) > 0 {
			args = append(args, "-tags", strings.Join(tags, ","))
		}
		build := exec.Command(goTool, append(args, ".")...)
		build.Env = append(os.Environ(), "CGO_ENABLED=0")
		if output, err := build.CombinedOutput(); err != nil {
			t.Fatalf("go %s: %v\n%s", strings.Join(args, " "), err, output)
		}
		nm := exec.Command(goTool, "tool", "nm", out)
		output, err := nm.Output()
		if err != nil {
			t.Fatalf("go tool nm: %v", err)
		}
		return string(output)
	}

	production := symbols()
	for _, line := range strings.Split(production, "\n") {
		for _, marker := range markers {
			if strings.Contains(line, marker) {
				t.Fatalf("the production binary links test-only code: %s", strings.TrimSpace(line))
			}
		}
	}
	// 反过来核对检查本身有效：测试构建里确实有这些符号。
	test := symbols("amai_testcontrol")
	for _, marker := range markers {
		if !strings.Contains(test, marker) {
			t.Fatalf("the test build has no %s symbols; the check above proves nothing", marker)
		}
	}
}
