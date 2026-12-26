package adopt

import (
	"compress/gzip"
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"io"
	"maps"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/export"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// 接管与回滚的测试只用合成数据：internal/store/testdata 里两份由 `amai-agent synth` 生成、GRDB 创建的数据库
// （Swift 时代的真实文件，不是 Go 写出来的仿制品）。

var ctxBg = context.Background()

// swiftInstall 是一个按 Swift 应用布局摆好的安装：<root>/store/amai.sqlite、blobs/、<root>/config.json、
// <root>/index/assistant.sqlite、记忆目录。
type swiftInstall struct {
	root, store, memory string
	// original：接管前数据库的基线指纹（从原文件现算）。
	original map[string]store.TableFingerprint
}

func gunzipTo(t *testing.T, fixture, to string) {
	t.Helper()
	in, err := os.Open(filepath.Join("..", "store", "testdata", fixture))
	if err != nil {
		t.Fatal(err)
	}
	defer in.Close()
	reader, err := gzip.NewReader(in)
	if err != nil {
		t.Fatal(err)
	}
	out, err := os.Create(to)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := io.Copy(out, reader); err != nil {
		t.Fatal(err)
	}
	if err := out.Close(); err != nil {
		t.Fatal(err)
	}
}

func writeFile(t *testing.T, path, content string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(content), 0o600); err != nil {
		t.Fatal(err)
	}
}

func markSwiftMemoryTruth(t *testing.T, file string) {
	t.Helper()
	db, err := sql.Open("sqlite", file)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	if _, err := db.Exec("INSERT INTO cursor (name, position, updated_at) VALUES (?, 1790000000, 1790000000)", store.MemoryTruthCursor); err != nil {
		t.Fatal(err)
	}
}

func newInstall(t *testing.T, fixture string) *swiftInstall {
	t.Helper()
	root := t.TempDir()
	in := &swiftInstall{root: root, store: filepath.Join(root, "store"), memory: filepath.Join(root, "memory")}
	if err := os.MkdirAll(in.store, 0o700); err != nil {
		t.Fatal(err)
	}
	gunzipTo(t, fixture, filepath.Join(in.store, store.DatabaseFileName))
	// v0.3.x 的库都有"数据库是记忆的真相"的标记（迁移完成或全新安装时写下）；没有标记时下面的 Markdown 会被当成没迁移的旧记忆。
	markSwiftMemoryTruth(t, filepath.Join(in.store, store.DatabaseFileName))
	// 一张不被数据库引用的图像文件：接管不读也不删图像，只备份。
	writeFile(t, filepath.Join(in.store, "blobs", "2026-10-20", "0123abcd.heic"), "synthetic image bytes")
	writeFile(t, filepath.Join(in.memory, "work.md"), "# Work\n\n- synthetic memory export\n")
	writeFile(t, filepath.Join(in.memory, "daily", "2026-10-20.md"), "# 2026-10-20\n")
	config := map[string]any{
		"memory":             map[string]any{"root": in.memory, "language": "en"},
		"extraction":         map[string]any{"enabled": true, "modelTag": "synthetic-model", "maxFramesPerBatch": 15},
		"observations":       map[string]any{"textRetentionDays": 90, "storesImages": true, "imageRetentionDays": nil, "cloudEngineImages": true},
		"memoryGeneration":   map[string]any{"enabled": false, "initialBackfillHours": 12},
		"mcp":                map[string]any{"enabled": true, "categories": []string{"work"}},
		"consolidationModel": map[string]any{"mode": "apiKey", "provider": "anthropic", "anthropicModel": "claude-test"},
		"assistant": map[string]any{
			"agent":             map[string]any{"source": map[string]any{"mode": "apiKey", "provider": "anthropic", "anthropicModel": "claude-test"}, "localModelTag": "t"},
			"cloudAcknowledged": true, "screenUserInput": false, "memoryAccess": map[string]any{}, "chatHotKey": map[string]any{},
		},
	}
	data, _ := json.Marshal(config)
	writeFile(t, filepath.Join(root, "config.json"), string(data))
	chat, err := store.OpenChatSessions(ctxBg, filepath.Join(root, "index", "assistant.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	if err := chat.Save(ctxBg, "s1", store.ChatMessage{ID: "m1", Role: "user", Content: "synthetic question", CreatedAt: time.Unix(1_790_000_000, 0)}, "Synthetic", time.Unix(1_790_000_000, 0)); err != nil {
		t.Fatal(err)
	}
	_ = chat.Close()
	in.original, err = store.BaselineFingerprints(ctxBg, filepath.Join(in.store, store.DatabaseFileName), false)
	if err != nil {
		t.Fatal(err)
	}
	return in
}

// plantHubIdentity 模拟 Hub 运行过：数据目录里有它的 TLS 身份（接管本身不建它，serve 才建）。
func (in *swiftInstall) plantHubIdentity(t *testing.T) {
	t.Helper()
	// 检索索引同样是 Hub 运行时建的（可重建）。
	writeFile(t, filepath.Join(in.store, "index", "assistant-recall.sqlite"), "synthetic index")
	writeFile(t, filepath.Join(in.store, "index", "recall", "0123456789abcdef.sqlite"), "synthetic index of an MCP client")
	writeFile(t, filepath.Join(in.store, "identity", "host-key.pem"), "synthetic key")
	writeFile(t, filepath.Join(in.store, "identity", "host-cert.pem"), "synthetic cert")
}

// assertNoHubResidue：回滚之后数据目录里没有 Hub 的对话记录副本与 TLS 身份，按设计保留的文件还在；
// Swift 位置的对话记录是 Hub 那份（含 hubOnly 这次会话）。
func (in *swiftInstall) assertNoHubResidue(t *testing.T, hubOnlySession string) {
	t.Helper()
	for _, rel := range []string{"index", "identity"} {
		if _, err := os.Stat(filepath.Join(in.store, rel)); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("%s is left in the data directory after the rollback (%v)", rel, err)
		}
	}
	for _, rel := range []string{JournalFileName, "tombstones.journal"} {
		if _, err := os.Stat(filepath.Join(in.store, rel)); err != nil {
			t.Fatalf("%s should be kept: %v", rel, err)
		}
	}
	chat, err := store.OpenChatSessions(ctxBg, filepath.Join(in.root, "index", "assistant.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	defer chat.Close()
	sessions, err := chat.RecentSessions(ctxBg, domain.Owner(), 50)
	if err != nil {
		t.Fatal(err)
	}
	if !slices.ContainsFunc(sessions, func(s store.ChatSessionSummary) bool { return s.ID == hubOnlySession }) {
		t.Fatalf("the Hub's assistant history was not returned to the Swift location (%d sessions)", len(sessions))
	}
}

// saveHubChat 在 Hub 的对话记录里写一次只有 Hub 才有的会话。
func (in *swiftInstall) saveHubChat(t *testing.T, id string) {
	t.Helper()
	chat, err := store.OpenChatSessions(ctxBg, filepath.Join(in.store, "index", "assistant.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	at := time.Unix(1_790_100_000, 0)
	if err := chat.Save(ctxBg, id, store.ChatMessage{ID: id + "-m", Role: "user", Content: "synthetic", CreatedAt: at}, "Synthetic", at); err != nil {
		t.Fatal(err)
	}
	_ = chat.Close()
}

// adoptionBackups 列出备份根目录（缺省位置）里的接管备份。
func (in *swiftInstall) adoptionBackups(t *testing.T) []string {
	t.Helper()
	entries, err := os.ReadDir(in.store + "-adoption-backups")
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		t.Fatal(err)
	}
	var out []string
	for _, e := range entries {
		if e.IsDir() && strings.HasPrefix(e.Name(), "adoption-") {
			out = append(out, filepath.Join(in.store+"-adoption-backups", e.Name()))
		}
	}
	return out
}

func (in *swiftInstall) options() Options {
	return Options{DataDir: in.store, HostVersion: "test", Home: in.root}
}

func (in *swiftInstall) db() string { return filepath.Join(in.store, store.DatabaseFileName) }

func lineage(t *testing.T, dir string) store.Lineage {
	t.Helper()
	l, err := store.InspectLineage(ctxBg, dir)
	if err != nil {
		t.Fatal(err)
	}
	return l
}

// assertOriginal：数据库是 Swift 的、基线数据与接管前逐表相同、schema 与 v7 基线相同、没有 Hub 留下的文件。
func (in *swiftInstall) assertOriginal(t *testing.T) {
	t.Helper()
	if got := lineage(t, in.store); got != store.LineageSwift {
		t.Fatalf("lineage %v, want Swift", got)
	}
	now, err := store.BaselineFingerprints(ctxBg, in.db(), false)
	if err != nil {
		t.Fatal(err)
	}
	for table, want := range in.original {
		if now[table] != want {
			t.Fatalf("table %s differs from before the adoption", table)
		}
	}
	if problem, err := store.SchemaMatchesBaseline(ctxBg, in.db()); err != nil || problem != "" {
		t.Fatalf("schema: %q %v", problem, err)
	}
	for _, name := range []string{"tombstones.journal", "index"} {
		if _, err := os.Stat(filepath.Join(in.store, name)); err == nil {
			t.Fatalf("%s was left behind", name)
		}
	}
	if _, err := os.Stat(filepath.Join(in.store, "blobs", "2026-10-20", "0123abcd.heic")); err != nil {
		t.Fatal("the image file is gone")
	}
}

func TestRun_AdoptsWithBackupAndVerification(t *testing.T) {
	for _, fixture := range []string{"grdb-attribution-window.sqlite.gz", "grdb-people.sqlite.gz"} {
		t.Run(fixture, func(t *testing.T) {
			in := newInstall(t, fixture)
			configBefore, _ := os.ReadFile(filepath.Join(in.root, "config.json"))
			report, err := Run(ctxBg, in.options())
			if err != nil {
				t.Fatal(err)
			}
			if report.Outcome != OutcomeAdopted {
				t.Fatalf("outcome %s", report.Outcome)
			}
			if v := report.Verification; v == nil || !v.OK() || v.Tables < 20 || v.Rows == 0 {
				t.Fatalf("verification %+v", report.Verification)
			}
			if v := report.Rehearsal; v == nil || !v.OK() {
				t.Fatalf("rehearsal %+v", report.Rehearsal)
			}
			if report.Verification.Probes == 0 {
				t.Fatal("no full-text probes were made")
			}
			if got := lineage(t, in.store); got != store.LineageHub {
				t.Fatalf("lineage %v", got)
			}
			journal, ok, err := ReadJournal(in.store)
			if err != nil || !ok || journal.State != StateCommitted || journal.CommittedAt == nil {
				t.Fatalf("journal %+v %v %v", journal, ok, err)
			}
			// 备份：清单里的每个文件都在且哈希相符；记忆目录、图像、配置、对话记录都在里面。
			m, err := readManifest(report.BackupDir)
			if err != nil {
				t.Fatal(err)
			}
			for _, entry := range append(append([]FileEntry{m.Database, *m.Config, *m.Chat}, m.Blobs...), m.Memory...) {
				if err := verifyEntry(report.BackupDir, entry); err != nil {
					t.Fatal(err)
				}
			}
			if len(m.Blobs) != 1 || len(m.Memory) != 2 {
				t.Fatalf("backup has %d images and %d memory files", len(m.Blobs), len(m.Memory))
			}
			if !strings.HasPrefix(report.BackupDir, in.store+"-adoption-backups") {
				t.Fatalf("backup at %s", report.BackupDir)
			}
			// 设置：config.json 里属于 Hub 的项进了设置表；Hub 往原来的记忆目录导出。
			st, err := store.Open(ctxBg, in.store, store.Options{})
			if err != nil {
				t.Fatal(err)
			}
			snap, err := st.Settings(ctxBg)
			_ = st.Close()
			if err != nil {
				t.Fatal(err)
			}
			s := snap.Settings
			if s.MemoryLanguage != "en" || s.MemoryGenerationEnabled || s.InitialBackfillHours != 12 ||
				s.TextRetentionDays == nil || *s.TextRetentionDays != 90 || s.ImageRetentionDays != nil || !s.CloudEngineImages ||
				!s.MCPEnabled() || s.MemoryExportDirectory != in.memory ||
				string(s.MemoryModel) != `{"anthropicModel":"claude-test","mode":"apiKey","provider":"anthropic"}` ||
				!s.Assistant.CloudAcknowledged || s.Assistant.ScreenUserInput || !strings.Contains(string(s.Assistant.Agent), "claude-test") {
				t.Fatalf("imported settings %+v", s)
			}
			// 对话记录并进 Hub 的位置；Swift 的原文件与配置文件不变。
			chat, err := store.OpenChatSessions(ctxBg, filepath.Join(in.store, "index", "assistant.sqlite"))
			if err != nil {
				t.Fatal(err)
			}
			_ = chat.Close()
			if configAfter, _ := os.ReadFile(filepath.Join(in.root, "config.json")); string(configAfter) != string(configBefore) {
				t.Fatal("config.json was modified")
			}
			// 再跑一次什么都不改。
			again, err := Run(ctxBg, in.options())
			if err != nil || again.Outcome != OutcomeAlreadyHub {
				t.Fatalf("second run: %+v %v", again, err)
			}
		})
	}
}

// 升级中途被杀：在每个检查点模拟进程被杀（不做任何收尾）。之后 serve 会拒绝启动（Pending），Recover 回到接管前的原状，
// 再 Run 一次完成接管。提交点之后被杀的，已经是接管完成的状态。
// Swift 时代的库里有截断过的定级：接管时的迁移会清除它们（ADR-0024），接管的核对不把这当成数据损坏；
// 但任何等级变低、用户设定的或 L4 被改动，仍然算核对失败。
func TestRun_AdoptsADatabaseWhoseLevelsTheMigrationChanges(t *testing.T) {
	in := newInstall(t, "grdb-attribution-window.sqlite.gz")
	edit := func(file string, statements ...string) {
		t.Helper()
		db, err := sql.Open("sqlite", file)
		if err != nil {
			t.Fatal(err)
		}
		defer db.Close()
		for _, st := range statements {
			if _, err := db.Exec(st); err != nil {
				t.Fatal(st, err)
			}
		}
	}
	edit(in.db(),
		"UPDATE block SET privacy_level = 2, privacy_basis = 'auto:llm:m'",
		// 改标题而不是内容块：全文索引是 Swift 建的，这里不能一起改。
		"UPDATE context SET window_title = replace(hex(zeroblob(200)), '0', 'synthetic '), title_level = 1, title_basis = 'auto:llm:m' WHERE id = (SELECT MIN(id) FROM context)",
		"UPDATE block SET privacy_level = 1, privacy_basis = 'user' WHERE id = (SELECT MAX(id) FROM block)",
		"UPDATE block SET privacy_level = 4, privacy_basis = 'auto:rules' WHERE id = (SELECT MAX(id) - 1 FROM block)")
	snapshot := filepath.Join(t.TempDir(), "before.sqlite")
	if err := store.SnapshotFile(ctxBg, in.db(), snapshot); err != nil {
		t.Fatal(err)
	}
	report, err := Run(ctxBg, in.options())
	if err != nil {
		t.Fatal(err)
	}
	if !report.Verification.OK() {
		t.Fatalf("verification %+v", report.Verification)
	}
	db, err := sql.Open("sqlite", in.db())
	if err != nil {
		t.Fatal(err)
	}
	var cleared int
	err = db.QueryRow("SELECT COUNT(*) FROM context WHERE LENGTH(window_title) > 300 AND title_level IS NULL").Scan(&cleared)
	_ = db.Close()
	if err != nil || cleared != 1 {
		t.Fatalf("cleared %d ratings (%v)", cleared, err)
	}
	for _, c := range []struct{ name, statement string }{
		{"lowered", "UPDATE block SET privacy_level = 1 WHERE privacy_level = 2"},
		{"a user setting", "UPDATE block SET privacy_level = NULL WHERE privacy_basis = 'user'"},
		{"L4", "UPDATE block SET privacy_level = NULL WHERE privacy_level = 4"},
	} {
		damaged := filepath.Join(t.TempDir(), "damaged.sqlite")
		if err := store.SnapshotFile(ctxBg, in.db(), damaged); err != nil {
			t.Fatal(err)
		}
		if problems, err := store.CompareLevels(ctxBg, snapshot, damaged); err != nil || len(problems) != 0 {
			t.Fatalf("%s: before the damage: %v %v", c.name, problems, err)
		}
		edit(damaged, c.statement)
		if problems, err := store.CompareLevels(ctxBg, snapshot, damaged); err != nil || len(problems) != 1 {
			t.Fatalf("%s: %v %v", c.name, problems, err)
		}
	}
}

func TestRun_CrashAtEveryCheckpoint(t *testing.T) {
	for _, checkpoint := range Checkpoints {
		t.Run(checkpoint, func(t *testing.T) {
			in := newInstall(t, "grdb-attribution-window.sqlite.gz")
			opts := in.options()
			opts.Hook = func(at string) error {
				if at == checkpoint {
					return ErrSimulatedCrash
				}
				return nil
			}
			if _, err := Run(ctxBg, opts); !errors.Is(err, ErrSimulatedCrash) {
				t.Fatalf("got %v", err)
			}
			switch checkpoint {
			case "preflight":
				if Pending(in.store) {
					t.Fatal("pending before anything was written")
				}
				in.assertOriginal(t)
			case "commit.done":
				if Pending(in.store) || lineage(t, in.store) != store.LineageHub {
					t.Fatal("not committed")
				}
				return
			default:
				if !Pending(in.store) {
					t.Fatal("an interrupted adoption is not pending")
				}
				recovered, err := Recover(ctxBg, in.options())
				if err != nil || !recovered {
					t.Fatalf("recover: %v %v", recovered, err)
				}
				if Pending(in.store) {
					t.Fatal("still pending after recovery")
				}
				in.assertOriginal(t)
				// 恢复成功之后，这次失败的接管的备份删掉了。
				if backups := in.adoptionBackups(t); len(backups) != 0 {
					t.Fatalf("the backup of the interrupted adoption was kept after the recovery: %v", backups)
				}
			}
			report, err := Run(ctxBg, in.options())
			if err != nil || report.Outcome != OutcomeAdopted || !report.Verification.OK() {
				t.Fatalf("adopt after the crash: %+v %v", report, err)
			}
			// 只剩已提交的那一份。
			if backups := in.adoptionBackups(t); len(backups) != 1 || backups[0] != report.BackupDir {
				t.Fatalf("backups after the adoption: %v (committed %s)", backups, report.BackupDir)
			}
		})
	}
}

// Run 自己发现上一次没有完成的接管：先恢复再接管。
func TestRun_ResumesAfterAKill(t *testing.T) {
	in := newInstall(t, "grdb-people.sqlite.gz")
	opts := in.options()
	opts.Hook = func(at string) error {
		if at == "adopt.settings" {
			return ErrSimulatedCrash
		}
		return nil
	}
	if _, err := Run(ctxBg, opts); !errors.Is(err, ErrSimulatedCrash) {
		t.Fatal(err)
	}
	report, err := Run(ctxBg, in.options())
	if err != nil || !report.Recovered || report.Outcome != OutcomeAdopted {
		t.Fatalf("%+v %v", report, err)
	}
	if backups := in.adoptionBackups(t); len(backups) != 1 || backups[0] != report.BackupDir {
		t.Fatalf("backups: %v (committed %s)", backups, report.BackupDir)
	}
}

// 恢复之后没能删掉的备份（例如删除途中进程被杀）：下一次 Run 在覆盖日志之前删掉。
func TestRun_RemovesTheBackupOfARecoveredAdoptionLeftBehind(t *testing.T) {
	in := newInstall(t, "grdb-people.sqlite.gz")
	boom := errors.New("injected failure")
	opts := in.options()
	opts.Hook = func(at string) error {
		if at == "rehearsal.done" {
			return boom
		}
		return nil
	}
	if _, err := Run(ctxBg, opts); !errors.Is(err, boom) {
		t.Fatal(err)
	}
	journal, _, _ := ReadJournal(in.store)
	// 模拟删除没有完成：把备份目录放回去。
	writeFile(t, filepath.Join(journal.BackupDir, "amai.sqlite"), "leftover")
	report, err := Run(ctxBg, in.options())
	if err != nil || report.Outcome != OutcomeAdopted {
		t.Fatalf("%+v %v", report, err)
	}
	if backups := in.adoptionBackups(t); len(backups) != 1 || backups[0] != report.BackupDir {
		t.Fatalf("backups: %v", backups)
	}
}

// 已提交的接管的备份只在用户确认之后删除；之后 snapshot 回滚被拒绝，reverse 照常。
func TestDiscardBackup_OnlyAfterACommittedAdoption(t *testing.T) {
	in := newInstall(t, "grdb-people.sqlite.gz")
	if _, err := DiscardBackup(in.options()); !errors.Is(err, ErrBackupNeeded) {
		t.Fatalf("discard before any adoption: %v", err)
	}
	report, err := Run(ctxBg, in.options())
	if err != nil {
		t.Fatal(err)
	}
	removed, err := DiscardBackup(in.options())
	if err != nil || removed != report.BackupDir {
		t.Fatalf("discard: %q %v", removed, err)
	}
	if backups := in.adoptionBackups(t); len(backups) != 0 {
		t.Fatalf("backups after the discard: %v", backups)
	}
	if _, err := Rollback(ctxBg, in.options(), RollbackSnapshot); err == nil || !strings.Contains(err.Error(), "discarded") {
		t.Fatalf("snapshot rollback without a backup: %v", err)
	}
	if _, err := Rollback(ctxBg, in.options(), RollbackReverse); err != nil {
		t.Fatal(err)
	}
	if _, err := DiscardBackup(in.options()); !errors.Is(err, ErrBackupNeeded) {
		t.Fatalf("discard after the rollback: %v", err)
	}
}

// 普通的失败（不是被杀）：立即恢复到接管前，日志记为 recovered。
func TestRun_FailureRestoresImmediately(t *testing.T) {
	for _, checkpoint := range []string{"backup.blobs", "rehearsal.done", "adopt.migrated", "verify.done"} {
		t.Run(checkpoint, func(t *testing.T) {
			in := newInstall(t, "grdb-attribution-window.sqlite.gz")
			opts := in.options()
			boom := errors.New("injected failure")
			opts.Hook = func(at string) error {
				if at == checkpoint {
					return boom
				}
				return nil
			}
			if _, err := Run(ctxBg, opts); !errors.Is(err, boom) {
				t.Fatalf("got %v", err)
			}
			journal, ok, _ := ReadJournal(in.store)
			if !ok || journal.State != StateRecovered || journal.LastError != "failed" {
				t.Fatalf("journal %+v", journal)
			}
			in.assertOriginal(t)
			if backups := in.adoptionBackups(t); len(backups) != 0 {
				t.Fatalf("the backup of the failed adoption was kept: %v", backups)
			}
		})
	}
}

func TestRun_FreshInstall(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "store")
	report, err := Run(ctxBg, Options{DataDir: dir})
	if err != nil || report.Outcome != OutcomeFresh {
		t.Fatalf("%+v %v", report, err)
	}
	journal, ok, _ := ReadJournal(dir)
	if !ok || !journal.Fresh || journal.State != StateCommitted {
		t.Fatalf("%+v", journal)
	}
	if _, err := os.Stat(dir + "-adoption-backups"); err == nil {
		t.Fatal("a fresh install made a backup")
	}
	// 全新安装同样写好缺省设置（没有给 Swift 根目录时没有导出目录；记忆模型未配置）。
	st, err := store.Open(ctxBg, dir, store.Options{})
	if err != nil {
		t.Fatal(err)
	}
	snap, _ := st.Settings(ctxBg)
	_ = st.Close()
	if snap.Version != 1 || snap.Settings.MemoryModel != nil {
		t.Fatalf("version %d, %+v", snap.Version, snap.Settings)
	}
	// 再跑一次不改动 Hub 自己的设置。
	if again, err := Run(ctxBg, Options{DataDir: dir}); err != nil || again.SettingsImported {
		t.Fatalf("%+v %v", again, err)
	}
}

func TestRun_FreshInstallTakesTheAppConfig(t *testing.T) {
	root := t.TempDir()
	memory := filepath.Join(root, "memory")
	writeFile(t, filepath.Join(root, "config.json"), `{"memory": {"root": `+strconv.Quote(memory)+`, "language": "ja"}, "observations": {"storesImages": false}}`)
	dir := filepath.Join(root, "store")
	report, err := Run(ctxBg, Options{DataDir: dir, SwiftRoot: root})
	if err != nil || report.Outcome != OutcomeFresh || !report.SettingsImported {
		t.Fatalf("%+v %v", report, err)
	}
	st, err := store.Open(ctxBg, dir, store.Options{})
	if err != nil {
		t.Fatal(err)
	}
	snap, _ := st.Settings(ctxBg)
	_ = st.Close()
	if snap.Settings.MemoryLanguage != "ja" || snap.Settings.StoresImages || snap.Settings.MemoryExportDirectory != memory {
		t.Fatalf("%+v", snap.Settings)
	}
}

// v0.2.x 的旧数据（Markdown 记忆、旧的抽取结果）而没有数据库：拒绝，不建库、不写日志、不动旧数据（Hub 不实现 v0.2 的迁移）。
func TestRun_RefusesLegacyDataWithoutADatabase(t *testing.T) {
	cases := map[string]func(root, memory string){
		"markdown memory": func(root, memory string) { writeFile(t, filepath.Join(memory, "work.md"), "# 工作\n") },
		"nested markdown": func(root, memory string) { writeFile(t, filepath.Join(memory, "daily", "2026-10-19.md"), "- x\n") },
		"extracted days": func(root, memory string) {
			writeFile(t, filepath.Join(root, "extracted", "2026-10-19", "segments.json"), "[]")
		},
	}
	for name, seed := range cases {
		t.Run(name, func(t *testing.T) {
			root := t.TempDir()
			memory := filepath.Join(root, "memory")
			writeFile(t, filepath.Join(root, "config.json"), `{"memory": {"root": `+strconv.Quote(memory)+`}}`)
			seed(root, memory)
			dir := filepath.Join(root, "store")
			report, err := Run(ctxBg, Options{DataDir: dir, SwiftRoot: root})
			if !errors.Is(err, ErrLegacyData) || report.Outcome != "" {
				t.Fatalf("%+v %v", report, err)
			}
			if _, err := os.Stat(filepath.Join(dir, store.DatabaseFileName)); !errors.Is(err, os.ErrNotExist) {
				t.Fatalf("a database was created: %v", err)
			}
			if _, ok, _ := ReadJournal(dir); ok {
				t.Fatal("a journal was written")
			}
		})
	}
	// 隐藏文件、空的 extracted/ 与没有 segments.json 的日期目录不算旧数据（应用每次启动都会建空的 extracted/）。
	t.Run("not legacy", func(t *testing.T) {
		root := t.TempDir()
		memory := filepath.Join(root, "memory")
		writeFile(t, filepath.Join(root, "config.json"), `{"memory": {"root": `+strconv.Quote(memory)+`}}`)
		writeFile(t, filepath.Join(memory, ".obsidian", "notes.md"), "x")
		writeFile(t, filepath.Join(memory, "README.txt"), "x")
		writeFile(t, filepath.Join(root, "extracted", "2026-10-19", "frames.json"), "[]")
		report, err := Run(ctxBg, Options{DataDir: filepath.Join(root, "store"), SwiftRoot: root})
		if err != nil || report.Outcome != OutcomeFresh {
			t.Fatalf("%+v %v", report, err)
		}
	})
}

// 主数据库被删掉（`brew uninstall --zap`）、导出留在记忆目录里：重新安装时不当作 v0.2 的数据。
// 只认标记里路径与内容都对得上的文件；v0.2 的文件、改过的导出、没有标记的目录（旧版本的导出）照旧拒绝。都不改动任何文件。
func TestRun_LeftoverExportsAreNotLegacyData(t *testing.T) {
	root := t.TempDir()
	memory := filepath.Join(root, "memory")
	source, err := store.Open(ctxBg, filepath.Join(root, "old"), store.Options{})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := source.CreateMemory(ctxBg, store.MemoryWrite{
		Category: "work", Text: "合成的一条记忆", SourceDays: []string{"2026-10-19"},
		Privacy: store.FixedPrivacy(*domain.Verdict(domain.Personal, domain.BasisUser)),
	}, nil, domain.AuthorUser(), time.Now()); err != nil {
		t.Fatal(err)
	}
	if _, err := export.New(source, export.Options{}).Run(ctxBg, memory, export.RunOptions{}); err != nil {
		t.Fatal(err)
	}
	if err := source.Close(); err != nil {
		t.Fatal(err)
	}
	marker := filepath.Join(memory, export.MarkerFileName)
	work := filepath.Join(memory, "work.md")
	exported, err := os.ReadFile(work)
	if err != nil {
		t.Fatal(err)
	}
	cases := map[string]struct {
		change func(memory string)
		fresh  bool
	}{
		"only exports":       {func(string) {}, true},
		"a v0.2 file beside": {func(m string) { writeFile(t, filepath.Join(m, "daily", "2026-10-19.md"), "- x\n") }, false},
		"an edited export":   {func(m string) { writeFile(t, filepath.Join(m, "work.md"), string(exported)+"mine\n") }, false},
		"an export moved":    {func(m string) { writeFile(t, filepath.Join(m, "goals.md"), string(exported)) }, false},
		"no marker":          {func(m string) { _ = os.Remove(filepath.Join(m, export.MarkerFileName)) }, false},
		"a damaged marker":   {func(m string) { writeFile(t, filepath.Join(m, export.MarkerFileName), "{") }, false},
		"an unknown marker":  {func(m string) { writeFile(t, filepath.Join(m, export.MarkerFileName), `{"format":"x","version":1}`) }, false},
		"extracted days as well": {func(m string) {
			writeFile(t, filepath.Join(filepath.Dir(m), "extracted", "2026-10-19", "segments.json"), "[]")
		}, false},
	}
	for name, c := range cases {
		t.Run(name, func(t *testing.T) {
			root := t.TempDir()
			copied := filepath.Join(root, "memory")
			if err := os.CopyFS(copied, os.DirFS(memory)); err != nil {
				t.Fatal(err)
			}
			if _, err := os.Stat(marker); err != nil {
				t.Fatal(err)
			}
			writeFile(t, filepath.Join(root, "config.json"), `{"memory": {"root": `+strconv.Quote(copied)+`}}`)
			c.change(copied)
			before, err := os.ReadFile(filepath.Join(copied, "work.md"))
			if err != nil {
				t.Fatal(err)
			}
			report, err := Run(ctxBg, Options{DataDir: filepath.Join(root, "store"), SwiftRoot: root})
			if c.fresh && (err != nil || report.Outcome != OutcomeFresh) || !c.fresh && !errors.Is(err, ErrLegacyData) {
				t.Fatalf("%+v %v", report, err)
			}
			if after, err := os.ReadFile(filepath.Join(copied, "work.md")); err != nil || string(after) != string(before) {
				t.Fatalf("work.md changed: %v", err)
			}
		})
	}
}

// Swift 的库还没有"数据库是记忆的真相"的标记、记忆目录里却有 Markdown：v0.3.x 的应用内迁移没做或没做完。
// 拒绝，不写日志、不动数据库与旧记忆；没有旧数据时照常接管（标记缺失本身不是问题）。
func TestRun_RefusesASwiftDatabaseWhoseLegacyDataWasNotMigrated(t *testing.T) {
	in := newInstall(t, "grdb-people.sqlite.gz")
	db := filepath.Join(in.store, store.DatabaseFileName)
	clear := func() {
		conn, err := sql.Open("sqlite", db)
		if err != nil {
			t.Fatal(err)
		}
		defer conn.Close()
		if _, err := conn.Exec("DELETE FROM cursor WHERE name = ?", store.MemoryTruthCursor); err != nil {
			t.Fatal(err)
		}
	}
	clear()
	before, err := store.BaselineFingerprints(ctxBg, db, false)
	if err != nil {
		t.Fatal(err)
	}
	report, err := Run(ctxBg, in.options())
	if !errors.Is(err, ErrLegacyData) || report.Outcome != "" {
		t.Fatalf("%+v %v", report, err)
	}
	if _, ok, _ := ReadJournal(in.store); ok {
		t.Fatal("a journal was written")
	}
	after, err := store.BaselineFingerprints(ctxBg, db, false)
	if err != nil {
		t.Fatal(err)
	}
	if !maps.Equal(before, after) {
		t.Fatal("the database changed")
	}
	if _, err := os.Stat(filepath.Join(in.memory, "work.md")); err != nil {
		t.Fatal(err)
	}

	// 没有旧数据：照常接管。
	if err := os.RemoveAll(in.memory); err != nil {
		t.Fatal(err)
	}
	if report, err := Run(ctxBg, in.options()); err != nil || report.Outcome != OutcomeAdopted {
		t.Fatalf("%+v %v", report, err)
	}
}

// 有其他进程打开着数据库（这里是 sqlite3 命令行，代表 Swift 应用或进程内模式的 amai-mcp）：拒绝，不做任何改动。
func TestRun_RefusesWhileAnotherProcessHasTheDatabaseOpen(t *testing.T) {
	sqlite, err := exec.LookPath("sqlite3")
	if err != nil {
		t.Skip("no sqlite3 command")
	}
	in := newInstall(t, "grdb-people.sqlite.gz")
	cmd := exec.Command(sqlite, in.db())
	stdin, err := cmd.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	ready, _ := cmd.StdoutPipe()
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() { _ = stdin.Close(); _ = cmd.Wait() }()
	if _, err := io.WriteString(stdin, "SELECT 'ready' FROM memory LIMIT 1;\n"); err != nil {
		t.Fatal(err)
	}
	buf := make([]byte, 6)
	if _, err := io.ReadFull(ready, buf); err != nil {
		t.Fatal(err)
	}
	if _, err := Run(ctxBg, in.options()); !errors.Is(err, ErrInUse) {
		t.Fatalf("got %v", err)
	}
	if Pending(in.store) {
		t.Fatal("a refused adoption left a journal")
	}
	in.assertOriginal(t)
}

// 回滚（reverse）：接管之后写入的数据与删除都保留，schema 回到 v7 基线，Swift 的迁移台账仍是 v1–v7。
func TestRollback_ReverseKeepsDataWrittenAfterTheCommit(t *testing.T) {
	in := newInstall(t, "grdb-attribution-window.sqlite.gz")
	if _, err := Run(ctxBg, in.options()); err != nil {
		t.Fatal(err)
	}
	st, err := store.Open(ctxBg, in.store, store.Options{})
	if err != nil {
		t.Fatal(err)
	}
	before, _ := st.Statistics(ctxBg)
	noteID, err := st.CreateNote(ctxBg, store.DayNotes("2026-10-20"), "a note written after the adoption", nil, store.NoteAuthorUser, time.Now())
	if err != nil {
		t.Fatal(err)
	}
	from := time.Date(2026, 10, 20, 14, 0, 0, 0, time.FixedZone("JST", 9*3600))
	if _, err := st.Erase(ctxBg, from, from.Add(20*time.Minute), time.Now()); err != nil {
		t.Fatal(err)
	}
	after, _ := st.Statistics(ctxBg)
	_ = st.Close()
	in.plantHubIdentity(t)
	in.saveHubChat(t, "hub-only")
	if after.Observations >= before.Observations {
		t.Fatalf("the erase deleted nothing (%d → %d)", before.Observations, after.Observations)
	}

	report, err := Rollback(ctxBg, in.options(), RollbackReverse)
	if err != nil {
		t.Fatal(err)
	}
	if len(report.Reverse.DroppedObjects) == 0 || len(report.Reverse.DroppedColumns) != 21 || !report.ChatReturned {
		t.Fatalf("report %+v", report)
	}
	if got := lineage(t, in.store); got != store.LineageSwift {
		t.Fatalf("lineage %v", got)
	}
	if problem, err := store.SchemaMatchesBaseline(ctxBg, in.db()); err != nil || problem != "" {
		t.Fatalf("schema: %q %v", problem, err)
	}
	if err := store.CheckSwiftMigrations(ctxBg, in.db()); err != nil {
		t.Fatal(err)
	}
	fp, _ := store.BaselineFingerprints(ctxBg, in.db(), false)
	if fp["observation"].Rows != int64(after.Observations) || fp["note"].Rows != in.original["note"].Rows+1 || fp["tombstone"].Rows != in.original["tombstone"].Rows+1 {
		t.Fatalf("observations %d (want %d), notes %d, tombstones %d", fp["observation"].Rows, after.Observations, fp["note"].Rows, fp["tombstone"].Rows)
	}
	_ = noteID
	in.assertNoHubResidue(t, "hub-only")
	// 再次执行回滚：已经回滚过，只补做清理。
	if _, err := Rollback(ctxBg, in.options(), RollbackReverse); !errors.Is(err, ErrNotAdopted) {
		t.Fatalf("a second rollback: %v", err)
	}
	// 再次接管：日志里的删除照样有效，数据与回滚前相同。
	again, err := Run(ctxBg, in.options())
	if err != nil || again.Outcome != OutcomeAdopted {
		t.Fatalf("re-adopt: %+v %v", again, err)
	}
}

// 回滚（snapshot）：回到接管前的快照，但接管之后用户删除的数据不会重新出现（按当前的墓碑日志重放）。
func TestRollback_SnapshotReplaysDeletionsMadeAfterTheCommit(t *testing.T) {
	in := newInstall(t, "grdb-attribution-window.sqlite.gz")
	if _, err := Run(ctxBg, in.options()); err != nil {
		t.Fatal(err)
	}
	st, err := store.Open(ctxBg, in.store, store.Options{})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := st.CreateNote(ctxBg, store.DayNotes("2026-10-20"), "lost on a snapshot rollback", nil, store.NoteAuthorUser, time.Now()); err != nil {
		t.Fatal(err)
	}
	from := time.Date(2026, 10, 20, 14, 0, 0, 0, time.FixedZone("JST", 9*3600))
	if _, err := st.Erase(ctxBg, from, from.Add(20*time.Minute), time.Now()); err != nil {
		t.Fatal(err)
	}
	erased, _ := st.Statistics(ctxBg)
	_ = st.Close()
	in.plantHubIdentity(t)
	in.saveHubChat(t, "hub-only")

	report, err := Rollback(ctxBg, in.options(), RollbackSnapshot)
	if err != nil {
		t.Fatal(err)
	}
	// 改名保留的：回滚前的数据库、Swift 原来的对话记录。
	if report.TombstonesReplayed != 1 || len(report.SetAside) != 2 || !report.ChatReturned {
		t.Fatalf("report %+v", report)
	}
	if got := lineage(t, in.store); got != store.LineageSwift {
		t.Fatalf("lineage %v", got)
	}
	if problem, err := store.SchemaMatchesBaseline(ctxBg, in.db()); err != nil || problem != "" {
		t.Fatalf("schema: %q %v", problem, err)
	}
	fp, _ := store.BaselineFingerprints(ctxBg, in.db(), false)
	if fp["observation"].Rows != int64(erased.Observations) {
		t.Fatalf("observations %d after the rollback, %d after the erase: deleted data came back", fp["observation"].Rows, erased.Observations)
	}
	if fp["note"].Rows != in.original["note"].Rows {
		t.Fatal("the snapshot rollback kept a note written after the commit")
	}
	// 没有删除的表与接管前相同。
	for _, table := range []string{"memory", "activity", "person", "grdb_migrations"} {
		if fp[table] != in.original[table] {
			t.Fatalf("%s differs from before the adoption", table)
		}
	}
	journal, _, _ := ReadJournal(in.store)
	if journal.State != StateRolledBack || journal.RollbackMode != "snapshot" {
		t.Fatalf("%+v", journal)
	}
	// 回滚前的数据库保留在备份目录里。
	if _, err := os.Stat(report.SetAside[0]); err != nil {
		t.Fatal(err)
	}
	in.assertNoHubResidue(t, "hub-only")
	// 再次接管：备份恢复同样不让删除的数据回来。
	again, err := Run(ctxBg, in.options())
	if err != nil || again.Outcome != OutcomeAdopted {
		t.Fatalf("%+v %v", again, err)
	}
	st, _ = store.Open(ctxBg, in.store, store.Options{})
	stats, _ := st.Statistics(ctxBg)
	_ = st.Close()
	if stats.Observations != erased.Observations {
		t.Fatal("deleted data came back after re-adoption")
	}
}

// 不知道 Swift 的根目录（非标准布局、没有给 --swift-root）时对话记录复制不回去：Hub 那一份是唯一的一份，回滚不删它；身份照样删。
func TestRollback_KeepsTheHubChatWhenItCannotBeReturned(t *testing.T) {
	in := newInstall(t, "grdb-people.sqlite.gz")
	data := filepath.Join(in.root, "data")
	if err := os.Rename(in.store, data); err != nil {
		t.Fatal(err)
	}
	opts := Options{DataDir: data, SwiftRoot: in.root, BackupRoot: filepath.Join(in.root, "backups"), HostVersion: "test", Home: in.root}
	if report, err := Run(ctxBg, opts); err != nil || !report.ChatImported {
		t.Fatalf("%+v %v", report, err)
	}
	writeFile(t, filepath.Join(data, "identity", "host-key.pem"), "synthetic key")
	opts.SwiftRoot = ""
	report, err := Rollback(ctxBg, opts, RollbackReverse)
	if err != nil || report.ChatReturned {
		t.Fatalf("%+v %v", report, err)
	}
	if _, err := os.Stat(filepath.Join(data, "index", "assistant.sqlite")); err != nil {
		t.Fatalf("the only copy of the assistant history was removed: %v", err)
	}
	if _, err := os.Stat(filepath.Join(data, "identity")); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("identity/ was left: %v", err)
	}
}

func TestRollback_RequiresACommittedAdoption(t *testing.T) {
	in := newInstall(t, "grdb-people.sqlite.gz")
	if _, err := Rollback(ctxBg, in.options(), RollbackReverse); !errors.Is(err, ErrNotAdopted) {
		t.Fatalf("got %v", err)
	}
	in.assertOriginal(t)
}

func TestCheckpointsAreUnique(t *testing.T) {
	seen := slices.Clone(Checkpoints)
	slices.Sort(seen)
	if len(slices.Compact(seen)) != len(Checkpoints) {
		t.Fatal("duplicate checkpoints")
	}
}

// 逐项核对 Swift ConfigStore 的语义：缺字段、坏字段时的缺省值与 Swift 相同。
func TestSwiftConfigImportFollowsTheSwiftDefaults(t *testing.T) {
	apply := func(t *testing.T, text string) store.HubSettings {
		t.Helper()
		var cfg swiftConfig
		if err := json.Unmarshal([]byte(text), &cfg); err != nil {
			t.Fatal(err)
		}
		settings := store.DefaultHubSettings()
		if err := cfg.apply(&settings, "/export"); err != nil {
			t.Fatal(err)
		}
		return settings
	}
	// 只有记忆目录与语言（首次启动后 Swift 一定会写下的两项）：其余与 Swift 的缺省值相同。
	got := apply(t, `{"memory":{"root":"~/.amai/memory","language":"ja"}}`)
	want := store.DefaultHubSettings()
	want.MemoryLanguage, want.MemoryExportDirectory = "ja", "/export"
	backupOff := false
	want.Backup.Enabled = &backupOff
	if g, w := mustJSON(t, got), mustJSON(t, want); g != w {
		t.Fatalf("defaults:\n got %s\nwant %s", g, w)
	}
	if !got.StoresImages || got.ImageRetentionDays == nil || *got.ImageRetentionDays != 30 || got.TextRetentionDays != nil ||
		!got.MemoryGenerationEnabled || got.InitialBackfillHours != 24 || got.CloudEngineImages || got.MCPEnabled() ||
		got.Assistant.Agent != nil || got.Assistant.CloudAcknowledged || !got.Assistant.ScreenUserInput || got.MemoryModel != nil {
		t.Fatalf("defaults %+v", got)
	}
	// 图像保留期显式写成 null 是永久保留；没有这个键是 30 天。
	if s := apply(t, `{"observations":{"imageRetentionDays":null}}`); s.ImageRetentionDays != nil {
		t.Fatal("null image retention must mean forever")
	}
	// 坏掉的助手模型（source 解码失败）= 没有选（Swift 的 try?）；不认识的语言不导入。
	if s := apply(t, `{"assistant":{"agent":{"source":7}},"memory":{"language":"xx"}}`); s.Assistant.Agent != nil || s.MemoryLanguage != "zh-Hans" {
		t.Fatalf("%+v", s)
	}
	// 坏掉的记忆模型：取缺省（本机模型）。
	if s := apply(t, `{"consolidationModel":7}`); s.MemoryModel != nil {
		t.Fatalf("%s", s.MemoryModel)
	}
	// 确认过的云端引擎与看图开关原样导入。
	s := apply(t, `{"memoryGeneration":{"confirmedCloudEngine":"claude-code:sonnet","enabled":true},"observations":{"cloudEngineImages":true,"textRetentionDays":7}}`)
	if s.ConfirmedCloudEngine == nil || *s.ConfirmedCloudEngine != "claude-code:sonnet" || !s.CloudEngineImages || s.TextRetentionDays == nil || *s.TextRetentionDays != 7 {
		t.Fatalf("%+v", s)
	}
}

func mustJSON(t *testing.T, v any) string {
	t.Helper()
	data, err := json.Marshal(v)
	if err != nil {
		t.Fatal(err)
	}
	return string(data)
}

// 导入只在第一次接管时做一次：之后 Hub 上的修改不被 config.json 覆盖；中途被杀之后重新接管会重新导入。
func TestSettingsImportHappensOnceAndIsRedoneAfterARecovery(t *testing.T) {
	in := newInstall(t, "grdb-people.sqlite.gz")
	opts := in.options()
	opts.Hook = func(at string) error {
		if at == "adopt.settings" {
			return ErrSimulatedCrash
		}
		return nil
	}
	if _, err := Run(ctxBg, opts); !errors.Is(err, ErrSimulatedCrash) {
		t.Fatal(err)
	}
	report, err := Run(ctxBg, in.options())
	if err != nil || !report.Recovered || !report.SettingsImported {
		t.Fatalf("%+v %v", report, err)
	}
	st, err := store.Open(ctxBg, in.store, store.Options{})
	if err != nil {
		t.Fatal(err)
	}
	snap, _ := st.Settings(ctxBg)
	if snap.Version != 1 || snap.Settings.MemoryLanguage != "en" {
		t.Fatalf("version %d, %+v", snap.Version, snap.Settings)
	}
	if _, err := st.UpdateSettings(ctxBg, 1, func(s *store.HubSettings) error { s.MemoryLanguage = "ja"; return nil }, time.Now()); err != nil {
		t.Fatal(err)
	}
	_ = st.Close()
	if again, err := Run(ctxBg, in.options()); err != nil || again.SettingsImported {
		t.Fatalf("%+v %v", again, err)
	}
	st, _ = store.Open(ctxBg, in.store, store.Options{})
	snap, _ = st.Settings(ctxBg)
	_ = st.Close()
	if snap.Settings.MemoryLanguage != "ja" {
		t.Fatal("a later run overwrote the hub's own settings")
	}
}
