package app

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// 对外 MCP 的检索：每个客户端一个索引文件（index/recall/），重启后照样打开，用户删除的内容从每一个索引里清掉。
func TestRecall_PerPrincipalIndexFilesAreScrubbedAndReopened(t *testing.T) {
	const canary = "CANARY-RECALL-7781"
	dir := t.TempDir()
	configure := func(c *Config) { c.DataDir, c.Jobs.Disabled = dir, true }
	th := startHub(t, configure)
	created, err := th.hub.Store.CreateMemory(ctxBg, store.MemoryWrite{
		Category: "work", Text: canary + " 迁移计划",
		Privacy: store.FixedPrivacy(domain.PrivacyVerdict{Level: domain.Level(domain.Personal), Basis: domain.BasisRule("test")}),
	}, nil, domain.AuthorImporter(), time.Now())
	if err != nil {
		t.Fatal(err)
	}
	agent := domain.External("mcp:agent")
	if err := th.hub.Store.SetGrant(ctxBg, agent, domain.ScopeMemory("work"), domain.Personal, store.GrantOptions{}, time.Now()); err != nil {
		t.Fatal(err)
	}
	source, err := th.hub.mcpRecall.source(ctxBg, agent)
	if err != nil {
		t.Fatal(err)
	}
	hits, err := source.SearchForRecall(ctxBg, canary, 5, time.Now(), nil)
	if err != nil || len(hits) != 1 || hits[0].ID != created.ID {
		t.Fatalf("hits %+v %v", hits, err)
	}
	file := filepath.Join(dir, indexDirectory, store.PrincipalRecallDirectory, principalRecallFileName(agent))
	if !containsInFiles(t, file, canary) {
		t.Fatal("the client's index does not hold the record")
	}
	// 同一份设置与授权：来源复用；授权变了重建。
	if again, _ := th.hub.mcpRecall.source(ctxBg, agent); again != source {
		t.Fatal("the source was rebuilt without a change")
	}

	if _, err := th.hub.Store.DeleteMemory(ctxBg, created.ID, domain.AuthorUser()); err != nil {
		t.Fatal(err)
	}
	if _, err := th.hub.scrubDeleted(ctxBg, false); err != nil {
		t.Fatal(err)
	}
	if containsInFiles(t, file, canary) {
		t.Fatal("the deleted memory is still in the client's index")
	}

	// 重启：已有的索引文件在启动时打开（删除后的清理覆盖它）；0.5.0 的内置助手留下的那一份删掉。
	shutdown(t, th)
	retired := filepath.Join(dir, indexDirectory, store.RecallIndexFileName)
	for _, suffix := range []string{"", "-wal"} {
		if err := os.WriteFile(retired+suffix, []byte(canary), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	th = startHub(t, configure)
	if n := len(th.hub.recalls.all()); n != 1 {
		t.Fatalf("indexes after restart = %d", n)
	}
	if containsInFiles(t, retired, canary) {
		t.Fatal("the retired assistant's index is still there")
	}
}

func containsInFiles(t *testing.T, path, needle string) bool {
	t.Helper()
	for _, suffix := range []string{"", "-wal"} {
		data, err := os.ReadFile(path + suffix)
		if err != nil && !os.IsNotExist(err) {
			t.Fatal(err)
		}
		if strings.Contains(string(data), needle) {
			return true
		}
	}
	return false
}
