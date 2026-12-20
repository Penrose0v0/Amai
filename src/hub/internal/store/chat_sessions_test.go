package store

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 助手的对话记录（chat_sessions.go）。对应 Tests/AmaiAssistantTests/AssistantTests.swift 的 ChatSessionStoreTests。
// 标题的截取（第一行、60 个字形簇）在 assistant 包里；这里只测存取。

func openChat(t testing.TB) (*ChatSessions, string) {
	t.Helper()
	path := filepath.Join(t.TempDir(), "index", "assistant.sqlite")
	chat, err := OpenChatSessions(ctxBg, path)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = chat.Close() })
	return chat, path
}

func chatIDs(messages []ChatMessage) string {
	var ids []string
	for _, m := range messages {
		ids = append(ids, m.ID)
	}
	return strings.Join(ids, ",")
}

// ChatSessionStoreTests.roundTrip
func TestChatSessionsRoundTrip(t *testing.T) {
	chat, _ := openChat(t)
	sources := `[{"category":"work","file":"work.md","section":"Amai","date":"2026-11-10"}]`
	if err := chat.Save(ctxBg, "A", ChatMessage{ID: "q1", Role: "user", Content: "论文投到哪了？\n第二行", CreatedAt: at(1)}, "论文投到哪了？", at(10)); err != nil {
		t.Fatal(err)
	}
	if err := chat.Save(ctxBg, "A", ChatMessage{ID: "a1", Role: "assistant", Content: "CHI 2027。", SourcesJSON: sources, CreatedAt: at(2)}, "忽略", at(11)); err != nil {
		t.Fatal(err)
	}
	long := strings.Repeat("长", 60) + "…"
	if err := chat.Save(ctxBg, "B", ChatMessage{ID: "q2", Role: "user", Content: strings.Repeat("长", 80), CreatedAt: at(3)}, long, at(12)); err != nil {
		t.Fatal(err)
	}

	messages, err := chat.Messages(ctxBg, owner, "A")
	if err != nil {
		t.Fatal(err)
	}
	if chatIDs(messages) != "q1,a1" || messages[0].Role != "user" || messages[1].Role != "assistant" {
		t.Fatalf("messages = %+v", messages)
	}
	if messages[0].SourcesJSON != "[]" || messages[1].SourcesJSON != sources || messages[0].Content != "论文投到哪了？\n第二行" {
		t.Fatalf("contents = %+v", messages)
	}
	if !messages[0].CreatedAt.Equal(at(1)) {
		t.Fatalf("createdAt = %v", messages[0].CreatedAt)
	}
	sessions, err := chat.RecentSessions(ctxBg, owner, 50)
	if err != nil {
		t.Fatal(err)
	}
	if len(sessions) != 2 || sessions[0].ID != "B" || sessions[1].ID != "A" {
		t.Fatalf("sessions = %+v", sessions)
	}
	// 标题取自第一条消息保存时给的那一个，之后的消息不改它，只更新时间。
	if sessions[1].Title != "论文投到哪了？" || sessions[0].Title != long || !sessions[1].UpdatedAt.Equal(at(11)) {
		t.Fatalf("titles = %+v", sessions)
	}

	if err := chat.Prune(ctxBg, 1); err != nil {
		t.Fatal(err)
	}
	if sessions, _ := chat.RecentSessions(ctxBg, owner, 50); len(sessions) != 1 || sessions[0].ID != "B" {
		t.Fatalf("after prune = %+v", sessions)
	}
	if messages, _ := chat.Messages(ctxBg, owner, "A"); len(messages) != 0 {
		t.Fatalf("messages of a pruned session = %+v", messages)
	}
	if err := chat.DeleteAll(ctxBg); err != nil {
		t.Fatal(err)
	}
	if sessions, _ := chat.RecentSessions(ctxBg, owner, 50); len(sessions) != 0 {
		t.Fatalf("after delete all = %+v", sessions)
	}
}

// ChatSessionStoreTests.deleteMessage：重新生成时只撤回旧的回答。
func TestChatSessionsDeleteMessage(t *testing.T) {
	chat, _ := openChat(t)
	_ = chat.Save(ctxBg, "S", ChatMessage{ID: "q", Role: "user", Content: "问题", CreatedAt: at(1)}, "问题", at(1))
	_ = chat.Save(ctxBg, "S", ChatMessage{ID: "a", Role: "assistant", Content: "旧回答", CreatedAt: at(2)}, "", at(2))
	if err := chat.DeleteMessage(ctxBg, "a"); err != nil {
		t.Fatal(err)
	}
	messages, _ := chat.Messages(ctxBg, owner, "S")
	if chatIDs(messages) != "q" {
		t.Fatalf("messages = %+v", messages)
	}
	if sessions, _ := chat.RecentSessions(ctxBg, owner, 50); len(sessions) != 1 || sessions[0].ID != "S" {
		t.Fatalf("sessions = %+v", sessions)
	}
	// 同一个标识再保存一次是覆盖。
	_ = chat.Save(ctxBg, "S", ChatMessage{ID: "q", Role: "user", Content: "改过的问题", CreatedAt: at(1)}, "", at(3))
	if messages, _ := chat.Messages(ctxBg, owner, "S"); len(messages) != 1 || messages[0].Content != "改过的问题" {
		t.Fatalf("overwrite = %+v", messages)
	}
	if err := chat.DeleteSession(ctxBg, "S"); err != nil {
		t.Fatal(err)
	}
	if sessions, _ := chat.RecentSessions(ctxBg, owner, 50); len(sessions) != 0 {
		t.Fatalf("after delete session = %+v", sessions)
	}
}

// 表结构与 Swift 的迁移 "v1" 相同：列名、类型、外键（ON DELETE CASCADE）与 sessionId 上的索引。
func TestChatSessionsSchemaMatchesSwift(t *testing.T) {
	chat, _ := openChat(t)
	columns := func(table string) string {
		rows, err := chat.db.QueryContext(ctxBg, "SELECT name, type, \"notnull\", dflt_value, pk FROM pragma_table_info(?) ORDER BY cid", table)
		if err != nil {
			t.Fatal(err)
		}
		defer rows.Close()
		var out []string
		for rows.Next() {
			var name, typ string
			var notNull, pk int
			var dflt *string
			if err := rows.Scan(&name, &typ, &notNull, &dflt, &pk); err != nil {
				t.Fatal(err)
			}
			d := ""
			if dflt != nil {
				d = "=" + *dflt
			}
			flags := ""
			if notNull == 1 {
				flags += " notnull"
			}
			if pk == 1 {
				flags += " pk"
			}
			out = append(out, name+" "+typ+d+flags)
		}
		return strings.Join(out, "; ")
	}
	if got := columns("sessions"); got != "id TEXT notnull pk; title TEXT notnull; createdAt DOUBLE notnull; updatedAt DOUBLE notnull" {
		t.Errorf("sessions = %s", got)
	}
	if got := columns("messages"); got != "id TEXT notnull pk; sessionId TEXT notnull; role TEXT notnull; content TEXT notnull; sources TEXT='[]' notnull; createdAt DOUBLE notnull" {
		t.Errorf("messages = %s", got)
	}
	var table, from, to, onDelete string
	if err := chat.db.QueryRowContext(ctxBg, `SELECT "table", "from", "to", on_delete FROM pragma_foreign_key_list('messages')`).Scan(&table, &from, &to, &onDelete); err != nil {
		t.Fatal(err)
	}
	if table != "sessions" || from != "sessionId" || to != "id" || onDelete != "CASCADE" {
		t.Errorf("foreign key = %s.%s→%s %s", table, from, to, onDelete)
	}
	var index string
	if err := chat.db.QueryRowContext(ctxBg, `SELECT name FROM pragma_index_list('messages') WHERE name = 'messages_on_sessionId'`).Scan(&index); err != nil {
		t.Errorf("index: %v", err)
	}
	// 外键是开着的：直接删对话，消息随之删除。
	_ = chat.Save(ctxBg, "S", ChatMessage{ID: "q", Role: "user", Content: "问题", CreatedAt: at(1)}, "问题", at(1))
	if _, err := chat.db.ExecContext(ctxBg, "DELETE FROM sessions WHERE id = 'S'"); err != nil {
		t.Fatal(err)
	}
	var n int
	_ = chat.db.QueryRowContext(ctxBg, "SELECT COUNT(*) FROM messages").Scan(&n)
	if n != 0 {
		t.Errorf("cascade left %d messages", n)
	}
}

// 对话记录只对用户本人开放。
func TestChatSessionsReadOnlyByTheOwner(t *testing.T) {
	chat, _ := openChat(t)
	_ = chat.Save(ctxBg, "S", ChatMessage{ID: "q", Role: "user", Content: "问题", CreatedAt: at(1)}, "问题", at(1))
	for _, principal := range []domain.Principal{domain.Assistant(), domain.External("claude"), domain.OnDevice("gemma")} {
		if _, err := chat.Messages(ctxBg, principal, "S"); !errors.Is(err, domain.ErrAccessDenied) {
			t.Errorf("%s messages: %v", principal.Identifier(), err)
		}
		if _, err := chat.RecentSessions(ctxBg, principal, 10); !errors.Is(err, domain.ErrAccessDenied) {
			t.Errorf("%s sessions: %v", principal.Identifier(), err)
		}
	}
	if err := chat.Save(ctxBg, "", ChatMessage{ID: "x"}, "", at(1)); err == nil {
		t.Error("a message without a session was saved")
	}
}

// 对话记录不可重建：打不开时返回错误，原文件原样保留。
func TestChatSessionsUnopenableFileIsKept(t *testing.T) {
	path := filepath.Join(t.TempDir(), "assistant.sqlite")
	garbage := []byte(strings.Repeat("not a database ", 600))
	if err := os.WriteFile(path, garbage, 0o600); err != nil {
		t.Fatal(err)
	}
	if chat, err := OpenChatSessions(ctxBg, path); err == nil {
		_ = chat.Close()
		t.Fatal("opened a file that is not a database")
	}
	data, err := os.ReadFile(path)
	if err != nil || string(data) != string(garbage) {
		t.Fatalf("the original file changed: %v", err)
	}
}
