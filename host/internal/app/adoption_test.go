package app

import (
	"encoding/json"
	"io"
	"log/slog"
	"os"
	"path/filepath"
	"testing"
	"time"

	amaiv1 "github.com/Penrose0v0/Amai/host/gen/amai/v1"
	"github.com/Penrose0v0/Amai/host/internal/app/apptest"
	"github.com/Penrose0v0/Amai/host/internal/llm"
	"github.com/Penrose0v0/Amai/host/internal/llm/llmtest"
	"github.com/Penrose0v0/Amai/host/internal/secrets"
	"github.com/Penrose0v0/Amai/host/internal/store"
)

// 接管之后功能不退化（§8.4 第 4 步）：config.json 里归 Host 的设置进了设置表，App 钥匙串里的凭据经管理端点的同一个
// 实现进了 Host 的凭据存储；记忆生成的引擎可用、助手选得出模型（测试用的假模型，不联网）。
func TestAdoption_ImportsSettingsAndSecretsSoGenerationAndAssistantWork(t *testing.T) {
	root := t.TempDir()
	dataDir := filepath.Join(root, "store")
	if err := os.Rename(swiftDatabase(t), dataDir); err != nil {
		t.Fatal(err)
	}
	memory := filepath.Join(root, "memory")
	if err := os.MkdirAll(memory, 0o700); err != nil {
		t.Fatal(err)
	}
	model := map[string]any{"mode": "apiKey", "provider": "anthropic", "anthropicModel": "claude-test-model"}
	config, _ := json.Marshal(map[string]any{
		"memory":             map[string]any{"root": memory, "language": "en"},
		"consolidationModel": model,
		"memoryGeneration":   map[string]any{"enabled": true, "confirmedCloudEngine": "anthropic:claude-test-model"},
		"assistant":          map[string]any{"agent": map[string]any{"source": model}, "cloudAcknowledged": true},
	})
	if err := os.WriteFile(filepath.Join(root, "config.json"), config, 0o600); err != nil {
		t.Fatal(err)
	}

	keys := secrets.NewFile(filepath.Join(t.TempDir(), "secrets"))
	fake := func(store.HostSettings) (llm.Model, error) {
		return llmtest.New(llmtest.Turns(llmtest.Say("scripted"))), nil
	}
	host, err := Start(ctxBg, Config{
		DataDir: dataDir, SocketPath: filepath.Join(apptest.ShortDir(t), "h.sock"),
		Logger: slog.New(slog.NewTextHandler(io.Discard, nil)), Secrets: keys,
		AdoptSwiftDatabase: true, Adoption: AdoptionConfig{SwiftRoot: root, MemoryDir: memory},
		AssistantModel: fake, Jobs: JobsConfig{Disabled: true},
		// 即使启动配置的缺省是开启（独立形态显式给出了目录），接管 v0.3.x 之后定时备份也是关闭：v0.3.x 没有定时备份。
		Backup: BackupConfig{Dir: filepath.Join(root, "backups"), DefaultEnabled: true},
	})
	if err != nil {
		t.Fatal(err)
	}
	defer host.Shutdown(ctxBg)

	snap, err := host.Store.Settings(ctxBg)
	if err != nil {
		t.Fatal(err)
	}
	if s := snap.Settings; s.MemoryLanguage != "en" || s.ConfirmedCloudEngine == nil || !s.Assistant.CloudAcknowledged || s.MemoryExportDirectory != memory {
		t.Fatalf("imported settings %+v", s)
	}
	if e := snap.Settings.Backup.Enabled; e == nil || *e || host.currentBackupPolicy().Enabled {
		t.Fatalf("scheduled backups after the adoption: %v %+v", e, host.currentBackupPolicy())
	}
	if err := host.Jobs.RunNow(ctxBg, jobBackup); !isSkip(err, "disabled") {
		t.Fatalf("scheduled backup after the adoption: %v", err)
	}

	// 导入之前：没有 Key，记忆生成的引擎不可用、助手不可用。
	reporter := host.memgen.(memoryGenerationReporter)
	readiness := func() amaiv1.MemoryEngineReadiness {
		if g, ok := host.memgen.(*schedulerGeneration); ok {
			g.readinessMu.Lock()
			g.readinessAt = time.Time{}
			g.readinessMu.Unlock()
		}
		report, _ := reporter.Report(ctxBg)
		return report.Readiness
	}
	if got := readiness(); got != amaiv1.MemoryEngineReadiness_MEMORY_ENGINE_READINESS_UNAVAILABLE {
		t.Fatalf("before the key import: %v", got)
	}
	// 不用假模型时按设置真实地选（只构造客户端，不联网）：没有 Key 选不出来。
	realDeps := func() assistantModelDeps {
		deps := host.assistant.modelDeps(snap.Settings)
		deps.testModel = nil
		return deps
	}
	if _, err := selectAssistantModel(ctxBg, snap.Settings, realDeps()); err == nil {
		t.Fatal("the assistant had a model before the key was imported")
	}

	// App 读自己的钥匙串交给 Host（与 POST /v1/admin/secrets/import 同一个实现）。只填空，重复调用不覆盖。
	result, err := host.ImportDeviceSecrets([]SecretImport{{Name: secrets.NameAnthropic, Value: "sk-ant-test-key\n"}, {Name: "bogus", Value: "x"}})
	if err != nil || len(result.Imported) != 1 || result.Imported[0] != secrets.NameAnthropic {
		t.Fatalf("%+v %v", result, err)
	}
	again, _ := host.ImportDeviceSecrets([]SecretImport{{Name: secrets.NameAnthropic, Value: "sk-ant-other"}})
	if len(again.Imported) != 0 {
		t.Fatal("an import overwrote the host's key")
	}
	if key, _ := secrets.APIKey(keys, secrets.NameAnthropic); key != "sk-ant-test-key" {
		t.Fatal("the imported key was not stored as given")
	}

	if got := readiness(); got != amaiv1.MemoryEngineReadiness_MEMORY_ENGINE_READINESS_READY {
		t.Fatalf("after the import: %v", got)
	}
	if _, err := selectAssistantModel(ctxBg, snap.Settings, realDeps()); err != nil {
		t.Fatalf("assistant after the import: %v", err)
	}
	// 测试构建的假模型：导入的助手选择通过了"选了模型、确认过云端"的检查之后才用它，回答一轮。
	chosen, err := selectAssistantModel(ctxBg, snap.Settings, host.assistant.modelDeps(snap.Settings))
	if err != nil || chosen == nil {
		t.Fatalf("assistant with the fake model: %v", err)
	}
	if answer, err := llm.Complete(ctxBg, chosen, llm.Request{}); err != nil || answer != "scripted" {
		t.Fatalf("answer %q %v", answer, err)
	}
}

// 全新安装：Host 建的库必须带"数据库是记忆的真相"的标记，否则 Swift 的安装状态判定会把 Host 导出的 Markdown
// 当成 v0.2 的旧数据去迁移。已有的标记（接管来的库的切换时刻）不被改写。
func TestStart_MarksAFreshDatabaseAsTheMemoryTruth(t *testing.T) {
	th := startHost(t, nil)
	first, err := th.host.Store.MemoryTruthSwitchedAt(ctxBg)
	if err != nil || first == nil {
		t.Fatalf("marker %v %v", first, err)
	}
	dir := th.dir
	if err := th.host.Shutdown(ctxBg); err != nil {
		t.Fatal(err)
	}
	th.host = nil
	again := startHost(t, func(cfg *Config) { cfg.DataDir = dir })
	second, err := again.host.Store.MemoryTruthSwitchedAt(ctxBg)
	if err != nil || second == nil || !second.Equal(*first) {
		t.Fatalf("marker changed: %v → %v (%v)", first, second, err)
	}
}
