//go:build unix

package claudecode

import (
	"os"
	"path/filepath"
	"sort"
	"strings"
)

// Candidates 是常见的安装位置。Hub 作为后台服务启动时 PATH 只有系统目录，因此直接查找文件，不查 PATH。
// home 为空时用当前用户的主目录。
func Candidates(home string) []string {
	if home == "" {
		home, _ = os.UserHomeDir()
	}
	list := []string{
		filepath.Join(home, ".claude/local/claude"),
		filepath.Join(home, ".local/bin/claude"),
		"/opt/homebrew/bin/claude",
		"/usr/local/bin/claude",
	}
	nvm := filepath.Join(home, ".nvm/versions/node")
	if entries, err := os.ReadDir(nvm); err == nil {
		versions := make([]string, len(entries))
		for i, entry := range entries {
			versions[i] = entry.Name()
		}
		// 版本号新的优先。
		sort.SliceStable(versions, func(i, j int) bool { return numericLess(versions[j], versions[i]) })
		for _, version := range versions {
			list = append(list, filepath.Join(nvm, version, "bin/claude"))
		}
	}
	return list
}

// numericLess 对应 `compare(_:options: .numeric) == .orderedAscending`：数字串按数值比较，其余按字符。
func numericLess(a, b string) bool {
	for len(a) > 0 && len(b) > 0 {
		if isDigit(a[0]) && isDigit(b[0]) {
			ai, bi := digitRun(a), digitRun(b)
			an, bn := strings.TrimLeft(a[:ai], "0"), strings.TrimLeft(b[:bi], "0")
			if len(an) != len(bn) {
				return len(an) < len(bn)
			}
			if an != bn {
				return an < bn
			}
			a, b = a[ai:], b[bi:]
			continue
		}
		if a[0] != b[0] {
			return a[0] < b[0]
		}
		a, b = a[1:], b[1:]
	}
	return len(a) < len(b)
}

func isDigit(c byte) bool { return c >= '0' && c <= '9' }

func digitRun(s string) int {
	i := 0
	for i < len(s) && isDigit(s[i]) {
		i++
	}
	return i
}

// configuredProgram：设置里写的就是程序本身。
func configuredProgram(path string) string { return path }

// isExecutable 对应 FileManager.isExecutableFile：有任何执行位。
func isExecutable(info os.FileInfo) bool { return info.Mode()&0o111 != 0 }

// inheritedVariables 是交给子进程的变量。
var inheritedVariables = []string{"HOME", "USER", "LOGNAME", "TMPDIR", "LANG"}

// searchPath 是子进程的 PATH：程序所在的目录与系统目录。
func searchPath(directory string, _ map[string]string) string {
	return directory + ":/usr/bin:/bin:/usr/sbin:/sbin"
}
