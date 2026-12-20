package export

import (
	"bytes"
	"compress/gzip"
	"context"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"testing"
	"time"
	_ "time/tzdata"

	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// 与 Swift 的差分：testdata/stores/ 下是几份合成数据库，testdata/golden/ 下是
// Swift 的 MemoryExporter / MemoryJSONExporter 对同一份数据库导出的文件。这里用 Go 的实现各导出一次，逐文件逐字节比较。
// 生成它们的 Swift 实现与 regen.sh 已移除（最后能重新生成的提交是 171ff95），这些文件现在是冻结的参照（见 testdata/README.md）。

var differentialStores = []string{"preview-zh", "preview-en", "preview-ja", "hard", "hard-edited", "people"}

// goldenNow 是 regen.sh 里固定的导出时间。
var goldenNow = time.Unix(1_800_000_000, 0)

func tokyo(t testing.TB) *time.Location {
	t.Helper()
	location, err := time.LoadLocation("Asia/Tokyo")
	if err != nil {
		t.Fatal(err)
	}
	return location
}

// openFixtureStore 把 testdata/stores/<name>.sqlite.gz 解到临时目录并用 Host 的存储层打开（Swift 建的库在这一步被接管）。
func openFixtureStore(t testing.TB, name string) *store.Store {
	t.Helper()
	directory := t.TempDir()
	compressed, err := os.Open(filepath.Join("testdata", "stores", name+".sqlite.gz"))
	if err != nil {
		t.Fatal(err)
	}
	defer compressed.Close()
	reader, err := gzip.NewReader(compressed)
	if err != nil {
		t.Fatal(err)
	}
	target, err := os.Create(filepath.Join(directory, store.DatabaseFileName))
	if err != nil {
		t.Fatal(err)
	}
	if _, err := io.Copy(target, reader); err != nil {
		t.Fatal(err)
	}
	if err := target.Close(); err != nil {
		t.Fatal(err)
	}
	s, err := store.Open(context.Background(), directory, store.Options{})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = s.Close() })
	return s
}

// goldenFiles 读出一个黄金目录下的全部文件：相对路径（用 "/"）→ 内容。
func goldenFiles(t testing.TB, directory string) map[string][]byte {
	t.Helper()
	files := map[string][]byte{}
	err := filepath.WalkDir(directory, func(path string, entry fs.DirEntry, err error) error {
		if err != nil || entry.IsDir() {
			return err
		}
		relative, err := filepath.Rel(directory, path)
		if err != nil {
			return err
		}
		data, err := os.ReadFile(path)
		files[filepath.ToSlash(relative)] = data
		return err
	})
	if err != nil {
		t.Fatal(err)
	}
	return files
}

func sortedPaths[V any](files map[string]V) []string {
	paths := make([]string, 0, len(files))
	for path := range files {
		paths = append(paths, path)
	}
	sort.Strings(paths)
	return paths
}

// firstDifference 给出两段字节第一处不同的位置与两边在那里的一小段，只用于失败时的诊断（内容是合成的）。
func firstDifference(want, got []byte) string {
	n := min(len(want), len(got))
	at := n
	for i := 0; i < n; i++ {
		if want[i] != got[i] {
			at = i
			break
		}
	}
	excerpt := func(data []byte) string {
		return strings.ToValidUTF8(string(data[max(0, at-60):min(len(data), at+60)]), "?")
	}
	return "offset " + itoa(at) + "\n--- swift ---\n" + excerpt(want) + "\n--- go ---\n" + excerpt(got)
}

func itoa(v int) string {
	var buffer bytes.Buffer
	if v == 0 {
		return "0"
	}
	var digits []byte
	for ; v > 0; v /= 10 {
		digits = append(digits, byte('0'+v%10))
	}
	for i := len(digits) - 1; i >= 0; i-- {
		buffer.WriteByte(digits[i])
	}
	return buffer.String()
}

func TestDifferential_MarkdownMatchesSwiftByteForByte(t *testing.T) {
	files, total := 0, 0
	for _, name := range differentialStores {
		for _, language := range allLanguages {
			t.Run(name+"/"+string(language), func(t *testing.T) {
				s := openFixtureStore(t, name)
				exporter := New(s, Options{Language: language, Location: tokyo(t)})
				rendered, err := exporter.Render(context.Background(), "")
				if err != nil {
					t.Fatal(err)
				}
				golden := goldenFiles(t, filepath.Join("testdata", "golden", name, string(language)))
				produced := map[string][]byte{}
				for _, file := range rendered.Files {
					produced[file.Path] = file.Data
					if file.SHA256 != sha256Hex(file.Data) {
						t.Errorf("%s: recorded hash does not match the content", file.Path)
					}
				}
				if got, want := strings.Join(sortedPaths(produced), " "), strings.Join(sortedPaths(golden), " "); got != want {
					t.Fatalf("file set differs\n swift: %s\n    go: %s", want, got)
				}
				for _, path := range sortedPaths(golden) {
					files++
					total += len(golden[path])
					if !bytes.Equal(golden[path], produced[path]) {
						t.Errorf("%s differs: %s", path, firstDifference(golden[path], produced[path]))
					}
				}
			})
		}
	}
	t.Logf("compared %d files, %d bytes", files, total)
}

func TestDifferential_JSONMatchesSwiftByteForByte(t *testing.T) {
	total := 0
	for _, name := range differentialStores {
		t.Run(name, func(t *testing.T) {
			s := openFixtureStore(t, name)
			exporter := New(s, Options{Location: tokyo(t)})
			produced, err := exporter.RenderJSON(context.Background(), goldenNow)
			if err != nil {
				t.Fatal(err)
			}
			golden := goldenFiles(t, filepath.Join("testdata", "golden", name, "json"))
			// Swift 写下的文件名：导出时间按给定的时区。
			fileName := exporter.JSONFileName(goldenNow, 1)
			want, ok := golden[fileName]
			if !ok || len(golden) != 1 {
				t.Fatalf("expected exactly %s in the golden directory, found %v", fileName, sortedPaths(golden))
			}
			total += len(want)
			if !bytes.Equal(want, produced) {
				t.Errorf("JSON differs: %s", firstDifference(want, produced))
			}
		})
	}
	t.Logf("compared %d JSON files, %d bytes", len(differentialStores), total)
}
