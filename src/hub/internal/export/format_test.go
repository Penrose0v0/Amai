package export

import (
	"bytes"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// 格式代码的单元测试。期望值来自 Swift：swift-json-format.json 原由 testdata/swift_json_format.swift 生成（已移除，最后能重新生成的提交是 171ff95，现在是冻结的参照）；
// 字符串操作的期望值是在 Swift 6.4 / macOS 27 上对同样的输入实测得到的（见各用例的注释）。

func TestJSONFormat_MatchesSwiftJSONEncoder(t *testing.T) {
	keys := []string{
		"b", "B", "a", "A", "a10", "a2", "a_b", "aB", "ab", "Ab", "_x", "1", "10", "2", "09", "9", "e", "f", "z", "Z",
		"中", "日本", "あ", "ア", "ｱ", "Ａ", "ａ", "a b", "a-b", "a.b", "", " ", "relationship", "organization", "Role", "role", "ROLE",
		"a01", "a1", "a001", "ß", "ss", "İ", "i", "I", "ı", "😀", "\U00010000", "\uFFFF", "x/y", "x\"y", "x\\y", "ä", "ae", "az", "æ",
		"a1b2", "a1b10", "a1B3", "txn", "cur", "amount", "note", "id", "src", "a_", "a__", "aa", "a~", "a{", "a[", "A_", "é",
	}
	var all strings.Builder
	for value := rune(0); value <= 0xA0; value++ {
		all.WriteRune(value)
	}
	stringsIn := []string{all.String(), "\u2028\u2029/\uFEFF\U0001F600é\u0065\u0301", "</script>", "行一\n行二\r\n\t制表", ""}
	doubles := []float64{
		0.88, 1, 0.5, 0.30000000000000004, 1e-5, 0.0001, 0.00012345, 1e15, 1e16, 1234567, 123456789012345680, 0, negativeZero(), 5e-324,
		1.7976931348623157e308, 100, 0.495, 0.999, -2.5, 9007199254740993, 1e21, 123456.789,
	}
	dates := []float64{
		1_800_000_000, 1_800_000_000.0005, 1_800_000_000.9996, 1_800_000_000.1234, 1_800_000_000.9999, 1_797_300_000.4995,
		1_797_300_000.0015, 1_765_000_000.2565, 1_765_000_000.2575, 1_765_000_000.001, 1_765_000_000.002, 1_765_000_000.003,
		1_765_000_000.999, 1_765_000_000.007, 1_792_378_800.125, 978_307_200, 0.5, 1_793_502_001.007, 1_793_502_002.014,
	}

	keyValues := jsonObject{}
	for _, key := range keys {
		keyValues[key] = jsonString("v")
	}
	doubleValues := jsonArray{}
	for _, value := range doubles {
		doubleValues = append(doubleValues, jsonDouble(value))
	}
	dateValues := jsonArray{}
	for _, value := range dates {
		// 与存储层读出时间的方式相同：浮点秒 → time.Time（四舍五入到纳秒）。
		whole := int64(value)
		moment := time.Unix(whole, int64((value-float64(whole))*1e9+0.5))
		dateValues = append(dateValues, jsonString(timestamp(moment)))
	}
	document := jsonObject{
		"keys": keyValues, "strings": stringArray(stringsIn), "doubles": doubleValues, "dates": dateValues,
		"emptyArray": jsonArray{}, "emptyObject": jsonObject{}, "nothing": jsonNull{}, "flag": jsonBool(true),
		"nested": jsonArray{
			jsonObject{"x": jsonArray{jsonInt(1), jsonInt(2)}}, jsonObject{}, jsonObject{"y": jsonArray{}},
		},
	}
	want, err := os.ReadFile(filepath.Join("testdata", "swift-json-format.json"))
	if err != nil {
		t.Fatal(err)
	}
	if got := encodeJSON(document); !bytes.Equal(want, got) {
		t.Errorf("JSON differs from Swift's JSONEncoder: %s", firstDifference(want, got))
	}
}

func negativeZero() float64 {
	zero := 0.0
	return -zero
}

func TestSwiftStringSemantics(t *testing.T) {
	// "### \u{301}x".hasPrefix("### ") == false；"- \u{301}".hasPrefix("- ") == false
	if swiftHasPrefix("### \u0301x", "### ") || swiftHasPrefix("- \u0301", "- ") || !swiftHasPrefix("### 小节", "### ") {
		t.Error("hasPrefix must stop at a grapheme boundary")
	}
	// "a\r\n".hasSuffix("\n") == false
	if swiftHasSuffix("a\r\n", "\n") || !swiftHasSuffix("a\n", "\n") {
		t.Error("hasSuffix must start at a grapheme boundary")
	}
	// "a<!--\u{301}".contains("<!--") == false；range(of:) == nil
	if foundationIndex("a<!--\u0301", "<!--") != -1 || foundationIndex("a<!--b", "<!--") != 1 {
		t.Error("Foundation search does not match right before a combining mark")
	}
	// "a\r\nb\rc".replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ") → "a  b c"
	if got := foundationReplaceAll(foundationReplaceAll("a\r\nb\rc", "\r", " "), "\n", " "); got != "a  b c" {
		t.Errorf("replace: %q", got)
	}
	// "-->\u{301}x".replacingOccurrences(of: "-->", with: "") 不变
	if got := foundationReplaceAll("-->\u0301x-->", "-->", ""); got != "-->\u0301x" {
		t.Errorf("replace before a combining mark: %q", got)
	}
	// "a\r\nb\nc".split(separator: "\n", omittingEmptySubsequences: false).count == 2
	if got := splitSwiftLines("a\r\nb\nc"); len(got) != 2 || got[0] != "a\r\nb" || got[1] != "c" {
		t.Errorf("split: %q", got)
	}
	// "\r\n\u{85}x\u{2028}\u{0B}\u{0C}".trimmingCharacters(in: .newlines) == "x"
	if got := trimFunc("\r\n\u0085x\u2028\u000B\u000C", isNewlineSet); got != "x" {
		t.Errorf("trim newlines: %q", got)
	}
	// " \t\u{3000}\u{A0}x\u{200B}\u{FEFF} ".trimmingCharacters(in: .whitespaces) == "x\u{200B}\u{FEFF}"
	if got := trimFunc(" \t\u3000\u00A0x\u200B\uFEFF ", isWhitespaceSet); got != "x\u200B\uFEFF" {
		t.Errorf("trim whitespaces: %q", got)
	}
	// removingPercentEncoding
	for input, want := range map[string]string{"a%20b%25": "a b%", "%E4%B8%AD": "中", "%e4%b8%ad": "中", "a%00b": "a\x00b", "plain": "plain"} {
		if got, ok := removingPercentEncoding(input); !ok || got != want {
			t.Errorf("removingPercentEncoding(%q) = %q, %v", input, got, ok)
		}
	}
	for _, input := range []string{"%zz", "%", "%4", "100%", "%FF"} {
		if _, ok := removingPercentEncoding(input); ok {
			t.Errorf("removingPercentEncoding(%q) should fail", input)
		}
	}
	// "cafe\u{301}" == "café"
	if !swiftEqual("cafe\u0301", "café") || swiftEqual("cafe", "café") {
		t.Error("string equality is canonical equivalence")
	}
	if got := strings.Join(splitCharacters("a\n\nb\r\nc\u2028d", isNewlineSet), "|"); got != "a|b|c|d" {
		t.Errorf("split on newline characters: %q", got)
	}
}

func TestItems_RenderLikeMemoryItems(t *testing.T) {
	// Tests/AmaiMemoryTests 里 MemoryItems 的写法：来源在前，其余字段按键排序，值做百分号编码，kind 不写出。
	item := memoryItem{text: "11 月房租", sources: []string{"2026-10-20", "2026-10-21"}, attributes: map[string]string{
		"cur": "JPY", "amount": "85000", "note": "a b%>\tc\nd", "kind": "inferred", "src": "ignored", "Bad": "x", "empty": "",
	}}
	want := "- 11 月房租 <!-- src:2026-10-20,2026-10-21 amount:85000 cur:JPY note:a%20b%25%3E%09c%0Ad -->"
	if got := renderItemLine(item); got != want {
		t.Errorf("line:\n got %s\nwant %s", got, want)
	}
	if got := renderItemLine(memoryItem{text: "没有字段"}); got != "- 没有字段" {
		t.Errorf("bare line: %s", got)
	}
	if got := renderSectionHeader("Orbit", map[string]string{"project": "p-333333", "aka": "Atlas"}); got != "### Orbit <!-- aka:Atlas project:p-333333 -->" {
		t.Errorf("header: %s", got)
	}
	if got := renderSectionHeader("计划", nil); got != "### 计划" {
		t.Errorf("plain header: %s", got)
	}
}

func TestItems_ParseSectionHeader(t *testing.T) {
	header, ok := parseSectionHeader("### Orbit <!-- project:p-333333 aka:Atlas%20X -->")
	if !ok || header.name != "Orbit" || header.meta["project"] != "p-333333" || header.meta["aka"] != "Atlas X" {
		t.Errorf("header with meta: %+v %v", header, ok)
	}
	if header, ok := parseSectionHeader("### 计划"); !ok || header.name != "计划" || len(header.meta) != 0 {
		t.Errorf("plain header: %+v %v", header, ok)
	}
	for _, line := range []string{
		"### Orbit <!-- project:p-1 这是备注 -->",        // 注释里夹了别的文字
		"### Orbit <!-- project:p-1 project:p-2 -->", // 键重复
		"### Orbit <!-- project: -->",                // 值为空
		"### <!-- project:p-1 -->",                   // 没有名字
		"### a --> b",                                // 名字里有注释符号
	} {
		if _, ok := parseSectionHeader(line); ok {
			t.Errorf("%q should not parse as a section header", line)
		}
	}
}

func TestTimeline_LineLikeTimelineBlock(t *testing.T) {
	location := time.FixedZone("JST", 9*3600)
	start := time.Date(2026, 11, 7, 0, 0, 0, 0, time.UTC) // 09:00 JST
	segment := timelineSegment{
		id: "687A25A4-4ED0-546E-9486-9B0ECAD6FE8C", start: start, end: start.Add(90 * time.Minute),
		title: "实现 Lumen 的离线同步队列", summary: "在 Xcode 中编写本地变更队列。", category: "work", confidence: 0.88, provider: "sample",
	}
	want := "- 09:00–10:30 实现 Lumen 的离线同步队列 <!-- seg:687A25A4-4ED0-546E-9486-9B0ECAD6FE8C conf:0.88 src:sample -->\n  在 Xcode 中编写本地变更队列。"
	if got := renderTimelineLine(segment, location, LanguageZhHans); got != want {
		t.Errorf("line:\n got %s\nwant %s", got, want)
	}
	low := segment
	low.confidence, low.summary, low.title = 0.3, "", " 标题 <!-- x -->\r\n第二行 "
	for language, tag := range map[Language]string{LanguageZhHans: "〔低置信〕", LanguageEn: "[low confidence] ", LanguageJa: "〔低信頼度〕"} {
		want := "- 09:00–10:30 " + tag + "标题  x   第二行 <!-- seg:687A25A4-4ED0-546E-9486-9B0ECAD6FE8C conf:0.30 src:sample -->"
		if got := renderTimelineLine(low, location, language); got != want {
			t.Errorf("%s:\n got %s\nwant %s", language, got, want)
		}
	}
	fallback := segment
	fallback.provider = "fallback:metadata"
	if !isLowConfidence(fallback) || isLowConfidence(segment) {
		t.Error("a fallback provider is low confidence regardless of the score")
	}
	for _, skipped := range []timelineSegment{{category: "idle"}, {provider: "rule:idle"}, {provider: "rule:privacy"}} {
		if includesSegment(skipped) {
			t.Errorf("%+v must not be written", skipped)
		}
	}
	// 凭据脱敏兜底（TimelineBlock.sanitize 的最后一步）。
	if got := sanitizeTimelineText("token sk-ant-api03-abcdefghijklmnopqrstuvwxyz0123456789"); strings.Contains(got, "abcdefghijklmnopqrstuvwxyz0123456789") {
		t.Errorf("credential was not redacted: %s", got)
	}
}

func TestSystemBlock_Splice(t *testing.T) {
	b := block(digestBlockName, LanguageEn)
	text, err := b.splice("body", nil, "2026-11-06", "## Summary")
	if err != nil || text != "# 2026-11-06\n\n## Summary\n\n"+b.beginMarker()+"\nbody\n"+b.endMarker()+"\n" {
		t.Errorf("new file: %q %v", text, err)
	}
	empty, _ := b.splice("", nil, "T", "## H")
	if empty != "# T\n\n## H\n\n"+b.beginMarker()+"\n"+b.endMarker()+"\n" {
		t.Errorf("empty body: %q", empty)
	}
	timeline := block(timelineBlockName, LanguageEn)
	appended, err := timeline.splice("- x", &text, "2026-11-06", "## Timeline")
	if err != nil || appended != text+"\n## Timeline\n\n"+timeline.beginMarker()+"\n- x\n"+timeline.endMarker()+"\n" {
		t.Errorf("append: %q %v", appended, err)
	}
	unterminated := "no trailing newline"
	if got, _ := timeline.splice("", &unterminated, "T", "## Timeline"); !strings.HasPrefix(got, "no trailing newline\n\n## Timeline\n\n") {
		t.Errorf("append without trailing newline: %q", got)
	}
	replaced, err := timeline.splice("- y", &appended, "T", "## Timeline")
	if err != nil || replaced != text+"\n## Timeline\n\n"+timeline.beginMarker()+"\n- y\n"+timeline.endMarker()+"\n" {
		t.Errorf("replace: %q %v", replaced, err)
	}
	broken := "x\n" + timeline.beginPrefix() + " · half -->\n"
	if _, err := timeline.splice("", &broken, "T", "## Timeline"); err == nil {
		t.Error("a lone begin marker must be rejected")
	}
}

func TestLayout_DecodesSwiftCodable(t *testing.T) {
	layout := decodeLayout([]byte(`{"parts":[
		{"scaffold":{"_0":"IyDlt6XkvZwNCg0K"}},
		{"note":{"key":"n:1"}},
		{"missing":{}},
		{"memory":{"_0":{"foreign":[
			{"anchor":{"item":{"_0":"m:1"}},"noteKey":"n:2"},
			{"anchor":{"section":{"_0":"Lumen Lab"}},"noteKey":"n:3"},
			{"anchor":{"sectionEnd":{}},"noteKey":"n:4"},
			{"anchor":{"start":{}},"noteKey":"n:5"}],
			"sections":[{"meta":{"aka":"Atlas"},"name":"Lumen"}],"endsWithNewline":false}}},
		{"digest":{"endsWithNewline":true}},
		{"digest":{"endsWithNewline":false,"noteKey":"d:1"}},
		{"timeline":{"_0":{"foreign":[{"anchor":{"activity":{"_0":"2222"}},"noteKey":"n:6"}],"endsWithNewline":true}}}
	]}`))
	if len(layout.parts) != 7 {
		t.Fatalf("parts: %d", len(layout.parts))
	}
	if string(layout.parts[0].scaffold) != "# 工作\r\n\r\n" || layout.parts[1].noteKey != "n:1" || layout.parts[2].kind != partMissing {
		t.Errorf("scaffold / note / missing: %+v", layout.parts[:3])
	}
	memory := layout.parts[3].memory
	if memory.endsWithNewline || len(memory.sections) != 1 || memory.sections[0].meta["aka"] != "Atlas" || len(memory.foreign) != 4 {
		t.Errorf("memory block: %+v", memory)
	}
	if memory.foreign[0].anchor.kind != anchorItem || *memory.foreign[0].anchor.name != "m:1" ||
		memory.foreign[2].anchor.kind != anchorSectionEnd || memory.foreign[2].anchor.name != nil || memory.foreign[3].anchor.kind != anchorStart {
		t.Errorf("anchors: %+v", memory.foreign)
	}
	if layout.parts[4].hasNoteKey || !layout.parts[5].hasNoteKey || layout.parts[5].endsWithNewline {
		t.Errorf("digest: %+v %+v", layout.parts[4], layout.parts[5])
	}
	if timeline := layout.parts[6].timeline; len(timeline.foreign) != 1 || timeline.foreign[0].anchor.kind != anchorActivity {
		t.Errorf("timeline: %+v", timeline)
	}
	// 读不懂的版式是空的版式，不是错误（与 Swift 的 `try?` 相同）。
	for _, broken := range []string{``, `{}`, `{"parts":[{"unknown":{}}]}`, `{"parts":[{"note":{}}]}`, `not json`} {
		if got := decodeLayout([]byte(broken)); len(got.parts) != 0 {
			t.Errorf("%q should decode to an empty layout", broken)
		}
	}
}

func TestShape_SplitsUserContentAndBlocks(t *testing.T) {
	memory := block(memoryBlockName, LanguageZhHans)
	file := "# 工作\n\n手写的一段\n\n## Amai 整理的记忆\n\n" + memory.beginMarker() + "\n### A\n- 条目\n" + memory.endMarker() + "\n\n后面的话\n"
	shape := parseShape([]byte(file), categoryFile("work"))
	if shape.joinKinds() != "user,memory,user" || string(shape.users[0]) != "手写的一段\n" || string(shape.users[1]) != "后面的话\n" {
		t.Errorf("shape: %s %q", shape.joinKinds(), shape.users)
	}
	// 代码块里的标记不是区块；没有合上的代码块把后面的区块也吞掉。
	fenced := "```\n" + memory.beginMarker() + "\n" + memory.endMarker() + "\n```\n"
	if shape := parseShape([]byte(fenced), categoryFile("work")); shape.joinKinds() != "user" {
		t.Errorf("fenced markers: %s", shape.joinKinds())
	}
	open := "```\n没有合上\n\n" + memory.beginMarker() + "\n" + memory.endMarker() + "\n"
	if shape := parseShape([]byte(open), categoryFile("work")); shape.joinKinds() != "user" {
		t.Errorf("unterminated fence: %s", shape.joinKinds())
	}
	// 小节标题读不出来：整个区块不按区块处理。
	bad := memory.beginMarker() + "\n### A <!-- project:p-1 备注 -->\n- 条目\n" + memory.endMarker() + "\n"
	if shape := parseShape([]byte(bad), categoryFile("work")); shape.joinKinds() != "user" {
		t.Errorf("unreadable section header: %s", shape.joinKinds())
	}
	// daily：标题、区块小节标题与空行是骨架；CRLF 与没有结尾换行的内容原样保留。
	digest, timeline := block(digestBlockName, LanguageEn), block(timelineBlockName, LanguageJa)
	daily := "# 2026-10-20\r\n\r\n## Summary\n\n" + digest.beginMarker() + "\n正文\n" + digest.endMarker() + "\n\n## タイムライン\n\n" +
		timeline.beginMarker() + "\n" + timeline.endMarker() + "\n\n笔记\r\n第二行"
	shape = parseShape([]byte(daily), dailyFile("2026-10-20"))
	if shape.joinKinds() != "digest,timeline,user" || string(shape.users[0]) != "笔记\r\n第二行" {
		t.Errorf("daily shape: %s %q", shape.joinKinds(), shape.users)
	}
	// 同一种区块只认第一个。
	twice := memory.beginMarker() + "\n" + memory.endMarker() + "\n" + memory.beginMarker() + "\n" + memory.endMarker() + "\n"
	if shape := parseShape([]byte(twice), categoryFile("goals")); shape.joinKinds() != "memory,user" {
		t.Errorf("second block: %s", shape.joinKinds())
	}
}

func TestSchema_LanguagesAndSections(t *testing.T) {
	// Tests/AmaiMemoryTests/MemoryLanguageTests.swift：认不出来的取值按默认语言。
	if ParseLanguage("en") != LanguageEn || ParseLanguage("ja") != LanguageJa || ParseLanguage("zh-Hans") != LanguageZhHans || ParseLanguage("fr") != DefaultLanguage {
		t.Error("ParseLanguage")
	}
	for _, name := range []string{"变更记录", "Change history", "変更履歴"} {
		if !isHistory(&name) {
			t.Errorf("%s is the history section", name)
		}
	}
	plans := "Plans"
	key := newSectionKey(&plans, "goals")
	if key != (sectionKey{kind: sectionRecommended, value: "plans"}) || *key.title(&plans, "goals", LanguageJa) != "計画" {
		t.Errorf("recommended section: %+v", key)
	}
	// Work 没有推荐小节：项目名原样。
	if key := newSectionKey(&plans, "work"); key.kind != sectionNamed || *key.title(&plans, "work", LanguageJa) != "Plans" {
		t.Errorf("project section: %+v", key)
	}
	for _, title := range []string{"工作", "Work", "仕事"} {
		if !isGeneratedTitle(title, "work") {
			t.Errorf("%s is a generated title", title)
		}
	}
	if isGeneratedTitle("我的档案", "general") || !isGeneratedTitle("ソーシャル", "social") || isGeneratedTitle("Social ", "social") {
		t.Error("isGeneratedTitle")
	}
	if day, ok := dayOfDailyPath("daily/2026-10-19.md"); !ok || day != "2026-10-19" {
		t.Error("dayOfDailyPath")
	}
	for _, path := range []string{"daily/2026-1-9.md", "work.md", "daily/2026-10-19.txt", "other/2026-10-19.md"} {
		if _, ok := dayOfDailyPath(path); ok {
			t.Errorf("%s is not a daily file", path)
		}
	}
}
