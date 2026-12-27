//go:build amai_testcontrol

package assistant

import (
	"context"
	"crypto/rand"
	"encoding/json"
	"fmt"
	"strings"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/retrieval"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// 对话记录：只保存界面上看到的内容——用户的问题、助手的回答和回答引用的记忆来源。
// 存储在 store.ChatSessions（Swift 的 ChatSessionStore）；这里是它之上与界面无关的规则：
// 保存的时机、标题、重新生成时的撤回、超过上限的清理。对应 Sources/Amai/Assistant/ChatViewModel.swift 的相关部分。
//
// 它不是记忆的一部分，记忆生成不读取它。时间段删除不清理它（未决的产品判断，保持 Swift 的现有行为）。

// SessionSummary 是历史列表里的一行。
type SessionSummary struct {
	ID        string
	Title     string
	UpdatedAt time.Time
}

// DefaultRecentSessions 是历史列表默认取多少段对话（Swift 的 recentSessions(limit: 50)）。
const DefaultRecentSessions = 50

// chatTitle 取第一行、最多 60 个字符作为对话标题。对应 ChatSessionStore.title(from:)。
func chatTitle(text string) string {
	line := ""
	if lines := splitNewline(trimWhitespace(text)); len(lines) > 0 {
		line = lines[0]
	}
	if characterCount(line) > 60 {
		return characterPrefix(line, 60) + "…"
	}
	return line
}

// newMessageID 生成一个随机 UUID，写法与 Swift 的 UUID().uuidString 相同（大写）。
func newMessageID() string {
	var b [16]byte
	if _, err := rand.Read(b[:]); err != nil {
		panic("assistant: no randomness available: " + err.Error())
	}
	b[6] = b[6]&0x0f | 0x40
	b[8] = b[8]&0x3f | 0x80
	return strings.ToUpper(fmt.Sprintf("%x-%x-%x-%x-%x", b[0:4], b[4:6], b[6:8], b[8:10], b[10:16]))
}

// saveMessage 把一条消息写进对话记录，返回它的标识；没有配置对话记录或保存失败时返回空字符串
// （存储出问题时助手照常可用，只是不保存记录）。
func (s *Service) saveMessage(ctx context.Context, sessionID string, role MessageRole, text string, sources []MemorySource, titleFrom string) string {
	if s.chat == nil {
		return ""
	}
	encoded := encodeSources(sources)
	now := s.config.Now()
	message := store.ChatMessage{ID: newMessageID(), Role: string(role), Content: text, SourcesJSON: encoded, CreatedAt: now}
	// 记录要落盘：这一轮被取消也不影响已经完成的内容的保存。
	if err := s.chat.Save(context.WithoutCancel(ctx), sessionID, message, chatTitle(titleFrom), now); err != nil {
		s.log.Warn("chat message not saved", "error_type", fmt.Sprintf("%T", err))
		return ""
	}
	return message.ID
}

// encodeSources 把来源编码成 JSON，写法与 Swift 的 JSONEncoder 相同（ChatSessionStore.save）：
// 键按声明顺序（category、file、section、date），没有的可选字段省略，字符串里的 `/` 写成 `\/`，
// 不转义 HTML 字符与 U+2028 / U+2029。与已有的 Swift 记录逐字节一致，两边可以互相读写。
func encodeSources(sources []MemorySource) string {
	var b strings.Builder
	b.WriteByte('[')
	for i, source := range sources {
		if i > 0 {
			b.WriteByte(',')
		}
		b.WriteString(`{"category":`)
		writeSwiftJSONString(&b, string(source.Category))
		b.WriteString(`,"file":`)
		writeSwiftJSONString(&b, source.File)
		if source.Section != "" {
			b.WriteString(`,"section":`)
			writeSwiftJSONString(&b, source.Section)
		}
		if source.Date != "" {
			b.WriteString(`,"date":`)
			writeSwiftJSONString(&b, source.Date)
		}
		b.WriteByte('}')
	}
	b.WriteByte(']')
	return b.String()
}

// writeSwiftJSONString 按 Swift JSONEncoder 的规则写一个 JSON 字符串：`"`、`\`、`/` 加反斜杠，
// 控制字符用 \b \f \n \r \t 或 \u00XX（小写十六进制），其余原样。
func writeSwiftJSONString(b *strings.Builder, s string) {
	b.WriteByte('"')
	for _, r := range s {
		switch r {
		case '"':
			b.WriteString(`\"`)
		case '\\':
			b.WriteString(`\\`)
		case '/':
			b.WriteString(`\/`)
		case '\b':
			b.WriteString(`\b`)
		case '\f':
			b.WriteString(`\f`)
		case '\n':
			b.WriteString(`\n`)
		case '\r':
			b.WriteString(`\r`)
		case '\t':
			b.WriteString(`\t`)
		default:
			if r < 0x20 {
				fmt.Fprintf(b, `\u%04x`, r)
			} else {
				b.WriteRune(r)
			}
		}
	}
	b.WriteByte('"')
}

func (s *Service) pruneSessions(ctx context.Context) {
	if s.chat == nil {
		return
	}
	if err := s.chat.Prune(context.WithoutCancel(ctx), store.MaxChatSessions); err != nil {
		s.log.Warn("chat sessions not pruned", "error_type", fmt.Sprintf("%T", err))
	}
}

// rewind 撤回最后一条回答，把会话恢复到最后一个问题之前，返回那个问题。对应 ChatViewModel.regenerate。
func (s *Service) rewind(ctx context.Context, sessionID string, c *session) (string, error) {
	if s.chat == nil {
		return "", ErrNothingToRegenerate
	}
	history, err := s.History(ctx, sessionID)
	if err != nil {
		return "", err
	}
	if len(history) == 0 || history[len(history)-1].Role != RoleAssistant {
		return "", ErrNothingToRegenerate
	}
	userIndex := -1
	for index := len(history) - 2; index >= 0; index-- {
		if history[index].Role == RoleUser {
			userIndex = index
			break
		}
	}
	if userIndex < 0 {
		return "", ErrNothingToRegenerate
	}
	c.mu.Lock()
	busy := c.busy
	c.mu.Unlock()
	if busy {
		return "", ErrBusy
	}
	if err := s.chat.DeleteMessage(ctx, history[len(history)-1].ID); err != nil {
		return "", err
	}
	s.restore(ctx, c, history[:userIndex])
	return history[userIndex].Text, nil
}

// History 返回一段对话保存的消息，按时间从旧到新。没有配置对话记录时为空。
func (s *Service) History(ctx context.Context, sessionID string) ([]DisplayMessage, error) {
	if s.chat == nil {
		return nil, nil
	}
	saved, err := s.chat.Messages(ctx, domain.Owner(), sessionID)
	if err != nil {
		return nil, err
	}
	var out []DisplayMessage
	for _, message := range saved {
		role := MessageRole(message.Role)
		if role != RoleUser && role != RoleAssistant {
			continue
		}
		display := DisplayMessage{ID: message.ID, Role: role, Text: message.Content, CreatedAt: message.CreatedAt}
		// 解不出来的来源按没有来源处理（Swift 的 `try?`）。
		var sources []MemorySource
		if json.Unmarshal([]byte(message.SourcesJSON), &sources) == nil {
			for _, source := range sources {
				if _, ok := retrieval.ParseCategory(string(source.Category)); ok {
					display.Sources = append(display.Sources, source)
				}
			}
		}
		out = append(out, display)
	}
	return out, nil
}

// RecentSessions 返回最近更新的对话，新的在前。limit 不大于零时用 DefaultRecentSessions。
func (s *Service) RecentSessions(ctx context.Context, limit int) ([]SessionSummary, error) {
	if s.chat == nil {
		return nil, nil
	}
	if limit <= 0 {
		limit = DefaultRecentSessions
	}
	saved, err := s.chat.RecentSessions(ctx, domain.Owner(), limit)
	if err != nil {
		return nil, err
	}
	out := make([]SessionSummary, len(saved))
	for i, summary := range saved {
		out[i] = SessionSummary{ID: summary.ID, Title: summary.Title, UpdatedAt: summary.UpdatedAt}
	}
	return out, nil
}

// DeleteSession 删除一段对话的记录，并丢掉它在 Hub 上的状态。
func (s *Service) DeleteSession(ctx context.Context, sessionID string) error {
	s.EndSession(sessionID)
	if s.chat == nil {
		return nil
	}
	return s.chat.DeleteSession(ctx, sessionID)
}

// DeleteAllSessions 删除全部对话记录，并丢掉全部会话状态。
func (s *Service) DeleteAllSessions(ctx context.Context) error {
	s.mu.Lock()
	s.sessions = map[string]*session{}
	s.mu.Unlock()
	if s.chat == nil {
		return nil
	}
	return s.chat.DeleteAll(ctx)
}
