//go:build windows

package files

import (
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/files/filestest"
)

// 已有的目录对别人开放：收紧它，里面已有的文件与之后新建的文件都跟着变。
func TestEnsurePrivateDirectory_TightensAnExistingDirectory(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "existing")
	if err := os.MkdirAll(filepath.Join(dir, "images"), 0o700); err != nil {
		t.Fatal(err)
	}
	filestest.OpenToEveryone(t, dir)
	old := filepath.Join(dir, "images", "old")
	write(t, old, "x")
	if private(t, old) {
		t.Fatal("the file should inherit access for everyone")
	}
	if err := EnsurePrivateDirectory(dir); err != nil {
		t.Fatal(err)
	}
	fresh := filepath.Join(dir, "images", "fresh")
	write(t, fresh, "x")
	for _, path := range []string{dir, filepath.Join(dir, "images"), old, fresh} {
		if !private(t, path) {
			t.Errorf("%s is accessible to others", filepath.Base(path))
		}
	}
}

// 一直打开着的文件：到时限就报错，不会一直等下去。
func TestReplace_GivesUpOnAFileThatStaysOpen(t *testing.T) {
	dir := t.TempDir()
	path, next := filepath.Join(dir, "file"), filepath.Join(dir, "next")
	write(t, path, "old")
	write(t, next, "new")
	reader, err := os.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer reader.Close()
	started := time.Now()
	if err := Replace(next, path); err == nil {
		t.Error("an open file was replaced")
	}
	if elapsed := time.Since(started); elapsed < inUseLimit/2 || elapsed > 2*inUseLimit {
		t.Errorf("gave up after %v", elapsed)
	}
	if data, _ := os.ReadFile(path); string(data) != "old" {
		t.Errorf("content = %q", data)
	}
}
