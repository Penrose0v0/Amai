package store

import (
	"context"
	"fmt"
	"math/rand"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// 删除之后的原始字节扫描（docs/audits/2026-12-16-host-adoption-rehearsal.md 第 4 节的方法）：被删内容块的 12 字节哈希与文字
// 不应出现在数据目录的任何文件里，包括页面里单元指针数组与单元内容之间的未分配区。
//
// secure_delete 只清零被删除的单元与释放的页；SQLite 在平衡 B 树时重建页面（rebuildPage）不清零新内容区之前的旧字节，
// 移走的单元在原页面的未分配区留下一份旧副本，之后这一行被删除时只有新位置被清零。工作负载让同一个时间段里的内容块
// 与留存的内容块在 id 上交错（一半被之后的采集继续引用），删除时 block 表的叶子页大量合并，复现这种残留。

// residueWorkload 写入交错的内容块，返回删除时间段。
func residueWorkload(t *testing.T, s *Store) (from, to float64) {
	t.Helper()
	r := rand.New(rand.NewSource(7))
	letters := "abcdefghijklmnopqrstuvwxyz"
	word := func() string {
		var b strings.Builder
		for range 24 + r.Intn(60) {
			b.WriteByte(letters[r.Intn(len(letters))])
		}
		return b.String()
	}
	const captures = 1200
	var middle []string
	for i := range captures {
		lines := []string{word(), word(), word(), word()}
		if i >= captures/4 && i < 3*captures/4 {
			middle = append(middle, lines...)
		}
		title := fmt.Sprintf("Window %d", i%2)
		mustWrite(t, s, capture(float64(i*10), withText(strings.Join(lines, "\n")), withTitle(title), withID(fmt.Sprintf("c-%d", i))))
	}
	// 之后的采集继续引用中间一段的一半文字（同一个窗口：同一个内容块），删除中间一段时这些块保留。
	for i := 0; i < len(middle); i += 8 {
		var lines []string
		for j := i; j < min(i+8, len(middle)); j += 2 {
			lines = append(lines, middle[j])
		}
		k := captures + i
		mustWrite(t, s, capture(float64(k*10), withText(strings.Join(lines, "\n")), withTitle(fmt.Sprintf("Window %d", (captures/4+i/4)%2)), withID(fmt.Sprintf("c-%d", k))))
	}
	return float64(captures/4*10) - 1, float64(3*captures/4*10) - 1
}

type blockRow struct {
	hash []byte
	text string
}

func blocksByID(t *testing.T, s *Store) map[int64]blockRow {
	t.Helper()
	rows, err := s.readDB.QueryContext(ctxBg, "SELECT id, hash, text FROM block")
	noError(t, err)
	defer rows.Close()
	out := map[int64]blockRow{}
	for rows.Next() {
		var id int64
		var b blockRow
		noError(t, rows.Scan(&id, &b.hash, &b.text))
		out[id] = b
	}
	noError(t, rows.Err())
	return out
}

// residueFound 扫描目录里的全部文件（不含子目录），报告找到的被删哈希与文字各有几个。
func residueFound(t *testing.T, dir string, needles [][]byte) int {
	t.Helper()
	byPrefix := map[string][][]byte{}
	for _, n := range needles {
		byPrefix[string(n[:12])] = append(byPrefix[string(n[:12])], n)
	}
	found := map[string]bool{}
	entries, err := os.ReadDir(dir)
	noError(t, err)
	for _, e := range entries {
		if e.IsDir() {
			continue
		}
		data, err := os.ReadFile(filepath.Join(dir, e.Name()))
		noError(t, err)
		for i := 0; i+12 <= len(data); i++ {
			for _, n := range byPrefix[string(data[i:i+12])] {
				if i+len(n) <= len(data) && string(data[i:i+len(n)]) == string(n) {
					found[string(n)] = true
				}
			}
		}
	}
	return len(found)
}

// erasedNeedles 是删除前后 block 表的差：被删块的哈希，以及不是任何留存块文字的一部分的文字。
func erasedNeedles(t *testing.T, before, after map[int64]blockRow) (hashes, texts [][]byte) {
	t.Helper()
	var kept strings.Builder
	for _, b := range after {
		kept.WriteString(b.text)
		kept.WriteByte(0)
	}
	for id, b := range before {
		if _, ok := after[id]; ok {
			continue
		}
		hashes = append(hashes, b.hash)
		if len(b.text) >= 12 && !strings.Contains(kept.String(), b.text) {
			texts = append(texts, []byte(b.text))
		}
	}
	return hashes, texts
}

func TestErase_LeavesNoDeletedBlockBytesInTheFiles(t *testing.T) {
	if testing.Short() {
		t.Skip("writes a few thousand blocks")
	}
	dir := t.TempDir()
	s := openStoreAt(t, dir)
	from, to := residueWorkload(t, s)
	before := blocksByID(t, s)
	outcome, err := s.Erase(ctxBg, at(from), at(to), at(100_000))
	noError(t, err)
	if outcome.Report.Blocks < 1000 {
		t.Fatalf("the erase removed only %d blocks", outcome.Report.Blocks)
	}
	after := blocksByID(t, s)
	hashes, texts := erasedNeedles(t, before, after)
	if len(hashes) != outcome.Report.Blocks || len(texts) == 0 {
		t.Fatalf("needles: %d hashes for %d erased blocks, %d texts", len(hashes), outcome.Report.Blocks, len(texts))
	}
	if n := residueFound(t, dir, hashes); n > 0 {
		t.Errorf("%d of %d erased block hashes are still in the files", n, len(hashes))
	}
	if n := residueFound(t, dir, texts); n > 0 {
		t.Errorf("%d of %d erased block texts are still in the files", n, len(texts))
	}
	// 留存的数据照常可读。
	equal(t, "kept blocks", len(after), len(before)-outcome.Report.Blocks)
}

// 回滚与恢复时的重放（reconcileTombstones）走同一个删除：旧快照放回之后按墓碑日志重放，同样不留残留。
func TestTombstoneReplay_LeavesNoDeletedBlockBytesInTheFiles(t *testing.T) {
	if testing.Short() {
		t.Skip("writes a few thousand blocks")
	}
	dir := t.TempDir()
	s := openStoreAt(t, dir)
	from, to := residueWorkload(t, s)
	snapshot := filepath.Join(t.TempDir(), "snapshot.sqlite")
	noError(t, s.Backup(ctxBg, snapshot))
	before := blocksByID(t, s)
	_, err := s.Erase(ctxBg, at(from), at(to), at(100_000))
	noError(t, err)
	after := blocksByID(t, s)
	noError(t, s.Close())

	for _, suffix := range []string{"", "-wal", "-shm"} {
		_ = os.Remove(filepath.Join(dir, DatabaseFileName+suffix))
	}
	data, err := os.ReadFile(snapshot)
	noError(t, err)
	noError(t, os.WriteFile(filepath.Join(dir, DatabaseFileName), data, 0o600))
	hashes, texts := erasedNeedles(t, before, after)
	if residueFound(t, dir, hashes) != len(hashes) {
		t.Fatal("the restored snapshot should hold every erased hash before the replay")
	}

	restored, err := Open(context.Background(), dir, testOptions())
	noError(t, err)
	defer restored.Close()
	equal(t, "blocks after the replay", len(blocksByID(t, restored)), len(after))
	if n := residueFound(t, dir, hashes); n > 0 {
		t.Errorf("%d of %d erased block hashes are still in the files after the replay", n, len(hashes))
	}
	if n := residueFound(t, dir, texts); n > 0 {
		t.Errorf("%d of %d erased block texts are still in the files after the replay", n, len(texts))
	}
}
