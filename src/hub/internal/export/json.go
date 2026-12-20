package export

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"io/fs"
	"math"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"time"

	"golang.org/x/text/unicode/norm"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// JSON 导出：把主数据库里的全部有效记忆、活动、笔记与人物档案导出为一个 JSON 文件。
// 对应 AmaiMemoryMigration/MemoryJSONExporter.swift。
//
//   - 以用户本人的身份读取：导出的是用户自己的数据，包含全部等级。
//   - 每条带等级与等级的由来、写入者（origin）、来源日期，以及来源关联的**标识**（指向哪条活动、感知数据或内容块，
//     角色与是否仍然有效）。**不含感知数据的原文**：内容块与屏幕文字一律不写出。
//   - UTF-8，键按字典序排列，同样的数据导出两次逐字节相同（除了导出时间）。
//   - 不覆盖已有文件：同名文件存在时另起名字。
//
// 输出的字节与 Swift 的 JSONEncoder（prettyPrinted、sortedKeys、withoutEscapingSlashes）相同，所以这里不用
// encoding/json 的编码器（缩进、冒号两边的空格、空数组的写法、转义与浮点数的写法都不同），而是自己写出。

const (
	// JSONFormatName 对应 MemoryJSONExporter.formatName。
	JSONFormatName = "amai-memory-export"
	// JSONFormatVersion 对应 MemoryJSONExporter.formatVersion。
	JSONFormatVersion = 1
)

// JSONReport 是一次 JSON 导出的结果：写到了哪里、各有多少条。对应 JSONExportReport。
type JSONReport struct {
	File       string
	Memories   int
	Activities int
	Notes      int
	Bytes      int
}

// MARK: 值

// jsonValue 是要写出的一个 JSON 值。
type jsonValue interface {
	writeJSON(out *bytes.Buffer, depth int)
}

type (
	jsonNull   struct{}
	jsonBool   bool
	jsonInt    int64
	jsonDouble float64
	jsonString string
	jsonArray  []jsonValue
	jsonObject map[string]jsonValue
)

func indent(out *bytes.Buffer, depth int) {
	for i := 0; i < depth; i++ {
		out.WriteString("  ")
	}
}

func (jsonNull) writeJSON(out *bytes.Buffer, _ int) { out.WriteString("null") }

func (v jsonBool) writeJSON(out *bytes.Buffer, _ int) {
	out.WriteString(strconv.FormatBool(bool(v)))
}

func (v jsonInt) writeJSON(out *bytes.Buffer, _ int) {
	out.WriteString(strconv.FormatInt(int64(v), 10))
}

func (v jsonDouble) writeJSON(out *bytes.Buffer, _ int) { out.WriteString(swiftDouble(float64(v))) }

func (v jsonString) writeJSON(out *bytes.Buffer, _ int) { writeJSONString(out, string(v)) }

// 空数组与空对象在 Swift 里写成两行，中间一个空行。
func (v jsonArray) writeJSON(out *bytes.Buffer, depth int) {
	out.WriteString("[\n")
	for i, item := range v {
		indent(out, depth+1)
		item.writeJSON(out, depth+1)
		if i < len(v)-1 {
			out.WriteByte(',')
		}
		out.WriteByte('\n')
	}
	if len(v) == 0 {
		out.WriteByte('\n')
	}
	indent(out, depth)
	out.WriteByte(']')
}

func (v jsonObject) writeJSON(out *bytes.Buffer, depth int) {
	// sortedKeys：按 Unicode 码位排序（实测：大写在小写之前，"a10" 在 "a2" 之前，U+FFFF 在 U+10000 之前）。
	keys := make([]string, 0, len(v))
	for key := range v {
		keys = append(keys, key)
	}
	sort.Strings(keys)
	out.WriteString("{\n")
	for i, key := range keys {
		indent(out, depth+1)
		writeJSONString(out, key)
		out.WriteString(" : ")
		v[key].writeJSON(out, depth+1)
		if i < len(keys)-1 {
			out.WriteByte(',')
		}
		out.WriteByte('\n')
	}
	if len(keys) == 0 {
		out.WriteByte('\n')
	}
	indent(out, depth)
	out.WriteByte('}')
}

// writeJSONString 按 Swift 的 JSONEncoder 写出一个字符串：引号、反斜杠与 U+0020 以下的控制字符转义
// （\b \t \n \f \r 用短写法，其余 \u00xx 小写），斜杠与非 ASCII 字符原样。
func writeJSONString(out *bytes.Buffer, s string) {
	const hexDigits = "0123456789abcdef"
	out.WriteByte('"')
	for i := 0; i < len(s); i++ {
		c := s[i]
		switch {
		case c == '"':
			out.WriteString(`\"`)
		case c == '\\':
			out.WriteString(`\\`)
		case c == '\b':
			out.WriteString(`\b`)
		case c == '\t':
			out.WriteString(`\t`)
		case c == '\n':
			out.WriteString(`\n`)
		case c == '\f':
			out.WriteString(`\f`)
		case c == '\r':
			out.WriteString(`\r`)
		case c < 0x20:
			out.WriteString(`\u00`)
			out.WriteByte(hexDigits[c>>4])
			out.WriteByte(hexDigits[c&0xF])
		default:
			out.WriteByte(c)
		}
	}
	out.WriteByte('"')
}

// swiftDouble 按 Swift 的 JSONEncoder 写出一个浮点数：Double.description（最短的、能读回原值的十进制；
// 指数小于 -4 或不小于 16 时用科学计数法，指数至少两位），整数值去掉 ".0"。
func swiftDouble(v float64) string {
	if v == 0 {
		if math.Signbit(v) {
			return "-0"
		}
		return "0"
	}
	// 最短的有效数字与十进制指数：d.ddddde±xx
	scientific := strconv.FormatFloat(v, 'e', -1, 64)
	mantissa, exponentText, _ := strings.Cut(scientific, "e")
	exponent, _ := strconv.Atoi(exponentText)
	negative := strings.HasPrefix(mantissa, "-")
	digits := strings.Replace(strings.TrimPrefix(mantissa, "-"), ".", "", 1)
	var text string
	switch {
	case exponent < -4 || exponent >= 16:
		text = digits[:1]
		if len(digits) > 1 {
			text += "." + digits[1:]
		}
		sign := "+"
		if exponent < 0 {
			sign, exponent = "-", -exponent
		}
		text += fmt.Sprintf("e%s%02d", sign, exponent)
	case exponent < 0:
		text = "0." + strings.Repeat("0", -exponent-1) + digits
	case len(digits) <= exponent+1:
		text = digits + strings.Repeat("0", exponent+1-len(digits))
	default:
		text = digits[:exponent+1] + "." + digits[exponent+1:]
	}
	if negative {
		text = "-" + text
	}
	return text
}

// timestamp 对应 MemoryJSONExporter.timestamp：ISO 8601，UTC，带毫秒。毫秒向下取整（实测：Swift 按 Date 里的
// 浮点秒数截断，例如库里存的 ….007 的最近浮点数略小于它，写出的是 .006）。
//
// 存储层把库里的 REAL 读成 time.Time 时四舍五入到纳秒；这里先还原成库里的那个浮点数，再按 Swift 的算法取毫秒，
// 两边在毫秒的边界上才一致。
func timestamp(t time.Time) string {
	seconds := float64(t.Unix()) + float64(t.Nanosecond())/1e9
	// Date 以 2001-01-01 为参考点保存秒数：timeIntervalSince1970 − 978307200（这一步在浮点数上是精确的）。
	reference := seconds - 978307200
	whole := math.Floor(reference)
	milliseconds := int(math.Floor((reference - whole) * 1000))
	if milliseconds > 999 {
		milliseconds = 999
	}
	moment := time.Unix(int64(whole)+978307200, 0).UTC()
	return fmt.Sprintf("%s.%03dZ", moment.Format("2006-01-02T15:04:05"), milliseconds)
}

func optionalTimestamp(t *time.Time) jsonValue {
	if t == nil {
		return jsonNull{}
	}
	return jsonString(timestamp(*t))
}

func optionalString(s *string) jsonValue {
	if s == nil {
		return jsonNull{}
	}
	return jsonString(*s)
}

func stringArray(items []string) jsonArray {
	out := make(jsonArray, 0, len(items))
	for _, item := range items {
		out = append(out, jsonString(item))
	}
	return out
}

func stringMap(items map[string]string) jsonObject {
	out := make(jsonObject, len(items))
	for key, value := range items {
		out[key] = jsonString(value)
	}
	return out
}

// privacyValue 对应 MemoryJSONExporter.Privacy：level 为 null 表示未分类；显式写出，不省略。
func privacyValue(level *domain.PrivacyLevel, basis *domain.PrivacyBasis) jsonObject {
	out := jsonObject{"level": jsonNull{}, "basis": jsonNull{}}
	if level != nil {
		out["level"] = jsonInt(*level)
	}
	if basis != nil {
		out["basis"] = jsonString(basis.StorageValue())
	}
	return out
}

// evidenceValue 对应 MemoryJSONExporter.Evidence：只有终点的种类与标识，没有终点的内容。
func evidenceValue(links []store.EvidenceLink) jsonArray {
	out := make(jsonArray, 0, len(links))
	for _, link := range links {
		out = append(out, jsonObject{
			"kind": jsonString(link.Target.Kind()), "id": jsonString(link.Target.StorageID()),
			"role": jsonString(string(link.Role)), "state": jsonString(string(link.State)),
		})
	}
	return out
}

// swiftLess 对应 Swift 的 String <：按规范等价之后的 Unicode 码位比较。
func swiftLess(a, b string) bool {
	if isASCII(a) && isASCII(b) {
		return a < b
	}
	return norm.NFC.String(a) < norm.NFC.String(b)
}

// MARK: 读取

// jsonSnapshot 是导出的内容与数量。
type jsonSnapshot struct {
	document   jsonObject
	memories   int
	activities int
	notes      int
}

// snapshot 对应 MemoryJSONExporter.snapshot。
func (e *Exporter) snapshot(ctx context.Context, now time.Time) (*jsonSnapshot, error) {
	owner := domain.Owner()
	links, err := e.store.AllEvidenceLinks(ctx, owner)
	if err != nil {
		return nil, err
	}

	memories, err := e.store.SearchMemories(ctx, owner, store.MemoryQuery{
		Statuses: []store.MemoryStatus{store.MemoryActive}, Limit: math.MaxInt32,
	})
	if err != nil {
		return nil, err
	}
	order := map[string]int{}
	for i, category := range store.MemoryCategories() {
		order[category] = i
	}
	rank := func(category string) int {
		if i, ok := order[category]; ok {
			return i
		}
		return math.MaxInt
	}
	section := func(m store.MemoryRecord) string {
		if m.Section == nil {
			return ""
		}
		return *m.Section
	}
	sort.SliceStable(memories, func(i, j int) bool {
		a, b := memories[i], memories[j]
		if rank(a.Category) != rank(b.Category) {
			return rank(a.Category) < rank(b.Category)
		}
		if !swiftEqual(section(a), section(b)) {
			return swiftLess(section(a), section(b))
		}
		if a.Position != b.Position {
			return a.Position < b.Position
		}
		return a.ID < b.ID
	})

	activities, err := e.store.SearchActivities(ctx, owner, store.ActivityQuery{Limit: math.MaxInt32})
	if err != nil {
		return nil, err
	}
	sort.SliceStable(activities, func(i, j int) bool {
		if !activities[i].Start.Equal(activities[j].Start) {
			return activities[i].Start.Before(activities[j].Start)
		}
		return activities[i].ID < activities[j].ID
	})

	notes, err := e.store.AllNotes(ctx, owner)
	if err != nil {
		return nil, err
	}

	// 人物档案（ADR-0016）：档案本身、它关联的有效记忆的标识、档案的来源。按标识排序，输出稳定。
	overviews, err := e.store.PeopleOverview(ctx, owner)
	if err != nil {
		return nil, err
	}
	sort.SliceStable(overviews, func(i, j int) bool { return overviews[i].Person.ID < overviews[j].Person.ID })
	people := make(jsonArray, 0, len(overviews))
	for _, overview := range overviews {
		person := overview.Person
		linked, _, err := e.store.MemoriesOfPerson(ctx, owner, person.ID)
		if err != nil {
			return nil, err
		}
		var linkedIDs []string
		for _, memory := range linked {
			if memory.Status == store.MemoryActive {
				linkedIDs = append(linkedIDs, memory.ID)
			}
		}
		sort.Strings(linkedIDs)
		sources, err := e.store.PersonSources(ctx, owner, person.ID)
		if err != nil {
			return nil, err
		}
		people = append(people, jsonObject{
			"id": jsonString(person.ID), "name": jsonString(person.DisplayName),
			"aliases": stringArray(person.Aliases), "attributes": stringMap(person.Attributes),
			"mergedIds": stringArray(person.MergedIDs), "origin": jsonString(person.Origin),
			"userEditedAt": optionalTimestamp(person.UserEditedAt),
			"privacy":      privacyValue(person.PrivacyLevel, person.PrivacyBasis),
			"createdAt":    jsonString(timestamp(person.CreatedAt)), "updatedAt": jsonString(timestamp(person.UpdatedAt)),
			"memories": stringArray(linkedIDs), "evidence": evidenceValue(sources),
		})
	}

	memoryValues := make(jsonArray, 0, len(memories))
	for _, memory := range memories {
		memoryValues = append(memoryValues, jsonObject{
			"id": jsonString(memory.ID), "category": jsonString(memory.Category), "section": optionalString(memory.Section),
			"text": jsonString(memory.Text), "attributes": stringMap(memory.Attributes),
			"sourceDays": stringArray(memory.SourceDays), "origin": jsonString(memory.Origin),
			"confirmedAt": optionalTimestamp(memory.ConfirmedAt), "userEditedAt": optionalTimestamp(memory.UserEditedAt),
			"privacy":   privacyValue(memory.PrivacyLevel, memory.PrivacyBasis),
			"createdAt": jsonString(timestamp(memory.CreatedAt)), "updatedAt": jsonString(timestamp(memory.UpdatedAt)),
			"evidence": evidenceValue(links[store.MemoryRef(memory.ID)]),
		})
	}
	activityValues := make(jsonArray, 0, len(activities))
	for _, activity := range activities {
		var confidence jsonValue = jsonNull{}
		if activity.Confidence != nil {
			confidence = jsonDouble(*activity.Confidence)
		}
		activityValues = append(activityValues, jsonObject{
			"id": jsonString(activity.ID), "day": jsonString(activity.Day),
			"start": jsonString(timestamp(activity.Start)), "end": jsonString(timestamp(activity.End)),
			"title": jsonString(activity.Title), "summary": jsonString(activity.Summary),
			"category": jsonString(activity.Category), "apps": stringArray(activity.Apps), "confidence": confidence,
			"origin": jsonString(activity.Origin), "status": jsonString(string(activity.Status)),
			"userEditedAt": optionalTimestamp(activity.UserEditedAt),
			"privacy":      privacyValue(activity.PrivacyLevel, activity.PrivacyBasis),
			"createdAt":    jsonString(timestamp(activity.CreatedAt)), "updatedAt": jsonString(timestamp(activity.UpdatedAt)),
			"evidence": evidenceValue(links[store.ActivityRef(activity.ID)]),
		})
	}
	noteValues := make(jsonArray, 0, len(notes))
	for _, note := range notes {
		noteValues = append(noteValues, jsonObject{
			"id": jsonString(note.ID), "scope": jsonString(note.Scope.StorageValue()), "body": jsonString(note.Body),
			"origin": jsonString(note.Origin), "isDayDigest": jsonBool(note.IsDayDigest()),
			"privacy":   privacyValue(note.PrivacyLevel, note.PrivacyBasis),
			"createdAt": jsonString(timestamp(note.CreatedAt)), "updatedAt": jsonString(timestamp(note.UpdatedAt)),
		})
	}
	return &jsonSnapshot{
		document: jsonObject{
			"format": jsonString(JSONFormatName), "version": jsonInt(JSONFormatVersion), "exportedAt": jsonString(timestamp(now)),
			"memories": memoryValues, "activities": activityValues, "notes": noteValues, "people": people,
		},
		memories: len(memories), activities: len(activities), notes: len(notes),
	}, nil
}

func encodeJSON(document jsonObject) []byte {
	var out bytes.Buffer
	document.writeJSON(&out, 0)
	out.WriteByte('\n')
	return out.Bytes()
}

// RenderJSON 返回导出内容的字节，不写磁盘。对应 MemoryJSONExporter.render。
func (e *Exporter) RenderJSON(ctx context.Context, now time.Time) ([]byte, error) {
	snapshot, err := e.snapshot(ctx, now)
	if err != nil {
		return nil, err
	}
	return encodeJSON(snapshot.document), nil
}

// JSONFileName 是以导出时间命名的文件名（不含目录）：amai-memory-yyyyMMdd-HHmmss.json，时间按导出器的时区。
// attempt 大于 1 时带 -<attempt> 后缀（同名文件已存在时另起的名字）。
func (e *Exporter) JSONFileName(now time.Time, attempt int) string {
	stem := "amai-memory-" + now.In(e.location).Format("20060102-150405")
	if attempt > 1 {
		return fmt.Sprintf("%s-%d.json", stem, attempt)
	}
	return stem + ".json"
}

// linkFile 把临时文件以不覆盖的方式放到目标名：目标已存在时失败。测试用它注入故障。
var linkFile = os.Link

// WriteJSON 把 JSON 导出写到 directory 下一个以导出时间命名的新文件。不覆盖已有文件。
// 对应 MemoryJSONExporter.write(to:now:timeZone:)。
func (e *Exporter) WriteJSON(ctx context.Context, directory string, now time.Time) (*JSONReport, error) {
	snapshot, err := e.snapshot(ctx, now)
	if err != nil {
		return nil, err
	}
	data := encodeJSON(snapshot.document)
	if err := os.MkdirAll(directory, 0o755); err != nil {
		return nil, err
	}
	// 先写同目录下的临时文件，再放到目标名：中途失败不会留下写了一半的文件；
	// 目标已存在时放不上去，不会覆盖同时出现的同名文件。
	var suffix [8]byte
	if _, err := rand.Read(suffix[:]); err != nil {
		return nil, err
	}
	stem := strings.TrimSuffix(e.JSONFileName(now, 1), ".json")
	temporary := filepath.Join(directory, "."+stem+"-"+hex.EncodeToString(suffix[:])+".tmp")
	if err := writeExclusive(temporary, data); err != nil {
		_ = os.Remove(temporary)
		return nil, err
	}
	defer os.Remove(temporary)
	for attempt := 1; ; attempt++ {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		target := filepath.Join(directory, e.JSONFileName(now, attempt))
		err := linkFile(temporary, target)
		if err == nil {
			return &JSONReport{
				File: target, Memories: snapshot.memories, Activities: snapshot.activities, Notes: snapshot.notes, Bytes: len(data),
			}, nil
		}
		if errors.Is(err, fs.ErrExist) {
			continue
		}
		// 文件系统不支持硬链接：先以"不存在才创建"占住目标名，再把临时文件改名过去。
		reserved, reserveErr := os.OpenFile(target, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o644)
		if errors.Is(reserveErr, fs.ErrExist) {
			continue
		}
		if reserveErr != nil {
			return nil, err
		}
		_ = reserved.Close()
		if renameErr := renameFile(temporary, target); renameErr != nil {
			_ = os.Remove(target)
			return nil, renameErr
		}
		return &JSONReport{
			File: target, Memories: snapshot.memories, Activities: snapshot.activities, Notes: snapshot.notes, Bytes: len(data),
		}, nil
	}
}

func writeExclusive(path string, data []byte) error {
	file, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o644)
	if err != nil {
		return err
	}
	if err := writeTemporary(file, data); err != nil {
		_ = file.Close()
		return err
	}
	if err := file.Sync(); err != nil {
		_ = file.Close()
		return err
	}
	return file.Close()
}
