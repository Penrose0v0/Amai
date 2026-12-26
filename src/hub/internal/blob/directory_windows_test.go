//go:build windows

package blob

import (
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"testing"
)

// junction 建一个目录联接（不需要特权，与指向目录的符号链接同样会把路径带到别处）。
func junction(t *testing.T, link, target string) {
	t.Helper()
	if output, err := exec.Command("cmd", "/c", "mklink", "/J", link, target).CombinedOutput(); err != nil {
		t.Fatalf("mklink: %v: %s", err, output)
	}
}

// 正在读的图像可以立即删除，也可以被另一份替换。
func TestWindows_AnImageBeingReadCanBeRemovedAndReplaced(t *testing.T) {
	store := t.TempDir()
	dir := NewDirectory(store)
	path := NewRelativePath(day, HEIC)
	if err := dir.Write([]byte("first"), path); err != nil {
		t.Fatal(err)
	}
	reader, err := openRegular(filepath.Join(store, DirectoryName, filepath.FromSlash(path)))
	if err != nil {
		t.Fatal(err)
	}
	defer reader.Close()
	if removal := dir.Remove(path); removal.Kind != Removed {
		t.Fatalf("removal while it is being read = %+v", removal)
	}
	if dir.Exists(path) {
		t.Error("the removed image still exists")
	}
	if err := dir.Write([]byte("second"), path); err != nil {
		t.Fatalf("writing the same path again: %v", err)
	}
	if data, err := dir.Read(path); err != nil || string(data) != "second" {
		t.Errorf("Read = %q, %v", data, err)
	}
}

// 图像目录或日期目录被换成了指向别处的目录联接：不往里写，不从里面读，也不删那里的东西。
func TestWindows_JunctionsAreNotFollowed(t *testing.T) {
	path := day + "/b-" + hexA + ".heic"
	for _, replaced := range []string{"root", "day"} {
		t.Run(replaced, func(t *testing.T) {
			store, elsewhere := t.TempDir(), t.TempDir()
			dir := NewDirectory(store)
			victim := filepath.Join(elsewhere, "b-"+hexA+".heic")
			link := filepath.Join(store, DirectoryName, day)
			if replaced == "root" {
				victim = filepath.Join(elsewhere, filepath.FromSlash(path))
				link = filepath.Join(store, DirectoryName)
			}
			writeFile(t, victim, "not ours")
			if err := os.MkdirAll(filepath.Dir(link), 0o700); err != nil {
				t.Fatal(err)
			}
			junction(t, link, elsewhere)

			if _, err := dir.Read(path); !errors.Is(err, ErrAbsent) {
				t.Errorf("Read = %v", err)
			}
			if err := dir.Write([]byte("x"), NewRelativePath(day, HEIC)); err == nil {
				t.Error("a file was written through the junction")
			}
			if removal := dir.Remove(path); removal.Kind != Failed {
				t.Errorf("Remove = %+v", removal)
			}
			if data, err := os.ReadFile(victim); err != nil || string(data) != "not ours" {
				t.Errorf("the file outside = %q, %v", data, err)
			}
		})
	}
}
