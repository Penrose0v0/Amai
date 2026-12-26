package store

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 内置助手的对话记录（来自 Swift 的 `index/assistant.sqlite`：Sources/AmaiAssistant/ChatSessionStore.swift）。
// 助手改由 Amai Agent 执行（ADR-0030）之后产品只读取与删除它；写入只剩测试构建里的旧助手。
//
// 只保存界面上看到的内容：用户的问题、助手的回答和回答引用的记忆来源（JSON）。当时附带的屏幕上下文、截图不保存。
// 它不是记忆的一部分，记忆生成不读取它；**它不可重建**，所以打不开时返回错误、原文件原样保留，不删除重建。
// 与 Swift 相同，它是主数据库之外的一个独立文件，时间段删除不清理它（是否清理是未决的产品判断，保持现有行为）。
//
// 读取内容的方法按本包的约定接收访问主体：对话记录只对用户本人开放。

// MaxChatSessions 是最多保留的对话数。对应 ChatSessionStore.maxSessions。
const MaxChatSessions = 200

// 表结构与 Swift 的迁移 "v1" 相同（列名、类型、外键）。
const chatSessionsSchema = `
CREATE TABLE IF NOT EXISTS sessions (
	id TEXT PRIMARY KEY NOT NULL,
	title TEXT NOT NULL,
	createdAt DOUBLE NOT NULL,
	updatedAt DOUBLE NOT NULL
);
CREATE TABLE IF NOT EXISTS messages (
	id TEXT PRIMARY KEY NOT NULL,
	sessionId TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
	role TEXT NOT NULL,
	content TEXT NOT NULL,
	sources TEXT NOT NULL DEFAULT '[]',
	createdAt DOUBLE NOT NULL
);
CREATE INDEX IF NOT EXISTS messages_on_sessionId ON messages(sessionId);
`

// ChatSessions 是打开的对话记录。并发安全（一个连接，操作串行）。
type ChatSessions struct {
	db *sql.DB
}

// ChatMessage 是保存的一条消息。SourcesJSON 是回答引用的记忆来源（JSON 数组），由调用方编码与解码。
type ChatMessage struct {
	ID          string
	Role        string
	Content     string
	SourcesJSON string
	CreatedAt   time.Time
}

// ChatSessionSummary 是历史列表里的一行。对应 SessionSummary。
type ChatSessionSummary struct {
	ID        string
	Title     string
	UpdatedAt time.Time
}

// OpenChatSessions 打开（必要时创建）path 处的对话记录。
func OpenChatSessions(ctx context.Context, path string) (*ChatSessions, error) {
	abs, err := filepath.Abs(path)
	if err != nil {
		return nil, domain.Unusable("path", err)
	}
	if err := os.MkdirAll(filepath.Dir(abs), 0o700); err != nil {
		return nil, domain.Unusable("directory", err)
	}
	db, err := sql.Open("sqlite", dataSourceName(abs, 5*time.Second, false))
	if err != nil {
		return nil, domain.Unusable("open", err)
	}
	db.SetMaxOpenConns(1)
	db.SetConnMaxLifetime(0)
	if _, err := db.ExecContext(ctx, chatSessionsSchema); err != nil {
		_ = db.Close()
		return nil, domain.Unusable("chat-sessions", err)
	}
	return &ChatSessions{db: db}, nil
}

// Close 关闭连接。
func (c *ChatSessions) Close() error { return c.db.Close() }

func (c *ChatSessions) write(ctx context.Context, fn func(tx *sql.Tx) error) error {
	tx, err := c.db.BeginTx(ctx, nil)
	if err != nil {
		return fmt.Errorf("store: chat sessions begin: %w", err)
	}
	if err := fn(tx); err != nil {
		_ = tx.Rollback()
		return err
	}
	return tx.Commit()
}

// Save 保存一条消息。对话的第一条消息会创建对话，标题是 title；之后的消息只更新对话的时间。
// 同一个标识的消息再次保存时覆盖。对应 ChatSessionStore.save。
func (c *ChatSessions) Save(ctx context.Context, sessionID string, message ChatMessage, title string, now time.Time) error {
	if sessionID == "" || message.ID == "" {
		return domain.InvalidWrite("chat message without session or id")
	}
	sources := message.SourcesJSON
	if sources == "" {
		sources = "[]"
	}
	return c.write(ctx, func(tx *sql.Tx) error {
		var exists bool
		if err := tx.QueryRow("SELECT EXISTS(SELECT 1 FROM sessions WHERE id = ?)", sessionID).Scan(&exists); err != nil {
			return err
		}
		if exists {
			if _, err := tx.Exec("UPDATE sessions SET updatedAt = ? WHERE id = ?", toUnix(now), sessionID); err != nil {
				return err
			}
		} else if _, err := tx.Exec(
			"INSERT INTO sessions (id, title, createdAt, updatedAt) VALUES (?, ?, ?, ?)", sessionID, title, toUnix(now), toUnix(now),
		); err != nil {
			return err
		}
		_, err := tx.Exec(
			"INSERT OR REPLACE INTO messages (id, sessionId, role, content, sources, createdAt) VALUES (?, ?, ?, ?, ?, ?)",
			message.ID, sessionID, message.Role, message.Content, sources, toUnix(message.CreatedAt),
		)
		return err
	})
}

// Messages 返回一段对话的全部消息，按时间从旧到新。
func (c *ChatSessions) Messages(ctx context.Context, principal domain.Principal, sessionID string) ([]ChatMessage, error) {
	if err := requireOwner(principal, "chat_sessions"); err != nil {
		return nil, err
	}
	rows, err := c.db.QueryContext(ctx,
		"SELECT id, role, content, sources, createdAt FROM messages WHERE sessionId = ? ORDER BY createdAt, rowid", sessionID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []ChatMessage
	for rows.Next() {
		var m ChatMessage
		var created float64
		if err := rows.Scan(&m.ID, &m.Role, &m.Content, &m.SourcesJSON, &created); err != nil {
			return nil, err
		}
		m.CreatedAt = fromUnix(created)
		out = append(out, m)
	}
	return out, rows.Err()
}

// RecentSessions 返回最近更新的对话，新的在前。Swift 的默认 limit 是 50。
func (c *ChatSessions) RecentSessions(ctx context.Context, principal domain.Principal, limit int) ([]ChatSessionSummary, error) {
	if err := requireOwner(principal, "chat_sessions"); err != nil {
		return nil, err
	}
	rows, err := c.db.QueryContext(ctx, "SELECT id, title, updatedAt FROM sessions ORDER BY updatedAt DESC LIMIT ?", limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []ChatSessionSummary
	for rows.Next() {
		var s ChatSessionSummary
		var updated float64
		if err := rows.Scan(&s.ID, &s.Title, &updated); err != nil {
			return nil, err
		}
		s.UpdatedAt = fromUnix(updated)
		out = append(out, s)
	}
	return out, rows.Err()
}

// DeleteMessage 删除一条消息（重新生成时撤回旧的回答）。
func (c *ChatSessions) DeleteMessage(ctx context.Context, id string) error {
	return c.write(ctx, func(tx *sql.Tx) error {
		_, err := tx.Exec("DELETE FROM messages WHERE id = ?", id)
		return err
	})
}

// DeleteSession 删除一段对话及其消息。
func (c *ChatSessions) DeleteSession(ctx context.Context, sessionID string) error {
	return c.write(ctx, func(tx *sql.Tx) error {
		_, err1 := tx.Exec("DELETE FROM messages WHERE sessionId = ?", sessionID)
		_, err2 := tx.Exec("DELETE FROM sessions WHERE id = ?", sessionID)
		return errors.Join(err1, err2)
	})
}

// DeleteAll 删除全部对话。
func (c *ChatSessions) DeleteAll(ctx context.Context) error {
	return c.write(ctx, func(tx *sql.Tx) error {
		_, err1 := tx.Exec("DELETE FROM messages")
		_, err2 := tx.Exec("DELETE FROM sessions")
		return errors.Join(err1, err2)
	})
}

// Prune 删除超出上限的最旧对话。keeping 通常是 MaxChatSessions。
func (c *ChatSessions) Prune(ctx context.Context, keeping int) error {
	return c.write(ctx, func(tx *sql.Tx) error {
		rows, err := tx.Query("SELECT id FROM sessions ORDER BY updatedAt DESC LIMIT -1 OFFSET ?", keeping)
		if err != nil {
			return err
		}
		var stale []string
		for rows.Next() {
			var id string
			if err := rows.Scan(&id); err != nil {
				_ = rows.Close()
				return err
			}
			stale = append(stale, id)
		}
		if err := errors.Join(rows.Err(), rows.Close()); err != nil {
			return err
		}
		for _, id := range stale {
			if _, err := tx.Exec("DELETE FROM messages WHERE sessionId = ?", id); err != nil {
				return err
			}
			if _, err := tx.Exec("DELETE FROM sessions WHERE id = ?", id); err != nil {
				return err
			}
		}
		return nil
	})
}
