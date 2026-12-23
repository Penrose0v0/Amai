package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log/slog"
	"os"
	"os/signal"
	"syscall"

	"github.com/Penrose0v0/Amai/src/hub/internal/adopt"
	"github.com/Penrose0v0/Amai/src/hub/internal/app"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// adoptionHook 是接管流程的故障注入点。正式构建里为 nil；带 amai_faultinject 标签的测试构建（faultinject_on.go）
// 在环境变量指定的检查点上 kill -9 自己，验证"升级中途被杀"之后的恢复。
var adoptionHook func(checkpoint string) error

const adoptionUsage = `用法：amai-hub adoption <子命令> [选项]

接管 Swift 应用的主数据库（docs/host-client-architecture.md §8.4）与回滚（§8.5）。都要求 Hub 没有在运行。

子命令：
  run        预检 → 备份 → 演练 → 原地接管 → 核对 → 提交点；失败或中途被杀时恢复到接管前
  status     接管的状态（数据库的来历、日志）
  recover    把一次没有完成的接管恢复到接管前（run 与带接管标志的 serve 也会先做这一步）
  rollback   从 Hub 回到 Swift 单进程：--mode reverse（缺省，保留接管之后的数据）| snapshot（回到接管前的快照，
             接管之后的删除照样生效）
  discard-backup --confirm
             观察期结束：删除已提交的接管的备份（接管前的快照、图像 clone、记忆与配置的副本）。之后只能按 reverse 回滚。
             失败的接管的备份在恢复成功之后自动删除，不需要这一步
  compare    --before <接管前的库> --after <接管后的库>：基线表逐表等价、完整性、全文检索探测结果一致（只读，验证用）
  fingerprint --file <库>：基线表逐表的行数与摘要、schema 是否与 v7 基线相同（只读，验证用；没有内容）

共同的选项：--data-dir（Swift 应用的 store/ 目录）、--swift-root（Swift 应用的数据根目录：config.json、index/）、
--memory-dir（Markdown 记忆目录）、--backup-root（接管备份放在哪里）、--json。
`

func runAdoption(args []string, stdout, stderr io.Writer, getenv func(string) string) int {
	if len(args) == 0 || args[0] == "-h" || args[0] == "--help" || args[0] == "help" {
		fmt.Fprint(stdout, adoptionUsage)
		if len(args) == 0 {
			return 2
		}
		return 0
	}
	sub := args[0]
	var swiftRoot, memoryDir, backupRoot, mode, before, after, file string
	asJSON, confirm := false, false
	flags, ok := parseFlags("adoption "+sub, args[1:], stderr, false, func(fs *flag.FlagSet) {
		fs.StringVar(&swiftRoot, "swift-root", "", "Swift 应用的数据根目录（缺省：数据目录名为 store 时取它的上一级）")
		fs.StringVar(&memoryDir, "memory-dir", "", "Markdown 记忆目录（缺省：config.json 的 memory.root）")
		fs.StringVar(&backupRoot, "backup-root", "", "接管备份放在哪个目录下（缺省：<数据目录>-adoption-backups）")
		fs.BoolVar(&asJSON, "json", false, "以 JSON 输出")
		switch sub {
		case "rollback":
			fs.StringVar(&mode, "mode", string(adopt.RollbackReverse), "reverse | snapshot")
		case "discard-backup":
			fs.BoolVar(&confirm, "confirm", false, "确认观察期已经结束、不再需要 snapshot 回滚")
		case "compare":
			fs.StringVar(&before, "before", "", "接管前的数据库文件（不会被改动）")
			fs.StringVar(&after, "after", "", "接管后的数据库文件（只读）")
		case "fingerprint":
			fs.StringVar(&file, "file", "", "数据库文件（只读）")
		}
	})
	if !ok {
		return 2
	}
	cfg, err := resolveSettings(flags, getenv)
	if err != nil {
		fmt.Fprintf(stderr, "amai-hub: 配置读不出来：%v\n", err)
		return 2
	}
	logger := slog.New(slog.NewJSONHandler(stderr, &slog.HandlerOptions{Level: slog.LevelWarn}))
	opts := adopt.Options{
		DataDir: cfg.dataDir, SwiftRoot: swiftRoot, MemoryDir: memoryDir, BackupRoot: backupRoot,
		HostVersion: app.Version, Logger: logger, Hook: adoptionHook,
	}
	// 中断信号：让正在进行的一步结束在事务边界上（数据库的改动都在事务里）；被 kill -9 时由下一次运行恢复。
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	emit := func(v any) {
		encoded, _ := json.MarshalIndent(v, "", "  ")
		fmt.Fprintln(stdout, string(encoded))
	}
	fail := func(err error) int {
		switch {
		case errors.Is(err, adopt.ErrInUse):
			fmt.Fprintln(stderr, "amai-hub adoption: 数据库正被其他进程使用（Amai 应用、进程内模式的 amai-mcp，或者 Hub 正在运行）。先退出它们。没有做任何改动。")
		case errors.Is(err, adopt.ErrNotEnoughSpace):
			fmt.Fprintf(stderr, "amai-hub adoption: %v。没有做任何改动。\n", err)
		case errors.Is(err, adopt.ErrLegacyData):
			fmt.Fprintf(stderr, "amai-hub adoption: 发现还没迁移的 Amai v0.2.x 旧数据（%v）。先安装 Amai v0.3.x 完成迁移，再升级。没有做任何改动。\n", err)
		default:
			fmt.Fprintf(stderr, "amai-hub adoption %s: %v\n", sub, err)
		}
		if asJSON {
			emit(map[string]string{"error": err.Error()})
		}
		return adoptionExitCode(err)
	}

	switch sub {
	case "run":
		report, err := adopt.Run(ctx, opts)
		if err != nil {
			if asJSON {
				emit(map[string]any{"error": err.Error(), "report": report})
				return adoptionExitCode(err)
			}
			return fail(err)
		}
		if asJSON {
			emit(report)
			return 0
		}
		switch report.Outcome {
		case adopt.OutcomeFresh:
			fmt.Fprintln(stdout, "没有 Swift 应用的数据库：全新安装，Hub 启动时新建。")
		case adopt.OutcomeAlreadyHub:
			fmt.Fprintln(stdout, "数据库已经由 Hub 持有，没有改动。")
		default:
			fmt.Fprintf(stdout, "接管完成。备份在 %s。\n", report.BackupDir)
			if v := report.Verification; v != nil {
				fmt.Fprintf(stdout, "核对：%d 张表、%d 行逐表相同；%d 次检索探测结果相同。\n", v.Tables, v.Rows, v.Probes)
			}
		}
		if report.Recovered {
			fmt.Fprintln(stdout, "（开始之前先恢复了一次没有完成的接管。）")
		}
		return 0
	case "status":
		status, err := adopt.ReadStatus(ctx, cfg.dataDir)
		if err != nil {
			return fail(err)
		}
		if asJSON {
			emit(status)
			return 0
		}
		fmt.Fprintf(stdout, "数据库：%s\n", status.Lineage)
		if status.Journal == nil {
			fmt.Fprintln(stdout, "接管日志：没有")
		} else {
			fmt.Fprintf(stdout, "接管日志：%s（阶段 %s）；备份 %s\n", status.Journal.State, status.Journal.Phase, status.Journal.BackupDir)
		}
		if status.Pending {
			fmt.Fprintln(stdout, "有一次没有完成的接管：执行 amai-hub adoption recover，或重新 run。")
			return 1
		}
		return 0
	case "recover":
		recovered, err := adopt.Recover(ctx, opts)
		if err != nil {
			return fail(err)
		}
		if asJSON {
			emit(map[string]bool{"recovered": recovered})
			return 0
		}
		if recovered {
			fmt.Fprintln(stdout, "已恢复到接管前的状态。")
		} else {
			fmt.Fprintln(stdout, "没有待恢复的接管。")
		}
		return 0
	case "rollback":
		report, err := adopt.Rollback(ctx, opts, adopt.RollbackMode(mode))
		if err != nil {
			return fail(err)
		}
		if asJSON {
			emit(report)
			return 0
		}
		fmt.Fprintf(stdout, "已回滚（%s）：数据库回到 Swift 的 v7 schema。删掉了 %d 个 Hub 的对象、%d 列。\n",
			report.Mode, len(report.Reverse.DroppedObjects), len(report.Reverse.DroppedColumns))
		if report.Mode == adopt.RollbackSnapshot {
			fmt.Fprintf(stdout, "按当前的墓碑日志重放了 %d 个接管之后的删除。\n", report.TombstonesReplayed)
		}
		for _, path := range report.SetAside {
			fmt.Fprintf(stdout, "保留在：%s\n", path)
		}
		fmt.Fprintln(stdout, "现在用接管之前的 App（v0.3.x）打开；这个版本的 App 一启动就会再次接管。")
		return 0
	case "discard-backup":
		if !confirm {
			fmt.Fprintln(stderr, "amai-hub adoption discard-backup: 删除之后不能再按快照回滚。确认观察期已经结束时加 --confirm。")
			return 2
		}
		removed, err := adopt.DiscardBackup(opts)
		if errors.Is(err, adopt.ErrBackupNeeded) {
			fmt.Fprintln(stderr, "amai-hub adoption discard-backup: 没有已提交的接管；备份不能删除。")
			return 1
		}
		if err != nil {
			return fail(err)
		}
		if asJSON {
			emit(map[string]string{"removed": removed})
			return 0
		}
		if removed == "" {
			fmt.Fprintln(stdout, "没有接管备份（全新安装）。")
		} else {
			fmt.Fprintf(stdout, "已删除接管备份：%s。之后只能按 reverse 回滚。\n", removed)
		}
		return 0
	case "compare":
		if before == "" || after == "" {
			fmt.Fprintln(stderr, "amai-hub adoption compare: 需要 --before 与 --after")
			return 2
		}
		v, err := adopt.Compare(ctx, before, nil, after)
		if err != nil {
			return fail(err)
		}
		emit(map[string]any{"ok": v.OK(), "verification": v})
		if !v.OK() {
			return 1
		}
		return 0
	case "fingerprint":
		if file == "" {
			fmt.Fprintln(stderr, "amai-hub adoption fingerprint: 需要 --file")
			return 2
		}
		tables, err := store.BaselineFingerprints(ctx, file, false)
		if err != nil {
			return fail(err)
		}
		problem, err := store.SchemaMatchesBaseline(ctx, file)
		if err != nil {
			return fail(err)
		}
		emit(map[string]any{"schema_matches_v7": problem == "", "schema_difference": problem, "tables": tables})
		return 0
	default:
		fmt.Fprintf(stderr, "amai-hub adoption: 不认识的子命令 %q\n\n%s", sub, adoptionUsage)
		return 2
	}
}

// adoptionExitCode 是接管失败时的退出码。App 带 --json 调用、按它区分原因（HubSupervisor.runAdoption），所以两种输出方式的退出码必须相同。
func adoptionExitCode(err error) int {
	switch {
	case errors.Is(err, adopt.ErrInUse):
		return exitLockHeld
	case errors.Is(err, adopt.ErrLegacyData):
		return exitLegacyData
	default:
		return 1
	}
}
