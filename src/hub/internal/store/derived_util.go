package store

import (
	"bytes"
	"crypto/rand"
	"database/sql"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 派生数据各文件共用的校验与小工具。对应 AmaiDatabase+Links.swift 的"校验"一节与 AmaiDatabase+Memories.swift 的"内部"一节。

// authorClass 是写入者的种类。domain.WriteAuthor 不公开种类，这里从它的值判断。
type authorClass int

const (
	authorInvalid authorClass = iota
	authorIsUser
	authorIsAgent
	authorIsImporter
	authorIsSystem
)

func classifyAuthor(author domain.WriteAuthor) authorClass {
	if !author.IsValid() {
		return authorInvalid
	}
	if author.IsUser() {
		return authorIsUser
	}
	if author == domain.AuthorImporter() {
		return authorIsImporter
	}
	value := author.StorageValue()
	if run, ok := strings.CutPrefix(value, "agent:"); ok && author == domain.AuthorAgent(run) {
		return authorIsAgent
	}
	return authorIsSystem
}

// validateAuthor：写入者的标识要能与内置的三种区分开，也不能为空。对应 validate(_ author:)。
func validateAuthor(author domain.WriteAuthor) error {
	switch classifyAuthor(author) {
	case authorIsUser, authorIsImporter:
		return nil
	case authorIsAgent:
		if author.StorageValue() == "agent:" {
			return domain.InvalidWrite("agent run id is empty")
		}
		return nil
	case authorIsSystem:
		name := author.StorageValue()
		if name == "" || name == "user" || name == "import" || strings.HasPrefix(name, "agent:") {
			return domain.InvalidWrite("system author name is empty or collides with a built-in author")
		}
		return nil
	default:
		return domain.InvalidWrite("write author is missing")
	}
}

// validateMemoryAuthor：长期记忆的来源只有用户、Agent 运行与导入（不变式 41）。对应 validateMemoryAuthor。
func validateMemoryAuthor(author domain.WriteAuthor) error {
	if err := validateAuthor(author); err != nil {
		return err
	}
	if classifyAuthor(author) == authorIsSystem {
		return domain.InvalidWrite("memories can only be written by the user, an agent run or an import")
	}
	return nil
}

// isDay：yyyy-MM-dd。只检查形状，不检查日历上是否存在。
func isDay(text string) bool {
	if len(text) != 10 {
		return false
	}
	for i := 0; i < 10; i++ {
		c := text[i]
		if i == 4 || i == 7 {
			if c != '-' {
				return false
			}
		} else if c < '0' || c > '9' {
			return false
		}
	}
	return true
}

// rejectNUL：SQLite 的文本在第一个 NUL 处截断的风险在 Swift 一侧存在；含 NUL 的文字一律拒绝（不变式 8）。
func rejectNUL(text, field string) error {
	if strings.IndexByte(text, 0) >= 0 {
		return domain.InvalidWrite(field + " contains a NUL character")
	}
	return nil
}

func rejectNULPtr(text *string, field string) error {
	if text == nil {
		return nil
	}
	return rejectNUL(*text, field)
}

// encodeJSON 把值编码成键排序的 JSON 文本（不转义斜杠与 HTML 字符）。对应 Swift 的 encodeJSON（.sortedKeys、.withoutEscapingSlashes）。
// 与 Swift 的输出在常见内容上逐字节相同；键的排序规则（Swift 在 macOS 上按不分大小写、数字感知的次序）与少数转义
// （U+2028、U+2029）可能不同，所以"内容有没有变"一律按解码后的值比较，不比较文本（见 sameStringMap、sameStrings）。
func encodeJSON(value any) (string, error) {
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(value); err != nil {
		return "", fmt.Errorf("store: encode json: %w", err)
	}
	return strings.TrimSuffix(buf.String(), "\n"), nil
}

func encodeStrings(values []string) (string, error) {
	if values == nil {
		values = []string{}
	}
	return encodeJSON(values)
}

func encodeStringMap(values map[string]string) (string, error) {
	if values == nil {
		values = map[string]string{}
	}
	return encodeJSON(values)
}

// decodeStrings、decodeStringMap：解不出来的 JSON 按空处理（与 Swift 的 decodeJSON(default:) 相同）。
func decodeStrings(text string) []string {
	var out []string
	if err := json.Unmarshal([]byte(text), &out); err != nil || out == nil {
		return []string{}
	}
	return out
}

func decodeStringMap(text string) map[string]string {
	var out map[string]string
	if err := json.Unmarshal([]byte(text), &out); err != nil || out == nil {
		return map[string]string{}
	}
	return out
}

func sameStrings(a, b []string) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

func sameStringMap(a, b map[string]string) bool {
	if len(a) != len(b) {
		return false
	}
	for k, v := range a {
		if other, ok := b[k]; !ok || other != v {
			return false
		}
	}
	return true
}

// identicalPtr：逐字节相同（不做 Unicode 规范等价，不变式 38）；nil 只与 nil 相同。
func identicalPtr(a, b *string) bool {
	if a == nil || b == nil {
		return a == nil && b == nil
	}
	return *a == *b
}

// unionStrings：a 在前，b 里没出现过的接在后面，保持顺序。
func unionStrings(a, b []string) []string {
	seen := make(map[string]bool, len(a)+len(b))
	out := make([]string, 0, len(a)+len(b))
	for _, v := range a {
		seen[v] = true
		out = append(out, v)
	}
	for _, v := range b {
		if !seen[v] {
			seen[v] = true
			out = append(out, v)
		}
	}
	return out
}

// randomUint32 是标识后缀的随机源；测试替换它来构造相撞。
var randomUint32 = func() (uint32, error) {
	var b [4]byte
	if _, err := rand.Read(b[:]); err != nil {
		return 0, err
	}
	return binary.BigEndian.Uint32(b[:]), nil
}

// newIdentifier：稳定标识：前缀加 8 位十六进制。与已有的行相撞时重新生成。查重与随后的插入在调用方的同一个写事务里。
// 对应 newIdentifier(prefix:table:in:)。table 只会是代码里写死的表名。
func newIdentifier(tx *sql.Tx, prefix, table string) (string, error) {
	for {
		n, err := randomUint32()
		if err != nil {
			return "", fmt.Errorf("store: random identifier: %w", err)
		}
		id := fmt.Sprintf("%s%08x", prefix, n)
		var exists bool
		if err := tx.QueryRow("SELECT EXISTS(SELECT 1 FROM "+table+" WHERE id = ?)", id).Scan(&exists); err != nil {
			return "", err
		}
		if !exists {
			return id, nil
		}
	}
}

// newUUID 生成一个随机 UUID，写法与 Swift 的 UUID().uuidString 相同（大写）。
func newUUID() (string, error) {
	var b [16]byte
	if _, err := rand.Read(b[:]); err != nil {
		return "", fmt.Errorf("store: random uuid: %w", err)
	}
	b[6] = (b[6] & 0x0f) | 0x40
	b[8] = (b[8] & 0x3f) | 0x80
	return fmt.Sprintf("%08X-%04X-%04X-%04X-%012X", b[0:4], b[4:6], b[6:8], b[8:10], b[10:16]), nil
}

// canonicalActivityID：活动（与人物）的标识是 UUID；大小写不同的写法归到同一个标识上。不是 UUID 时 ok 为 false。
// 对应 canonicalActivityId（UUID(uuidString:)?.uuidString）。
func canonicalActivityID(raw string) (id string, ok bool) {
	if !uuidPattern.MatchString(raw) {
		return "", false
	}
	return strings.ToUpper(raw), true
}

// canonicalOrRaw：是 UUID 时规范化，否则原样（Swift 的 canonicalActivityId(raw) ?? raw）。
func canonicalOrRaw(raw string) string {
	if id, ok := canonicalActivityID(raw); ok {
		return id
	}
	return raw
}

// overlapsTombstone 报告 [start, end] 是否与用户删除过的时间段有重叠（不变式 36）。
//
// 只对一台设备生效的墓碑（ADR-0025）不挡住这段时间：别的设备的数据仍然可以产生活动。唯一的例外是删除发生时
// 正在进行的运行——它可能已经读到了被删的内容，所以它的写入照样被挡住；之后开始的运行读不到，不受影响。
// 找不到运行记录的 Agent 按"可能读到过"处理。不经模型的写入（rule:、fallback:）不需要这一条：它们的文字来自
// 随写入一起校验的证据，证据已被删除时写入失败。
func overlapsTombstone(q querier, author domain.WriteAuthor, start, end float64) (bool, error) {
	const inRange = "start_time <= ? AND end_time >= ?"
	run, isAgent := strings.CutPrefix(author.StorageValue(), "agent:")
	var overlaps bool
	err := q.QueryRow(
		`SELECT EXISTS(SELECT 1 FROM tombstone WHERE `+inRange+` AND (device_id IS NULL OR
		     (? AND created_at >= COALESCE((SELECT started_at FROM agent_run WHERE id = ?), 0))))`, end, start, isAgent, run,
	).Scan(&overlaps)
	return overlaps, err
}

// MARK: 可空列

func nullString(p *string) any {
	if p == nil {
		return nil
	}
	return *p
}

func nullFloat(p *float64) any {
	if p == nil {
		return nil
	}
	return *p
}

func nullTimeArg(p *time.Time) any {
	if p == nil {
		return nil
	}
	return toUnix(*p)
}

func floatPointer(v sql.NullFloat64) *float64 {
	if !v.Valid {
		return nil
	}
	return &v.Float64
}

func basisPointer(v sql.NullString) *domain.PrivacyBasis {
	if !v.Valid {
		return nil
	}
	basis, ok := domain.ParsePrivacyBasis(v.String)
	if !ok {
		return nil
	}
	return &basis
}

func sameNullInt(a, b sql.NullInt64) bool {
	return a.Valid == b.Valid && (!a.Valid || a.Int64 == b.Int64)
}

func levelArg(level *domain.PrivacyLevel) sql.NullInt64 {
	if level == nil {
		return sql.NullInt64{}
	}
	return sql.NullInt64{Int64: int64(*level), Valid: true}
}

// queryRows 读完一个查询的全部行再返回：同一个连接上不交错读写。
func queryRows[T any](q querier, scan func(*sql.Rows) (T, error), query string, args ...any) ([]T, error) {
	rows, err := q.Query(query, args...)
	if err != nil {
		return nil, err
	}
	var out []T
	for rows.Next() {
		item, err := scan(rows)
		if err != nil {
			rows.Close()
			return nil, err
		}
		out = append(out, item)
	}
	if err := errors.Join(rows.Err(), rows.Close()); err != nil {
		return nil, err
	}
	return out, nil
}

type rowScanner interface {
	Scan(dest ...any) error
}

func existsRow(q querier, query string, args ...any) (bool, error) {
	var exists bool
	err := q.QueryRow("SELECT EXISTS("+query+")", args...).Scan(&exists)
	return exists, err
}
