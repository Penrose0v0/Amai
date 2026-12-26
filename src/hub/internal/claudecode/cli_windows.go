//go:build windows

package claudecode

import (
	"os"
	"path/filepath"
	"strings"
)

// npm 的包里真正的程序（`bin` 字段指向它；`postinstall` 把当前平台的可执行文件放到这个位置）。
const npmProgram = `node_modules\@anthropic-ai\claude-code\bin\claude.exe`

// Candidates 是常见的安装位置：官方安装脚本、WinGet（便携包：一个链接；不能建立链接时只有包目录）、npm 的全局目录。
// 不查 PATH：npm 放在 PATH 里的是脚本入口，不是程序（见 configuredProgram）。home 为空时用当前用户的主目录。
func Candidates(home string) []string {
	local, roaming := os.Getenv("LOCALAPPDATA"), os.Getenv("APPDATA")
	if home == "" {
		home, _ = os.UserHomeDir()
	} else {
		local, roaming = filepath.Join(home, `AppData\Local`), filepath.Join(home, `AppData\Roaming`)
	}
	list := []string{filepath.Join(home, `.local\bin\claude.exe`)}
	if local != "" {
		winget := filepath.Join(local, `Microsoft\WinGet`)
		list = append(list, filepath.Join(winget, `Links\claude.exe`))
		packages, _ := filepath.Glob(filepath.Join(winget, `Packages\Anthropic.ClaudeCode_*\claude.exe`))
		list = append(list, packages...)
	}
	if roaming != "" {
		list = append(list, filepath.Join(roaming, "npm", npmProgram))
	}
	return list
}

// configuredProgram 把设置里写的路径换成真正的程序。
//
//   - 资源管理器的"复制文件地址"带一对双引号；文件名里不可能有双引号，去掉。
//   - `where claude` 对 npm 的安装给出的是脚本入口（claude、claude.cmd、claude.ps1）。脚本要经 cmd.exe 或 PowerShell 启动，
//     参数的转义不可靠，命令行也只有 8191 个字符：换成它旁边包目录里的程序。
func configuredProgram(path string) string {
	path = strings.Trim(path, "\" \t")
	switch strings.ToLower(filepath.Base(path)) {
	case "claude", "claude.cmd", "claude.ps1":
		if program := filepath.Join(filepath.Dir(path), npmProgram); isExecutableFile(program) {
			return program
		}
	}
	return path
}

// isExecutable：只有 .exe 能直接启动（原因见 configuredProgram）。
func isExecutable(info os.FileInfo) bool {
	return strings.EqualFold(filepath.Ext(info.Name()), ".exe")
}

// inheritedVariables 是交给子进程的变量：用户目录（登录状态在里面）、临时目录、系统与程序目录，
// 以及 Claude Code 自己用来找 Git Bash 的那一个。
var inheritedVariables = []string{
	"USERPROFILE", "HOMEDRIVE", "HOMEPATH", "USERNAME", "USERDOMAIN", "APPDATA", "LOCALAPPDATA", "TEMP", "TMP",
	"SystemRoot", "SystemDrive", "windir", "ComSpec", "PATHEXT",
	"ProgramData", "ProgramFiles", "ProgramFiles(x86)", "ProgramW6432",
	"LANG", "CLAUDE_CODE_GIT_BASH_PATH",
}

// searchPath 是子进程的 PATH：程序所在的目录与系统目录。environment 是已经选出的变量。
func searchPath(directory string, environment map[string]string) string {
	root := environment["SystemRoot"]
	if root == "" {
		root = `C:\Windows`
	}
	system := filepath.Join(root, "System32")
	return strings.Join([]string{
		directory, system, root, filepath.Join(system, "Wbem"), filepath.Join(system, `WindowsPowerShell\v1.0`),
	}, ";")
}
