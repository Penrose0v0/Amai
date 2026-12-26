// Package assistantrpc 是 amai.v1.AssistantService 的 Connect 处理器。助手改由 Amai Agent 执行（ADR-0030）之后，
// 它只提供 0.5.0 及之前内置助手留下的对话记录：列出、读取与删除。提问的两个方法（PrepareTurn、Ask）返回 UNIMPLEMENTED。
//
//   - 只给 owner 角色的设备（PERMISSION_DENIED）。调用方由 transport 的认证放进 context，这里不读请求里的任何身份。
//   - 会话标识按设备隔离：Node 给的 session_id 在 Hub 里存成 "<设备标识>/<session_id>"，列表、对话记录与删除
//     只看得到这台设备自己的会话；一台设备不能读、删另一台设备的会话（猜中标识也不行）。
//
// 日志只有方法名与错误类别，不含问题、回答与标题。
package assistantrpc

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"strings"

	"connectrpc.com/connect"
	"google.golang.org/protobuf/types/known/timestamppb"

	amaiv1 "github.com/Penrose0v0/Amai/src/hub/gen/amai/v1"
	"github.com/Penrose0v0/Amai/src/hub/gen/amai/v1/amaiv1connect"
	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/retrieval"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// defaultSessions 是请求没有给出数量时列出多少段对话。
const defaultSessions = 50

// Caller 是一次请求的调用方。
type Caller struct {
	DeviceID string
	// Owner：设备有 owner 角色。
	Owner bool
}

// Options 配置处理器。
type Options struct {
	// Chat 是对话记录。为 nil 时会话列表与对话记录为空，删除什么都不做。
	Chat *store.ChatSessions
	// Caller 从 context 取出调用方；没有通过认证时 ok 为 false。必须给出。
	Caller func(ctx context.Context) (Caller, bool)
	// Logger 为 nil 时用 slog.Default()。
	Logger *slog.Logger
}

// Handler 实现 amaiv1connect.AssistantServiceHandler。
type Handler struct {
	// PrepareTurn 与 Ask：UNIMPLEMENTED。
	amaiv1connect.UnimplementedAssistantServiceHandler

	opts Options
	log  *slog.Logger
}

var _ amaiv1connect.AssistantServiceHandler = (*Handler)(nil)

// New 创建处理器。
func New(opts Options) (*Handler, error) {
	if opts.Caller == nil {
		return nil, errors.New("assistantrpc: Caller is required")
	}
	h := &Handler{opts: opts, log: opts.Logger}
	if h.log == nil {
		h.log = slog.Default()
	}
	return h, nil
}

// Register 把服务挂到 mux 上。options 由 transport 给出（拦截器、读写上限）。
func (h *Handler) Register(mux *http.ServeMux, options ...connect.HandlerOption) {
	mux.Handle(amaiv1connect.NewAssistantServiceHandler(h, options...))
}

// MARK: 调用方与会话标识

func (h *Handler) caller(ctx context.Context) (Caller, error) {
	c, ok := h.opts.Caller(ctx)
	if !ok || c.DeviceID == "" {
		return Caller{}, connect.NewError(connect.CodeUnauthenticated, errors.New("not authenticated"))
	}
	if !c.Owner {
		return Caller{}, connect.NewError(connect.CodePermissionDenied, errors.New("only owner devices can read conversations"))
	}
	return c, nil
}

// maxSessionIDLength 是 Node 给的会话标识的长度上限（UUID 是 36）。
const maxSessionIDLength = 128

// validSessionID：只允许字母、数字、`-`、`_`、`.`——标识要拼进 Hub 里的会话标识，不能含分隔符。
func validSessionID(id string) bool {
	if id == "" || len(id) > maxSessionIDLength {
		return false
	}
	for _, r := range id {
		if !(r >= 'a' && r <= 'z') && !(r >= 'A' && r <= 'Z') && !(r >= '0' && r <= '9') && r != '-' && r != '_' && r != '.' {
			return false
		}
	}
	return true
}

// internalID 是会话在 Hub 里的标识：设备标识 + "/" + Node 给的标识。设备标识不含 "/"（由认证层生成）。
func internalID(deviceID, sessionID string) string { return deviceID + "/" + sessionID }

// sessionOf 从 Hub 里的会话标识取出这台设备的那一段；不属于这台设备时 ok 为 false。
func sessionOf(deviceID, internal string) (string, bool) {
	return strings.CutPrefix(internal, deviceID+"/")
}

func (h *Handler) sessionID(c Caller, id string) (string, error) {
	if !validSessionID(id) {
		return "", connect.NewError(connect.CodeInvalidArgument, errors.New("session_id must be 1–128 letters, digits, '-', '_' or '.'"))
	}
	return internalID(c.DeviceID, id), nil
}

// MARK: 错误

func (h *Handler) fail(method string, err error) error {
	switch {
	case errors.Is(err, context.Canceled):
		return connect.NewError(connect.CodeCanceled, errors.New("canceled"))
	case errors.Is(err, context.DeadlineExceeded):
		return connect.NewError(connect.CodeDeadlineExceeded, errors.New("deadline exceeded"))
	}
	h.log.Error("assistant history: request failed", "method", method, "error_type", errorType(err))
	return connect.NewError(connect.CodeInternal, errors.New("internal error"))
}

func errorType(err error) string {
	for u := errors.Unwrap(err); u != nil; u = errors.Unwrap(err) {
		err = u
	}
	return fmt.Sprintf("%T", err)
}

// MARK: 对话记录

func (h *Handler) ownSessions(ctx context.Context, c Caller) ([]store.ChatSessionSummary, error) {
	if h.opts.Chat == nil {
		return nil, nil
	}
	all, err := h.opts.Chat.RecentSessions(ctx, domain.Owner(), store.MaxChatSessions)
	if err != nil {
		return nil, err
	}
	var out []store.ChatSessionSummary
	for _, s := range all {
		if _, ok := sessionOf(c.DeviceID, s.ID); ok {
			out = append(out, s)
		}
	}
	return out, nil
}

func (h *Handler) ListAssistantSessions(
	ctx context.Context, req *connect.Request[amaiv1.ListAssistantSessionsRequest],
) (*connect.Response[amaiv1.ListAssistantSessionsResponse], error) {
	c, err := h.caller(ctx)
	if err != nil {
		return nil, err
	}
	limit := int(req.Msg.GetLimit())
	if limit < 0 {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("limit must not be negative"))
	}
	if limit == 0 {
		limit = defaultSessions
	}
	sessions, err := h.ownSessions(ctx, c)
	if err != nil {
		return nil, h.fail("ListAssistantSessions", err)
	}
	out := &amaiv1.ListAssistantSessionsResponse{}
	for _, s := range sessions {
		if len(out.Sessions) >= limit {
			break
		}
		id, _ := sessionOf(c.DeviceID, s.ID)
		out.Sessions = append(out.Sessions, &amaiv1.AssistantSessionSummary{Id: id, Title: s.Title, UpdateTime: timestamppb.New(s.UpdatedAt)})
	}
	return connect.NewResponse(out), nil
}

func (h *Handler) GetAssistantTranscript(
	ctx context.Context, req *connect.Request[amaiv1.GetAssistantTranscriptRequest],
) (*connect.Response[amaiv1.GetAssistantTranscriptResponse], error) {
	c, err := h.caller(ctx)
	if err != nil {
		return nil, err
	}
	id, err := h.sessionID(c, req.Msg.GetSessionId())
	if err != nil {
		return nil, err
	}
	out := &amaiv1.GetAssistantTranscriptResponse{}
	if h.opts.Chat == nil {
		return connect.NewResponse(out), nil
	}
	messages, err := h.opts.Chat.Messages(ctx, domain.Owner(), id)
	if err != nil {
		return nil, h.fail("GetAssistantTranscript", err)
	}
	for _, m := range messages {
		if m.Role != "user" && m.Role != "assistant" {
			continue
		}
		out.Messages = append(out.Messages, &amaiv1.AssistantMessage{
			Id: m.ID, Role: m.Role, Text: m.Content, Sources: sourcesToProto(m.SourcesJSON), CreateTime: timestamppb.New(m.CreatedAt),
		})
	}
	return connect.NewResponse(out), nil
}

// sourcesToProto 是一条回答的来源。解不出来的按没有来源处理，认不出的分区丢掉。
func sourcesToProto(raw string) []*amaiv1.AssistantMemorySource {
	var sources []struct {
		Category string  `json:"category"`
		File     string  `json:"file"`
		Section  *string `json:"section"`
		Date     *string `json:"date"`
	}
	if json.Unmarshal([]byte(raw), &sources) != nil {
		return nil
	}
	var out []*amaiv1.AssistantMemorySource
	for _, s := range sources {
		if _, ok := retrieval.ParseCategory(s.Category); ok {
			out = append(out, &amaiv1.AssistantMemorySource{Category: s.Category, File: s.File, Section: s.Section, Date: s.Date})
		}
	}
	return out
}

func (h *Handler) DeleteAssistantSession(
	ctx context.Context, req *connect.Request[amaiv1.DeleteAssistantSessionRequest],
) (*connect.Response[amaiv1.DeleteAssistantSessionResponse], error) {
	c, err := h.caller(ctx)
	if err != nil {
		return nil, err
	}
	var targets []string
	if req.Msg.GetSessionId() == "" {
		// 删除全部：只是这台设备自己的会话。
		sessions, err := h.ownSessions(ctx, c)
		if err != nil {
			return nil, h.fail("DeleteAssistantSession", err)
		}
		for _, s := range sessions {
			targets = append(targets, s.ID)
		}
	} else {
		id, err := h.sessionID(c, req.Msg.GetSessionId())
		if err != nil {
			return nil, err
		}
		if h.opts.Chat != nil {
			targets = []string{id}
		}
	}
	for _, id := range targets {
		if err := h.opts.Chat.DeleteSession(ctx, id); err != nil {
			return nil, h.fail("DeleteAssistantSession", err)
		}
	}
	return connect.NewResponse(&amaiv1.DeleteAssistantSessionResponse{}), nil
}

func (h *Handler) DeleteAssistantMessage(
	ctx context.Context, req *connect.Request[amaiv1.DeleteAssistantMessageRequest],
) (*connect.Response[amaiv1.DeleteAssistantMessageResponse], error) {
	c, err := h.caller(ctx)
	if err != nil {
		return nil, err
	}
	messageID := req.Msg.GetMessageId()
	if messageID == "" {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("message_id is required"))
	}
	// 只在这台设备自己的会话里找：别的设备的消息与不存在一样是 NOT_FOUND。
	sessions, err := h.ownSessions(ctx, c)
	if err != nil {
		return nil, h.fail("DeleteAssistantMessage", err)
	}
	for _, s := range sessions {
		messages, err := h.opts.Chat.Messages(ctx, domain.Owner(), s.ID)
		if err != nil {
			return nil, h.fail("DeleteAssistantMessage", err)
		}
		for _, m := range messages {
			if m.ID != messageID {
				continue
			}
			if err := h.opts.Chat.DeleteMessage(ctx, messageID); err != nil {
				return nil, h.fail("DeleteAssistantMessage", err)
			}
			return connect.NewResponse(&amaiv1.DeleteAssistantMessageResponse{}), nil
		}
	}
	return nil, connect.NewError(connect.CodeNotFound, errors.New("message not found"))
}
