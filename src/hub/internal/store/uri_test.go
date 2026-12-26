package store

import (
	"path/filepath"
	"runtime"
	"testing"
)

func TestFileURI(t *testing.T) {
	cases := map[string]string{"/a dir/100%/库?#.sqlite": "file:///a%20dir/100%25/%E5%BA%93%3F%23.sqlite"}
	if runtime.GOOS == "windows" {
		cases[`C:\Users\a dir\库#.sqlite`] = "file:///C:/Users/a%20dir/%E5%BA%93%23.sqlite"
		cases[`\\server\share\x.sqlite`] = "file:////server/share/x.sqlite"
	}
	for path, want := range cases {
		if got := FileURI(path); got != want {
			t.Errorf("FileURI(%q) = %q, want %q", path, got, want)
		}
	}
}

// 数据目录的路径里有 URI 的特殊字符与非 ASCII 字符时照样打得开，文件就建在那里。
func TestOpen_InADirectoryWithSpecialCharacters(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "数据 #1 100%", "库")
	s := openStoreAt(t, dir)
	noError(t, s.Close())
	if !fileExists(filepath.Join(dir, DatabaseFileName)) {
		t.Fatal("the database is not in the data directory")
	}
}
