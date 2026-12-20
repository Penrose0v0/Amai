package memorygen

import (
	"strconv"
	"strings"
	"sync"

	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// EvidenceKind 是证据引用的种类。
type EvidenceKind int

const (
	// b:123（内容块）
	EvidenceBlock EvidenceKind = iota + 1
	// o:<标识>（感知数据）
	EvidenceObservation
	// a:<UUID>（活动记录）
	EvidenceActivity
)

// EvidenceRef 是模型给出的一条证据引用：`b:123`、`o:<标识>`、`a:<UUID>`。可以用 == 比较。
// 对应 EvidenceRef（RunEvidence.swift:10-70）。
//
// 解析是严格的：前缀必须是这三个之一，标识必须符合各自的形状。写错的引用直接拒绝，不去猜它想指什么。
// 只接受几种不改变所指对象的写法差异：连着方括号抄过来（`[b:123]`）、冒号后带空格（`b: 123`）、全角冒号、
// 前缀大写，以及漏了冒号的 `b123`。
type EvidenceRef struct {
	Kind EvidenceKind
	// Kind 为 EvidenceBlock 时的内容块标识。
	Block int64
	// 感知数据的标识（原样），或规范化后的活动 UUID（大写）。
	ID string
}

// maxObservationIDLength 是感知数据标识的最大长度，与 get_observation 的参数上限一致（RunEvidence.swift:17）。
const maxObservationIDLength = 64

// ParseEvidenceRef 对应 EvidenceRef.init?(parsing:)（RunEvidence.swift:19-51）。
// Swift 按 Character 取首字符、计数与截取，这里用同样的切分；每次拼出新字符串之后都重新切分
// （与 Swift 的 String 一样：拼接处的字符可能连成一个，例如冒号后面紧跟组合符号）。
func ParseEvidenceRef(raw string) (EvidenceRef, bool) {
	// RunEvidence.swift:20-22：去掉首尾空白（CharacterSet.whitespaces，含 U+200B），再去掉一对方括号。
	chars := characters(trimWhitespace(raw))
	if len(chars) >= 2 && chars[0] == "[" && chars[len(chars)-1] == "]" {
		chars = characters(trimWhitespace(strings.Join(chars[1:len(chars)-1], "")))
	}
	// RunEvidence.swift:24：全角冒号换成半角。
	chars = characters(strings.ReplaceAll(strings.Join(chars, ""), "：", ":"))
	// RunEvidence.swift:25：前缀大写。
	if len(chars) >= 2 && (chars[0] == "B" || chars[0] == "O" || chars[0] == "A") && chars[1] == ":" {
		chars[0] = strings.ToLower(chars[0])
	}
	if len(chars) > 2 && chars[1] == ":" {
		// RunEvidence.swift:26-28，冒号后的空格：`b: 123` → `b:123`。
		rest := trimWhitespace(strings.Join(chars[2:], ""))
		chars = characters(chars[0] + chars[1] + rest)
	} else if len(chars) > 1 && chars[0] == "b" && allASCIIDigits(strings.Join(chars[1:], "")) {
		// RunEvidence.swift:29-31，漏了冒号：`b123`。
		chars = characters("b:" + strings.Join(chars[1:], ""))
	}
	// RunEvidence.swift:33-50。
	if len(chars) <= 2 || len(chars) > maxObservationIDLength+2 {
		return EvidenceRef{}, false
	}
	body := strings.Join(chars[2:], "")
	switch chars[0] + chars[1] {
	case "b:":
		// 只接受十进制数字：`+12`、全角数字、前导空格都不算；最多 18 个字符，所以不会超出 Int64。
		if len(chars)-2 > 18 || !allASCIIDigits(body) {
			return EvidenceRef{}, false
		}
		id, err := strconv.ParseInt(body, 10, 64)
		if err != nil || id <= 0 {
			return EvidenceRef{}, false
		}
		return EvidenceRef{Kind: EvidenceBlock, Block: id}, true
	case "o:":
		for _, r := range body {
			if !isIdentifierScalar(r) {
				return EvidenceRef{}, false
			}
		}
		return EvidenceRef{Kind: EvidenceObservation, ID: body}, true
	case "a:":
		uuid, ok := normalizeUUID(body)
		if !ok {
			return EvidenceRef{}, false
		}
		return EvidenceRef{Kind: EvidenceActivity, ID: uuid}, true
	default:
		return EvidenceRef{}, false
	}
}

// Label 是给模型看的写法。
func (r EvidenceRef) Label() string {
	switch r.Kind {
	case EvidenceBlock:
		return "b:" + strconv.FormatInt(r.Block, 10)
	case EvidenceObservation:
		return "o:" + r.ID
	default:
		return "a:" + r.ID
	}
}

func allASCIIDigits(s string) bool {
	for i := 0; i < len(s); i++ {
		if s[i] < '0' || s[i] > '9' {
			return false
		}
	}
	return true
}

// isIdentifierScalar：感知数据的标识由 Amai 生成（UUID）；只放行字母、数字与 `-`、`_`、`.`（RunEvidence.swift:55-60）。
func isIdentifierScalar(r rune) bool {
	switch {
	case r >= 'a' && r <= 'z', r >= 'A' && r <= 'Z', r >= '0' && r <= '9', r == '-', r == '_', r == '.':
		return true
	}
	return false
}

// normalizeUUID 对应 UUID(uuidString:)?.uuidString：只认 8-4-4-4-12 的十六进制写法（不分大小写），给出大写
// （花括号、不带连字符、urn:uuid: 前缀都不接受，见参照向量）。
func normalizeUUID(text string) (string, bool) {
	if len(text) != 36 {
		return "", false
	}
	for i := 0; i < 36; i++ {
		c := text[i]
		switch i {
		case 8, 13, 18, 23:
			if c != '-' {
				return "", false
			}
		default:
			if !(c >= '0' && c <= '9') && !(c >= 'a' && c <= 'f') && !(c >= 'A' && c <= 'F') {
				return "", false
			}
		}
	}
	return strings.ToUpper(text), true
}

// RunEvidenceIndex 是一次运行里"哪个内容块在哪条感知数据里"。对应 RunEvidenceIndex（RunEvidence.swift:81-105）。
//
// 内容块的标识是小整数，模型凭印象乱填一个也很可能真的存在；所以引用内容块之前，它必须先出现在这里：
//   - 读取工具把它返回给模型时记下（get_observation、get_perception_overview）；
//   - 或者模型在同一次写入里把它所在的感知数据（`o:…`）一起给出，由 Writer 带着访问主体去读并记下。
//
// 这里只保存对应关系，不保存文字与等级：每次写入都带着访问主体重新读取那条感知数据。可以并发使用。
type RunEvidenceIndex struct {
	mu                 sync.Mutex
	observationOfBlock map[int64]string
}

// runEvidenceCapacity 是记录的内容块数上限。超过时整体清空：之后引用更早读到的内容块需要重新给出它所在的感知数据。
const runEvidenceCapacity = 50_000

// NewRunEvidenceIndex 创建空的索引。
func NewRunEvidenceIndex() *RunEvidenceIndex {
	return &RunEvidenceIndex{observationOfBlock: make(map[int64]string)}
}

// Note 记下一条感知数据里对这次运行的访问主体可见的内容块（文字识别与辅助功能的都算）。
// detail 必须是带着这个主体读出来的。
func (x *RunEvidenceIndex) Note(detail *store.ObservationDetail) {
	x.mu.Lock()
	defer x.mu.Unlock()
	count := len(detail.Blocks) + len(detail.AXBlocks)
	if len(x.observationOfBlock)+count > runEvidenceCapacity {
		clear(x.observationOfBlock)
	}
	for _, block := range detail.Blocks {
		x.observationOfBlock[block.ID] = detail.ID
	}
	for _, block := range detail.AXBlocks {
		x.observationOfBlock[block.ID] = detail.ID
	}
}

// NoteBlock 记下概览里给出的一个内容块与它所在的感知数据。只是对应关系：写入时仍会带着访问主体重新读那条感知数据核对。
func (x *RunEvidenceIndex) NoteBlock(block int64, observation string) {
	x.mu.Lock()
	defer x.mu.Unlock()
	if len(x.observationOfBlock) >= runEvidenceCapacity {
		clear(x.observationOfBlock)
	}
	x.observationOfBlock[block] = observation
}

// ObservationContaining 给出内容块所在的感知数据；没有记过时 ok 为 false。
func (x *RunEvidenceIndex) ObservationContaining(block int64) (observation string, ok bool) {
	x.mu.Lock()
	defer x.mu.Unlock()
	observation, ok = x.observationOfBlock[block]
	return observation, ok
}

// RunReadLedger 记一次 Agent 运行读到过什么等级的内容：只用于运行记录（agent_run.read_max_level）与事后审计，
// 不决定派生数据的等级。对应 RunReadLedger（RunReadLedger.swift:9-20）。可以并发使用。
type RunReadLedger struct {
	mu         sync.Mutex
	disclosure store.Disclosure
	reads      int
}

// NewRunReadLedger 创建空的账本。
func NewRunReadLedger() *RunReadLedger { return &RunReadLedger{} }

// Record 记下一次读取披露的等级。
func (l *RunReadLedger) Record(disclosure store.Disclosure) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.disclosure.Merge(disclosure)
	l.reads++
}

// Disclosure 是到目前为止读到的最高等级与是否读到过未分类内容。
func (l *RunReadLedger) Disclosure() store.Disclosure {
	l.mu.Lock()
	defer l.mu.Unlock()
	result := l.disclosure
	if result.MaxLevel != nil {
		level := *result.MaxLevel
		result.MaxLevel = &level
	}
	return result
}

// Reads 是读取类工具被调用的次数。
func (l *RunReadLedger) Reads() int {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.reads
}
