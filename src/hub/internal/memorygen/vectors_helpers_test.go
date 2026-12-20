package memorygen

import (
	"bufio"
	"encoding/json"
	"math"
	"os"
	"path/filepath"
	"testing"
	"time"
)

// 与 Swift 实现的一致性：testdata/spec/memorygen 下的向量是 Swift（AmaiMemoryAgent 里不碰数据库的部分）对一批固定输入的输出，
// 原由 testdata/spec/memorygen/gen 生成；生成器已随 Swift 后端移除（最后能重新生成的提交是 171ff95），向量现在是冻结的参照。vectors_*_test.go 逐字节 / 逐值比较；被接受的差异只能按码位精确豁免并计数。

const vecDirectory = "../../testdata/spec/memorygen"

// vecLines 读一个 JSONL 向量文件的各行。
func vecLines(t testing.TB, name string) [][]byte {
	t.Helper()
	file, err := os.Open(filepath.Join(vecDirectory, name))
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	var lines [][]byte
	scanner := bufio.NewScanner(file)
	scanner.Buffer(make([]byte, 0, 1<<20), 64<<20)
	for scanner.Scan() {
		if len(scanner.Bytes()) == 0 {
			continue
		}
		lines = append(lines, append([]byte(nil), scanner.Bytes()...))
	}
	if err := scanner.Err(); err != nil {
		t.Fatal(err)
	}
	if len(lines) == 0 {
		t.Fatalf("%s is empty", name)
	}
	return lines
}

// vecDecode 解码一行；多出来的字段不算错（各行的种类不同）。
func vecDecode(t testing.TB, line []byte, into any) {
	t.Helper()
	if err := json.Unmarshal(line, into); err != nil {
		t.Fatalf("decode %s: %v", line, err)
	}
}

// vecTime 把 Unix 秒（可以带二进制里精确的小数）变成时刻。
func vecTime(seconds float64) time.Time {
	whole, fraction := math.Modf(seconds)
	return time.Unix(int64(whole), int64(math.Round(fraction*1e9)))
}

// vecSeconds 是 vecTime 的逆运算。
func vecSeconds(t time.Time) float64 {
	return float64(t.Unix()) + float64(t.Nanosecond())/1e9
}

func vecOptionalTime(seconds *float64) *time.Time {
	if seconds == nil {
		return nil
	}
	t := vecTime(*seconds)
	return &t
}

var vecLocations = map[string]*time.Location{}

func vecLocation(t testing.TB, name string) *time.Location {
	t.Helper()
	if location, ok := vecLocations[name]; ok {
		return location
	}
	location, err := time.LoadLocation(name)
	if err != nil {
		t.Fatalf("time zone %s: %v", name, err)
	}
	vecLocations[name] = location
	return location
}

// vecFailures 限制一个测试打印的不一致条数：向量有上万条，全部打印没有意义，但总数要报。
// 排查时设置环境变量 VEC_ALL 打印全部。
type vecFailures struct {
	t     *testing.T
	count int
}

func (f *vecFailures) add(format string, args ...any) {
	f.count++
	if f.count <= 25 || os.Getenv("VEC_ALL") != "" {
		f.t.Errorf(format, args...)
	}
}

func (f *vecFailures) done(total int) {
	if f.count > 25 {
		f.t.Errorf("… %d mismatches in total (of %d vectors)", f.count, total)
	}
}
