package export

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"io/fs"
	"log/slog"
	"os"
	"path/filepath"
	"reflect"
	"runtime"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// 导出行为的测试。前半部分移植 Tests/AmaiMemoryMigrationTests/MemoryExportTests.swift 与 PeopleExportTests.swift
// （用例名在注释里）；后半部分是冲突处理的各分支、故障、并发与日志。全部是合成数据。

var (
	ctx   = context.Background()
	owner = domain.Owner()
	user  = domain.AuthorUser()
	// writeAt：测试里固定的写入时间。
	writeAt = time.Unix(1_793_000_000, 0)
)

func newStore(t testing.TB) *store.Store {
	t.Helper()
	s, err := store.Open(ctx, t.TempDir(), store.Options{})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = s.Close() })
	return s
}

func userPrivacy(level domain.PrivacyLevel) store.DerivedPrivacy {
	return store.FixedPrivacy(*domain.Verdict(level, domain.BasisUser))
}

func createMemory(t testing.TB, s *store.Store, category string, section *string, text string, days ...string) string {
	t.Helper()
	created, err := s.CreateMemory(ctx, store.MemoryWrite{
		Category: category, Section: section, Text: text, SourceDays: days, Privacy: userPrivacy(domain.Personal),
	}, nil, user, writeAt)
	if err != nil {
		t.Fatal(err)
	}
	return created.ID
}

func createNote(t testing.TB, s *store.Store, scope store.NoteScope, body string, author store.NoteAuthor) string {
	t.Helper()
	id, err := s.CreateNote(ctx, scope, body, nil, author, writeAt)
	if err != nil {
		t.Fatal(err)
	}
	return id
}

func exporterFor(t testing.TB, s *store.Store, language Language) *Exporter {
	return New(s, Options{Language: language, Location: tokyo(t), Logger: slog.New(slog.NewTextHandler(io.Discard, nil))})
}

func renderedFiles(t testing.TB, e *Exporter) map[string]string {
	t.Helper()
	rendered, err := e.Render(ctx, "")
	if err != nil {
		t.Fatal(err)
	}
	files := map[string]string{}
	for _, file := range rendered.Files {
		files[file.Path] = string(file.Data)
	}
	return files
}

func mustRun(t testing.TB, e *Exporter, root string, options RunOptions) *Report {
	t.Helper()
	report, err := e.Run(ctx, root, options)
	if err != nil {
		t.Fatal(err)
	}
	return report
}

func readFile(t testing.TB, path string) string {
	t.Helper()
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	return string(data)
}

func conflictPaths(report *Report) []string {
	var paths []string
	for _, conflict := range report.Conflicts {
		paths = append(paths, conflict.Path)
	}
	return paths
}

// treeOf：目录下每个普通文件的内容（含隐藏文件）。
func treeOf(t testing.TB, root string) map[string]string {
	t.Helper()
	files := map[string]string{}
	for path, data := range goldenFiles(t, root) {
		files[path] = string(data)
	}
	return files
}

// MARK: 移植的 Swift 测试

// MemoryExportTests.readableByExistingCode（导入由 Swift 完成：用 preview-zh 库）：
// 七个文件，每个条目带稳定标识，项目的稳定 ID 与别名还在小节标题上，再导出一次什么都不用写。
func TestExport_ImportedStoreRoundTrips(t *testing.T) {
	s := openFixtureStore(t, "preview-zh")
	e := exporterFor(t, s, LanguageZhHans)
	target := filepath.Join(t.TempDir(), "export")
	report := mustRun(t, e, target, RunOptions{})
	if len(report.Conflicts) != 0 || len(report.Written) != 7 {
		t.Fatalf("first export: written %v conflicts %v", report.Written, report.Conflicts)
	}
	work := readFile(t, filepath.Join(target, "work.md"))
	for _, header := range []string{
		"### Lumen <!-- project:p-111111 -->\n", "### Lumen Lab 官网 <!-- project:p-222222 -->\n",
		"### Orbit <!-- aka:Atlas project:p-333333 -->\n", "### 变更记录\n",
	} {
		if !strings.Contains(work, header) {
			t.Errorf("work.md lacks %q", header)
		}
	}
	memories, err := s.SearchMemories(ctx, owner, store.MemoryQuery{
		Categories: []string{"work"}, Statuses: []store.MemoryStatus{store.MemoryActive, store.MemoryRetired}, Limit: 1000,
	})
	if err != nil || len(memories) == 0 {
		t.Fatal(err, len(memories))
	}
	for _, memory := range memories {
		if !strings.Contains(work, " id:"+memory.ID+" ") {
			t.Errorf("work.md lacks the stable id of %s", memory.ID)
		}
	}
	daily := readFile(t, filepath.Join(target, "daily", "2026-11-07.md"))
	if !strings.Contains(daily, "- 09:00–10:30 实现 Lumen 的离线同步队列 <!-- seg:687A25A4-4ED0-546E-9486-9B0ECAD6FE8C conf:0.88 src:sample -->") {
		t.Error("the timeline entry keeps the segment's id and provider")
	}
	if strings.Count(daily, "<!-- seg:") != 18 {
		t.Errorf("timeline entries: %d", strings.Count(daily, "<!-- seg:"))
	}
	again := mustRun(t, e, target, RunOptions{})
	if len(again.Written) != 0 || len(again.Unchanged) != 7 || len(again.Conflicts) != 0 {
		t.Errorf("second export: %+v", again)
	}
}

// MemoryExportTests.onlyActive
func TestExport_OnlyActiveMemories(t *testing.T) {
	s := newStore(t)
	keep := createMemory(t, s, "work", store.Str("A"), "保留", "2026-11-01")
	retired := createMemory(t, s, "work", store.Str("A"), "撤下")
	merged := createMemory(t, s, "work", store.Str("A"), "合并掉")
	if _, err := s.RetireMemory(ctx, retired, user, writeAt); err != nil {
		t.Fatal(err)
	}
	if err := s.MergeMemories(ctx, keep, []string{merged}, user, writeAt); err != nil {
		t.Fatal(err)
	}
	want := "# 工作\n\n## Amai 整理的记忆\n\n" + block(memoryBlockName, LanguageZhHans).beginMarker() + "\n### A\n- 保留 <!-- src:2026-11-01 id:" + keep + " -->\n<!-- amai:memory:end -->\n"
	if got := renderedFiles(t, exporterFor(t, s, LanguageZhHans))["work.md"]; got != want {
		t.Errorf("work.md:\n%s\nwant:\n%s", got, want)
	}
}

// MemoryExportTests.withoutImport
func TestExport_ContentCreatedWithoutImport(t *testing.T) {
	s := newStore(t)
	memory := createMemory(t, s, "social", nil, "和导师约了周五见面", "2026-11-06")
	createNote(t, s, store.CategoryNotes("social"), "我自己写的\n第二行", store.NoteAuthorUser)
	day := "2026-11-06"
	start := time.Date(2026, 11, 6, 9, 0, 0, 0, tokyo(t))
	confidence := 0.9
	outcome, err := s.UpsertActivity(ctx, store.ActivityWrite{
		Day: day, Start: start, End: start.Add(30 * time.Minute), Title: "写周报", Summary: "整理本周进展。", Category: "work",
		Confidence: &confidence, Privacy: userPrivacy(domain.Personal),
	}, nil, user, writeAt)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := s.UpsertActivity(ctx, store.ActivityWrite{
		Day: day, Start: start.Add(30 * time.Minute), End: start.Add(time.Hour), Title: "离开", Category: "idle",
		Privacy: store.InheritedPrivacy(store.PrivacyFloor{}),
	}, nil, domain.AuthorSystem("rule:idle"), writeAt); err != nil {
		t.Fatal(err)
	}
	createNote(t, s, store.DayNotes(day), "今天的摘要。\n", store.NoteAuthorImportedDigest)
	createNote(t, s, store.DayNotes(day), "今天的随笔", store.NoteAuthorUser)

	files := renderedFiles(t, exporterFor(t, s, LanguageEn))
	if len(files) != 2 {
		t.Fatalf("files: %v", sortedPaths(files))
	}
	wantSocial := "# Social\n\n## Curated by Amai\n\n" + block(memoryBlockName, LanguageEn).beginMarker() +
		"\n- 和导师约了周五见面 <!-- src:2026-11-06 id:" + memory + " -->\n<!-- amai:memory:end -->\n\n我自己写的\n第二行"
	if files["social.md"] != wantSocial {
		t.Errorf("social.md:\n%s\nwant:\n%s", files["social.md"], wantSocial)
	}
	wantDaily := "# 2026-11-06\n\n## Summary\n\n" + block(digestBlockName, LanguageEn).beginMarker() + "\n今天的摘要。\n<!-- amai:digest:end -->\n\n" +
		"## Timeline\n\n" + block(timelineBlockName, LanguageEn).beginMarker() + "\n- 09:00–09:30 写周报 <!-- seg:" + outcome.ID +
		" conf:0.90 src:user -->\n  整理本周进展。\n<!-- amai:timeline:end -->\n\n今天的随笔"
	if files["daily/2026-11-06.md"] != wantDaily {
		t.Errorf("daily:\n%s\nwant:\n%s", files["daily/2026-11-06.md"], wantDaily)
	}
}

// MemoryExportTests.externalModification
func TestExport_ExternalModificationIsNotOverwritten(t *testing.T) {
	s := openFixtureStore(t, "preview-zh")
	e := exporterFor(t, s, LanguageZhHans)
	target := filepath.Join(t.TempDir(), "export")
	mustRun(t, e, target, RunOptions{})

	// 用户在编辑器里改了导出的文件；数据库里也有了新的记忆。
	goals := filepath.Join(target, "goals.md")
	edited := readFile(t, goals) + "\n我在导出的文件里加的一行\n"
	if err := os.WriteFile(goals, []byte(edited), 0o644); err != nil {
		t.Fatal(err)
	}
	createMemory(t, s, "goals", store.Str("计划"), "新的计划")
	createMemory(t, s, "work", store.Str("Lumen"), "新的进展")

	report := mustRun(t, e, target, RunOptions{})
	pending := filepath.Join(target, ".conflicts", "goals.md")
	if !reflect.DeepEqual(report.Written, []string{"work.md"}) {
		t.Errorf("written: %v", report.Written)
	}
	if !reflect.DeepEqual(report.Conflicts, []Conflict{{Path: "goals.md", Reason: ConflictModifiedExternally, Pending: pending}}) {
		t.Errorf("conflicts: %+v", report.Conflicts)
	}
	if readFile(t, goals) != edited {
		t.Error("the user's file was touched")
	}
	waiting := readFile(t, pending)
	if !strings.Contains(waiting, "- 新的计划") || strings.Contains(waiting, "我在导出的文件里加的一行") {
		t.Error("the pending file should hold this export's content")
	}
	// 没有处理之前，每次导出都照样报告，仍然不覆盖。
	if got := conflictPaths(mustRun(t, e, target, RunOptions{})); !reflect.DeepEqual(got, []string{"goals.md"}) {
		t.Errorf("conflicts on the next run: %v", got)
	}
	if readFile(t, goals) != edited {
		t.Error("the user's file was touched on the next run")
	}

	// 用户同意替换：先把他的版本另存，再写入。
	resolved := mustRun(t, e, target, RunOptions{Replacing: []string{"goals.md"}, Now: time.Unix(1_800_000_000, 0)})
	if len(resolved.Conflicts) != 0 || !reflect.DeepEqual(resolved.Written, []string{"goals.md"}) || len(resolved.Replaced) != 1 {
		t.Fatalf("resolved: %+v", resolved)
	}
	userCopy := resolved.Replaced[0].UserCopy
	if !strings.HasSuffix(filepath.ToSlash(userCopy), ".conflicts/goals.user-20270115-080000.md") {
		t.Errorf("user copy: %s", userCopy)
	}
	if readFile(t, userCopy) != edited || readFile(t, goals) != waiting {
		t.Error("the user's version must be saved before the file is replaced")
	}
	if _, err := os.Stat(pending); !errors.Is(err, fs.ErrNotExist) {
		t.Error("the pending file should be gone once the export is written")
	}
	if got := mustRun(t, e, target, RunOptions{}); len(got.Unchanged) != 7 {
		t.Errorf("after resolving: %+v", got)
	}
}

// repositorySample 把仓库里的合成示例目录（eval/samples/<name>）复制到一个临时目录。
func repositorySample(t testing.TB, name string) string {
	t.Helper()
	source := filepath.Join("..", "..", "..", "..", "eval", "samples", name)
	target := filepath.Join(t.TempDir(), "memory")
	for path, data := range goldenFiles(t, source) {
		destination := filepath.Join(target, filepath.FromSlash(path))
		if err := os.MkdirAll(filepath.Dir(destination), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(destination, data, 0o644); err != nil {
			t.Fatal(err)
		}
	}
	return target
}

// MemoryExportTests.existingFiles：preview-zh 库就是从 eval/samples/memory-preview 导入的。
func TestExport_FirstExportLeavesExistingFilesAlone(t *testing.T) {
	s := openFixtureStore(t, "preview-zh")
	e := exporterFor(t, s, LanguageZhHans)
	root := repositorySample(t, "memory-preview")
	before := treeOf(t, root)

	// 向记忆目录本身导出：那里的文件都不是导出生成的。
	report := mustRun(t, e, root, RunOptions{})
	if len(report.Written) != 0 {
		t.Errorf("written: %v", report.Written)
	}
	for _, conflict := range report.Conflicts {
		if conflict.Reason != ConflictNotCreatedByExport {
			t.Errorf("%s: %s", conflict.Path, conflict.Reason)
		}
	}
	want := []string{"daily/2026-11-06.md", "daily/2026-11-07.md", "finance.md", "general.md", "goals.md", "health.md", "work.md"}
	if got := conflictPaths(report); !reflect.DeepEqual(got, want) {
		t.Errorf("conflicts: %v", got)
	}
	after := treeOf(t, root)
	pending := 0
	for path := range after {
		if strings.HasPrefix(path, ".conflicts/") {
			pending++
			delete(after, path)
		}
	}
	if pending != 7 || !reflect.DeepEqual(after, before) {
		t.Errorf("pending files: %d; originals untouched: %v", pending, reflect.DeepEqual(after, before))
	}

	// 切换时：与导入时读到的文件逐字节相同的，全部内容已经在数据库里，可以直接替换。
	if err := os.WriteFile(filepath.Join(root, "ideas.md"), []byte("不归迁移管的文件\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	health := filepath.Join(root, "health.md")
	if err := os.WriteFile(health, []byte(readFile(t, health)+"\n导入之后我又加了一行\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	switched := mustRun(t, e, root, RunOptions{ReplacingImportedSources: true})
	if len(switched.Written) != 6 || !reflect.DeepEqual(conflictPaths(switched), []string{"health.md"}) {
		t.Errorf("switch export: written %v conflicts %v", switched.Written, conflictPaths(switched))
	}
	if !strings.HasSuffix(readFile(t, health), "\n导入之后我又加了一行\n") || readFile(t, filepath.Join(root, "ideas.md")) != "不归迁移管的文件\n" {
		t.Error("files changed after the import, and files the export does not own, stay as they are")
	}
	if !strings.Contains(readFile(t, filepath.Join(root, "work.md")), " id:m-") {
		t.Error("work.md should have been replaced")
	}
}

// MemoryExportTests.identicalFile
func TestExport_IdenticalFileIsAdopted(t *testing.T) {
	s := newStore(t)
	createMemory(t, s, "work", store.Str("A"), "一条记忆")
	e := exporterFor(t, s, LanguageZhHans)
	root := t.TempDir()
	if err := os.WriteFile(filepath.Join(root, "work.md"), []byte(renderedFiles(t, e)["work.md"]), 0o644); err != nil {
		t.Fatal(err)
	}
	report := mustRun(t, e, root, RunOptions{})
	if !reflect.DeepEqual(report.Unchanged, []string{"work.md"}) || len(report.Conflicts) != 0 || len(report.Written) != 0 {
		t.Errorf("report: %+v", report)
	}
	// 哈希记下了：之后数据库里有变化时直接更新，不算冲突。
	createMemory(t, s, "work", store.Str("A"), "又一条")
	if next := mustRun(t, e, root, RunOptions{}); !reflect.DeepEqual(next.Written, []string{"work.md"}) {
		t.Errorf("next: %+v", next)
	}
}

// MemoryExportTests.ownerSeesEverything
func TestExport_ReadsAsOwner(t *testing.T) {
	s := newStore(t)
	created, err := s.CreateMemory(ctx, store.MemoryWrite{
		Category: "health", Section: store.Str("医学诊断"), Text: "只有本人可读", Privacy: userPrivacy(domain.Restricted),
	}, nil, user, writeAt)
	if err != nil {
		t.Fatal(err)
	}
	protected, err := s.CreateMemory(ctx, store.MemoryWrite{
		Category: "health", Section: store.Str("医学诊断"), Text: "不发给云端", Privacy: userPrivacy(domain.CloudProhibited),
	}, nil, user, writeAt)
	if err != nil {
		t.Fatal(err)
	}
	health := renderedFiles(t, exporterFor(t, s, LanguageZhHans))["health.md"]
	if !strings.Contains(health, "- 只有本人可读 <!-- id:"+created.ID+" -->") || !strings.Contains(health, "- 不发给云端 <!-- id:"+protected.ID+" -->") {
		t.Errorf("restricted content must be exported:\n%s", health)
	}
}

// PeopleExportTests.peopleAreExportedWithTheirAssociations
func TestJSON_PeopleAreExportedWithTheirAssociations(t *testing.T) {
	s := newStore(t)
	importer := domain.AuthorImporter()
	personal := store.InheritedPrivacy(store.Floor(domain.Personal))
	memory := func(section, text string) string {
		created, err := s.CreateMemory(ctx, store.MemoryWrite{Category: "social", Section: &section, Text: text, Privacy: personal}, nil, importer, writeAt)
		if err != nil {
			t.Fatal(err)
		}
		return created.ID
	}
	kept, retired := memory("关系", "林溪是研究室同学"), memory("约定", "已经过期的约定")
	agent := domain.AuthorAgent("run-1")
	lin, err := s.CreatePerson(ctx, store.PersonWrite{
		DisplayName: "林溪", Aliases: []string{"小林"}, Attributes: map[string]string{store.PersonAttributeRelationship: "研究室同学"}, Privacy: personal,
	}, nil, []string{kept, retired}, agent, writeAt)
	if err != nil {
		t.Fatal(err)
	}
	old, err := s.CreatePerson(ctx, store.PersonWrite{DisplayName: "Lin Xi", Privacy: personal}, nil, nil, agent, writeAt)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := s.MergePeople(ctx, lin.ID, old.ID, user, nil, writeAt); err != nil {
		t.Fatal(err)
	}
	if _, err := s.RetireMemory(ctx, retired, user, writeAt); err != nil {
		t.Fatal(err)
	}

	data, err := exporterFor(t, s, LanguageZhHans).RenderJSON(ctx, time.Unix(1_800_000_000, 0))
	if err != nil {
		t.Fatal(err)
	}
	var root struct {
		Format     string `json:"format"`
		Version    int    `json:"version"`
		ExportedAt string `json:"exportedAt"`
		Memories   []struct {
			ID string `json:"id"`
		} `json:"memories"`
		People []struct {
			ID         string            `json:"id"`
			Name       string            `json:"name"`
			Aliases    []string          `json:"aliases"`
			Attributes map[string]string `json:"attributes"`
			MergedIDs  []string          `json:"mergedIds"`
			Origin     string            `json:"origin"`
			Memories   []string          `json:"memories"`
			Privacy    struct {
				Level *int `json:"level"`
			} `json:"privacy"`
		} `json:"people"`
	}
	if err := json.Unmarshal(data, &root); err != nil {
		t.Fatal(err)
	}
	if root.Format != "amai-memory-export" || root.Version != 1 || root.ExportedAt != "2027-01-15T08:00:00.000Z" {
		t.Errorf("header: %+v", root)
	}
	if len(root.People) != 1 {
		t.Fatalf("people: %d", len(root.People))
	}
	person := root.People[0]
	if person.ID != lin.ID || person.Name != "林溪" || !reflect.DeepEqual(person.Aliases, []string{"小林", "Lin Xi"}) ||
		person.Attributes[store.PersonAttributeRelationship] != "研究室同学" || !reflect.DeepEqual(person.MergedIDs, []string{old.ID}) ||
		person.Origin != "agent:run-1" {
		t.Errorf("person: %+v", person)
	}
	// 只列有效的记忆：导出里的 memories 也只有有效的。
	if !reflect.DeepEqual(person.Memories, []string{kept}) || len(root.Memories) != 1 || root.Memories[0].ID != kept {
		t.Errorf("linked memories: %v; memories: %+v", person.Memories, root.Memories)
	}
	if person.Privacy.Level == nil || *person.Privacy.Level != 1 {
		t.Errorf("privacy: %+v", person.Privacy)
	}
	// 没有人物时是空数组，不是缺这个键。
	empty, err := exporterFor(t, newStore(t), LanguageZhHans).RenderJSON(ctx, writeAt)
	if err != nil {
		t.Fatal(err)
	}
	var emptyRoot map[string]json.RawMessage
	if err := json.Unmarshal(empty, &emptyRoot); err != nil {
		t.Fatal(err)
	}
	if people, ok := emptyRoot["people"]; !ok || strings.Join(strings.Fields(string(people)), "") != "[]" {
		t.Errorf("people in an empty store: %s", people)
	}
}

// MARK: 冲突处理的其余分支

func TestExport_UnreadableTargetIsReportedAndLeftAlone(t *testing.T) {
	s := newStore(t)
	createMemory(t, s, "work", nil, "一条记忆")
	createMemory(t, s, "goals", nil, "另一条")
	root := t.TempDir()
	// 目标位置是一个目录：读不出来。
	if err := os.Mkdir(filepath.Join(root, "work.md"), 0o755); err != nil {
		t.Fatal(err)
	}
	report := mustRun(t, exporterFor(t, s, LanguageZhHans), root, RunOptions{})
	if !reflect.DeepEqual(report.Conflicts, []Conflict{{Path: "work.md", Reason: ConflictUnreadable}}) {
		t.Errorf("conflicts: %+v", report.Conflicts)
	}
	if !reflect.DeepEqual(report.Written, []string{"goals.md"}) {
		t.Errorf("the other files are still written: %v", report.Written)
	}
	if _, err := os.Stat(filepath.Join(root, ".conflicts")); !errors.Is(err, fs.ErrNotExist) {
		t.Error("nothing is put aside for an unreadable target")
	}
	if hash, err := s.ExportHash(ctx, owner, TargetKey(root), "work.md"); err != nil || hash != nil {
		t.Errorf("no hash is recorded for a file that was not written: %v %v", hash, err)
	}
}

func TestExport_UserCopiesAreNeverOverwritten(t *testing.T) {
	s := newStore(t)
	createMemory(t, s, "work", nil, "一条记忆")
	e := exporterFor(t, s, LanguageZhHans)
	root := t.TempDir()
	work := filepath.Join(root, "work.md")
	now := time.Unix(1_800_000_000, 0)
	var copies []string
	for round, version := range []string{"用户的第一个版本\n", "用户的第二个版本\n", "用户的第三个版本\n"} {
		if err := os.WriteFile(work, []byte(version), 0o644); err != nil {
			t.Fatal(err)
		}
		// 没有同意之前不替换。
		if report := mustRun(t, e, root, RunOptions{Now: now}); len(report.Conflicts) != 1 || readFile(t, work) != version {
			t.Fatalf("round %d: %+v", round, report)
		}
		report := mustRun(t, e, root, RunOptions{Replacing: []string{"work.md"}, Now: now})
		if len(report.Replaced) != 1 {
			t.Fatalf("round %d: %+v", round, report)
		}
		copies = append(copies, report.Replaced[0].UserCopy)
		if readFile(t, report.Replaced[0].UserCopy) != version {
			t.Errorf("round %d: the saved copy differs", round)
		}
	}
	// 同一时刻的三份：另起名字，不覆盖。
	want := []string{"work.user-20270115-080000.md", "work.user-20270115-080000-2.md", "work.user-20270115-080000-3.md"}
	for i, name := range want {
		if filepath.Base(copies[i]) != name {
			t.Errorf("copy %d: %s", i, copies[i])
		}
	}
	if readFile(t, copies[0]) != "用户的第一个版本\n" {
		t.Error("an earlier copy was overwritten")
	}
	// 同意替换一个没有冲突的文件：什么都不发生。
	if report := mustRun(t, e, root, RunOptions{Replacing: []string{"work.md"}}); len(report.Replaced) != 0 || len(report.Unchanged) != 1 {
		t.Errorf("replacing without a conflict: %+v", report)
	}
}

func TestExport_UserCopyFailureKeepsTheFile(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("directory permissions")
	}
	s := newStore(t)
	createMemory(t, s, "work", nil, "一条记忆")
	e := exporterFor(t, s, LanguageZhHans)
	root := t.TempDir()
	work := filepath.Join(root, "work.md")
	if err := os.WriteFile(work, []byte("用户的版本\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	// .conflicts 是一个普通文件：副本存不进去。
	if err := os.WriteFile(filepath.Join(root, ".conflicts"), nil, 0o644); err != nil {
		t.Fatal(err)
	}
	_, err := e.Run(ctx, root, RunOptions{Replacing: []string{"work.md"}})
	var copyError *UserCopyError
	if !errors.As(err, &copyError) || copyError.Path != "work.md" {
		t.Fatalf("error: %v", err)
	}
	if readFile(t, work) != "用户的版本\n" {
		t.Error("the file must not be replaced when the user's copy could not be saved")
	}
}

func TestExport_TargetsAreTrackedSeparately(t *testing.T) {
	s := newStore(t)
	createMemory(t, s, "work", nil, "一条记忆")
	e := exporterFor(t, s, LanguageZhHans)
	first, second := t.TempDir(), t.TempDir()
	mustRun(t, e, first, RunOptions{})
	if err := os.WriteFile(filepath.Join(second, "work.md"), []byte("另一个目录里的文件\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	// 第二个目标没有导出过：那里的文件不是导出生成的。
	if report := mustRun(t, e, second, RunOptions{}); len(report.Conflicts) != 1 || report.Conflicts[0].Reason != ConflictNotCreatedByExport {
		t.Errorf("second target: %+v", report)
	}
	// 显式的目标标识：同一个目录换了标识就是另一个目标。
	if err := os.WriteFile(filepath.Join(first, "work.md"), []byte("被改过\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if report := mustRun(t, e, first, RunOptions{}); len(report.Conflicts) != 1 || report.Conflicts[0].Reason != ConflictModifiedExternally {
		t.Errorf("default target: %+v", report)
	}
	if report := mustRun(t, e, first, RunOptions{Target: "device-b:/exports"}); len(report.Conflicts) != 1 || report.Conflicts[0].Reason != ConflictNotCreatedByExport {
		t.Errorf("explicit target: %+v", report)
	}
}

// 往一个目标导出过的文件，之后数据库里没有它的内容了，仍然渲染（写成只有空区块的文件），不会停在旧内容上。
func TestExport_PreviouslyExportedFilesKeepBeingRendered(t *testing.T) {
	s := newStore(t)
	id := createMemory(t, s, "goals", nil, "会被删掉的记忆")
	e := exporterFor(t, s, LanguageZhHans)
	root := t.TempDir()
	mustRun(t, e, root, RunOptions{})
	if _, err := s.DeleteMemory(ctx, id, user); err != nil {
		t.Fatal(err)
	}
	report := mustRun(t, e, root, RunOptions{})
	if !reflect.DeepEqual(report.Written, []string{"goals.md"}) {
		t.Fatalf("report: %+v", report)
	}
	want := "# 目标\n\n## Amai 整理的记忆\n\n" + block(memoryBlockName, LanguageZhHans).beginMarker() + "\n<!-- amai:memory:end -->\n"
	if got := readFile(t, filepath.Join(root, "goals.md")); got != want {
		t.Errorf("goals.md:\n%s", got)
	}
	// 不带目标标识的渲染（Node 自己落盘、没有导出过）里没有这个文件。
	if files := renderedFiles(t, e); len(files) != 0 {
		t.Errorf("render without a target: %v", sortedPaths(files))
	}
}

func TestExport_CancelledContextStops(t *testing.T) {
	s := newStore(t)
	createMemory(t, s, "work", nil, "一条记忆")
	cancelled, cancel := context.WithCancel(ctx)
	cancel()
	root := t.TempDir()
	if _, err := exporterFor(t, s, LanguageZhHans).Run(cancelled, root, RunOptions{}); !errors.Is(err, context.Canceled) {
		t.Errorf("error: %v", err)
	}
	if len(treeOf(t, root)) != 0 {
		t.Error("nothing should be written after cancellation")
	}
}

// MARK: 故障

// temporaryFiles：目录树里导出留下的临时文件。
func temporaryFiles(t testing.TB, root string) []string {
	var found []string
	for path := range treeOf(t, root) {
		if strings.HasSuffix(path, ".tmp") {
			found = append(found, path)
		}
	}
	return found
}

func TestExport_FailedWriteLeavesNoPartialFile(t *testing.T) {
	s := newStore(t)
	createMemory(t, s, "work", nil, "第一版")
	e := exporterFor(t, s, LanguageZhHans)
	root := t.TempDir()
	mustRun(t, e, root, RunOptions{})
	work := filepath.Join(root, "work.md")
	original := readFile(t, work)
	createMemory(t, s, "work", nil, "第二版")
	createMemory(t, s, "goals", nil, "新文件")

	failure := errors.New("disk full")
	t.Run("write fails halfway", func(t *testing.T) {
		writeTemporary = func(file *os.File, data []byte) error {
			_, _ = file.Write(data[:len(data)/2])
			return failure
		}
		defer func() {
			writeTemporary = func(file *os.File, data []byte) error { _, err := file.Write(data); return err }
		}()
		if _, err := e.Run(ctx, root, RunOptions{}); !errors.Is(err, failure) {
			t.Fatalf("error: %v", err)
		}
	})
	t.Run("rename fails", func(t *testing.T) {
		renameFile = func(string, string) error { return failure }
		defer func() { renameFile = os.Rename }()
		if _, err := e.Run(ctx, root, RunOptions{}); !errors.Is(err, failure) {
			t.Fatalf("error: %v", err)
		}
	})
	if readFile(t, work) != original {
		t.Error("the existing file must stay whole")
	}
	if _, err := os.Stat(filepath.Join(root, "goals.md")); !errors.Is(err, fs.ErrNotExist) {
		t.Error("a file that could not be written must not appear")
	}
	if leftovers := temporaryFiles(t, root); len(leftovers) != 0 {
		t.Errorf("temporary files left behind: %v", leftovers)
	}
	// 没有写成的文件不记哈希：下一次照常写入，不会被当成"被外部改过"。
	report := mustRun(t, e, root, RunOptions{})
	if !reflect.DeepEqual(report.Written, []string{"goals.md", "work.md"}) || len(report.Conflicts) != 0 {
		t.Errorf("recovery: %+v", report)
	}
}

func TestJSON_WriteNeverOverwritesAndLeavesNoPartialFile(t *testing.T) {
	s := newStore(t)
	createMemory(t, s, "work", nil, "一条记忆")
	e := exporterFor(t, s, LanguageZhHans)
	directory := filepath.Join(t.TempDir(), "json")
	now := time.Unix(1_800_000_000, 0)
	first, err := e.WriteJSON(ctx, directory, now)
	if err != nil {
		t.Fatal(err)
	}
	// 文件名按导出器的时区（Asia/Tokyo）。
	if filepath.Base(first.File) != "amai-memory-20270115-170000.json" || first.Memories != 1 || first.Bytes != len(readFile(t, first.File)) {
		t.Errorf("first: %+v", first)
	}
	createMemory(t, s, "work", nil, "第二条")
	second, err := e.WriteJSON(ctx, directory, now)
	if err != nil {
		t.Fatal(err)
	}
	if filepath.Base(second.File) != "amai-memory-20270115-170000-2.json" || second.Memories != 2 {
		t.Errorf("second: %+v", second)
	}
	if strings.Contains(readFile(t, first.File), "第二条") {
		t.Error("the first export was overwritten")
	}
	rendered, err := e.RenderJSON(ctx, now)
	if err != nil || string(rendered) != readFile(t, second.File) {
		t.Errorf("the written file should be exactly the rendered bytes (%v)", err)
	}

	failure := errors.New("disk full")
	writeTemporary = func(file *os.File, data []byte) error {
		_, _ = file.Write(data[:len(data)/2])
		return failure
	}
	_, err = e.WriteJSON(ctx, directory, now)
	writeTemporary = func(file *os.File, data []byte) error { _, err := file.Write(data); return err }
	if !errors.Is(err, failure) {
		t.Fatalf("error: %v", err)
	}
	if files := treeOf(t, directory); len(files) != 2 {
		t.Errorf("a failed export must leave nothing behind: %v", sortedPaths(files))
	}
}

// JSON 导出不含感知数据的原文：来源关联只有标识。
func TestJSON_HasNoObservationText(t *testing.T) {
	s := openFixtureStore(t, "people")
	data, err := exporterFor(t, s, LanguageZhHans).RenderJSON(ctx, writeAt)
	if err != nil {
		t.Fatal(err)
	}
	var root map[string]json.RawMessage
	if err := json.Unmarshal(data, &root); err != nil {
		t.Fatal(err)
	}
	if len(root) != 7 {
		t.Errorf("top-level keys: %d", len(root))
	}
	var memories []struct {
		Evidence []map[string]string `json:"evidence"`
	}
	if err := json.Unmarshal(root["memories"], &memories); err != nil {
		t.Fatal(err)
	}
	for _, memory := range memories {
		for _, evidence := range memory.Evidence {
			if len(evidence) != 4 || evidence["kind"] == "" || evidence["id"] == "" || evidence["role"] == "" || evidence["state"] == "" {
				t.Errorf("evidence carries only kind, id, role and state: %v", evidence)
			}
		}
	}
}

// MARK: 定时导出、并发、日志

func TestExport_ScheduledRoundReportsCountsOnly(t *testing.T) {
	s := newStore(t)
	createMemory(t, s, "work", nil, "机密的记忆文字")
	createNote(t, s, store.CategoryNotes("work"), "机密的笔记正文", store.NoteAuthorUser)
	var logs bytes.Buffer
	e := New(s, Options{Location: tokyo(t), Logger: slog.New(slog.NewJSONHandler(&logs, &slog.HandlerOptions{Level: slog.LevelDebug}))})
	root := t.TempDir()
	report, err := e.RunScheduled(ctx, root)
	if err != nil {
		t.Fatal(err)
	}
	if report.Written != 1 || report.Memories != 1 || report.Notes != 1 || report.Conflicts != 0 {
		t.Errorf("report: %+v", report)
	}
	if err := os.WriteFile(filepath.Join(root, "work.md"), []byte("用户改过\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	report, err = e.RunScheduled(ctx, root)
	if err != nil || report.Conflicts != 1 || report.Written != 0 {
		t.Errorf("a conflict is counted, not raised: %+v %v", report, err)
	}
	// 失败的一轮：返回错误，日志里只有错误的类别。
	renameFile = func(string, string) error { return errors.New("机密的错误信息 work.md") }
	if err := os.Remove(filepath.Join(root, "work.md")); err != nil {
		t.Fatal(err)
	}
	_, err = e.RunScheduled(ctx, root)
	renameFile = os.Rename
	if err == nil {
		t.Fatal("a failed round returns its error")
	}
	for _, secret := range []string{"机密的记忆文字", "机密的笔记正文", "用户改过", "机密的错误信息"} {
		if strings.Contains(logs.String(), secret) {
			t.Errorf("logs contain content: %q", secret)
		}
	}
	if !strings.Contains(logs.String(), "export finished") || !strings.Contains(logs.String(), "memory export failed") {
		t.Errorf("expected count-only log lines, got: %s", logs.String())
	}
	if ScheduledInterval != 600*time.Second {
		t.Error("the scheduled interval is 600 seconds")
	}
}

func TestExport_ConcurrentRendersAndWrites(t *testing.T) {
	s := openFixtureStore(t, "hard-edited")
	e := exporterFor(t, s, LanguageJa)
	want := renderedFiles(t, e)
	var wait sync.WaitGroup
	for worker := 0; worker < 6; worker++ {
		wait.Add(1)
		go func(worker int) {
			defer wait.Done()
			if worker%2 == 0 {
				if got := renderedFiles(t, e); !reflect.DeepEqual(got, want) {
					t.Error("concurrent renders disagree")
				}
				return
			}
			// 各写各的目录。
			report, err := e.Run(ctx, t.TempDir(), RunOptions{})
			if err != nil || len(report.Written) != len(want) {
				t.Errorf("concurrent run: %v", err)
			}
		}(worker)
	}
	wait.Wait()
}

func TestTargetKey_ResolvesSymlinks(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("symlinks")
	}
	real := t.TempDir()
	link := filepath.Join(t.TempDir(), "link")
	if err := os.Symlink(real, link); err != nil {
		t.Fatal(err)
	}
	if TargetKey(link) != TargetKey(real) {
		t.Errorf("%s vs %s", TargetKey(link), TargetKey(real))
	}
	if runtime.GOOS == "darwin" && strings.HasPrefix(TargetKey(real), "/private/") {
		// Foundation 的 resolvingSymlinksInPath 把 /private/var/… 写成 /var/…。
		t.Errorf("the /private prefix should be dropped: %s", TargetKey(real))
	}
}

// 标记文件列出导出写下的文件；没有变化的一轮不重写它，用户改过的文件对不上。
func TestExport_MarkerListsTheExportedFiles(t *testing.T) {
	s := newStore(t)
	createMemory(t, s, "work", nil, "合成的一条记忆", "2026-10-19")
	e := exporterFor(t, s, DefaultLanguage)
	root := t.TempDir()
	report, err := e.Run(ctx, root, RunOptions{})
	if err != nil {
		t.Fatal(err)
	}
	exported := ReadMarker(root)
	if len(report.Written) == 0 || len(exported.hashes) != len(report.Written) {
		t.Fatalf("written %v, marked %v", report.Written, exported.hashes)
	}
	for _, path := range report.Written {
		if !exported.Contains(filepath.Join(root, filepath.FromSlash(path))) {
			t.Fatalf("%s is not recognised", path)
		}
	}
	marker := filepath.Join(root, MarkerFileName)
	old := time.Unix(1_700_000_000, 0)
	if err := os.Chtimes(marker, old, old); err != nil {
		t.Fatal(err)
	}
	if _, err := e.Run(ctx, root, RunOptions{}); err != nil {
		t.Fatal(err)
	}
	if info, err := os.Stat(marker); err != nil || !info.ModTime().Equal(old) {
		t.Fatalf("an unchanged marker was rewritten: %v", err)
	}
	work := filepath.Join(root, "work.md")
	if err := os.WriteFile(work, []byte("用户改过的内容\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := e.Run(ctx, root, RunOptions{}); err != nil {
		t.Fatal(err)
	}
	if ReadMarker(root).Contains(work) {
		t.Fatal("an edited file is still taken for an export")
	}
}
