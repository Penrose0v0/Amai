package main

import (
	"errors"
	"flag"
	"fmt"
	"log/slog"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"time"
	"unicode"

	"github.com/Penrose0v0/Amai/src/hub/internal/localipc"
)

// 启动配置（docs/host-client-architecture.md §7.7）：文件 + 环境变量 + 命令行，后者覆盖前者。启动时读一次。
// 读不出来（文件语法错、不认识的键、取值不合法）时拒绝启动并说明原因：不回退默认值，也不重写文件。
//
// 文件是 TOML 的一个子集：顶层的 `键 = 值`，值是带引号的字符串、整数或布尔值；`#` 开头的是注释。
// 没有表、数组与多行字符串——启动配置只有几项，不为它引入一个 TOML 库。双引号里的反斜杠是转义的开头，
// 所以 Windows 的路径写在单引号里（原样，不处理转义），例如 data_dir = 'D:\Amai'。
//
//	data_dir  = "/path/to/data"      数据目录
//	socket    = "/path/to/host.sock" 本机通道的端点（internal/localipc）：Unix socket 的路径，不写时是 <数据目录>/host.sock；Windows 上是
//	                                 管道名，如 '\\.\pipe\amai-hub'（单引号里不处理转义），不写时由数据目录算出。"off" 表示不开
//	listen    = "127.0.0.1:47800"    TLS 的监听地址；不写或 "off" 表示不开
//	advertise = "hub.example:47800" 配对信息里给设备的地址（逗号分隔，可多个）；不写时用实际的监听地址
//	log_level = "info"               debug | info | warn | error
//	shutdown_timeout_seconds = 20    优雅关闭的总时限
//	secrets   = "keyring"            凭据（API Key）存在哪里：keyring（系统凭据存储，服务名前缀 com.amai.host）| file（<数据目录>/secrets，权限 0600）
//	keyring_prefix = "com.amai.host" 系统凭据存储里的服务名前缀；由启动方给出（App 的开发变体传 com.amai.host.dev，见 docs/switch-to-host.md）
//	inference、inference_token_file  已移除的内置本地推理服务（amai-inference）的地址与令牌：旧的配置文件里可能还有，读到时忽略
//	mcp_listen = "unix:/path"        对外 MCP 的监听：unix:<路径>（Windows 上是 pipe:<管道名>）| 127.0.0.1:<端口> | off；不写时与本机通道放在一起
//	backup_dir = "/path/to/backups"  备份的目录；不写时是 <数据目录>-backups；"off" 表示没有备份目录（定时与手动备份都不可用）。
//	                                 定时备份的开关在 Hub 的设置表里（backup.enabled），没有选过时：这里显式写了目录（或
//	                                 --backup-dir、AMAI_HUB_BACKUP_DIR）为开启，否则为关闭（docs §11.4）
//	backup_keep = 7                  保留最近几份备份（设置表里没有设置过份数时用它）
//	backup_interval_hours = 24       两份备份之间的间隔（设置表里没有设置过间隔时用它）
//	backup_after_erase = false       用户删除之后立即重新备份并删除更早的全部备份（默认关闭，见 docs §11.4 的 B7）

const (
	envConfig          = "AMAI_HUB_CONFIG"
	envDataDir         = "AMAI_HUB_DATA_DIR"
	envSocket          = "AMAI_HUB_SOCKET"
	envListen          = "AMAI_HUB_LISTEN"
	envAdvertise       = "AMAI_HUB_ADVERTISE"
	envLogLevel        = "AMAI_HUB_LOG_LEVEL"
	envShutdownTimeout = "AMAI_HUB_SHUTDOWN_TIMEOUT_SECONDS"
	envSecrets         = "AMAI_HUB_SECRETS"
	envKeyringPrefix   = "AMAI_HUB_KEYRING_PREFIX"
	// 已移除的内置推理服务：旧版本的 App 仍会设置它们，读到时忽略（见 ignoredInference）。
	envInference        = "AMAI_HUB_INFERENCE"
	envInferenceToken   = "AMAI_HUB_INFERENCE_TOKEN_FILE"
	envMCPListen        = "AMAI_HUB_MCP_LISTEN"
	envBackupDir        = "AMAI_HUB_BACKUP_DIR"
	envBackupKeep       = "AMAI_HUB_BACKUP_KEEP"
	envBackupInterval   = "AMAI_HUB_BACKUP_INTERVAL_HOURS"
	envBackupAfterErase = "AMAI_HUB_BACKUP_AFTER_ERASE"

	configFileName = "host.toml"
	// dataDirName：默认的数据目录名。**不是** "Amai"：~/Library/Application Support/Amai 是现有 Swift 应用的正式数据，
	// Hub 默认不去碰它。
	dataDirName = "Amai-Host"
	off         = "off"
)

// settings 是合并后的启动配置。
type settings struct {
	dataDir         string
	socket          string // 为空表示不开
	listen          string // 为空表示不开
	advertise       []string
	logLevel        slog.Level
	shutdownTimeout time.Duration
	adoptSwift      bool
	configFile      string

	secrets       string // keyring | file
	keyringPrefix string // 系统凭据存储的服务名前缀
	// ignoredInference：配置里还有已移除的内置推理服务的设置（忽略，启动时记一条日志）。
	ignoredInference bool
	mcpListen        string
	backupDir        string // 为空表示没有备份目录（定时与手动备份都不可用）
	// backupDirExplicit：备份目录是命令行、环境变量或配置文件显式给出的（不是缺省的 <数据目录>-backups）。
	// 这时定时备份缺省开启（独立形态保持原来的语义）；否则缺省关闭。设置表里选过以后以设置表为准。
	backupDirExplicit bool
	backupKeep        int
	backupInterval    time.Duration
	backupAfterErase  bool
}

// defaultDataDir 返回默认的数据目录：
// macOS ~/Library/Application Support/Amai-Host；Linux $XDG_DATA_HOME/amai-host 或 ~/.local/share/amai-host；
// Windows %LocalAppData%\Amai-Host。
func defaultDataDir(getenv func(string) string) (string, error) {
	home, err := os.UserHomeDir()
	if err != nil {
		return "", fmt.Errorf("cannot determine the home directory (set the data directory explicitly): %w", err)
	}
	switch runtime.GOOS {
	case "darwin":
		return filepath.Join(home, "Library", "Application Support", dataDirName), nil
	case "windows":
		if local := getenv("LocalAppData"); local != "" {
			return filepath.Join(local, dataDirName), nil
		}
		return filepath.Join(home, "AppData", "Local", dataDirName), nil
	default:
		if xdg := getenv("XDG_DATA_HOME"); xdg != "" {
			return filepath.Join(xdg, strings.ToLower(dataDirName)), nil
		}
		return filepath.Join(home, ".local", "share", strings.ToLower(dataDirName)), nil
	}
}

// parseConfigFile 解析配置文件的内容。不认识的键、重复的键、不合语法的行都是错误（带行号）。
func parseConfigFile(text string) (map[string]string, error) {
	known := map[string]bool{
		"data_dir": true, "socket": true, "listen": true, "advertise": true, "log_level": true, "shutdown_timeout_seconds": true,
		"secrets": true, "keyring_prefix": true, "inference": true, "inference_token_file": true, "mcp_listen": true,
		"backup_dir": true, "backup_keep": true, "backup_interval_hours": true, "backup_after_erase": true,
	}
	// Windows 上的编辑器与 PowerShell 可能在开头加字节序标记，或者存成 UTF-16。
	if strings.HasPrefix(text, "\xff\xfe") || strings.HasPrefix(text, "\xfe\xff") {
		return nil, errors.New("the file is encoded in UTF-16; save it as UTF-8")
	}
	text = strings.TrimPrefix(text, "\ufeff")
	values := map[string]string{}
	for i, line := range strings.Split(text, "\n") {
		number := i + 1
		line = strings.TrimSpace(strings.TrimSuffix(line, "\r"))
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		if strings.HasPrefix(line, "[") {
			return nil, fmt.Errorf("line %d: tables are not supported in the startup configuration", number)
		}
		key, raw, ok := strings.Cut(line, "=")
		if !ok {
			return nil, fmt.Errorf("line %d: expected `key = value`", number)
		}
		key, raw = strings.TrimSpace(key), strings.TrimSpace(raw)
		if !known[key] {
			return nil, fmt.Errorf("line %d: unknown key %q", number, key)
		}
		if _, dup := values[key]; dup {
			return nil, fmt.Errorf("line %d: key %q is set twice", number, key)
		}
		value, err := parseConfigValue(raw)
		if err != nil {
			return nil, fmt.Errorf("line %d: %w", number, err)
		}
		values[key] = value
	}
	return values, nil
}

// errEscape：双引号里的 Windows 路径要么读不出来（\U），要么悄悄变成别的字符（\n、\t）。没有一项配置需要控制字符，
// 遇到就当成这种写错的路径，不去建一个名字奇怪的目录。
var errEscape = errors.New(`the string is not valid: a backslash in double quotes starts an escape sequence (put Windows paths in single quotes, such as 'D:\Amai')`)

func parseConfigValue(raw string) (string, error) {
	if raw == "" {
		return "", errors.New("the value is missing")
	}
	switch raw[0] {
	case '"':
		// 基本字符串：到下一个没有被转义的引号为止，后面只能跟注释。
		for i := 1; i < len(raw); i++ {
			if raw[i] == '\\' {
				i++
				continue
			}
			if raw[i] == '"' {
				rest := strings.TrimSpace(raw[i+1:])
				if rest != "" && !strings.HasPrefix(rest, "#") {
					return "", errors.New("unexpected text after the string")
				}
				value, err := strconv.Unquote(raw[:i+1])
				if err != nil || strings.ContainsFunc(value, unicode.IsControl) {
					return "", errEscape
				}
				return value, nil
			}
		}
		return "", errors.New("the string is not terminated")
	case '\'':
		// 字面字符串：不处理转义。
		end := strings.IndexByte(raw[1:], '\'')
		if end < 0 {
			return "", errors.New("the string is not terminated")
		}
		rest := strings.TrimSpace(raw[end+2:])
		if rest != "" && !strings.HasPrefix(rest, "#") {
			return "", errors.New("unexpected text after the string")
		}
		return raw[1 : end+1], nil
	}
	if i := strings.IndexByte(raw, '#'); i >= 0 {
		raw = strings.TrimSpace(raw[:i])
	}
	if raw == "true" || raw == "false" {
		return raw, nil
	}
	if _, err := strconv.ParseInt(raw, 10, 64); err == nil {
		return raw, nil
	}
	return "", errors.New("the value must be a quoted string, an integer or a boolean")
}

func parseLogLevel(value string) (slog.Level, error) {
	switch strings.ToLower(value) {
	case "debug":
		return slog.LevelDebug, nil
	case "", "info":
		return slog.LevelInfo, nil
	case "warn", "warning":
		return slog.LevelWarn, nil
	case "error":
		return slog.LevelError, nil
	}
	return 0, fmt.Errorf("log level %q is not one of debug, info, warn, error", value)
}

// commonFlags 是各子命令共用的命令行选项。
type commonFlags struct {
	config, dataDir, socket, listen, advertise, logLevel string
	shutdownTimeout                                      int
	adoptSwift                                           bool
	mcpListen, backupDir                                 string
}

func (c *commonFlags) register(fs *flag.FlagSet, serve bool) {
	fs.StringVar(&c.config, "config", "", "配置文件的路径（默认：<默认数据目录>/"+configFileName+"，存在才读）")
	fs.StringVar(&c.dataDir, "data-dir", "", "数据目录")
	fs.StringVar(&c.socket, "socket", "", "本机通道的端点：Unix socket 的路径，Windows 上是管道名；off 表示不开（默认：<数据目录>/host.sock，或由数据目录算出的管道名）")
	if serve {
		fs.StringVar(&c.listen, "listen", "", "TLS 的监听地址，如 127.0.0.1:47800；off 表示不开（默认不开）")
		fs.StringVar(&c.advertise, "advertise", "", "配对信息里给设备的地址，逗号分隔")
		fs.StringVar(&c.logLevel, "log-level", "", "日志级别：debug | info | warn | error")
		fs.IntVar(&c.shutdownTimeout, "shutdown-timeout", 0, "优雅关闭的总时限（秒）")
		fs.BoolVar(&c.adoptSwift, "adopt-swift-database", false,
			"数据目录里是 Swift 应用的数据库时原地接管：先备份（数据库快照、图像、墓碑日志、记忆目录）、演练、核对，失败时恢复到接管前。要求 Swift 应用已退出；不带这个标志时拒绝启动")
		fs.StringVar(&c.mcpListen, "mcp-listen", "", "对外 MCP 的监听：unix:<路径>（Windows 上是 pipe:<管道名>）| 127.0.0.1:<端口> | off")
		fs.StringVar(&c.backupDir, "backup-dir", "", "备份目录；显式给出时定时备份缺省开启；off 表示没有备份目录（默认：<数据目录>-backups，定时备份缺省关闭）")
	}
}

// resolveSettings 合并三层配置：文件 → 环境变量 → 命令行。任何一层读不出来都返回错误。
func resolveSettings(flags commonFlags, getenv func(string) string) (settings, error) {
	var out settings
	fallbackDir, fallbackErr := defaultDataDir(getenv)

	// 配置文件：显式给出的必须存在；默认位置的存在才读。
	file := flags.config
	if file == "" {
		file = getenv(envConfig)
	}
	explicit := file != ""
	if !explicit && fallbackErr == nil {
		file = filepath.Join(fallbackDir, configFileName)
	}
	values := map[string]string{}
	if file != "" {
		data, err := os.ReadFile(file)
		switch {
		case err == nil:
			values, err = parseConfigFile(string(data))
			if err != nil {
				return out, fmt.Errorf("configuration file %s: %w", file, err)
			}
			out.configFile = file
		case errors.Is(err, os.ErrNotExist) && !explicit:
		default:
			return out, fmt.Errorf("configuration file %s: %w", file, err)
		}
	}
	// pick 取一项配置：命令行 > 环境变量 > 文件。
	pick := func(flagValue, env, key string) string {
		if flagValue != "" {
			return flagValue
		}
		if v := getenv(env); v != "" {
			return v
		}
		return values[key]
	}

	out.dataDir = pick(flags.dataDir, envDataDir, "data_dir")
	if out.dataDir == "" {
		if fallbackErr != nil {
			return out, fallbackErr
		}
		out.dataDir = fallbackDir
	}
	abs, err := filepath.Abs(out.dataDir)
	if err != nil {
		return out, fmt.Errorf("data directory: %w", err)
	}
	out.dataDir = abs

	switch socket := pick(flags.socket, envSocket, "socket"); socket {
	case "":
		out.socket = localipc.Default(out.dataDir)
	case off:
	default:
		if out.socket, err = localipc.Resolve(socket); err != nil {
			return out, fmt.Errorf("socket: %w", err)
		}
	}
	if listen := pick(flags.listen, envListen, "listen"); listen != "" && listen != off {
		out.listen = listen
	}
	for _, address := range strings.Split(pick(flags.advertise, envAdvertise, "advertise"), ",") {
		if address = strings.TrimSpace(address); address != "" {
			out.advertise = append(out.advertise, address)
		}
	}
	if out.logLevel, err = parseLogLevel(pick(flags.logLevel, envLogLevel, "log_level")); err != nil {
		return out, err
	}
	timeout := ""
	if flags.shutdownTimeout != 0 {
		timeout = strconv.Itoa(flags.shutdownTimeout)
	}
	out.shutdownTimeout = 20 * time.Second
	if value := pick(timeout, envShutdownTimeout, "shutdown_timeout_seconds"); value != "" {
		seconds, err := strconv.Atoi(value)
		if err != nil || seconds < 1 || seconds > 3600 {
			return out, fmt.Errorf("shutdown timeout %q is not a number of seconds between 1 and 3600", value)
		}
		out.shutdownTimeout = time.Duration(seconds) * time.Second
	}
	out.adoptSwift = flags.adoptSwift

	switch out.secrets = pick("", envSecrets, "secrets"); out.secrets {
	case "":
		out.secrets = "keyring"
	case "keyring", "file":
	default:
		return out, fmt.Errorf("secrets %q is not one of keyring, file", out.secrets)
	}
	// 前缀只由启动方给出（环境变量或配置文件），Hub 自己不推导实例：缺省是正式安装的 com.amai.host。
	out.keyringPrefix = pick("", envKeyringPrefix, "keyring_prefix")
	if out.keyringPrefix == "" {
		out.keyringPrefix = defaultKeyringPrefix
	}
	if !validKeyringPrefix(out.keyringPrefix) {
		return out, fmt.Errorf("keyring_prefix %q must be 1–128 letters, digits, '.', '-' or '_'", out.keyringPrefix)
	}
	if inference := pick("", envInference, "inference"); (inference != "" && inference != off) || pick("", envInferenceToken, "inference_token_file") != "" {
		out.ignoredInference = true
	}
	out.mcpListen = pick(flags.mcpListen, envMCPListen, "mcp_listen")
	switch dir := pick(flags.backupDir, envBackupDir, "backup_dir"); dir {
	case "":
		out.backupDir = out.dataDir + "-backups"
	case off:
	default:
		if out.backupDir, err = filepath.Abs(dir); err != nil {
			return out, fmt.Errorf("backup directory: %w", err)
		}
		out.backupDirExplicit = true
	}
	out.backupKeep = 7
	if value := pick("", envBackupKeep, "backup_keep"); value != "" {
		n, err := strconv.Atoi(value)
		if err != nil || n < 1 || n > 1000 {
			return out, fmt.Errorf("backup_keep %q is not a number between 1 and 1000", value)
		}
		out.backupKeep = n
	}
	out.backupInterval = 24 * time.Hour
	if value := pick("", envBackupInterval, "backup_interval_hours"); value != "" {
		n, err := strconv.Atoi(value)
		if err != nil || n < 1 || n > 24*365 {
			return out, fmt.Errorf("backup_interval_hours %q is not a number of hours between 1 and 8760", value)
		}
		out.backupInterval = time.Duration(n) * time.Hour
	}
	if value := pick("", envBackupAfterErase, "backup_after_erase"); value != "" {
		b, err := strconv.ParseBool(value)
		if err != nil {
			return out, fmt.Errorf("backup_after_erase %q is not true or false", value)
		}
		out.backupAfterErase = b
	}
	return out, nil
}

// validKeyringPrefix：服务名前缀只允许字母、数字与 `.-_`，最长 128。它会成为钥匙串条目服务名的一部分。
func validKeyringPrefix(prefix string) bool {
	if prefix == "" || len(prefix) > 128 {
		return false
	}
	for _, r := range prefix {
		switch {
		case r >= 'a' && r <= 'z', r >= 'A' && r <= 'Z', r >= '0' && r <= '9', r == '.', r == '-', r == '_':
		default:
			return false
		}
	}
	return true
}
