package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/Penrose0v0/Amai/host/internal/app"
	"github.com/Penrose0v0/Amai/host/internal/backup"
	"github.com/Penrose0v0/Amai/host/internal/llm/inference"
	"github.com/Penrose0v0/Amai/host/internal/mcpserver"
	"github.com/Penrose0v0/Amai/host/internal/secrets"
)

// MARK: serve 用到的依赖

// defaultKeyringPrefix 是 Host 在系统凭据存储里的服务名前缀的缺省（正式安装）。与 Swift 应用（com.amai.app）分开：两个进程不争用同一个条目
// （这个实现写入的条目 Swift 读不出原文，见 secrets/keyring.go）。启动方可以用 keyring_prefix / AMAI_HOST_KEYRING_PREFIX 换掉它
// （App 的开发变体用 com.amai.host.dev，与正式安装的条目互不相干）。
const defaultKeyringPrefix = "com.amai.host"

// lazySecrets 在第一次用到时才打开凭据存储：没有用到 API Key 的 Host（本机模型、测试）从不访问系统凭据存储。
type lazySecrets struct {
	once  sync.Once
	open  func() secrets.Store
	store secrets.Store
}

func (l *lazySecrets) get() secrets.Store {
	l.once.Do(func() { l.store = l.open() })
	return l.store
}

func (l *lazySecrets) Get(name string) ([]byte, error)    { return l.get().Get(name) }
func (l *lazySecrets) Set(name string, data []byte) error { return l.get().Set(name, data) }
func (l *lazySecrets) Delete(name string) error           { return l.get().Delete(name) }

func openSecrets(cfg settings, logger *slog.Logger) secrets.Store {
	fallback := filepath.Join(cfg.dataDir, "secrets")
	if cfg.secrets == "file" {
		return secrets.NewFile(fallback)
	}
	return &lazySecrets{open: func() secrets.Store {
		store, usingFile := secrets.Open(cfg.keyringPrefix, fallback)
		if usingFile {
			logger.Warn("no system credential store; secrets are kept in files with mode 0600")
		}
		return store
	}}
}

// inferenceConfig 解析推理服务的地址：unix:<路径> 或回环的 host:port（跨设备的推理服务需要先有传输加密，这里不接受）。
func inferenceConfig(cfg settings) (*app.InferenceConfig, error) {
	if cfg.inference == "" {
		return nil, nil
	}
	var endpoint inference.Endpoint
	if path, ok := strings.CutPrefix(cfg.inference, "unix:"); ok {
		if !filepath.IsAbs(path) {
			return nil, fmt.Errorf("inference socket path %q must be absolute", path)
		}
		endpoint = inference.UnixSocket(path)
	} else {
		host, portText, err := net.SplitHostPort(cfg.inference)
		if err != nil {
			return nil, fmt.Errorf("inference address %q: %w", cfg.inference, err)
		}
		port, err := strconv.Atoi(portText)
		if err != nil || port < 1 || port > 65535 {
			return nil, fmt.Errorf("inference address %q: bad port", cfg.inference)
		}
		endpoint = inference.TCP(host, port)
		if !endpoint.IsOnDevice() {
			return nil, fmt.Errorf("inference address %q is not on this machine; only unix sockets and loopback addresses are supported", cfg.inference)
		}
	}
	token := ""
	if cfg.inferenceTokenFile != "" {
		data, err := os.ReadFile(cfg.inferenceTokenFile)
		if err != nil {
			return nil, fmt.Errorf("inference token file: %w", err)
		}
		token = strings.TrimSpace(string(data))
	}
	return &app.InferenceConfig{Endpoint: endpoint, Token: token}, nil
}

// MARK: mcp（stdio 薄转发）

// runMCP 是外部 Agent 以子进程启动的入口：stdin / stdout 上的 MCP 帧逐条转发到运行中的 Host 的对外 MCP 端点。
// 不打开数据库、不读模型配置、不调用模型。端点没有给出时，从数据目录里运行中的 Host 写下的运行信息取。
func runMCP(args []string, stdin io.Reader, stdout, stderr io.Writer, getenv func(string) string) int {
	onDemand, args, err := splitOnDemandArgs(args)
	if err != nil {
		fmt.Fprintf(stderr, "amai-host mcp: %v\n", err)
		return 2
	}
	var starter *hostStarter
	if onDemand.enabled {
		// App 没有运行时自己把 Host 起来（ondemand.go）。数据目录与 serve 相同的解析（AMAI_HOST_DATA_DIR 或默认位置）。
		cfg, err := resolveSettings(commonFlags{}, getenv)
		if err != nil {
			fmt.Fprintf(stderr, "amai-host mcp: %v\n", err)
			return 2
		}
		onDemand.dataDir = cfg.dataDir
		if onDemand.socket == "" {
			onDemand.socket = cfg.socket
		}
		self, err := os.Executable()
		if err != nil || onDemand.socket == "" {
			fmt.Fprintln(stderr, "amai-host mcp: --start-host needs the host socket and this program's path")
			return 2
		}
		starter = &hostStarter{opts: onDemand, self: self, stderr: stderr}
		if _, err := starter.ensure(context.Background(), 2*time.Minute); err != nil {
			fmt.Fprintf(stderr, "amai-host mcp: could not start Amai's host: %v\n", err)
		}
	}
	lookup := getenv
	if getenv(mcpserver.EnvForwardURL) == "" && !hasArg(args, "--url") {
		// 数据目录：AMAI_HOST_DATA_DIR 或默认位置（与 serve 相同的解析）。
		if cfg, err := resolveSettings(commonFlags{}, getenv); err == nil {
			if info, err := app.ReadRuntimeInfo(cfg.dataDir); err == nil && info.MCP != "" {
				lookup = func(key string) string {
					if key == mcpserver.EnvForwardURL {
						return info.MCP
					}
					return getenv(key)
				}
			}
		}
	}
	opts, err := mcpserver.ForwardOptionsFromArgs(args, lookup)
	if err != nil {
		fmt.Fprintf(stderr, "amai-host mcp: %v\n", err)
		return 2
	}
	opts.Stderr = stderr
	if starter != nil {
		opts.Reconnect = func(ctx context.Context) (string, error) { return starter.ensure(ctx, time.Minute) }
	}
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	if err := mcpserver.Forward(ctx, stdin, stdout, opts); err != nil {
		fmt.Fprintf(stderr, "amai-host mcp: %v\n", err)
		return 1
	}
	return 0
}

func hasArg(args []string, name string) bool {
	for _, a := range args {
		if a == name || strings.HasPrefix(a, name+"=") {
			return true
		}
	}
	return false
}

// MARK: mcp-token

// runMCPToken 经本机 socket 调运行中的 Host 的管理端点（选这一种：令牌的签发与吊销要立即对运行中的 MCP 生效，
// 而 Host 停着时没有人用令牌；直接操作数据目录还要与运行中的 Host 争锁）。
//
//	amai-host mcp-token issue --client <名称> [--out <文件>]
//	amai-host mcp-token list
//	amai-host mcp-token revoke <标识>
func runMCPToken(args []string, stdout, stderr io.Writer, getenv func(string) string) int {
	if len(args) == 0 {
		fmt.Fprintln(stderr, "用法：amai-host mcp-token issue --client <名称> [--out <文件>] | list | revoke <标识>")
		return 2
	}
	action, rest := args[0], args[1:]
	client, out, asJSON := "", "", false
	var positional []string
	flags, ok := parseFlagsWithArgs("mcp-token "+action, rest, stderr, func(fs *flag.FlagSet) {
		if action == "issue" {
			fs.StringVar(&client, "client", "", "客户端名（1–64 个字母、数字与 -_.）：它是授权表里的主体名 external:mcp:<名称>")
			fs.StringVar(&out, "out", "", "把令牌写进这个文件（权限 0600）而不是打印出来")
		}
		fs.BoolVar(&asJSON, "json", false, "以 JSON 输出")
	}, &positional)
	if !ok {
		return 2
	}
	cfg, err := resolveSettings(flags, getenv)
	if err != nil {
		fmt.Fprintf(stderr, "amai-host: 配置读不出来：%v\n", err)
		return 2
	}
	local, err := newLocalClient(cfg)
	if err != nil {
		fmt.Fprintf(stderr, "amai-host mcp-token: %v（签发与吊销需要 Host 在运行）\n", err)
		return 1
	}
	switch action {
	case "issue":
		if client == "" || len(positional) > 0 {
			fmt.Fprintln(stderr, "amai-host mcp-token issue: 需要 --client <名称>")
			return 2
		}
		body, _ := json.Marshal(map[string]string{"client": client})
		var issued app.IssuedMCPToken
		if err := local.call(http.MethodPost, "/v1/admin/mcp-tokens", strings.NewReader(string(body)), &issued); err != nil {
			fmt.Fprintf(stderr, "amai-host mcp-token issue: %v\n", err)
			return 1
		}
		if out != "" {
			if err := writePrivateFile(out, issued.Token+"\n"); err != nil {
				fmt.Fprintf(stderr, "amai-host mcp-token issue: %v\n", err)
				return 1
			}
			issued.Token = ""
		}
		if asJSON {
			encoded, _ := json.MarshalIndent(issued, "", "  ")
			fmt.Fprintln(stdout, string(encoded))
			return 0
		}
		fmt.Fprintf(stdout, "已为 %s 签发令牌（标识 %s）。\n", issued.Client, issued.ID)
		if out != "" {
			fmt.Fprintf(stdout, "令牌已写入 %s。\n", out)
		} else {
			fmt.Fprintf(stdout, "令牌（只显示这一次）：%s\n", issued.Token)
		}
		if issued.URL != "" {
			fmt.Fprintf(stdout, "外部 Agent 的启动命令：amai-host mcp --url %s --token-file <令牌文件>\n", issued.URL)
		}
		return 0
	case "list":
		var tokens []app.MCPTokenView
		if err := local.call(http.MethodGet, "/v1/admin/mcp-tokens", nil, &tokens); err != nil {
			fmt.Fprintf(stderr, "amai-host mcp-token list: %v\n", err)
			return 1
		}
		if asJSON {
			encoded, _ := json.MarshalIndent(tokens, "", "  ")
			fmt.Fprintln(stdout, string(encoded))
			return 0
		}
		for _, t := range tokens {
			state := "有效"
			if t.RevokedAt != nil {
				state = "已吊销 " + t.RevokedAt.Local().Format(time.RFC3339)
			}
			fmt.Fprintf(stdout, "%s  %s  签发于 %s  %s\n", t.ID, t.Client, t.CreatedAt.Local().Format(time.RFC3339), state)
		}
		return 0
	case "revoke":
		if len(positional) != 1 {
			fmt.Fprintln(stderr, "amai-host mcp-token revoke: 需要令牌的标识")
			return 2
		}
		var result map[string]bool
		if err := local.call(http.MethodDelete, "/v1/admin/mcp-tokens/"+positional[0], nil, &result); err != nil {
			fmt.Fprintf(stderr, "amai-host mcp-token revoke: %v\n", err)
			return 1
		}
		fmt.Fprintln(stdout, "已吊销（立即生效）。")
		return 0
	default:
		fmt.Fprintf(stderr, "amai-host mcp-token: 不认识的操作 %q（issue | list | revoke）\n", action)
		return 2
	}
}

// parseFlagsWithArgs 与 parseFlags 相同，但允许位置参数（收进 positional）。
func parseFlagsWithArgs(name string, args []string, stderr io.Writer, extra func(*flag.FlagSet), positional *[]string) (commonFlags, bool) {
	var flags commonFlags
	fs := flag.NewFlagSet("amai-host "+name, flag.ContinueOnError)
	fs.SetOutput(stderr)
	flags.register(fs, false)
	if extra != nil {
		extra(fs)
	}
	// 位置参数可以出现在选项之前或之后。
	for len(args) > 0 {
		if err := fs.Parse(args); err != nil {
			return flags, false
		}
		args = fs.Args()
		if len(args) == 0 {
			break
		}
		*positional = append(*positional, args[0])
		args = args[1:]
	}
	return flags, true
}

func writePrivateFile(path, content string) error {
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return err
	}
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, []byte(content), 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}

// MARK: settings（契约里还没有的 Host 设置）

// runSettings 读或改 MCP 总开关与 Host 本机的导出目录（经运行中的 Host 的管理端点）。
//
//	amai-host settings [--mcp on|off] [--export-dir <绝对路径>|off]
func runSettings(args []string, stdout, stderr io.Writer, getenv func(string) string) int {
	mcp, exportDir, backupSwitch, asJSON := "", "", "", false
	flags, ok := parseFlags("settings", args, stderr, false, func(fs *flag.FlagSet) {
		fs.StringVar(&mcp, "mcp", "", "对外 MCP 的总开关：on | off")
		fs.StringVar(&exportDir, "export-dir", "", "Host 本机定时导出 Markdown 的目录（绝对路径）；off 表示不在 Host 本机导出")
		fs.StringVar(&backupSwitch, "backup", "", "定时备份：on | off（手动备份不受影响）")
		fs.BoolVar(&asJSON, "json", false, "以 JSON 输出")
	})
	if !ok {
		return 2
	}
	cfg, err := resolveSettings(flags, getenv)
	if err != nil {
		fmt.Fprintf(stderr, "amai-host: 配置读不出来：%v\n", err)
		return 2
	}
	local, err := newLocalClient(cfg)
	if err != nil {
		fmt.Fprintf(stderr, "amai-host settings: %v\n", err)
		return 1
	}
	var view app.HostSettingsView
	if mcp == "" && exportDir == "" && backupSwitch == "" {
		if err := local.call(http.MethodGet, "/v1/admin/host-settings", nil, &view); err != nil {
			fmt.Fprintf(stderr, "amai-host settings: %v\n", err)
			return 1
		}
	} else {
		var patch app.HostSettingsPatch
		switch mcp {
		case "":
		case "on", "off":
			enabled := mcp == "on"
			patch.MCPEnabled = &enabled
		default:
			fmt.Fprintln(stderr, "amai-host settings: --mcp 只能是 on 或 off")
			return 2
		}
		switch backupSwitch {
		case "":
		case "on", "off":
			enabled := backupSwitch == "on"
			patch.BackupEnabled = &enabled
		default:
			fmt.Fprintln(stderr, "amai-host settings: --backup 只能是 on 或 off")
			return 2
		}
		switch exportDir {
		case "":
		case off:
			empty := ""
			patch.MemoryExportDirectory = &empty
		default:
			abs, err := filepath.Abs(exportDir)
			if err != nil {
				fmt.Fprintf(stderr, "amai-host settings: %v\n", err)
				return 2
			}
			patch.MemoryExportDirectory = &abs
		}
		body, _ := json.Marshal(patch)
		if err := local.call(http.MethodPatch, "/v1/admin/host-settings", strings.NewReader(string(body)), &view); err != nil {
			fmt.Fprintf(stderr, "amai-host settings: %v\n", err)
			return 1
		}
	}
	if asJSON {
		encoded, _ := json.MarshalIndent(view, "", "  ")
		fmt.Fprintln(stdout, string(encoded))
		return 0
	}
	fmt.Fprintf(stdout, "对外 MCP：%s\n", onOff(view.MCPEnabled))
	if view.MemoryExportDirectory == "" {
		fmt.Fprintln(stdout, "Host 本机的导出目录：未设置（不在 Host 本机导出）")
	} else {
		fmt.Fprintf(stdout, "Host 本机的导出目录：%s\n", view.MemoryExportDirectory)
	}
	if view.BackupDirectory == "" {
		fmt.Fprintln(stdout, "定时备份：没有备份目录")
	} else {
		fmt.Fprintf(stdout, "定时备份：%s（%s）\n", onOff(view.BackupEnabled), view.BackupDirectory)
	}
	return 0
}

func onOff(b bool) string {
	if b {
		return "开"
	}
	return "关"
}

// MARK: backup / restore

// runBackup 生成一份备份。Host 在运行时经管理端点让它生成（写到它启动配置里的备份目录）；
// Host 停着时直接打开数据目录生成（写到 --dir 或启动配置里的备份目录）。
func runBackup(args []string, stdout, stderr io.Writer, getenv func(string) string) int {
	dir, keep, asJSON, list := "", 0, false, false
	flags, ok := parseFlags("backup", args, stderr, false, func(fs *flag.FlagSet) {
		fs.StringVar(&dir, "dir", "", "备份目录（只在 Host 停着时可用；默认：启动配置里的 backup_dir）")
		fs.IntVar(&keep, "keep", 0, "只保留最近几份（默认：Host 设置里的份数，没有设置过时是启动配置里的 backup_keep）")
		fs.BoolVar(&list, "list", false, "列出已有的备份，不生成新的")
		fs.BoolVar(&asJSON, "json", false, "以 JSON 输出")
	})
	if !ok {
		return 2
	}
	cfg, err := resolveSettings(flags, getenv)
	if err != nil {
		fmt.Fprintf(stderr, "amai-host: 配置读不出来：%v\n", err)
		return 2
	}
	if dir == "" {
		dir = cfg.backupDir
	}
	if list {
		if dir == "" {
			fmt.Fprintln(stderr, "amai-host backup: 没有备份目录（--dir 或启动配置里的 backup_dir）")
			return 2
		}
		backups, err := backup.List(dir)
		if err != nil {
			fmt.Fprintf(stderr, "amai-host backup: %v\n", err)
			return 1
		}
		if asJSON {
			encoded, _ := json.MarshalIndent(backups, "", "  ")
			fmt.Fprintln(stdout, string(encoded))
			return 0
		}
		for _, b := range backups {
			fmt.Fprintf(stdout, "%s  %s  图像 %d  墓碑编号 %d\n", b.Path, b.Manifest.CreatedAt.Local().Format(time.RFC3339),
				len(b.Manifest.Images), b.Manifest.TombstoneSeq)
		}
		return 0
	}
	var info backup.Info
	if local, err := newLocalClient(cfg); err == nil {
		if hasArg(args, "--dir") {
			fmt.Fprintln(stderr, "amai-host backup: Host 在运行：备份写到它启动配置里的备份目录，--dir 不可用")
			return 2
		}
		// 手动备份是 Host 上的异步任务：开始之后按任务编号查询，直到结束（大的数据目录要几分钟，不受单个请求的超时限制）。
		var task app.BackupTask
		if err := local.call(http.MethodPost, "/v1/admin/backups", nil, &task); err != nil {
			fmt.Fprintf(stderr, "amai-host backup: %v\n", err)
			return 1
		}
		for task.State == app.BackupTaskRunning {
			time.Sleep(time.Second)
			if err := local.call(http.MethodGet, "/v1/admin/backups/tasks/"+task.ID, nil, &task); err != nil {
				fmt.Fprintf(stderr, "amai-host backup: %v\n", err)
				return 1
			}
		}
		if task.State != app.BackupTaskSucceeded || task.Backup == nil {
			fmt.Fprintf(stderr, "amai-host backup: 备份失败（%s）\n", task.ErrorCategory)
			return 1
		}
		info = *task.Backup
	} else {
		if dir == "" {
			fmt.Fprintln(stderr, "amai-host backup: 没有备份目录（--dir 或启动配置里的 backup_dir）")
			return 2
		}
		logger := slog.New(slog.NewJSONHandler(stderr, &slog.HandlerOptions{Level: slog.LevelWarn}))
		result, err := app.BackupOffline(context.Background(), cfg.dataDir, dir, keep, cfg.backupKeep, logger)
		if err != nil {
			fmt.Fprintf(stderr, "amai-host backup: %v\n", err)
			return 1
		}
		info = backup.Info{Path: result.Path, Manifest: result.Manifest}
	}
	if asJSON {
		encoded, _ := json.MarshalIndent(info, "", "  ")
		fmt.Fprintln(stdout, string(encoded))
		return 0
	}
	fmt.Fprintf(stdout, "备份：%s\n", info.Path)
	fmt.Fprintf(stdout, "时间：%s；图像 %d 张；墓碑编号 %d；发件流 %d 个\n", info.Manifest.CreatedAt.Local().Format(time.RFC3339),
		len(info.Manifest.Images), info.Manifest.TombstoneSeq, len(info.Manifest.Streams))
	return 0
}

// runRestore 从一份备份恢复。要求 Host 已停止；中途失败之后再次执行同一条命令会继续完成。
func runRestore(args []string, stdout, stderr io.Writer, getenv func(string) string) int {
	from, asJSON := "", false
	flags, ok := parseFlags("restore", args, stderr, false, func(fs *flag.FlagSet) {
		fs.StringVar(&from, "from", "", "备份的目录（amai-backup-…）")
		fs.BoolVar(&asJSON, "json", false, "以 JSON 输出")
	})
	if !ok {
		return 2
	}
	if from == "" {
		fmt.Fprintln(stderr, "amai-host restore: 需要 --from <备份目录>")
		return 2
	}
	cfg, err := resolveSettings(flags, getenv)
	if err != nil {
		fmt.Fprintf(stderr, "amai-host: 配置读不出来：%v\n", err)
		return 2
	}
	logger := slog.New(slog.NewJSONHandler(stderr, &slog.HandlerOptions{Level: slog.LevelWarn}))
	report, err := app.Restore(context.Background(), app.RestoreConfig{DataDir: cfg.dataDir, From: from, Logger: logger})
	if err != nil {
		switch {
		case errors.Is(err, app.ErrAlreadyRunning):
			fmt.Fprintln(stderr, "amai-host restore: Host 正在运行。先停掉它再恢复。")
		case errors.Is(err, backup.ErrCorrupt):
			fmt.Fprintf(stderr, "amai-host restore: 这份备份不完整或被改动过，没有使用它；数据目录没有变化：%v\n", err)
		default:
			fmt.Fprintf(stderr, "amai-host restore: 恢复没有完成：%v\n再次执行同一条命令以继续。\n", err)
		}
		return 1
	}
	if asJSON {
		encoded, _ := json.MarshalIndent(report, "", "  ")
		fmt.Fprintln(stdout, string(encoded))
		return 0
	}
	fmt.Fprintf(stdout, "已从 %s 恢复（备份时间 %s）。\n", from, report.Manifest.CreatedAt.Local().Format(time.RFC3339))
	fmt.Fprintf(stdout, "重放了备份之后的 %d 个删除；声明了 %d 个缺口", report.ReplayedTombstones, report.Gaps)
	if report.UnknownDevices > 0 {
		fmt.Fprintf(stdout, "；%d 台设备是备份之后才配对的，需要重新配对", report.UnknownDevices)
	}
	if report.GapsUnknown {
		fmt.Fprint(stdout, "；恢复前的数据库读不出来，无法判断缺口")
	}
	fmt.Fprintln(stdout, "。")
	if report.PendingFrom != nil {
		fmt.Fprintf(stdout, "%s 之后生成的记忆不在备份里，已记为待补做。\n", report.PendingFrom.Local().Format(time.RFC3339))
	}
	return 0
}
