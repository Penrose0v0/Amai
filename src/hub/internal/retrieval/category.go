package retrieval

import "strings"

// Category 是记忆分区（Memory Schema v1）。对应 Sources/AmaiMemory/MemoryDirectory.swift 的 MemoryCategory。
// 检索索引按文件路径标分区：单文件分区是 `<名字>.md`，daily 是 `daily/<日期>.md`。
type Category string

const (
	General Category = "general"
	Work    Category = "work"
	Health  Category = "health"
	Finance Category = "finance"
	Goals   Category = "goals"
	Social  Category = "social"
	Daily   Category = "daily"
)

// DailyDirectory 对应 MemoryDirectory.dailyDirectory。
const DailyDirectory = "daily"

// AllCategories 的顺序与 MemoryCategory.allCases 相同。
var AllCategories = []Category{General, Work, Health, Finance, Goals, Social, Daily}

// ParseCategory 对应 MemoryCategory(rawValue:)。
func ParseCategory(name string) (Category, bool) {
	for _, c := range AllCategories {
		if string(c) == name {
			return c, true
		}
	}
	return "", false
}

// File 是单文件分区的相对路径；daily 没有（ok 为 false）。对应 MemoryCategory.file。
func (c Category) File() (file string, ok bool) {
	if c == Daily {
		return "", false
	}
	return string(c) + ".md", true
}

// DailyFile 是某一天的路径：`daily/YYYY-MM-DD.md`。
func DailyFile(day string) string { return DailyDirectory + "/" + day + ".md" }

// CategoryOfFile 是相对路径所属的分区；不属于任何分区时 ok 为 false。对应 MemoryCategory(file:)。
func CategoryOfFile(file string) (Category, bool) {
	if strings.HasPrefix(file, DailyDirectory+"/") {
		return Daily, true
	}
	for _, c := range AllCategories {
		if name, ok := c.File(); ok && name == file {
			return c, true
		}
	}
	return "", false
}

// CategorySet 是一组分区。
type CategorySet map[Category]bool

// NewCategorySet 由若干分区构造（一个都不给时得到非 nil 的空集）。
func NewCategorySet(categories ...Category) CategorySet {
	set := CategorySet{}
	for _, c := range categories {
		set[c] = true
	}
	return set
}

// 记录标识的写法：`m:<记忆>`、`a:<活动>`。同步（assistant.DatabaseSource）与删除后的清理（Cleaner）必须用同一种写法。

// MemoryRef 是一条长期记忆在索引里的标识。
func MemoryRef(id string) string { return "m:" + id }

// ActivityRef 是一条活动在索引里的标识。
func ActivityRef(id string) string { return "a:" + id }

// ParseRef 把标识拆成种类与主数据库里的标识。
func ParseRef(ref string) (id string, isMemory, isActivity bool) {
	switch {
	case strings.HasPrefix(ref, "m:"):
		return ref[2:], true, false
	case strings.HasPrefix(ref, "a:"):
		return ref[2:], false, true
	}
	return "", false, false
}
