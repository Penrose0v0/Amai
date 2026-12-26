package main

import (
	"bytes"
	"log/slog"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/localipc"
)

func env(values map[string]string) func(string) string {
	return func(key string) string { return values[key] }
}

// isolate 把家目录指到一个临时目录：测试不读、不写真实的用户目录。
func isolate(t *testing.T) string {
	t.Helper()
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("USERPROFILE", home)
	return home
}

// 默认的数据目录不是 Swift 应用的 ~/Library/Application Support/Amai。
func TestDefaults_TheDataDirectoryIsNotTheSwiftAppsDirectory(t *testing.T) {
	home := isolate(t)
	cfg, err := resolveSettings(commonFlags{}, env(nil))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.HasPrefix(cfg.dataDir, home) {
		t.Fatalf("data directory %q is outside the home directory", cfg.dataDir)
	}
	if base := filepath.Base(cfg.dataDir); strings.EqualFold(base, "Amai") || !strings.Contains(strings.ToLower(base), "amai-host") {
		t.Fatalf("default data directory %q", cfg.dataDir)
	}
	if runtime.GOOS == "darwin" && cfg.dataDir != filepath.Join(home, "Library", "Application Support", "Amai-Host") {
		t.Fatalf("default data directory on macOS: %q", cfg.dataDir)
	}
	if cfg.socket != localipc.Default(cfg.dataDir) || cfg.listen != "" || cfg.logLevel != slog.LevelInfo ||
		cfg.shutdownTimeout != 20*time.Second || cfg.adoptSwift {
		t.Fatalf("defaults %+v", cfg)
	}
}

// 文件 < 环境变量 < 命令行。
func TestPrecedence_FlagsOverrideEnvironmentOverridesFile(t *testing.T) {
	isolate(t)
	dir := t.TempDir()
	file := filepath.Join(dir, "host.toml")
	directory := func(name string) string { return filepath.Join(dir, "from", name) }
	endpoint := localipc.Default(directory("socket"))
	content := `# 启动配置
data_dir = '` + directory("file") + `'
socket = '` + endpoint + `'   # 行尾注释
listen = '127.0.0.1:1111'
advertise = "a.example:1, b.example:2"
log_level = "debug"
shutdown_timeout_seconds = 7
`
	if err := os.WriteFile(file, []byte(content), 0o600); err != nil {
		t.Fatal(err)
	}
	fromFile, err := resolveSettings(commonFlags{config: file}, env(nil))
	if err != nil {
		t.Fatal(err)
	}
	if fromFile.dataDir != directory("file") || fromFile.socket != endpoint || fromFile.listen != "127.0.0.1:1111" ||
		len(fromFile.advertise) != 2 || fromFile.advertise[1] != "b.example:2" || fromFile.logLevel != slog.LevelDebug ||
		fromFile.shutdownTimeout != 7*time.Second || fromFile.configFile != file {
		t.Fatalf("from file: %+v", fromFile)
	}

	environment := map[string]string{
		envConfig: file, envDataDir: directory("env"), envListen: "127.0.0.1:2222", envLogLevel: "warn", envShutdownTimeout: "9",
	}
	fromEnv, err := resolveSettings(commonFlags{}, env(environment))
	if err != nil {
		t.Fatal(err)
	}
	if fromEnv.dataDir != directory("env") || fromEnv.socket != endpoint || fromEnv.listen != "127.0.0.1:2222" ||
		fromEnv.logLevel != slog.LevelWarn || fromEnv.shutdownTimeout != 9*time.Second {
		t.Fatalf("from env: %+v", fromEnv)
	}

	fromFlags, err := resolveSettings(commonFlags{dataDir: directory("flag"), socket: "off", listen: "off", logLevel: "error", shutdownTimeout: 3}, env(environment))
	if err != nil {
		t.Fatal(err)
	}
	if fromFlags.dataDir != directory("flag") || fromFlags.socket != "" || fromFlags.listen != "" ||
		fromFlags.logLevel != slog.LevelError || fromFlags.shutdownTimeout != 3*time.Second {
		t.Fatalf("from flags: %+v", fromFlags)
	}
}

// Windows 的编辑器在开头加的字节序标记与行尾的回车不影响读取。
func TestConfigFile_AcceptsAByteOrderMarkAndCRLF(t *testing.T) {
	values, err := parseConfigFile("\ufeff# 启动配置\r\ndata_dir = 'D:\\new\\Amai'\r\nlog_level = \"warn\"\r\n")
	if err != nil {
		t.Fatal(err)
	}
	if values["data_dir"] != `D:\new\Amai` || values["log_level"] != "warn" {
		t.Fatalf("values = %q", values)
	}
}

// 钥匙串前缀：缺省是正式安装的 com.amai.host；启动方（App 的开发变体）经环境变量或配置文件换掉它；不合法的拒绝。
func TestKeyringPrefix_DefaultsToTheOfficialPrefixAndIsSetByTheLauncher(t *testing.T) {
	isolate(t)
	cfg, err := resolveSettings(commonFlags{}, env(nil))
	if err != nil {
		t.Fatal(err)
	}
	if cfg.keyringPrefix != "com.amai.host" {
		t.Fatalf("default keyring prefix %q", cfg.keyringPrefix)
	}
	fromEnv, err := resolveSettings(commonFlags{}, env(map[string]string{envKeyringPrefix: "com.amai.host.dev"}))
	if err != nil {
		t.Fatal(err)
	}
	if fromEnv.keyringPrefix != "com.amai.host.dev" {
		t.Fatalf("keyring prefix from the environment %q", fromEnv.keyringPrefix)
	}
	file := filepath.Join(t.TempDir(), "host.toml")
	if err := os.WriteFile(file, []byte("keyring_prefix = \"com.example.hub\"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	fromFile, err := resolveSettings(commonFlags{config: file}, env(nil))
	if err != nil {
		t.Fatal(err)
	}
	if fromFile.keyringPrefix != "com.example.hub" {
		t.Fatalf("keyring prefix from the file %q", fromFile.keyringPrefix)
	}
	for _, bad := range []string{"has space", "a/b", strings.Repeat("x", 129)} {
		if _, err := resolveSettings(commonFlags{}, env(map[string]string{envKeyringPrefix: bad})); err == nil || !strings.Contains(err.Error(), "keyring_prefix") {
			t.Errorf("keyring prefix %q: got %v", bad, err)
		}
	}
}

// 读不出来的配置：拒绝，并说明原因；不回退默认值。
func TestInvalidConfiguration_IsRefusedWithAReason(t *testing.T) {
	isolate(t)
	dir := t.TempDir()
	write := func(content string) string {
		file := filepath.Join(dir, "host.toml")
		if err := os.WriteFile(file, []byte(content), 0o600); err != nil {
			t.Fatal(err)
		}
		return file
	}
	cases := map[string]string{
		"data_dir = /no/quotes\n":            "line 1",
		"data_dir = \"a\"\nunknown = 1\n":    "unknown key",
		"data_dir = \"a\"\ndata_dir=\"b\"":   "set twice",
		"[server]\nlisten = \"x\"\n":         "tables are not supported",
		"data_dir \"a\"\n":                   "key = value",
		"data_dir = \"unterminated\n":        "not terminated",
		"log_level = \"loud\"\n":             "log level",
		"shutdown_timeout_seconds = 0\n":     "shutdown timeout",
		"data_dir = \"a\" trailing\n":        "unexpected text",
		"shutdown_timeout_seconds = 99999\n": "shutdown timeout",
		// 双引号里的 Windows 路径：前两个是合法的转义，得到的却是换行与制表符。
		`data_dir = "D:\new"`:   "single quotes",
		`data_dir = "D:\tmp"`:   "single quotes",
		`data_dir = "C:\Users"`: "single quotes",
		"\xff\xfed\x00a\x00":    "UTF-16",
	}
	for content, want := range cases {
		_, err := resolveSettings(commonFlags{config: write(content)}, env(nil))
		if err == nil || !strings.Contains(err.Error(), want) {
			t.Errorf("config %q: got %v, want an error mentioning %q", content, err, want)
		}
	}
	// 显式给出的配置文件必须存在。
	if _, err := resolveSettings(commonFlags{config: filepath.Join(dir, "missing.toml")}, env(nil)); err == nil {
		t.Fatal("a missing explicit configuration file was ignored")
	}
	if _, err := resolveSettings(commonFlags{logLevel: "verbose"}, env(nil)); err == nil {
		t.Fatal("an invalid log level flag was accepted")
	}

	// 命令行：配置读不出来时 serve 以用法错误退出，不启动。
	var stderr bytes.Buffer
	if exit := run([]string{"serve", "--config", write("nonsense")}, &stderr, &stderr, env(nil)); exit != 2 || !strings.Contains(stderr.String(), "拒绝启动") {
		t.Fatalf("serve with a broken configuration: exit %d, %s", exit, stderr.String())
	}
}

func TestCommandLine_VersionUsageAndUnknownCommands(t *testing.T) {
	isolate(t)
	var stdout, stderr bytes.Buffer
	if exit := run([]string{"version"}, &stdout, &stderr, env(nil)); exit != 0 || !strings.Contains(stdout.String(), "amai-hub ") ||
		!strings.Contains(stdout.String(), "protocol 1") {
		t.Fatalf("version: exit %d, %q", exit, stdout.String())
	}
	stdout.Reset()
	if exit := run(nil, &stdout, &stderr, env(nil)); exit != 2 || !strings.Contains(stderr.String(), "serve") {
		t.Fatalf("no command: exit %d", exit)
	}
	stderr.Reset()
	if exit := run([]string{"frobnicate"}, &stdout, &stderr, env(nil)); exit != 2 {
		t.Fatalf("unknown command: exit %d", exit)
	}
	stderr.Reset()
	if exit := run([]string{"serve", "extra"}, &stdout, &stderr, env(nil)); exit != 2 {
		t.Fatalf("stray argument: exit %d", exit)
	}
	// pair / doctor 在 Hub 没有运行时说明原因并以失败退出，不创建任何东西。
	dir := filepath.Join(t.TempDir(), "nothing-here")
	for _, command := range []string{"pair", "doctor"} {
		stderr.Reset()
		if exit := run([]string{command, "--data-dir", dir}, &stdout, &stderr, env(nil)); exit != 1 || stderr.Len() == 0 {
			t.Fatalf("%s without a running hub: exit %d, %q", command, exit, stderr.String())
		}
	}
	if _, err := os.Stat(dir); err == nil {
		t.Fatal("pair/doctor created the data directory")
	}
}

// 备份目录只表示位置。显式给出（命令行、环境变量、配置文件）时定时备份缺省开启（独立形态原来的语义）；
// 缺省的 <数据目录>-backups（一体形态：监管器不传）缺省关闭；off 没有备份目录。
func TestBackupDirectory_ExplicitMeansScheduledBackupsByDefault(t *testing.T) {
	isolate(t)
	data := t.TempDir()
	implicit, err := resolveSettings(commonFlags{dataDir: data}, env(nil))
	if err != nil {
		t.Fatal(err)
	}
	if implicit.backupDir != data+"-backups" || implicit.backupDirExplicit || implicit.backupKeep != 7 || implicit.backupInterval != 24*time.Hour {
		t.Fatalf("implicit: %+v", implicit)
	}
	explicitDir := filepath.Join(t.TempDir(), "backups")
	file := filepath.Join(t.TempDir(), "host.toml")
	if err := os.WriteFile(file, []byte("backup_dir = '"+explicitDir+"'\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	for name, flags := range map[string]commonFlags{
		"flag": {dataDir: data, backupDir: explicitDir},
		"file": {dataDir: data, config: file},
	} {
		cfg, err := resolveSettings(flags, env(nil))
		if err != nil || cfg.backupDir != explicitDir || !cfg.backupDirExplicit {
			t.Fatalf("%s: %+v %v", name, cfg, err)
		}
	}
	fromEnv, err := resolveSettings(commonFlags{dataDir: data}, env(map[string]string{envBackupDir: explicitDir}))
	if err != nil || !fromEnv.backupDirExplicit {
		t.Fatalf("env: %+v %v", fromEnv, err)
	}
	none, err := resolveSettings(commonFlags{dataDir: data, backupDir: "off"}, env(nil))
	if err != nil || none.backupDir != "" || none.backupDirExplicit {
		t.Fatalf("off: %+v %v", none, err)
	}
}
