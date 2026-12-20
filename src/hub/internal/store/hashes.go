package store

import (
	"crypto/sha256"
	"encoding/base64"
	"math"
	"regexp"
	"strconv"
	"strings"
)

// 去重哈希（对应 AmaiDatabase+Observations.swift 的 PreparedObservation 与 contentHash）。
// 全部是 SHA-256 截断，输入是**脱敏后**的内容的 UTF-8 字节，原样使用，不做 Unicode 归一化。
// 算法由 testdata/spec/hashes/dedup.jsonl 的向量固定：改动它等于让已有数据库里的去重全部失效。

const unitSeparator = "\x1f"

// truncatedHash 是内容寻址用的哈希：SHA-256 的前 n 字节。
func truncatedHash(text string, n int) []byte {
	sum := sha256.Sum256([]byte(text))
	return sum[:n:n]
}

// contextHash：16 字节，SHA256(bundle_id ␟ app_name ␟ window_title)，没有的字段当空串。
func contextHash(bundleID, appName, windowTitle *string) []byte {
	return truncatedHash(deref(bundleID)+unitSeparator+deref(appName)+unitSeparator+deref(windowTitle), 16)
}

// blockHash：12 字节（唯一性只在一个上下文之内，96 位足够），SHA256(kind ␟ text ␟ box [␟ role])。
// 位置进入哈希：同一行文字换了位置是另一个块，保存的坐标因此对引用它的每一条感知数据都成立。
// 量化到千分之一，容忍识别器的亚像素抖动。角色只在有的时候追加（没有角色时与加入角色之前的写法相同）。
func blockHash(kind, text string, box *Box, role *string) []byte {
	return blockHashQuantized(kind, text, quantizedBox(box), role)
}

// blockHashQuantized 接收已经量化好的位置（"x,y,w,h" 的千分之一整数，没有位置时是 "-"）。
func blockHashQuantized(kind, text, box string, role *string) []byte {
	input := kind + unitSeparator + text + unitSeparator + box
	if role != nil {
		input += unitSeparator + *role
	}
	return truncatedHash(input, 12)
}

func quantizedBox(box *Box) string {
	if box == nil {
		return "-"
	}
	parts := make([]string, 4)
	for i, v := range [4]float64{box.X, box.Y, box.Width, box.Height} {
		parts[i] = strconv.FormatInt(int64(math.Round(v*1000)), 10)
	}
	return strings.Join(parts, ",")
}

// extractionHash：16 字节，SHA256(各块哈希的标准 base64 用 "," 连接)。顺序敏感。
func extractionHash(blockHashes [][]byte) []byte {
	encoded := make([]string, len(blockHashes))
	for i, h := range blockHashes {
		encoded[i] = base64.StdEncoding.EncodeToString(h)
	}
	return truncatedHash(strings.Join(encoded, ","), 16)
}

// coordinateScale 是坐标的存储单位：万分之一（每个值 2 字节；内容块是行数最多的表）。
const coordinateScale = 10_000.0

func storedCoordinate(v float64) int64 { return int64(math.Round(v * coordinateScale)) }

func deref(s *string) string {
	if s == nil {
		return ""
	}
	return *s
}

var uuidPattern = regexp.MustCompile(`^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$`)

// canonicalID 把 UUID 形式的标识规范化为大写（Swift 的 UUID.uuidString 就是大写）；其余原样。
// 这样别的平台的 Client 送来小写的 UUID 时，与已有数据按同一个标识去重。
func canonicalID(id string) string {
	if uuidPattern.MatchString(id) {
		return strings.ToUpper(id)
	}
	return id
}
