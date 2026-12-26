package files

import (
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/files/filestest"
)

func write(t *testing.T, path, content string) {
	t.Helper()
	if err := os.WriteFile(path, []byte(content), 0o600); err != nil {
		t.Fatal(err)
	}
}

func private(t *testing.T, path string) bool {
	t.Helper()
	answer, err := IsPrivate(path)
	if err != nil {
		t.Fatal(err)
	}
	return answer
}

func TestReplace(t *testing.T) {
	dir := t.TempDir()
	from, to := filepath.Join(dir, "new"), filepath.Join(dir, "current")
	write(t, from, "1")
	if err := Replace(from, to); err != nil {
		t.Fatal(err)
	}
	write(t, from, "2")
	if err := Replace(from, to); err != nil {
		t.Fatal(err)
	}
	if data, err := os.ReadFile(to); err != nil || string(data) != "2" {
		t.Errorf("content = %q, %v", data, err)
	}
	started := time.Now()
	if err := Replace(from, to); !errors.Is(err, fs.ErrNotExist) {
		t.Errorf("replacing with a missing file = %v", err)
	}
	if elapsed := time.Since(started); elapsed > time.Second {
		t.Errorf("a missing file was retried for %v", elapsed)
	}
}

// 另一个进程正在读目标或源时，替换与删除等它读完，而不是失败。
func TestReplaceAndRemove_WaitForAReader(t *testing.T) {
	dir := t.TempDir()
	path, next := filepath.Join(dir, "file"), filepath.Join(dir, "next")
	holdOpen := func(path string) {
		t.Helper()
		reader, err := os.Open(path)
		if err != nil {
			t.Fatal(err)
		}
		time.AfterFunc(150*time.Millisecond, func() { _ = reader.Close() })
	}
	write(t, path, "old")
	write(t, next, "new")
	holdOpen(path)
	if err := Replace(next, path); err != nil {
		t.Errorf("the target is open: %v", err)
	}
	write(t, next, "newer")
	holdOpen(next)
	if err := Replace(next, path); err != nil {
		t.Errorf("the source is open: %v", err)
	}
	if data, _ := os.ReadFile(path); string(data) != "newer" {
		t.Errorf("content = %q", data)
	}
	holdOpen(path)
	if err := Remove(path); err != nil {
		t.Errorf("removing an open file: %v", err)
	}
	if err := Remove(path); !errors.Is(err, fs.ErrNotExist) {
		t.Errorf("removing a missing file = %v", err)
	}
}

func TestSyncDirectory(t *testing.T) {
	dir := t.TempDir()
	write(t, filepath.Join(dir, "file"), "x")
	started := time.Now()
	if err := SyncDirectory(dir); err != nil {
		t.Fatal(err)
	}
	t.Logf("synced in %v", time.Since(started))
	if err := SyncDirectory(filepath.Join(dir, "missing")); !errors.Is(err, fs.ErrNotExist) {
		t.Errorf("a missing directory = %v", err)
	}
}

func TestPrivateDirectories(t *testing.T) {
	root := t.TempDir()
	dir := filepath.Join(root, "private")
	if err := CreatePrivateDirectory(dir); err != nil {
		t.Fatal(err)
	}
	if !private(t, dir) {
		t.Error("the directory is accessible to others")
	}
	if err := CreatePrivateDirectory(dir); !errors.Is(err, fs.ErrExist) {
		t.Errorf("an existing directory = %v", err)
	}
	if err := CreatePrivateDirectory(filepath.Join(root, "missing", "child")); !errors.Is(err, fs.ErrNotExist) {
		t.Errorf("a missing parent = %v", err)
	}
	// 里面的文件（按 Hub 的写法建立）也是。
	file := filepath.Join(dir, "file")
	write(t, file, "x")
	if !private(t, file) {
		t.Error("a file inside is accessible to others")
	}

	nested := filepath.Join(root, "a", "b", "data")
	for range 2 {
		if err := EnsurePrivateDirectory(nested); err != nil {
			t.Fatal(err)
		}
	}
	if !private(t, nested) {
		t.Error("the nested directory is accessible to others")
	}
	if err := EnsurePrivateDirectory(file); err == nil {
		t.Error("a file was accepted as a directory")
	}
	if _, err := IsPrivate(filepath.Join(root, "nowhere")); !errors.Is(err, fs.ErrNotExist) {
		t.Errorf("a missing path = %v", err)
	}
}

// 对别人开放过的文件与目录收紧之后只有当前用户能访问。
func TestEnsurePrivate_TightensOpenPaths(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "open")
	if err := os.Mkdir(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	file := filepath.Join(dir, "file")
	write(t, file, "x")
	filestest.OpenToEveryone(t, file)
	if private(t, file) {
		t.Fatal("the file should be accessible to others")
	}
	if err := EnsurePrivate(file); err != nil {
		t.Fatal(err)
	}
	if !private(t, file) {
		t.Error("the file is still accessible to others")
	}
	filestest.OpenToEveryone(t, dir)
	if private(t, dir) {
		t.Fatal("the directory should be accessible to others")
	}
	if err := EnsurePrivate(dir); err != nil {
		t.Fatal(err)
	}
	if !private(t, dir) {
		t.Error("the directory is still accessible to others")
	}
	if data, err := os.ReadFile(file); err != nil || string(data) != "x" {
		t.Errorf("after tightening: %q, %v", data, err)
	}
}
