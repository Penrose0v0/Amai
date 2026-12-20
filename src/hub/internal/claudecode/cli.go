package claudecode

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"
	"unicode"

	"github.com/Penrose0v0/Amai/src/hub/internal/toolloop"
)

// Claude Code CLI 的定位、子进程环境与状态查询。对应 Sources/AmaiCloud/ClaudeCodeClient.swift 的
// ClaudeCodeLocator、ClaudeCodeClient.environment、ClaudeCodeStatus 与 ClaudeCodeClient.status。

// ModelAliases 是 `claude --model` 接受的别名。对应 ClaudeCodeClient.modelAliases。
var ModelAliases = []string{"opus", "sonnet", "haiku"}

// DefaultModel 对应 ClaudeCodeClient.defaultModel。
const DefaultModel = "opus"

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

// Locate 返回 CLI 的路径。设置中指定的路径优先（展开开头的 `~`；它不可执行时直接返回 false，不回退到自动查找）；
// 否则返回第一个存在且可执行的候选。
func Locate(configured, home string) (string, bool) {
	if strings.Trim(configured, " \t") != "" {
		path := expandTilde(configured, home)
		return path, isExecutableFile(path)
	}
	for _, candidate := range Candidates(home) {
		if isExecutableFile(candidate) {
			return candidate, true
		}
	}
	return "", false
}

func expandTilde(path, home string) string {
	if home == "" {
		home, _ = os.UserHomeDir()
	}
	if path == "~" {
		return home
	}
	if strings.HasPrefix(path, "~/") {
		return filepath.Join(home, path[2:])
	}
	return path
}

func isExecutableFile(path string) bool {
	info, err := os.Stat(path)
	if err != nil || info.IsDir() {
		return false
	}
	return isExecutableMode(info)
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

// Environment 是子进程的环境：只保留基本变量。刻意不传 `ANTHROPIC_API_KEY` 等变量——
// `-p` 模式下只要有 API Key 就会改用 API 计费，而不是订阅额度。parent 为 nil 时取当前进程的环境。
// 对应 ClaudeCodeClient.environment 与 ClaudeCodeExecutor.environment（两份相同的实现）。
func Environment(executable string, parent map[string]string) map[string]string {
	lookup := func(key string) (string, bool) {
		if parent == nil {
			return os.LookupEnv(key)
		}
		value, ok := parent[key]
		return value, ok
	}
	environment := map[string]string{}
	for _, key := range []string{"HOME", "USER", "LOGNAME", "TMPDIR", "LANG"} {
		if value, ok := lookup(key); ok {
			environment[key] = value
		}
	}
	if _, ok := environment["LANG"]; !ok {
		environment["LANG"] = "en_US.UTF-8"
	}
	environment["PATH"] = filepath.Dir(executable) + ":/usr/bin:/bin:/usr/sbin:/sbin"
	return environment
}

// Status 是 CLI 的版本与登录状态。对应 ClaudeCodeStatus。
type Status struct {
	Executable string
	Version    string
	LoggedIn   bool
	// 例如 `claude.ai`、`api_key`。只有 `claude.ai` 才使用订阅额度。空表示没有给出。
	AuthMethod string
	// 例如 `pro`、`max`。空表示没有给出。
	SubscriptionType string
}

// UsesSubscription 报告这次登录是否使用订阅额度。
func (s Status) UsesSubscription() bool { return s.LoggedIn && s.AuthMethod == "claude.ai" }

// statusTimeout 是 `--version` 与 `auth status` 各自的时限。
const statusTimeout = 20 * time.Second

// ErrToolNotFound 表示本机找不到（或无法启动）Claude Code 程序。对应 CloudError.toolNotFound。
var ErrToolNotFound = errors.New("agentmcp: claude executable not found")

// QueryStatus 运行 `claude --version` 与 `claude auth status`，只读取其输出中的登录状态，不接触凭据本身。
// workingDirectory 不存在时创建。对应 ClaudeCodeClient.status。
func QueryStatus(ctx context.Context, executable, workingDirectory string) (Status, error) {
	return queryStatus(ctx, systemRunner{}, executable, workingDirectory)
}

func queryStatus(ctx context.Context, run runner, executable, workingDirectory string) (Status, error) {
	if err := os.MkdirAll(workingDirectory, 0o700); err != nil {
		return Status{}, err
	}
	environment := Environment(executable, nil)
	version, err := run.run(ctx, runSpec{
		executable: executable, arguments: []string{"--version"}, environment: environment,
		directory: workingDirectory, timeout: statusTimeout,
	})
	if err != nil {
		return Status{}, err
	}
	auth, err := run.run(ctx, runSpec{
		executable: executable, arguments: []string{"auth", "status"}, environment: environment,
		directory: workingDirectory, timeout: statusTimeout,
	})
	if err != nil {
		return Status{}, err
	}
	status := Status{Executable: executable, Version: strings.TrimFunc(string(version.stdout), isWhitespaceOrNewline)}
	if parsed, err := toolloop.ParseJSON(string(auth.stdout)); err == nil {
		if members, ok := parsed.ObjectValue(); ok {
			status.LoggedIn = boolField(members, "loggedIn")
			status.AuthMethod, _ = stringField(members, "authMethod")
			status.SubscriptionType, _ = stringField(members, "subscriptionType")
		}
	}
	return status, nil
}

// isWhitespaceOrNewline 对应 CharacterSet.whitespacesAndNewlines。
func isWhitespaceOrNewline(r rune) bool {
	return unicode.Is(unicode.Z, r) || (r >= 0x09 && r <= 0x0D) || r == 0x85
}
