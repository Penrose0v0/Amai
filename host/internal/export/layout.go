package export

import (
	"bytes"
	"encoding/json"
	"errors"
)

// 文件版式：一个导入过的文件由哪些段依次组成。导出按它逐段写出：骨架原样写回，笔记从数据库取正文，
// 系统区块按数据库的内容重新渲染。对应 AmaiMemoryMigration/MemoryMigrationLedger.swift 的 MigrationFileLayout。
//
// 版式由 Swift 时代的导入写进 import_file.layout（JSON），Host 只读。JSON 是 Swift 编译器为带关联值的枚举合成的写法：
//
//	{"scaffold":{"_0":"<base64>"}}            {"note":{"key":"…"}}            {"missing":{}}
//	{"memory":{"_0":{…}}}                     {"timeline":{"_0":{…}}}
//	{"digest":{"noteKey":"…","endsWithNewline":true}}        （noteKey 为空时没有这个键）
//
// 锚点：{"start":{}}、{"section":{"_0":"名字"}}、{"sectionEnd":{"_0":"名字"}}（不属于任何小节时没有 _0）、
// {"item":{"_0":"键"}}、{"activity":{"_0":"标识"}}。

type layoutPartKind int

const (
	partScaffold layoutPartKind = iota
	partNote
	partMissing
	partMemory
	partDigest
	partTimeline
)

type layoutPart struct {
	kind layoutPartKind
	// scaffold：系统骨架的字节。
	scaffold []byte
	// noteKey：note 与 digest 的笔记键（import_record.key）；digest 没有笔记时 hasNoteKey 为 false。
	noteKey    string
	hasNoteKey bool
	// endsWithNewline：digest 的结束标记后有没有换行。
	endsWithNewline bool
	memory          memoryBlockLayout
	timeline        timelineBlockLayout
}

type anchorKind int

const (
	anchorStart anchorKind = iota
	anchorSection
	anchorSectionEnd
	anchorItem
	anchorActivity
)

// layoutAnchor 对应 MigrationFileLayout.Anchor：系统区块里的用户内容放在哪一行之后。
type layoutAnchor struct {
	kind anchorKind
	// name：section / sectionEnd 的小节原名（sectionEnd 可以为 nil：不属于任何小节的那些条目）；
	// item 的记录键；activity 的活动标识。
	name *string
}

type layoutForeign struct {
	noteKey string
	anchor  layoutAnchor
}

type layoutSection struct {
	name string
	meta map[string]string
}

type memoryBlockLayout struct {
	sections        []layoutSection
	foreign         []layoutForeign
	endsWithNewline bool
}

type timelineBlockLayout struct {
	foreign         []layoutForeign
	endsWithNewline bool
}

// fileLayout 对应 MigrationFileLayout。
type fileLayout struct {
	parts []layoutPart
}

var errLayout = errors.New("export: unrecognized file layout")

// decodeLayout 解析 import_file.layout。读不懂时返回空的版式（与 Swift 相同：
// `(try? decoder.decode(MigrationFileLayout.self, …)) ?? MigrationFileLayout()`）。
func decodeLayout(data []byte) fileLayout {
	layout, err := parseLayout(data)
	if err != nil {
		return fileLayout{}
	}
	return layout
}

// single 取出只有一个键的 JSON 对象的键与值（Swift 合成的枚举写法）。
func single(raw json.RawMessage) (string, json.RawMessage, error) {
	var object map[string]json.RawMessage
	if err := json.Unmarshal(raw, &object); err != nil || len(object) != 1 {
		return "", nil, errLayout
	}
	for key, value := range object {
		return key, value, nil
	}
	return "", nil, errLayout
}

// strict 解码一个字段必须齐全的对象（Swift 的 decode 对缺失的非可选键报错）。
func strict(raw json.RawMessage, into any, required ...string) error {
	var object map[string]json.RawMessage
	if err := json.Unmarshal(raw, &object); err != nil {
		return errLayout
	}
	for _, key := range required {
		if value, ok := object[key]; !ok || bytes.Equal(bytes.TrimSpace(value), []byte("null")) {
			return errLayout
		}
	}
	if err := json.Unmarshal(raw, into); err != nil {
		return errLayout
	}
	return nil
}

func parseLayout(data []byte) (fileLayout, error) {
	var document struct {
		Parts []json.RawMessage `json:"parts"`
	}
	if err := strict(data, &document, "parts"); err != nil {
		return fileLayout{}, err
	}
	layout := fileLayout{}
	for _, raw := range document.Parts {
		part, err := parsePart(raw)
		if err != nil {
			return fileLayout{}, err
		}
		layout.parts = append(layout.parts, part)
	}
	return layout, nil
}

func parsePart(raw json.RawMessage) (layoutPart, error) {
	key, value, err := single(raw)
	if err != nil {
		return layoutPart{}, err
	}
	switch key {
	case "scaffold":
		var payload struct {
			Data []byte `json:"_0"`
		}
		if err := strict(value, &payload, "_0"); err != nil {
			return layoutPart{}, err
		}
		return layoutPart{kind: partScaffold, scaffold: payload.Data}, nil
	case "note":
		var payload struct {
			Key string `json:"key"`
		}
		if err := strict(value, &payload, "key"); err != nil {
			return layoutPart{}, err
		}
		return layoutPart{kind: partNote, noteKey: payload.Key, hasNoteKey: true}, nil
	case "missing":
		return layoutPart{kind: partMissing}, nil
	case "digest":
		var payload struct {
			NoteKey         *string `json:"noteKey"`
			EndsWithNewline bool    `json:"endsWithNewline"`
		}
		if err := strict(value, &payload, "endsWithNewline"); err != nil {
			return layoutPart{}, err
		}
		part := layoutPart{kind: partDigest, endsWithNewline: payload.EndsWithNewline}
		if payload.NoteKey != nil {
			part.noteKey, part.hasNoteKey = *payload.NoteKey, true
		}
		return part, nil
	case "memory":
		var payload struct {
			Block json.RawMessage `json:"_0"`
		}
		if err := strict(value, &payload, "_0"); err != nil {
			return layoutPart{}, err
		}
		var blockPayload struct {
			Sections []struct {
				Name string            `json:"name"`
				Meta map[string]string `json:"meta"`
			} `json:"sections"`
			Foreign         []json.RawMessage `json:"foreign"`
			EndsWithNewline bool              `json:"endsWithNewline"`
		}
		if err := strict(payload.Block, &blockPayload, "sections", "foreign", "endsWithNewline"); err != nil {
			return layoutPart{}, err
		}
		part := layoutPart{kind: partMemory, memory: memoryBlockLayout{endsWithNewline: blockPayload.EndsWithNewline}}
		for _, section := range blockPayload.Sections {
			part.memory.sections = append(part.memory.sections, layoutSection{name: section.Name, meta: section.Meta})
		}
		if part.memory.foreign, err = parseForeign(blockPayload.Foreign); err != nil {
			return layoutPart{}, err
		}
		return part, nil
	case "timeline":
		var payload struct {
			Block json.RawMessage `json:"_0"`
		}
		if err := strict(value, &payload, "_0"); err != nil {
			return layoutPart{}, err
		}
		var blockPayload struct {
			Foreign         []json.RawMessage `json:"foreign"`
			EndsWithNewline bool              `json:"endsWithNewline"`
		}
		if err := strict(payload.Block, &blockPayload, "foreign", "endsWithNewline"); err != nil {
			return layoutPart{}, err
		}
		part := layoutPart{kind: partTimeline, timeline: timelineBlockLayout{endsWithNewline: blockPayload.EndsWithNewline}}
		if part.timeline.foreign, err = parseForeign(blockPayload.Foreign); err != nil {
			return layoutPart{}, err
		}
		return part, nil
	default:
		return layoutPart{}, errLayout
	}
}

func parseForeign(items []json.RawMessage) ([]layoutForeign, error) {
	var out []layoutForeign
	for _, raw := range items {
		var payload struct {
			NoteKey string          `json:"noteKey"`
			Anchor  json.RawMessage `json:"anchor"`
		}
		if err := strict(raw, &payload, "noteKey", "anchor"); err != nil {
			return nil, err
		}
		anchor, err := parseAnchor(payload.Anchor)
		if err != nil {
			return nil, err
		}
		out = append(out, layoutForeign{noteKey: payload.NoteKey, anchor: anchor})
	}
	return out, nil
}

func parseAnchor(raw json.RawMessage) (layoutAnchor, error) {
	key, value, err := single(raw)
	if err != nil {
		return layoutAnchor{}, err
	}
	var payload struct {
		Value *string `json:"_0"`
	}
	if err := json.Unmarshal(value, &payload); err != nil {
		return layoutAnchor{}, errLayout
	}
	anchor := layoutAnchor{name: payload.Value}
	switch key {
	case "start":
		anchor.kind, anchor.name = anchorStart, nil
	case "section":
		anchor.kind = anchorSection
	case "sectionEnd":
		// 可选的关联值：nil 表示不属于任何小节的那些条目。
		anchor.kind = anchorSectionEnd
		return anchor, nil
	case "item":
		anchor.kind = anchorItem
	case "activity":
		anchor.kind = anchorActivity
	default:
		return layoutAnchor{}, errLayout
	}
	if anchor.kind != anchorStart && anchor.name == nil {
		return layoutAnchor{}, errLayout
	}
	return anchor, nil
}
