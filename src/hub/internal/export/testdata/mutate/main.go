// mutate 对一个由 Swift 导入得到的合成数据库（hard 库的副本；生成它的 regen.sh 已随 Swift 后端移除，见 testdata/README.md）做一组"导入之后"的改动，
// 让导出差分覆盖切换之后才会出现的情况：导入过的文件里新增 / 撤下 / 合并的记忆、没有区块的文件后来有了记忆、
// 新增与删除的笔记、新增与删除的活动、之后才有的日终摘要、没有导入过的分区与日期。
//
// 改动经 Host 的存储层写入（与正式运行相同的路径），时间全部固定，内容全部是虚构的。
//
//	go run ./internal/export/testdata/mutate <库所在目录>
package main

import (
	"context"
	"fmt"
	"math"
	"os"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

var (
	ctx   = context.Background()
	owner = domain.Owner()
	user  = domain.AuthorUser()
	agent = domain.AuthorAgent("run-synthetic")
	tokyo = time.FixedZone("JST", 9*3600)
	clock = time.Date(2026, 11, 1, 3, 0, 0, 0, time.UTC)
)

// tick 返回下一个写入时间：每次前进 1.007 秒，毫秒部分各不相同（JSON 导出的时间戳因此覆盖取整的边界）。
func tick() time.Time {
	clock = clock.Add(1007 * time.Millisecond)
	return clock
}

func check(err error) {
	if err != nil {
		fmt.Fprintln(os.Stderr, "mutate:", err)
		os.Exit(1)
	}
}

func personal() store.DerivedPrivacy {
	return store.FixedPrivacy(*domain.Verdict(domain.Personal, domain.BasisUser))
}

func memory(s *store.Store, category string, section *string, text string, attributes map[string]string, days []string, author domain.WriteAuthor) string {
	privacy := personal()
	if !author.IsUser() {
		privacy = store.InheritedPrivacy(store.Floor(domain.Personal))
	}
	created, err := s.CreateMemory(ctx, store.MemoryWrite{
		Category: category, Section: section, Text: text, Attributes: attributes, SourceDays: days, Privacy: privacy,
	}, nil, author, tick())
	check(err)
	return created.ID
}

func find(s *store.Store, category, text string) string {
	memories, err := s.SearchMemories(ctx, owner, store.MemoryQuery{
		Categories: []string{category}, Statuses: []store.MemoryStatus{store.MemoryActive}, Limit: math.MaxInt32,
	})
	check(err)
	for _, m := range memories {
		if m.Text == text {
			return m.ID
		}
	}
	check(fmt.Errorf("no memory %q in %s", text, category))
	return ""
}

func at(day string, hour, minute int) time.Time {
	parsed, err := time.ParseInLocation("2006-01-02", day, tokyo)
	check(err)
	return parsed.Add(time.Duration(hour)*time.Hour + time.Duration(minute)*time.Minute)
}

func activity(s *store.Store, id *string, day string, startHour, startMinute, minutes int, title, summary, category string,
	confidence *float64, author domain.WriteAuthor) {
	privacy := personal()
	if !author.IsUser() {
		privacy = store.InheritedPrivacy(store.Floor(domain.Personal))
	}
	start := at(day, startHour, startMinute)
	_, err := s.UpsertActivity(ctx, store.ActivityWrite{
		ID: id, Day: day, Start: start, End: start.Add(time.Duration(minutes) * time.Minute), Title: title, Summary: summary,
		Category: category, Apps: []string{"com.example.app"}, Confidence: confidence, Privacy: privacy,
	}, nil, author, tick())
	check(err)
}

func f(v float64) *float64 { return &v }

func main() {
	if len(os.Args) != 2 {
		check(fmt.Errorf("usage: mutate <store directory>"))
	}
	s, err := store.Open(ctx, os.Args[1], store.Options{})
	check(err)
	defer s.Close()

	// work.md（有区块，区块里有用户内容）：已有小节里新增、新的小节、不属于任何小节的条目；条目文字里有换行。
	memory(s, "work", store.Str("Lumen"), "同步队列支持断点续传", map[string]string{"note": "a b>c%\td"}, []string{"2026-10-26"}, agent)
	memory(s, "work", store.Str("Nova（新项目）"), "立项评审通过\n第二行会被并到同一行", nil, []string{"2026-10-26", "2026-10-27"}, user)
	memory(s, "work", nil, "没有小节的新条目", nil, nil, user)
	// 撤下一条导入的记忆：它后面跟着的用户内容没有了锚点，落到区块末尾。
	_, err = s.RetireMemory(ctx, find(s, "work", "完成同步协议草案"), user, tick())
	check(err)

	// general.md：只有手写内容，其中有没有合上的代码块——加不上区块。
	memory(s, "general", store.Str("基本信息"), "住在东京（虚构）", nil, []string{"2026-10-26"}, user)
	// health.md：只剩一条开始标记——加不上区块。
	memory(s, "health", store.Str("Health concerns"), "偶尔头痛（虚构）", nil, []string{"2026-10-26"}, agent)

	// goals.md：推荐小节用别的语言写、同一个推荐小节的两种写法、撤下与合并。
	memory(s, "goals", store.Str("Completed"), "提交了开题报告", nil, []string{"2026-10-25"}, user)
	memory(s, "goals", store.Str("計画"), "下个月参加学会", nil, []string{"2026-10-26"}, agent)
	_, err = s.RetireMemory(ctx, find(s, "goals", "明年投稿"), user, tick())
	check(err)
	kept := memory(s, "goals", store.Str("自定义小节"), "每两周复盘一次", nil, []string{"2026-10-27"}, user)
	check(s.MergeMemories(ctx, kept, []string{find(s, "goals", "每周复盘一次")}, user, tick()))

	// finance.md：改一条导入的记忆的结构化字段。
	_, err = s.UpdateMemory(ctx, find(s, "finance", "备注里有空格的条目"), store.MemoryChange{
		Attributes: map[string]string{"note": "改过 的备注", "cur": "JPY", "Bad-Key": "不会写出", "empty": ""},
	}, nil, user, tick())
	check(err)

	// 笔记：分区里新增一条（接在文末）；删掉时间线区块里的一段用户内容。
	_, err = s.CreateNote(ctx, store.CategoryNotes("work"), "切换之后在界面里写的笔记\n\n第二段，末尾没有换行", nil, store.NoteAuthorUser, tick())
	check(err)
	_, err = s.CreateNote(ctx, store.DayNotes("2026-10-20"), "当天之后补记的一句话。\n", nil, store.NoteAuthorUser, tick())
	check(err)
	notes, err := s.Notes(ctx, owner, store.DayNotes("2026-10-20"))
	check(err)
	for _, note := range notes {
		if note.Body == "这一行是我在区块里随手写的\n" || note.Body == "这一行是我在区块里随手写的" {
			_, err := s.DeleteNote(ctx, note.ID, store.NoteAuthorUser)
			check(err)
		}
	}

	// 活动：导入过的一天里新增（低置信、没有置信度、空闲）；删掉一条有用户内容跟着的活动。
	activity(s, nil, "2026-10-20", 10, 32, 8, "查资料", "在浏览器里查 CRDT 的资料（虚构）。", "research", f(0.42), agent)
	activity(s, store.Str("99999999-9999-4999-8999-999999999999"), "2026-10-20", 14, 0, 45, "组会", "", "communication", nil,
		domain.AuthorSystem("fallback:overview"))
	activity(s, nil, "2026-10-20", 15, 0, 30, "离开", "", "idle", nil, domain.AuthorSystem("rule:idle"))
	_, err = s.DeleteActivity(ctx, "33333333-3333-4333-8333-333333333333", user)
	check(err)

	// 只有手写内容的一天后来有了活动与日终摘要；只有摘要区块（结束标记后没有换行）的一天后来有了活动。
	activity(s, nil, "2026-10-22", 9, 15, 50, "写周报", "整理本周进展。", "work", f(0.9), user)
	_, err = s.CreateNote(ctx, store.DayNotes("2026-10-22"), "活跃 50 分（虚构的日终摘要）。\n", nil, store.NoteAuthorImportedDigest, tick())
	check(err)
	activity(s, nil, "2026-10-23", 20, 0, 25, "読書", "技術書を読む（架空）。", "reading", f(0.5), agent)

	// 没有导入过的一天：摘要、活动（跨午夜）、用户笔记。
	_, err = s.CreateNote(ctx, store.DayNotes("2026-10-26"), "\n新一天的摘要（虚构）。\n\n- 要点一\n", nil, store.NoteAuthorImportedDigest, tick())
	check(err)
	activity(s, nil, "2026-10-26", 23, 40, 50, "Late call", "Call with a collaborator (synthetic).", "communication", f(0.71), agent)
	activity(s, nil, "2026-10-26", 8, 0, 20, "  早餐  ", "", "other", f(0.999), user)
	_, err = s.CreateNote(ctx, store.DayNotes("2026-10-26"), "今天的随笔", nil, store.NoteAuthorUser, tick())
	check(err)
	// 只有用户笔记的一天。
	_, err = s.CreateNote(ctx, store.DayNotes("2026-10-27"), "只有一条笔记的一天\n", nil, store.NoteAuthorUser, tick())
	check(err)
}
