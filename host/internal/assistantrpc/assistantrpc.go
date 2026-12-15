// Package assistantrpc 是 amai.v1.AssistantService 的 Connect 处理器：把契约里的消息换成 assistant.Service 的调用。
// 薄层，不含助手的逻辑（检索、提示词、模型调用都在 host/internal/assistant）。
//
//   - 只给 owner 角色的设备（PERMISSION_DENIED）。调用方由 transport 的认证放进 context，这里不读请求里的任何身份。
//   - 会话标识按设备隔离：Client 给的 session_id 在 Host 里存成 "<设备标识>/<session_id>"，列表、对话记录与删除
//     只看得到这台设备自己的会话；一台设备不能读、删另一台设备的会话（猜中标识也不行）。
//   - Ask 是服务端流：客户端断开（请求的 context 结束）即取消这一轮，模型调用随之中止，这一轮从历史中撤回。
//   - 对话记录的读取与删除不需要模型：模型不可用时照常工作（直接读写 store.ChatSessions）。
//
// 日志只有方法名、错误类别与数量，不含问题、回答、屏幕上下文与标题。
package assistantrpc

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"strings"
	"time"

	"connectrpc.com/connect"
	"google.golang.org/protobuf/types/known/timestamppb"

	amaiv1 "github.com/Penrose0v0/Amai/host/gen/amai/v1"
	"github.com/Penrose0v0/Amai/host/gen/amai/v1/amaiv1connect"
	"github.com/Penrose0v0/Amai/host/internal/assistant"
	"github.com/Penrose0v0/Amai/host/internal/domain"
	"github.com/Penrose0v0/Amai/host/internal/llm"
	"github.com/Penrose0v0/Amai/host/internal/llm/inference"
	"github.com/Penrose0v0/Amai/host/internal/retrieval"
	"github.com/Penrose0v0/Amai/host/internal/store"
)

// ErrUnavailable：现在没有可用的助手（没有配置模型、模型构造不出来、云端引擎没有确认）。Ask 与 PrepareTurn 返回 UNAVAILABLE。
var ErrUnavailable = errors.New("assistantrpc: the assistant is not available")

// Caller 是一次请求的调用方。
type Caller struct {
	DeviceID string
	// Owner：设备有 owner 角色。
	Owner bool
}

// Options 配置处理器。
type Options struct {
	// Assistant 返回当前的助手。模型或授权变化后由装配方重建，所以每个请求都重新取。
	// 没有可用的助手时返回包着 ErrUnavailable 的错误。必须给出。
	Assistant func(ctx context.Context) (*assistant.Service, error)
	// Chat 是对话记录。为 nil 时会话列表与对话记录为空，删除什么都不做。
	Chat *store.ChatSessions
	// Caller 从 context 取出调用方；没有通过认证时 ok 为 false。必须给出。
	Caller func(ctx context.Context) (Caller, bool)
	// OnTurn 在一轮开始（true）与结束（false）时调用：记忆生成据此在用户与助手交互时让路。可以为 nil。
	OnTurn func(active bool)
	// Logger 为 nil 时用 slog.Default()。
	Logger *slog.Logger
}

// Handler 实现 amaiv1connect.AssistantServiceHandler。
type Handler struct {
	opts Options
	log  *slog.Logger
}

var _ amaiv1connect.AssistantServiceHandler = (*Handler)(nil)

// New 创建处理器。
func New(opts Options) (*Handler, error) {
	if opts.Assistant == nil || opts.Caller == nil {
		return nil, errors.New("assistantrpc: Assistant and Caller are required")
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
		return Caller{}, connect.NewError(connect.CodePermissionDenied, errors.New("only owner devices can use the assistant"))
	}
	return c, nil
}

// maxSessionIDLength 是 Client 给的会话标识的长度上限（UUID 是 36）。
const maxSessionIDLength = 128

// validSessionID：只允许字母、数字、`-`、`_`、`.`——标识要拼进 Host 里的会话标识，不能含分隔符。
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

// internalID 是会话在 Host 里的标识：设备标识 + "/" + Client 给的标识。设备标识不含 "/"（由认证层生成）。
func internalID(deviceID, sessionID string) string { return deviceID + "/" + sessionID }

// sessionOf 从 Host 里的会话标识取出这台设备的那一段；不属于这台设备时 ok 为 false。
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
	var ce *connect.Error
	switch {
	case err == nil:
		return nil
	case errors.As(err, &ce):
		return err
	case errors.Is(err, context.Canceled):
		return connect.NewError(connect.CodeCanceled, errors.New("canceled"))
	case errors.Is(err, context.DeadlineExceeded):
		return connect.NewError(connect.CodeDeadlineExceeded, errors.New("deadline exceeded"))
	case errors.Is(err, ErrUnavailable):
		return connect.NewError(connect.CodeUnavailable, errors.New("the assistant is not available"))
	case errors.Is(err, assistant.ErrBusy):
		return connect.NewError(connect.CodeFailedPrecondition, errors.New("the previous turn has not finished"))
	case errors.Is(err, assistant.ErrNoPreparedScreen):
		return connect.NewError(connect.CodeFailedPrecondition, errors.New("no prepared screen context; send the context"))
	case errors.Is(err, assistant.ErrNothingToRegenerate):
		return connect.NewError(connect.CodeFailedPrecondition, errors.New("nothing to regenerate"))
	case errors.Is(err, assistant.ErrEmptyMessage):
		return connect.NewError(connect.CodeInvalidArgument, errors.New("the question is empty"))
	case errors.Is(err, assistant.ErrTooManySessions):
		return connect.NewError(connect.CodeResourceExhausted, errors.New("too many conversations in progress"))
	case errors.Is(err, domain.ErrNotFound):
		return connect.NewError(connect.CodeNotFound, errors.New("not found"))
	}
	if isModelError(err) {
		h.log.Warn("assistant: model call failed", "method", method, "error_type", errorType(err))
		return connect.NewError(connect.CodeUnavailable, errors.New("the model is not available"))
	}
	h.log.Error("assistant: request failed", "method", method, "error_type", errorType(err))
	return connect.NewError(connect.CodeInternal, errors.New("internal error"))
}

// isModelError：模型一侧的失败（网络、限流、服务端、推理服务的错误）对 Client 来说都是"模型不可用"。
func isModelError(err error) bool {
	var call *llm.CallError
	var transient llm.Transient
	var service *inference.ServiceError
	return errors.As(err, &call) || errors.As(err, &transient) || errors.As(err, &service) ||
		errors.Is(err, llm.ErrRedactionFailed)
}

func errorType(err error) string {
	for u := errors.Unwrap(err); u != nil; u = errors.Unwrap(err) {
		err = u
	}
	return fmt.Sprintf("%T", err)
}

// MARK: PrepareTurn

func (h *Handler) PrepareTurn(
	ctx context.Context, req *connect.Request[amaiv1.PrepareTurnRequest],
) (*connect.Response[amaiv1.PrepareTurnResponse], error) {
	c, err := h.caller(ctx)
	if err != nil {
		return nil, err
	}
	id, err := h.sessionID(c, req.Msg.GetSessionId())
	if err != nil {
		return nil, err
	}
	svc, err := h.opts.Assistant(ctx)
	if err != nil {
		return nil, h.fail("PrepareTurn", err)
	}
	summary, err := svc.Prepare(ctx, id, screenFromProto(req.Msg.GetContext()))
	if err != nil {
		return nil, h.fail("PrepareTurn", err)
	}
	out := &amaiv1.PrepareTurnResponse{Summary: &amaiv1.TurnContextSummary{}}
	if summary != nil {
		out.Summary = summaryToProto(*summary)
	}
	return connect.NewResponse(out), nil
}

// MARK: Ask

func (h *Handler) Ask(ctx context.Context, req *connect.Request[amaiv1.AskRequest], stream *connect.ServerStream[amaiv1.AskResponse]) error {
	c, err := h.caller(ctx)
	if err != nil {
		return err
	}
	id, err := h.sessionID(c, req.Msg.GetSessionId())
	if err != nil {
		return err
	}
	// 重新生成时问题取自对话记录（请求里的 question 被忽略）。
	if !req.Msg.GetRegenerate() && strings.TrimSpace(req.Msg.GetQuestion()) == "" {
		return connect.NewError(connect.CodeInvalidArgument, errors.New("the question is empty"))
	}
	svc, err := h.opts.Assistant(ctx)
	if err != nil {
		return h.fail("Ask", err)
	}
	request := askFromProto(id, req.Msg)
	if h.opts.OnTurn != nil {
		h.opts.OnTurn(true)
		defer h.opts.OnTurn(false)
	}
	started := time.Now()
	deltas := 0
	// 请求的 context 在客户端断开时结束：Ask 的迭代随之取消模型调用，这一轮撤回。发送失败（连接已断）时停止迭代，效果相同。
	for event, err := range svc.Ask(ctx, request) {
		if err != nil {
			return h.fail("Ask", err)
		}
		var message *amaiv1.AskResponse
		switch e := event.(type) {
		case assistant.ContextEvent:
			message = &amaiv1.AskResponse{Event: &amaiv1.AskResponse_Context{Context: summaryToProto(e.Summary)}}
		case assistant.TextEvent:
			deltas++
			message = &amaiv1.AskResponse{Event: &amaiv1.AskResponse_TextDelta{TextDelta: e.Text}}
		case assistant.FinishedEvent:
			message = &amaiv1.AskResponse{Event: &amaiv1.AskResponse_Finished{Finished: &amaiv1.AskFinished{
				Text: e.Text, Sources: sourcesToProto(e.Sources), MessageId: e.MessageID,
			}}}
		default:
			continue
		}
		if err := stream.Send(message); err != nil {
			// 跳出循环即停止迭代：Ask 取消这一轮。
			if ctx.Err() != nil {
				return h.fail("Ask", ctx.Err())
			}
			return connect.NewError(connect.CodeCanceled, errors.New("the client went away"))
		}
	}
	h.log.Debug("assistant: turn finished", "deltas", deltas, "duration_ms", time.Since(started).Milliseconds())
	return nil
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
		limit = assistant.DefaultRecentSessions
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
		if m.Role != string(assistant.RoleUser) && m.Role != string(assistant.RoleAssistant) {
			continue
		}
		out.Messages = append(out.Messages, &amaiv1.AssistantMessage{
			Id: m.ID, Role: m.Role, Text: m.Content, Sources: sourcesToProto(decodeSources(m.SourcesJSON)),
			CreateTime: timestamppb.New(m.CreatedAt),
		})
	}
	return connect.NewResponse(out), nil
}

// decodeSources 与 assistant.Service.History 相同：解不出来的按没有来源处理，认不出的分区丢掉。
func decodeSources(raw string) []assistant.MemorySource {
	var sources []assistant.MemorySource
	if json.Unmarshal([]byte(raw), &sources) != nil {
		return nil
	}
	out := sources[:0]
	for _, s := range sources {
		if _, ok := retrieval.ParseCategory(string(s.Category)); ok {
			out = append(out, s)
		}
	}
	return out
}

// endSession 丢掉一段对话在 Host 上的状态（有可用的助手时）。之后再用这段对话时从记录恢复。
func (h *Handler) endSession(ctx context.Context, internal string) {
	if svc, err := h.opts.Assistant(ctx); err == nil && svc != nil {
		svc.EndSession(internal)
	}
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
		targets = []string{id}
	}
	for _, id := range targets {
		h.endSession(ctx, id)
		if h.opts.Chat != nil {
			if err := h.opts.Chat.DeleteSession(ctx, id); err != nil {
				return nil, h.fail("DeleteAssistantSession", err)
			}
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
	if h.opts.Chat == nil {
		return nil, connect.NewError(connect.CodeNotFound, errors.New("message not found"))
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
			h.endSession(ctx, s.ID)
			if err := h.opts.Chat.DeleteMessage(ctx, messageID); err != nil {
				return nil, h.fail("DeleteAssistantMessage", err)
			}
			return connect.NewResponse(&amaiv1.DeleteAssistantMessageResponse{}), nil
		}
	}
	return nil, connect.NewError(connect.CodeNotFound, errors.New("message not found"))
}

// MARK: 转换

func screenFromProto(in *amaiv1.ScreenContext) *assistant.ScreenContext {
	if in == nil {
		return nil
	}
	out := &assistant.ScreenContext{BlockedReason: in.GetBlockedReason()}
	if f := in.GetFocus(); f != nil {
		out.Focus = assistant.Focus{AppName: f.GetAppName(), BundleID: f.GetBundleId(), WindowTitle: f.GetWindowTitle(), SelectedText: f.GetSelectedText()}
	}
	if in.ScreenText != nil {
		text := in.GetScreenText()
		out.ScreenText = &text
	}
	for _, r := range in.GetRecentStates() {
		out.Recent = append(out.Recent, assistant.RecentState{
			FirstSeen: r.GetFirstSeen().AsTime(), LastSeen: r.GetLastSeen().AsTime(),
			AppName: r.GetAppName(), WindowTitle: r.GetWindowTitle(), Text: r.GetText(),
		})
	}
	return out
}

func askFromProto(internal string, in *amaiv1.AskRequest) assistant.AskRequest {
	out := assistant.AskRequest{
		SessionID: internal, Question: in.GetQuestion(),
		SkipScreenContext: !in.GetIncludeLiveContext(), SkipMemory: !in.GetIncludeMemory(),
		Regenerate: in.GetRegenerate(),
	}
	if in.GetContext() != nil {
		out.Screen = screenFromProto(in.GetContext())
	} else if in.GetIncludeLiveContext() {
		// 契约：不设置屏幕上下文表示沿用准备时的那一份。
		out.ReusePreparedScreen = true
	}
	if a := in.GetAttachment(); a != nil {
		if len(a.GetJpeg()) > 0 {
			out.Attachment = &assistant.ScreenAttachment{Image: &llm.Image{JPEG: a.GetJpeg()}}
		} else {
			// 截图没有取到（设备上被拦下、没有权限等）：说明由 Host 按固定的文字给模型，Client 给的说明不直接进提示词。
			out.Attachment = &assistant.ScreenAttachment{Failure: assistant.ScreenshotUnavailable}
		}
	}
	return out
}

func summaryToProto(s assistant.TurnContextSummary) *amaiv1.TurnContextSummary {
	out := &amaiv1.TurnContextSummary{
		HasSelection: s.HasSelection, IncludesScreenText: s.IncludesScreenText, IncludesScreenshot: s.IncludesScreenshot,
		RecentStateCount: int32(s.RecentStateCount), MemorySourceCount: int32(s.MemorySourceCount),
		UsedPreparedContext: s.UsedPreparedContext,
	}
	if s.AppName != "" {
		out.AppName = &s.AppName
	}
	if s.WindowTitle != "" {
		out.WindowTitle = &s.WindowTitle
	}
	if s.BlockedReason != "" {
		out.BlockedReason = &s.BlockedReason
	}
	return out
}

func sourcesToProto(sources []assistant.MemorySource) []*amaiv1.AssistantMemorySource {
	out := make([]*amaiv1.AssistantMemorySource, 0, len(sources))
	for _, s := range sources {
		source := &amaiv1.AssistantMemorySource{Category: string(s.Category), File: s.File}
		if s.Section != "" {
			section := s.Section
			source.Section = &section
		}
		if s.Date != "" {
			date := s.Date
			source.Date = &date
		}
		out = append(out, source)
	}
	return out
}
