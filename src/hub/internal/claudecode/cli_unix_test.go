//go:build unix

package claudecode

import (
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
)

func TestEnvironment_KeepsOnlyTheBasicVariables(t *testing.T) {
	environment := Environment("/opt/fake/bin/claude", map[string]string{
		"HOME": "/Users/x", "USER": "x", "ANTHROPIC_API_KEY": "sk-secret", "CLAUDE_CODE_SESSION_ID": "s",
	})
	want := map[string]string{"HOME": "/Users/x", "USER": "x", "LANG": "en_US.UTF-8", "PATH": "/opt/fake/bin:/usr/bin:/bin:/usr/sbin:/sbin"}
	if !reflect.DeepEqual(environment, want) {
		t.Fatalf("environment = %v", environment)
	}
}

func TestLocator_PrefersTheConfiguredPathAndFindsNvmInstallsNewestFirst(t *testing.T) {
	home := t.TempDir()
	for _, version := range []string{"v18.0.0", "v24.21.0", "v9.11.2"} {
		bin := filepath.Join(home, ".nvm/versions/node", version, "bin")
		if err := os.MkdirAll(bin, 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(bin, "claude"), []byte("#!/bin/sh\n"), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	// 本机在 /opt/homebrew 或 /usr/local 装了 claude 时，那两个固定位置排在 nvm 前面。
	if !isExecutableFile("/opt/homebrew/bin/claude") && !isExecutableFile("/usr/local/bin/claude") {
		if found, ok := Locate("", home); !ok || !strings.Contains(found, "v24.21.0") {
			t.Fatalf("found = %q, ok = %v", found, ok)
		}
	}
	candidates := Candidates(home)
	var nvm []string
	for _, candidate := range candidates {
		if strings.Contains(candidate, ".nvm") {
			nvm = append(nvm, filepath.Base(filepath.Dir(filepath.Dir(candidate))))
		}
	}
	if !reflect.DeepEqual(nvm, []string{"v24.21.0", "v18.0.0", "v9.11.2"}) {
		t.Fatalf("nvm order = %v", nvm)
	}
	wantHead := []string{filepath.Join(home, ".claude/local/claude"), filepath.Join(home, ".local/bin/claude"), "/opt/homebrew/bin/claude", "/usr/local/bin/claude"}
	if !reflect.DeepEqual(candidates[:4], wantHead) {
		t.Fatalf("candidates = %v", candidates[:4])
	}
	if _, ok := Locate("/nonexistent/claude", home); ok {
		t.Fatal("a configured path that is not executable must not fall back")
	}
	configured := filepath.Join(home, ".nvm/versions/node/v18.0.0/bin/claude")
	if found, ok := Locate("~/.nvm/versions/node/v18.0.0/bin/claude", home); !ok || found != configured {
		t.Fatalf("configured = %q, ok = %v", found, ok)
	}
	// 不可执行的文件不算。
	plain := filepath.Join(home, "plain")
	_ = os.WriteFile(plain, []byte("x"), 0o644)
	if _, ok := Locate(plain, home); ok {
		t.Fatal("a file without the execute bit was accepted")
	}
}
