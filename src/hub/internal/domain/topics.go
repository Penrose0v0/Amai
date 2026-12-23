package domain

import "strings"

// Topics 是一条内容涉及的类别的集合（ADR-0024 决定一）：第 i 位是 MemoryCategories[i]。空集合表示不涉及任何个人内容。
// "还没有判定"不是一个 Topics 的值，由使用方另外表示（数据库里是 NULL），并且按涉及全部类别处理。
type Topics uint8

const (
	// TopicGeneral 是"综合"。涉及个人、又不属于其他五类的内容算它。
	TopicGeneral Topics = 1 << 0
	// AllTopics 是全部六个类别。
	AllTopics Topics = 1<<6 - 1
)

// TopicOf 返回一个类别名对应的集合；不认识的名字返回 false。
func TopicOf(name string) (Topics, bool) {
	for i, category := range MemoryCategories {
		if category == name {
			return 1 << i, true
		}
	}
	return 0, false
}

// TopicsOf 返回这些类别名的集合，不认识的忽略。
func TopicsOf(names ...string) Topics {
	var out Topics
	for _, name := range names {
		topic, _ := TopicOf(name)
		out |= topic
	}
	return out
}

// Names 按 MemoryCategories 的顺序列出类别名。
func (t Topics) Names() []string {
	var out []string
	for i, category := range MemoryCategories {
		if t&(1<<i) != 0 {
			out = append(out, category)
		}
	}
	return out
}

func (t Topics) String() string {
	if t == 0 {
		return "none"
	}
	return strings.Join(t.Names(), ",")
}
