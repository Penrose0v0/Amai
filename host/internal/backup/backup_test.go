package backup

import (
	"errors"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"testing"
	"time"
)

// 存储之外的部分（清单、列出、轮换、路径校验）。完整的备份与恢复（真实的存储、图像、墓碑重放）在 internal/app 的验收测试里。

func fakeBackup(t *testing.T, dir string, created time.Time) string {
	t.Helper()
	path := filepath.Join(dir, namePrefix+created.UTC().Format(nameLayout))
	if err := os.MkdirAll(path, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(path, DatabaseFileName), []byte("db"), 0o600); err != nil {
		t.Fatal(err)
	}
	entry, err := describe(path, DatabaseFileName)
	if err != nil {
		t.Fatal(err)
	}
	if err := writeManifest(path, Manifest{Format: FormatVersion, CreatedAt: created, Database: entry, Images: []FileEntry{}}); err != nil {
		t.Fatal(err)
	}
	return path
}

func TestListAndPrune(t *testing.T) {
	dir := t.TempDir()
	base := time.Date(2026, 12, 1, 0, 0, 0, 0, time.UTC)
	var paths []string
	for i := range 5 {
		paths = append(paths, fakeBackup(t, dir, base.Add(time.Duration(i)*time.Hour)))
	}
	// 不是备份的东西不列出、不删除。
	_ = os.MkdirAll(filepath.Join(dir, "unrelated"), 0o700)
	_ = os.MkdirAll(filepath.Join(dir, namePrefix+"broken"), 0o700)

	list, err := List(dir)
	if err != nil || len(list) != 5 || list[0].Path != paths[4] || list[4].Path != paths[0] {
		t.Fatalf("list %+v %v", list, err)
	}
	removed, err := Prune(dir, 3, "")
	if err != nil || len(removed) != 2 || !slices.Contains(removed, paths[0]) || !slices.Contains(removed, paths[1]) {
		t.Fatalf("prune keep 3: %v %v", removed, err)
	}
	// 只保留指定的那一份（删除之后的备份）。
	removed, err = Prune(dir, 0, paths[3])
	if err != nil || len(removed) != 2 {
		t.Fatalf("prune except: %v %v", removed, err)
	}
	list, _ = List(dir)
	if len(list) != 1 || list[0].Path != paths[3] {
		t.Fatalf("after prune except: %+v", list)
	}
	for _, name := range []string{"unrelated", namePrefix + "broken"} {
		if _, err := os.Stat(filepath.Join(dir, name)); err != nil {
			t.Fatalf("%s was removed", name)
		}
	}
}

func TestVerifyRejectsPathsOutsideTheBackup(t *testing.T) {
	for _, path := range []string{"../x", "/etc/passwd", "blobs/../../x", "blobs/not-an-image", "other.sqlite"} {
		if validEntryPath(path) {
			t.Fatalf("%q accepted", path)
		}
	}
	for _, path := range []string{DatabaseFileName, ChatFileName} {
		if !validEntryPath(path) {
			t.Fatalf("%q rejected", path)
		}
	}
	dir := fakeBackup(t, t.TempDir(), time.Now())
	if _, err := Verify(dir); err != nil {
		t.Fatalf("verify: %v", err)
	}
	if err := os.WriteFile(filepath.Join(dir, DatabaseFileName), []byte("dB"), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := Verify(dir); err == nil {
		t.Fatal("a changed file passed verification")
	}
}

func TestStalePartialsAreRemoved(t *testing.T) {
	dir := t.TempDir()
	partial := filepath.Join(dir, partialPrefix+"amai-backup-x")
	if err := os.MkdirAll(partial, 0o700); err != nil {
		t.Fatal(err)
	}
	RemoveStalePartials(dir)
	if _, err := os.Stat(partial); !os.IsNotExist(err) {
		t.Fatal("a partial backup was left behind")
	}
}

// 图像放进备份：能 clone 就 clone，不能就硬链接，再不能就复制；三种都得到同样的内容与哈希。
// 硬链接与 clone 的备份在原文件被删除之后仍保有内容（备份按保留期限轮换，B7）。
func TestPlaceImage_CloneThenLinkThenCopy(t *testing.T) {
	src := filepath.Join(t.TempDir(), "file_0123")
	content := []byte("synthetic image bytes")
	if err := os.WriteFile(src, content, 0o600); err != nil {
		t.Fatal(err)
	}
	want, _, _ := hashFile(src)
	defer func(original func(string, string) error) { cloneImage = original }(cloneImage)

	check := func(name string, wantHow placedBy) string {
		t.Helper()
		dst := filepath.Join(t.TempDir(), "blobs", "d", name)
		sum, n, how, err := placeImage(src, dst)
		if err != nil || sum != want || n != int64(len(content)) {
			t.Fatalf("%s: %s %d %v", name, sum, n, err)
		}
		if how != wantHow {
			t.Fatalf("%s: placed by %d, want %d", name, how, wantHow)
		}
		data, err := os.ReadFile(dst)
		if err != nil || string(data) != string(content) {
			t.Fatalf("%s: %q %v", name, data, err)
		}
		return dst
	}
	if runtime.GOOS == "darwin" && cloneSupported(t) {
		check("clone", placedByClone)
	}
	cloneImage = func(string, string) error { return errors.ErrUnsupported }
	linked := check("link", placedByLink)

	// 跨卷时链接也失败：复制。
	defer func(original func(string, string) error) { linkImage = original }(linkImage)
	linkImage = func(string, string) error { return errors.ErrUnsupported }
	check("copy", placedByCopy)
	linkImage = os.Link

	// 原文件删除之后，硬链接的备份仍保有内容。
	if err := os.Remove(src); err != nil {
		t.Fatal(err)
	}
	if got, _, err := hashFile(linked); err != nil || got != want {
		t.Fatalf("the linked backup lost its content after the original was deleted: %v", err)
	}
	// 源文件不存在：报告 ErrNotExist（备份记为缺失的图像），不留下目标文件。
	missing := filepath.Join(t.TempDir(), "missing")
	if _, _, _, err := placeImage(src, missing); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("missing source: %v", err)
	}
	if _, err := os.Stat(missing); !errors.Is(err, os.ErrNotExist) {
		t.Fatal("a missing source left a target file")
	}
}

// cloneSupported：临时目录所在的卷能不能 clone（APFS 能）。
func cloneSupported(t *testing.T) bool {
	probe := filepath.Join(t.TempDir(), "probe")
	if err := os.WriteFile(probe, []byte("x"), 0o600); err != nil {
		t.Fatal(err)
	}
	return cloneFile(probe, probe+"-clone") == nil
}
