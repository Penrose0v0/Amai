//go:build windows

package claudecode

import (
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
)

func TestEnvironment_KeepsOnlyTheBasicVariables(t *testing.T) {
	environment := Environment(`C:\Users\x\.local\bin\claude.exe`, map[string]string{
		"USERPROFILE": `C:\Users\x`, "APPDATA": `C:\Users\x\AppData\Roaming`, "SystemRoot": `D:\Windows`,
		"ANTHROPIC_API_KEY": "sk-secret", "CLAUDE_CODE_SESSION_ID": "s", "HOME": `C:\cygwin\home\x`,
	})
	want := map[string]string{
		"USERPROFILE": `C:\Users\x`, "APPDATA": `C:\Users\x\AppData\Roaming`, "SystemRoot": `D:\Windows`, "LANG": "en_US.UTF-8",
		"PATH": `C:\Users\x\.local\bin;D:\Windows\System32;D:\Windows;D:\Windows\System32\Wbem;D:\Windows\System32\WindowsPowerShell\v1.0`,
	}
	if !reflect.DeepEqual(environment, want) {
		t.Fatalf("environment = %v", environment)
	}
	// 实际的环境里有系统目录与用户目录。
	actual := Environment(`C:\x\claude.exe`, nil)
	for _, name := range []string{"SystemRoot", "USERPROFILE", "TEMP"} {
		if actual[name] == "" {
			t.Errorf("%s is missing", name)
		}
	}
}

func place(t *testing.T, elements ...string) string {
	t.Helper()
	path := filepath.Join(elements...)
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte("x"), 0o644); err != nil {
		t.Fatal(err)
	}
	return path
}

func TestLocator_FindsTheProgramOfEveryInstaller(t *testing.T) {
	home := t.TempDir()
	npm := filepath.Join(home, `AppData\Roaming\npm`)
	winget := filepath.Join(home, `AppData\Local\Microsoft\WinGet`)
	// npm 的脚本入口不是程序。
	place(t, npm, "claude")
	place(t, npm, "claude.cmd")
	if found, ok := Locate("", home); ok {
		t.Fatalf("found %q", found)
	}
	// 从最后一个候选放起：排在前面的优先。
	for _, elements := range [][]string{
		{npm, npmProgram},
		{winget, `Packages\Anthropic.ClaudeCode_Microsoft.Winget.Source_8wekyb3d8bbwe\claude.exe`},
		{winget, `Links\claude.exe`},
		{home, `.local\bin\claude.exe`},
	} {
		want := place(t, elements...)
		if found, ok := Locate("", home); !ok || found != want {
			t.Fatalf("found = %q, ok = %v, want %q", found, ok, want)
		}
	}
}

func TestLocator_AConfiguredPathIsUsedAsWritten(t *testing.T) {
	home := t.TempDir()
	place(t, home, `.local\bin\claude.exe`)
	tools := filepath.Join(home, "My Tools")
	program := place(t, tools, "Claude.EXE")
	for _, configured := range []string{program, `"` + program + `"`, `~\My Tools\Claude.EXE`, `~/My Tools/Claude.EXE`} {
		if found, ok := Locate(configured, home); !ok || found != program {
			t.Errorf("Locate(%s) = %q, %v", configured, found, ok)
		}
	}
	// 指定的路径不能启动：不回退到自动查找。
	for _, configured := range []string{filepath.Join(home, "missing.exe"), place(t, tools, "claude.cmd"), place(t, tools, "claude.txt"), tools} {
		if found, ok := Locate(configured, home); ok {
			t.Errorf("Locate(%s) = %q", configured, found)
		}
	}
	// npm 的脚本入口换成它旁边的程序，三种写法都行。
	native := place(t, tools, npmProgram)
	for _, script := range []string{"claude", "claude.cmd", "claude.ps1", "CLAUDE.CMD"} {
		if found, ok := Locate(filepath.Join(tools, script), home); !ok || !strings.EqualFold(found, native) {
			t.Errorf("Locate(%s) = %q, %v", script, found, ok)
		}
	}
}
