// amai-hub 是 Amai 的 Hub 进程：接收各设备上报的已封装感知数据并写入主数据库，提供查询、助手、对外 MCP、
// 定时导出与备份。
//
//	amai-hub serve       启动 Hub
//	amai-hub stop        让运行中的 Hub 优雅退出（与 SIGTERM 相同；Windows 上没有 SIGTERM）
//	amai-hub pair        让运行中的 Hub 生成一个配对码，打印配对信息（地址、指纹、配对码）
//	amai-hub doctor      打印运行中的 Hub 的诊断状态（不含任何内容），含后台任务与备份
//	amai-hub mcp         stdio 薄转发：外部 Agent 以子进程启动它，帧转发到运行中的 Hub 的对外 MCP
//	amai-hub devices     列出、吊销登记过的设备
//	amai-hub mcp-token   签发、列出、吊销对外 MCP 的令牌
//	amai-hub settings    读或改契约里还没有的 Hub 设置（MCP 总开关、Hub 本机的导出目录）与定时备份的开关
//	amai-hub backup      生成一份备份（Hub 运行时经它生成，停着时直接生成）
//	amai-hub restore     从一份备份恢复（要求 Hub 已停止）
//	amai-hub adoption    接管 Swift 应用的主数据库与回滚（run | status | recover | rollback，要求 Hub 已停止）
//	amai-hub version     打印版本
//
// stop、pair、doctor、devices、mcp-token、settings 经本机通道（internal/localipc）与本地令牌向运行中的 Hub 提问，自己不打开数据库。
// 这个包不导入数据库驱动：数据库只由 internal/store 访问。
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
	"slices"
	"strconv"
	"strings"
	"syscall"
	"time"
	// 时区数据随程序发布：Windows 与精简的 Linux 镜像上系统没有它，设置主时区、按天划分都要用。系统有的时候用系统的。
	_ "time/tzdata"

	"github.com/Penrose0v0/Amai/src/hub/internal/app"
	"github.com/Penrose0v0/Amai/src/hub/internal/auth"
	"github.com/Penrose0v0/Amai/src/hub/internal/dirlock"
	"github.com/Penrose0v0/Amai/src/hub/internal/localipc"
	"github.com/Penrose0v0/Amai/src/hub/internal/textrules"
	"github.com/Penrose0v0/Amai/src/hub/internal/transport"
)

// configureServe 在 serve 启动 Hub 之前调整配置。正式构建里什么都不做；测试构建（testcontrol_on.go）装上测试控制服务。
var configureServe = func(*app.Config) {}

func main() {
	os.Exit(run(os.Args[1:], os.Stdout, os.Stderr, os.Getenv))
}

const usage = `用法：amai-hub <命令> [选项]

命令：
  serve       启动 Hub
  stop        让运行中的 Hub 优雅退出
  pair        让运行中的 Hub 生成一个配对码并打印配对信息
  doctor      打印运行中的 Hub 的诊断状态（不含内容）
  devices     登记过的设备：list | revoke <标识>
  mcp         stdio 薄转发到运行中的 Hub 的对外 MCP（外部 Agent 以子进程启动）
  mcp-token   对外 MCP 的令牌：issue --client <名称> | list | revoke <标识>
  settings    读或改 MCP 总开关、Hub 本机的导出目录与定时备份的开关
  backup      生成一份备份（--list 列出已有的）
  restore     从一份备份恢复：--from <备份目录>（要求 Hub 已停止）
  adoption    接管 Swift 应用的主数据库与回滚：run | status | recover | rollback（要求 Hub 已停止）
  version     打印版本

"amai-hub <命令> -h" 查看各命令的选项。
`

// run 是命令行的入口，返回退出码：0 成功；1 运行失败；2 用法或配置错误。
func run(args []string, stdout, stderr io.Writer, getenv func(string) string) int {
	if len(args) == 0 {
		fmt.Fprint(stderr, usage)
		return 2
	}
	switch args[0] {
	case "serve":
		return runServe(args[1:], stderr, getenv)
	case "stop":
		return runStop(args[1:], stdout, stderr, getenv)
	case "pair":
		return runPair(args[1:], stdout, stderr, getenv)
	case "doctor":
		return runDoctor(args[1:], stdout, stderr, getenv)
	case "devices":
		return runDevices(args[1:], stdout, stderr, getenv)
	case "mcp":
		return runMCP(args[1:], os.Stdin, stdout, stderr, getenv)
	case "mcp-token":
		return runMCPToken(args[1:], stdout, stderr, getenv)
	case "settings":
		return runSettings(args[1:], stdout, stderr, getenv)
	case "backup":
		return runBackup(args[1:], stdout, stderr, getenv)
	case "restore":
		return runRestore(args[1:], stdout, stderr, getenv)
	case "adoption":
		return runAdoption(args[1:], stdout, stderr, getenv)
	case "version", "--version", "-version":
		fmt.Fprintf(stdout, "amai-hub %s\nprotocol %d (accepts clients from %d)\nredaction rules %d, L4 rules %s\n",
			app.Version, transport.ProtocolVersion, transport.MinClientProtocolVersion, textrules.RedactionVersion, textrules.L4RulesVersion)
		if testControlBuild {
			fmt.Fprintln(stdout, "test build: the test control service is enabled (never deploy this binary)")
		}
		if faultInjectionBuild {
			fmt.Fprintln(stdout, "test build: adoption fault injection is enabled (never deploy this binary)")
		}
		return 0
	case "help", "-h", "--help":
		fmt.Fprint(stdout, usage)
		return 0
	default:
		fmt.Fprintf(stderr, "amai-hub: 不认识的命令 %q\n\n%s", args[0], usage)
		return 2
	}
}

func parseFlags(name string, args []string, stderr io.Writer, serve bool, extra func(*flag.FlagSet)) (commonFlags, bool) {
	var flags commonFlags
	fs := flag.NewFlagSet("amai-hub "+name, flag.ContinueOnError)
	fs.SetOutput(stderr)
	flags.register(fs, serve)
	if extra != nil {
		extra(fs)
	}
	if err := fs.Parse(args); err != nil {
		return flags, false
	}
	if fs.NArg() > 0 {
		fmt.Fprintf(stderr, "amai-hub %s: 多余的参数 %q\n", name, fs.Arg(0))
		return flags, false
	}
	return flags, true
}

// MARK: serve

// exitLockHeld：数据目录的锁（internal/dirlock）在别的进程手里——另一个 Hub（serve）、接管或回滚正在进行。
// serve 与 adoption 都以它拒绝启动，什么都没有打开。
const exitLockHeld = 3

// exitLegacyData：没有主数据库，却有 Amai v0.2.x 的旧数据（adoption run）。App 据此提示先安装 v0.3.x 完成迁移。
const exitLegacyData = 4

// exitDatabaseUpgrade：升级数据库失败，数据库与升级之前相同。exitDiskSpace：磁盘空间不够升级，什么都没有改动。
// App 据此说明原因，并且不会无限地重来。
const (
	exitDatabaseUpgrade = 5
	exitDiskSpace       = 6
)

func runServe(args []string, stderr io.Writer, getenv func(string) string) int {
	// --memory-generation 只影响本次进程，不写设置表，也不进配置文件与环境变量：接管演练与截图比对时让 Hub 在启动时
	// 就不生成记忆（不写兜底时间线），之后正常启动的 Hub 照设置表运行。
	memoryGeneration := "on"
	var exitWhenIdle time.Duration
	var exitWithParent bool
	parentAlive := parentProcess() // 在最开始取：初始化期间父进程退出也能发现
	var adoption app.AdoptionConfig
	flags, ok := parseFlags("serve", args, stderr, true, func(fs *flag.FlagSet) {
		fs.StringVar(&adoption.SwiftRoot, "swift-root", "", "接管时 Swift 应用的数据根目录（config.json、index/；缺省：数据目录名为 store 时取上一级）")
		fs.StringVar(&adoption.MemoryDir, "memory-dir", "", "接管时要备份的 Markdown 记忆目录（缺省：config.json 的 memory.root）")
		fs.StringVar(&adoption.BackupRoot, "adoption-backup-dir", "", "接管备份放在哪个目录下（缺省：<数据目录>-adoption-backups）")
		fs.Func("memory-generation", "on（默认，按设置表）| off（本次进程不运行记忆生成，设置表不变）", func(value string) error {
			if value != "on" && value != off {
				return fmt.Errorf("must be on or off")
			}
			memoryGeneration = value
			return nil
		})
		fs.DurationVar(&exitWhenIdle, "exit-when-idle", 0,
			"按需启动（amai-hub mcp --start-hub 用）：本机 socket 与对外 MCP 上没有连接、持续这么久之后自行退出；0 表示一直运行")
		fs.BoolVar(&exitWithParent, "exit-with-parent", false,
			"启动本进程的父进程关掉给它的标准输入（管道）、或者父进程退出之后，优雅退出。Windows 上没有 SIGTERM，监管 Hub 的进程用它")
	})
	if !ok {
		return 2
	}
	cfg, err := resolveSettings(flags, getenv)
	if err != nil {
		fmt.Fprintf(stderr, "amai-hub: 启动配置读不出来，拒绝启动：%v\n", err)
		return 2
	}
	logger := slog.New(slog.NewJSONHandler(stderr, &slog.HandlerOptions{Level: cfg.logLevel}))

	if cfg.ignoredInference {
		logger.Warn("the built-in inference service was removed; the inference settings are ignored")
	}

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	ctx, release := context.WithCancelCause(ctx)
	defer release(nil)
	if exitWithParent {
		watchParent(ctx, parentPipe(os.Stdin), parentAlive, parentWatchInterval, release)
	}
	config := app.Config{
		DataDir: cfg.dataDir, SocketPath: cfg.socket, TCPAddr: cfg.listen, AdvertisedAddresses: cfg.advertise,
		AdoptSwiftDatabase: cfg.adoptSwift, Adoption: adoption, Logger: logger,
		Secrets: openSecrets(cfg, logger), MCPListen: cfg.mcpListen,
		Backup: app.BackupConfig{
			Dir: cfg.backupDir, DefaultEnabled: cfg.backupDirExplicit, Keep: cfg.backupKeep, Interval: cfg.backupInterval,
			AfterErase: cfg.backupAfterErase,
		},
		MemoryGenerationOff: memoryGeneration == off,
		ExitWhenIdle:        exitWhenIdle,
	}
	configureServe(&config)
	hub, err := app.Start(ctx, config)
	if err != nil {
		fmt.Fprintf(stderr, "amai-hub: 启动失败：%v\n", err)
		if errors.Is(err, app.ErrSwiftDatabase) || errors.Is(err, app.ErrAdoptionPending) || errors.Is(err, localipc.ErrInvalidAddress) {
			return 2
		}
		if errors.Is(err, app.ErrAlreadyRunning) {
			// 另一个 Hub 持有数据目录的锁（进程死亡时由系统释放）：明确的退出码，调用方据此改为连接它或等它退出。
			return exitLockHeld
		}
		if ctx.Err() == nil { // 被要求退出而中断的升级不算失败
			if errors.Is(err, app.ErrDiskSpace) {
				return exitDiskSpace
			}
			if errors.Is(err, app.ErrDatabaseUpgrade) {
				return exitDatabaseUpgrade
			}
		}
		return 1
	}

	served := make(chan error, 1)
	go func() { served <- hub.Wait() }()
	exit := 0
	select {
	case <-ctx.Done():
		if cause := context.Cause(ctx); errors.Is(cause, errParentExited) || errors.Is(cause, errParentLetGo) {
			logger.Info(cause.Error() + "; a hub started with --exit-with-parent exits")
		} else {
			logger.Info("shutdown requested", "timeout_seconds", int(cfg.shutdownTimeout.Seconds()))
		}
	case <-hub.StopRequested():
		logger.Info("shutdown requested on the local endpoint", "timeout_seconds", int(cfg.shutdownTimeout.Seconds()))
	case err := <-served:
		if err != nil {
			logger.Error("a listener stopped unexpectedly", "error", err.Error())
			exit = 1
		}
	case <-hub.IdleExpired():
		logger.Info("no connections for a while; an on-demand hub exits", "idle_seconds", int(exitWhenIdle.Seconds()))
	}
	// 再来一次信号：不再等，直接退出。
	stop()
	shutdownCtx, cancel := context.WithTimeout(context.Background(), cfg.shutdownTimeout)
	defer cancel()
	if err := hub.Shutdown(shutdownCtx); err != nil {
		logger.Error("shutdown did not complete cleanly", "error", err.Error())
		exit = 1
	}
	return exit
}

// MARK: stop

// runStop 让运行中的 Hub 优雅退出，等到它放开数据目录。
func runStop(args []string, stdout, stderr io.Writer, getenv func(string) string) int {
	flags, ok := parseFlags("stop", args, stderr, false, nil)
	if !ok {
		return 2
	}
	cfg, err := resolveSettings(flags, getenv)
	if err != nil {
		fmt.Fprintf(stderr, "amai-hub: 配置读不出来：%v\n", err)
		return 2
	}
	client, err := newLocalClient(cfg)
	if err != nil {
		fmt.Fprintf(stderr, "amai-hub stop: %v\n", err)
		return 1
	}
	if err := client.call(http.MethodPost, "/v1/admin/shutdown", nil, new(any)); err != nil {
		fmt.Fprintf(stderr, "amai-hub stop: %v\n", err)
		return 1
	}
	// Hub 自己有总时限；锁放开才说明数据库已经关好。
	deadline := time.Now().Add(cfg.shutdownTimeout + 10*time.Second)
	for heldByOther(filepath.Join(cfg.dataDir, dirlock.FileName)) {
		if time.Now().After(deadline) {
			fmt.Fprintln(stderr, "amai-hub stop: Hub 还没有退出")
			return 1
		}
		time.Sleep(50 * time.Millisecond)
	}
	fmt.Fprintln(stdout, "Hub 已停止。")
	return 0
}

// MARK: 本机客户端（stop、pair、doctor）

// localClient 经本机通道与本地令牌访问运行中的 Hub。
type localClient struct {
	http  *http.Client
	token string
}

func newLocalClient(cfg settings) (*localClient, error) {
	socket := cfg.socket
	// 运行中的 Hub 写下了它实际用的端点，以它为准。
	if info, err := app.ReadRuntimeInfo(cfg.dataDir); err == nil && info.Socket != "" {
		socket = info.Socket
	}
	if socket == "" {
		return nil, errors.New("Hub 没有开本机 socket（socket = \"off\"），本机命令行无法连接")
	}
	token, err := auth.ReadLocalToken(cfg.dataDir)
	if err != nil {
		return nil, fmt.Errorf("读不到本地令牌（Hub 在运行吗？数据目录：%s）：%w", cfg.dataDir, err)
	}
	client := &http.Client{
		Timeout: 3 * time.Minute,
		Transport: &http.Transport{
			DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) { return localipc.Dial(ctx, socket) },
		},
	}
	return &localClient{http: client, token: token}, nil
}

func (c *localClient) call(method, path string, body io.Reader, out any) error {
	req, err := http.NewRequest(method, "http://amai-host"+path, body)
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+c.token)
	req.Header.Set(transport.ProtocolVersionHeader, strconv.Itoa(transport.ProtocolVersion))
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := c.http.Do(req)
	if err != nil {
		return fmt.Errorf("连不上 Hub（它在运行吗？）：%w", err)
	}
	defer resp.Body.Close()
	data, err := io.ReadAll(io.LimitReader(resp.Body, 16<<20))
	if err != nil {
		return err
	}
	if resp.StatusCode < 200 || resp.StatusCode > 299 {
		var failure struct {
			Error string `json:"error"`
		}
		_ = json.Unmarshal(data, &failure)
		return fmt.Errorf("Hub 拒绝了请求：HTTP %d %s", resp.StatusCode, failure.Error)
	}
	return json.Unmarshal(data, out)
}

// MARK: pair

func runPair(args []string, stdout, stderr io.Writer, getenv func(string) string) int {
	roles, asJSON := "", false
	flags, ok := parseFlags("pair", args, stderr, false, func(fs *flag.FlagSet) {
		fs.StringVar(&roles, "roles", "sensor,owner", "新设备得到的角色，逗号分隔：sensor（只上报）、owner（界面，可读写全部）")
		fs.BoolVar(&asJSON, "json", false, "以 JSON 输出")
	})
	if !ok {
		return 2
	}
	cfg, err := resolveSettings(flags, getenv)
	if err != nil {
		fmt.Fprintf(stderr, "amai-hub: 配置读不出来：%v\n", err)
		return 2
	}
	client, err := newLocalClient(cfg)
	if err != nil {
		fmt.Fprintf(stderr, "amai-hub pair: %v\n", err)
		return 1
	}
	var request struct {
		Roles []string `json:"roles"`
	}
	for _, role := range strings.Split(roles, ",") {
		if role = strings.TrimSpace(role); role != "" {
			request.Roles = append(request.Roles, role)
		}
	}
	body, _ := json.Marshal(request)
	var info transport.PairingInfo
	if err := client.call(http.MethodPost, "/v1/admin/pairing-codes", strings.NewReader(string(body)), &info); err != nil {
		fmt.Fprintf(stderr, "amai-hub pair: %v\n", err)
		return 1
	}
	if asJSON {
		encoded, _ := json.MarshalIndent(info, "", "  ")
		fmt.Fprintln(stdout, string(encoded))
		return 0
	}
	fmt.Fprintf(stdout, "配对码：    %s\n", info.PairingCode)
	fmt.Fprintf(stdout, "有效期：    %d 秒，只能使用一次\n", info.ExpiresInSeconds)
	fmt.Fprintf(stdout, "角色：      %s\n", strings.Join(info.Roles, ", "))
	if len(info.Addresses) == 0 {
		fmt.Fprintln(stdout, "地址：      （Hub 没有开 TLS 监听，其他设备连不上；在配置里设置 listen 后重启）")
	} else {
		fmt.Fprintf(stdout, "地址：      %s\n", strings.Join(info.Addresses, ", "))
	}
	fmt.Fprintf(stdout, "Hub 指纹： %s\n", info.Fingerprint)
	return 0
}

// MARK: doctor

func runDoctor(args []string, stdout, stderr io.Writer, getenv func(string) string) int {
	asJSON := false
	flags, ok := parseFlags("doctor", args, stderr, false, func(fs *flag.FlagSet) {
		fs.BoolVar(&asJSON, "json", false, "以 JSON 输出")
	})
	if !ok {
		return 2
	}
	cfg, err := resolveSettings(flags, getenv)
	if err != nil {
		fmt.Fprintf(stderr, "amai-hub: 配置读不出来：%v\n", err)
		return 2
	}
	client, err := newLocalClient(cfg)
	if err != nil {
		fmt.Fprintf(stderr, "amai-hub doctor: %v\n", err)
		return 1
	}
	var status app.Status
	if err := client.call(http.MethodGet, "/v1/admin/status", nil, &status); err != nil {
		fmt.Fprintf(stderr, "amai-hub doctor: %v\n", err)
		return 1
	}
	if asJSON {
		encoded, _ := json.MarshalIndent(status, "", "  ")
		fmt.Fprintln(stdout, string(encoded))
	} else {
		printStatus(stdout, &status)
	}
	if len(status.IntegrityProblems) > 0 {
		return 1
	}
	return 0
}

func printStatus(w io.Writer, s *app.Status) {
	fmt.Fprintf(w, "amai-hub %s，启动于 %s\n", s.Version, s.StartedAt.Local().Format(time.RFC3339))
	fmt.Fprintf(w, "监听：socket %s，TLS %s\n", orDash(s.Socket), orDash(s.TCP))
	fmt.Fprintf(w, "Hub 指纹：%s\n", s.Fingerprint)
	if len(s.IntegrityProblems) == 0 {
		fmt.Fprintln(w, "存储完整性：正常")
	} else {
		fmt.Fprintf(w, "存储完整性：发现 %d 个问题\n", len(s.IntegrityProblems))
		for _, problem := range s.IntegrityProblems {
			fmt.Fprintf(w, "  - %s\n", problem)
		}
	}
	fmt.Fprintf(w, "迁移：%s\n", strings.Join(s.Migrations, ", "))
	fmt.Fprintf(w, "存储：%d 次感知，%d 条感知数据，%d 个内容块，%d 条待事后识别，%d 张图像（%d 字节），数据库 %d 字节\n",
		s.Store.Captures, s.Store.Observations, s.Store.Blocks, s.Store.DeferredObservations, s.Store.Images, s.Store.ImageBytes, s.Store.FileBytes)
	fmt.Fprintf(w, "缺口：%d；最新墓碑编号：%d；待补做的时间范围：%d\n", s.Gaps, s.LatestTombstoneSeq, s.PendingRegenerations)
	fmt.Fprintf(w, "设备（%d）：\n", len(s.Devices))
	for _, d := range s.Devices {
		state := "有效"
		if d.Revoked {
			state = "已吊销"
		}
		seen := "从未"
		if d.LastSeenAt != nil {
			seen = d.LastSeenAt.Local().Format(time.RFC3339)
		}
		fmt.Fprintf(w, "  %s  %s  [%s]  %s  最近活跃 %s\n", d.ID, d.Platform, strings.Join(d.Roles, ","), state, seen)
		confirmation := "已确认到最新"
		if d.TombstonesBehind > 0 {
			confirmation = fmt.Sprintf("还有 %d 个未确认", d.TombstonesBehind)
		}
		fmt.Fprintf(w, "    墓碑：确认到 %d（%s）；缺口 %d\n", d.TombstoneAcked, confirmation, d.Gaps)
		for _, stream := range d.Streams {
			fmt.Fprintf(w, "    流 %s：水位 %d，水位之上已到达 %d 条（%d 段空洞之后）\n", stream.ID, stream.AckedSeq, stream.Backlog, stream.Holes)
		}
	}
	fmt.Fprintf(w, "对外 MCP：%s，总开关%s，有效令牌 %d 个\n", orDash(s.MCP.Address), onOff(s.MCP.Enabled), s.MCP.Tokens)
	if s.AssistantAvailable {
		fmt.Fprintln(w, "助手：可用")
	} else {
		fmt.Fprintf(w, "助手：不可用（%s）\n", s.AssistantReason)
	}
	if s.MemoryGenerationInstalled {
		fmt.Fprintf(w, "记忆生成：已装，%s\n", map[bool]string{true: "正在运行", false: "空闲"}[s.MemoryGenerationRunning])
	} else {
		fmt.Fprintln(w, "记忆生成：这个构建里没有")
	}
	if s.Backup.Dir == "" {
		fmt.Fprintln(w, "备份：没有配置备份目录")
	} else {
		latest := "还没有"
		if s.Backup.Latest != nil {
			latest = s.Backup.Latest.Local().Format(time.RFC3339)
		}
		schedule := "定时备份已关闭"
		if s.Backup.Enabled {
			schedule = fmt.Sprintf("定时备份：保留 %d 份，每 %s", s.Backup.Keep, s.Backup.Interval)
		}
		fmt.Fprintf(w, "备份：%s，%d 份（%s），最近一份 %s", s.Backup.Dir, s.Backup.Count, schedule, latest)
		if s.Backup.TombstonesSinceLatest > 0 {
			fmt.Fprintf(w, "；之后有 %d 个删除还留在较早的备份里，直到轮换", s.Backup.TombstonesSinceLatest)
		}
		if s.Backup.IntegrityPaused {
			fmt.Fprint(w, "；完整性检查发现问题，定时备份已暂停")
		}
		fmt.Fprintln(w)
	}
	fmt.Fprintln(w, "后台任务：")
	for _, job := range s.Jobs {
		result := job.LastResult
		if result == "" {
			result = "尚未运行"
		}
		if job.Running {
			result += "（正在运行）"
		}
		line := fmt.Sprintf("  %-24s %s", job.Name, result)
		if job.LastSkipReason != "" {
			line += "：" + job.LastSkipReason
		}
		if job.LastErrorCategory != "" {
			line += fmt.Sprintf("；最近的错误 %s（%s）", job.LastErrorCategory, job.LastErrorAt.Local().Format(time.RFC3339))
		}
		if job.NextRun != nil {
			line += "；下一轮 " + job.NextRun.Local().Format(time.RFC3339)
		}
		fmt.Fprintln(w, line)
	}
	if len(s.Counters) > 0 {
		fmt.Fprintln(w, "本次运行的计数：")
		names := make([]string, 0, len(s.Counters))
		for name := range s.Counters {
			names = append(names, name)
		}
		slices.Sort(names)
		for _, name := range names {
			fmt.Fprintf(w, "  %s = %d\n", name, s.Counters[name])
		}
	}
}

func orDash(s string) string {
	if s == "" {
		return "未开"
	}
	return s
}
