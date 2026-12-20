// Package assistant 是内置助手的后端：记忆检索的编排、提示词组装、模型调用、会话状态与对话记录。
//
// 对应 Swift 的 Sources/AmaiAssistant（AssistantSession、ContextBuilder、MemoryRecall、DateMentions、
// DatabaseMemorySource、ChatSessionStore、ScreenLook）与 Sources/Amai/Assistant/AssistantController.swift 的装配。
//
// 每一轮是一条固定的流水线，全部由后端完成，模型只负责最后一步：
//
//	Client 交来的屏幕上下文 ─┐
//	                         ├→ 组装提示词 → 外发闸门 → 模型流式生成
//	检索记忆 ────────────────┘
//
// 与 Swift 相比架构上只有一处变化（docs/host-client-architecture.md §4.7、§5.8）：助手拆成两半。
// Client 负责热键、面板、读焦点 / 选区 / 屏幕文字 / 截图，并在设备上完成凭据脱敏与外发截图的涂黑；
// 这个包（在 Host 上）负责其余全部。所以这里没有 LiveContextReading 的实现，屏幕上下文是请求的一部分（ScreenContext）。
// 检索机制、参数与进入模型上下文的每一个字符串都与 Swift 相同（testdata/spec/assistant 的参照向量逐字节核对）。
//
// 日志（log/slog）只有数量、耗时与错误的类型名，不含问题、回答、屏幕文字与记忆。
package assistant

import (
	"errors"
	"log/slog"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
	"github.com/Penrose0v0/Amai/src/hub/internal/retrieval"
)

// 内容类型在日志里的固定占位：误把它们传给 slog 也不会泄漏内容。
const redactedLogValue = "[content]"

// MemorySource 是回答所依据的一处记忆。由后端检索的实际结果记录，而不是靠模型自己在回答里引用，
// 所以界面上列出的来源一定是这一轮真正放进提示词的内容。对应 AssistantTypes.swift 的 MemorySource
// （JSON 的键与 Swift 的 Codable 相同；空字符串表示没有）。
type MemorySource struct {
	Category retrieval.Category `json:"category"`
	// File 是记忆目录布局下的相对路径，例如 `work.md`、`daily/2026-11-10.md`。
	File    string `json:"file"`
	Section string `json:"section,omitempty"`
	// Date 是内容对应的日期（YYYY-MM-DD）。
	Date string `json:"date,omitempty"`
}

// ID 对应 MemorySource.id。
func (s MemorySource) ID() string { return s.File + "#" + s.Section + "#" + s.Date }

// MessageRole 是界面上一条消息的角色。
type MessageRole string

const (
	RoleUser      MessageRole = "user"
	RoleAssistant MessageRole = "assistant"
)

// DisplayMessage 是界面上显示、并持久化到对话记录里的一条消息。对应 DisplayMessage。
type DisplayMessage struct {
	// ID 是 UUID（大写，与 Swift 的 uuidString 相同）。
	ID        string
	Role      MessageRole
	Text      string
	Sources   []MemorySource
	CreatedAt time.Time
}

// LogValue 不输出消息内容。
func (DisplayMessage) LogValue() slog.Value { return slog.StringValue(redactedLogValue) }

// TurnContextSummary 是这一轮实际带给模型的实时上下文的摘要（供界面显示"正在看什么"）。对应 TurnContextSummary。
type TurnContextSummary struct {
	AppName            string
	WindowTitle        string
	HasSelection       bool
	IncludesScreenText bool
	IncludesScreenshot bool
	RecentStateCount   int
	// MemorySourceCount 是这一轮放进提示词的记忆来源数。
	MemorySourceCount int
	// UsedPreparedContext：是否直接用了面板唤出时准备好的上下文。
	UsedPreparedContext bool
	// BlockedReason 是屏幕读取被隐私策略拦下时的原因代码。
	BlockedReason string
}

// LogValue 不输出应用名与窗口标题。
func (TurnContextSummary) LogValue() slog.Value { return slog.StringValue(redactedLogValue) }

// Event 是一轮对话的流里的一个事件。对应 AssistantEvent。
type Event interface{ isEvent() }

// ContextEvent：上下文与记忆已经准备好，接下来开始生成。
type ContextEvent struct {
	Summary TurnContextSummary
	// UserMessageID 是这一轮的问题在对话记录里的标识（没有配置对话记录时为空）。
	UserMessageID string
}

// TextEvent 是一段文字增量。
type TextEvent struct{ Text string }

// FinishedEvent：一轮结束——完整回答与这一轮用到的记忆来源。
type FinishedEvent struct {
	Text    string
	Sources []MemorySource
	// MessageID 是回答在对话记录里的标识（没有保存时为空：没有配置对话记录，或回答为空）。
	MessageID string
}

func (ContextEvent) isEvent()  {}
func (TextEvent) isEvent()     {}
func (FinishedEvent) isEvent() {}

// LogValue 不输出内容。
func (ContextEvent) LogValue() slog.Value  { return slog.StringValue(redactedLogValue) }
func (TextEvent) LogValue() slog.Value     { return slog.StringValue(redactedLogValue) }
func (FinishedEvent) LogValue() slog.Value { return slog.StringValue(redactedLogValue) }

var (
	// ErrBusy：这段对话的上一轮还没结束。对应 AssistantError.busy。
	ErrBusy = errors.New("assistant: the previous turn has not finished")
	// ErrEmptyMessage 对应 AssistantError.emptyMessage。
	ErrEmptyMessage = errors.New("assistant: empty message")
	// ErrNoPreparedScreen：请求说"屏幕与准备时相同"，但这段对话没有准备好的屏幕上下文（没有准备过，或会话已被回收）。
	// Client 应当带上屏幕上下文重发。
	ErrNoPreparedScreen = errors.New("assistant: no prepared screen context to reuse")
	// ErrNothingToRegenerate：这段对话的最后一条不是已完成的回答。
	ErrNothingToRegenerate = errors.New("assistant: nothing to regenerate")
	// ErrCategoryNotAllowed：助手没有读这个分区的授权。对应 MemoryAPIError.notAllowed。
	ErrCategoryNotAllowed = errors.New("assistant: category not allowed")
)

// MARK: Client 交来的屏幕上下文

// Focus 是用户当前的焦点：前台应用、窗口标题与选中的文字。对应 Sources/AmaiCore/LiveContext.swift 的 FocusSnapshot
// 里 ContextBuilder 用到的字段。空字符串表示没有（没有权限、读不到，或被隐私策略拦下）。
type Focus struct {
	AppName string
	// BundleID 只用于本地的 L4 检测（前台是密码管理器时，来自屏幕的文字整段不给模型）。
	BundleID     string
	WindowTitle  string
	SelectedText string
}

// LogValue 不输出内容。
func (Focus) LogValue() slog.Value { return slog.StringValue(redactedLogValue) }

// RecentState 是最近一段时间里屏幕上出现过的一个"文本状态"：某个应用某一屏的文字。对应 RecentTextState。
type RecentState struct {
	FirstSeen   time.Time
	LastSeen    time.Time
	AppName     string
	WindowTitle string
	Text        string
}

// LogValue 不输出内容。
func (RecentState) LogValue() slog.Value { return slog.StringValue(redactedLogValue) }

// ScreenContext 是 Client 读到并交给 Host 的屏幕上下文：Swift 里 AssistantSession.collect 从 LiveContextReading
// 读到的全部内容。凭据脱敏已在设备上完成；这里在组装提示词时再过一遍外发闸门（幂等）。
//
// "屏幕与上一轮相比是否变化"由 Host 判断（上一轮带过的屏幕文字是会话状态，在 Host 上）：
// Client 每次都交当前的屏幕文字与最近状态的全量，Host 按与 Swift 相同的规则决定哪些不重复带。
type ScreenContext struct {
	// Focus：当前焦点。被隐私策略拦下时是空的 Focus（不含应用名）。
	Focus Focus
	// ScreenText：前台窗口的屏幕文字（`screenText(.focusedWindow, maxAge: 2)`）。
	// nil 表示没有读到（没有屏幕录制权限、截图失败、被拦下）；读到但为空时是指向空字符串的指针。
	ScreenText *string
	// BlockedReason：屏幕读取被隐私策略拦下时的原因代码（LiveContextError.blocked）。
	BlockedReason string
	// Recent：最近几分钟的文本状态，从旧到新（`recentStates()`）。
	Recent []RecentState
}

// LogValue 不输出内容。
func (ScreenContext) LogValue() slog.Value { return slog.StringValue(redactedLogValue) }

// ScreenshotFailureKind 是"带上屏幕"的截图没有取到的原因。对应 LiveContextError 的三个分支。
type ScreenshotFailureKind int

const (
	// ScreenshotBlocked：隐私策略不允许读取。Reason 是策略给出的原因代码。
	ScreenshotBlocked ScreenshotFailureKind = iota + 1
	// ScreenshotPermissionDenied：没有屏幕录制权限。
	ScreenshotPermissionDenied
	// ScreenshotUnavailable：其他原因。
	ScreenshotUnavailable
)

// ScreenAttachment 是用户明确要求随这条消息带上的屏幕截图（Swift 的 TurnOptions.attachScreen + ScreenLook）。
// 截图由 Client 截取，**并在设备上完成外发前的涂黑**（凭据与 L4 的行；前台是密码管理器时整张不发）。
// Image 与 Failure 只给一个；模型不能看图时两者都被忽略（Client 可以先用 Service.SupportsImages 判断，不必上传）。
type ScreenAttachment struct {
	Image       *llm.Image
	Failure     ScreenshotFailureKind
	BlockReason string
}

// LogValue 不输出内容。
func (ScreenAttachment) LogValue() slog.Value { return slog.StringValue(redactedLogValue) }

// screenshotNote 是读不到屏幕时给模型的说明。对应 ScreenLook.describe，逐字节相同。
func screenshotNote(kind ScreenshotFailureKind, reason string) string {
	switch kind {
	case ScreenshotBlocked:
		return "The user asked to attach a screenshot, but the screen can't be read right now because of their privacy settings (" + reason + "). Tell the user; do not guess what is on screen."
	case ScreenshotPermissionDenied:
		return "The user asked to attach a screenshot, but Amai does not have the Screen Recording permission. They can grant it in System Settings → Privacy & Security."
	default:
		return "The screenshot could not be taken."
	}
}
