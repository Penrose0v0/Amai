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

	"github.com/Penrose0v0/Amai/host/internal/app"
)

// 启动配置（docs/host-client-architecture.md §7.7）：文件 + 环境变量 + 命令行，后者覆盖前者。启动时读一次。
// 读不出来（文件语法错、不认识的键、取值不合法）时拒绝启动并说明原因：不回退默认值，也不重写文件。
//
// 文件是 TOML 的一个子集：顶层的 `键 = 值`，值是带引号的字符串、整数或布尔值；`#` 开头的是注释。
// 没有表、数组与多行字符串——启动配置只有几项，不为它引入一个 TOML 库。
//
//	data_dir  = "/path/to/data"      数据目录
//	socket    = "/path/to/host.sock" Unix socket 的路径；"off" 表示不开；不写时是 <数据目录>/host.sock
//	listen    = "127.0.0.1:47800"    TLS 的监听地址；不写或 "off" 表示不开
//	advertise = "host.example:47800" 配对信息里给设备的地址（逗号分隔，可多个）；不写时用实际的监听地址
//	log_level = "info"               debug | info | warn | error
//	shutdown_timeout_seconds = 20    优雅关闭的总时限

const (
	envConfig          = "AMAI_HOST_CONFIG"
	envDataDir         = "AMAI_HOST_DATA_DIR"
	envSocket          = "AMAI_HOST_SOCKET"
	envListen          = "AMAI_HOST_LISTEN"
	envAdvertise       = "AMAI_HOST_ADVERTISE"
	envLogLevel        = "AMAI_HOST_LOG_LEVEL"
	envShutdownTimeout = "AMAI_HOST_SHUTDOWN_TIMEOUT_SECONDS"

	configFileName = "host.toml"
	// dataDirName：默认的数据目录名。**不是** "Amai"：~/Library/Application Support/Amai 是现有 Swift 应用的正式数据，
	// Host 默认不去碰它。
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
	}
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
				if err != nil {
					return "", errors.New("the string is not valid")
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
}

func (c *commonFlags) register(fs *flag.FlagSet, serve bool) {
	fs.StringVar(&c.config, "config", "", "配置文件的路径（默认：<默认数据目录>/"+configFileName+"，存在才读）")
	fs.StringVar(&c.dataDir, "data-dir", "", "数据目录")
	fs.StringVar(&c.socket, "socket", "", "Unix socket 的路径；off 表示不开（默认：<数据目录>/"+app.DefaultSocketName+"）")
	if serve {
		fs.StringVar(&c.listen, "listen", "", "TLS 的监听地址，如 127.0.0.1:47800；off 表示不开（默认不开）")
		fs.StringVar(&c.advertise, "advertise", "", "配对信息里给设备的地址，逗号分隔")
		fs.StringVar(&c.logLevel, "log-level", "", "日志级别：debug | info | warn | error")
		fs.IntVar(&c.shutdownTimeout, "shutdown-timeout", 0, "优雅关闭的总时限（秒）")
		fs.BoolVar(&c.adoptSwift, "adopt-swift-database", false,
			"数据目录里是 Swift 应用的数据库时允许原地接管。接管前必须已经停掉 Swift 应用并备份；不带这个标志时拒绝启动")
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
		out.socket = filepath.Join(out.dataDir, app.DefaultSocketName)
	case off:
	default:
		if out.socket, err = filepath.Abs(socket); err != nil {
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
	return out, nil
}
