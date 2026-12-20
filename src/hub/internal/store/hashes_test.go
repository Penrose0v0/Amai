package store

import (
	"bufio"
	"encoding/hex"
	"encoding/json"
	"math"
	"os"
	"path/filepath"
	"strconv"
	"testing"
)

// 三种去重哈希必须通过 testdata/spec/hashes/dedup.jsonl 的向量（由 Swift 实现写下的合成数据库里读出）。
func TestDedupHashes_MatchTheSpecVectors(t *testing.T) {
	file, err := os.Open(filepath.Join("..", "..", "testdata", "spec", "hashes", "dedup.jsonl"))
	noError(t, err)
	defer file.Close()
	type vector struct {
		Kind        string   `json:"kind"`
		BundleID    *string  `json:"bundle_id"`
		AppName     *string  `json:"app_name"`
		WindowTitle *string  `json:"window_title"`
		BlockKind   string   `json:"block_kind"`
		Text        string   `json:"text"`
		X, Y, W, H  *int64   // 存储的坐标：万分之一
		Role        *string  `json:"role"`
		BlockHashes []string `json:"block_hashes"`
		Hash        string   `json:"hash"`
	}
	counts := map[string]int{}
	scanner := bufio.NewScanner(file)
	scanner.Buffer(make([]byte, 0, 1<<20), 1<<24)
	line := 0
	for scanner.Scan() {
		line++
		var v vector
		noError(t, json.Unmarshal(scanner.Bytes(), &v))
		var got []byte
		switch v.Kind {
		case "context":
			got = contextHash(v.BundleID, v.AppName, v.WindowTitle)
		case "block":
			// 两条路径都要对上：从归一化坐标算（写入时的路径），以及直接用量化后的整数。
			var box *Box
			quantized := "-"
			if v.X != nil && v.Y != nil && v.W != nil && v.H != nil {
				box = &Box{
					X: float64(*v.X) / coordinateScale, Y: float64(*v.Y) / coordinateScale,
					Width: float64(*v.W) / coordinateScale, Height: float64(*v.H) / coordinateScale,
				}
				q := func(stored int64) string { return strconv.FormatInt(int64(math.Round(float64(stored)/10)), 10) }
				quantized = q(*v.X) + "," + q(*v.Y) + "," + q(*v.W) + "," + q(*v.H)
			}
			got = blockHash(v.BlockKind, v.Text, box, v.Role)
			if direct := blockHashQuantized(v.BlockKind, v.Text, quantized, v.Role); hex.EncodeToString(direct) != v.Hash {
				t.Fatalf("line %d: block hash from quantized coordinates = %x, want %s", line, direct, v.Hash)
			}
		case "content":
			hashes := make([][]byte, len(v.BlockHashes))
			for i, h := range v.BlockHashes {
				hashes[i], err = hex.DecodeString(h)
				noError(t, err)
			}
			got = extractionHash(hashes)
		default:
			t.Fatalf("line %d: unknown vector kind %q", line, v.Kind)
		}
		if hex.EncodeToString(got) != v.Hash {
			t.Fatalf("line %d (%s): hash = %x, want %s", line, v.Kind, got, v.Hash)
		}
		counts[v.Kind]++
	}
	noError(t, scanner.Err())
	for _, kind := range []string{"context", "block", "content"} {
		if counts[kind] == 0 {
			t.Fatalf("no %s vectors were checked", kind)
		}
	}
	t.Logf("vectors checked: %v", counts)
}

// 哈希的几个性质：位置与角色进入块的哈希；没有的字段当空串；一次提取的哈希对顺序敏感。
func TestDedupHashes_Properties(t *testing.T) {
	role := "AXTextArea"
	plain := blockHash("ocr_line", "同一行", &Box{X: 0.1, Y: 0.2, Width: 0.3, Height: 0.04}, nil)
	equal(t, "block hash length", len(plain), 12)
	// 亚像素抖动（千分之一以内）不改变哈希；换了位置是另一个块。
	jitter := blockHash("ocr_line", "同一行", &Box{X: 0.1003, Y: 0.2004, Width: 0.2996, Height: 0.0401}, nil)
	moved := blockHash("ocr_line", "同一行", &Box{X: 0.1, Y: 0.3, Width: 0.3, Height: 0.04}, nil)
	withRole := blockHash("ocr_line", "同一行", &Box{X: 0.1, Y: 0.2, Width: 0.3, Height: 0.04}, &role)
	if string(jitter) != string(plain) || string(moved) == string(plain) || string(withRole) == string(plain) {
		t.Fatal("block hash does not treat position and role as specified")
	}
	empty := ""
	if string(contextHash(nil, nil, nil)) != string(contextHash(&empty, &empty, &empty)) {
		t.Fatal("missing context fields must hash like empty strings")
	}
	a, b := blockHash("ocr_line", "甲", nil, nil), blockHash("ocr_line", "乙", nil, nil)
	if string(extractionHash([][]byte{a, b})) == string(extractionHash([][]byte{b, a})) {
		t.Fatal("extraction hash must depend on block order")
	}
	// 字符串逐字节参与哈希，不做 Unicode 归一化：预组合与分解形式是两个块（不变式 38）。
	if string(blockHash("ocr_line", "é", nil, nil)) == string(blockHash("ocr_line", "é", nil, nil)) {
		t.Fatal("hash input must not be normalized")
	}
}

func TestCanonicalID_UppercasesUUIDsOnly(t *testing.T) {
	equal(t, "uuid", canonicalID("03549ea4-8bb2-4dc6-a595-9bee9430e4f8"), "03549EA4-8BB2-4DC6-A595-9BEE9430E4F8")
	equal(t, "non-uuid", canonicalID("o-c-0.0"), "o-c-0.0")
}
