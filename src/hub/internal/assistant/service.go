//go:build amai_testcontrol

package assistant

import (
	"context"
	"errors"
	"fmt"
	"iter"
	"log/slog"
	"maps"
	"slices"
	"sync"
	"sync/atomic"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// Config 是助手会话的参数。用 DefaultConfig 取默认值再按需改字段。对应 AssistantSession.Configuration，
// 外加 Hub 按会话标识持有会话状态所需的上限。
type Config struct {
	MaxTokens   int
	Temperature float32
	// MaxHistoryCharacters：历史超过这个字符数时丢掉最早的轮次（会让缓存从头重建一次）。
	MaxHistoryCharacters int
	// PreparedContextMaxAge：面板唤出时准备的上下文最多用多久。屏幕没变也有上限：上下文里的时间是准备时的时间。
	PreparedContextMaxAge time.Duration
	// MemoryTokenBudget：每轮放进提示词的记忆最多多少 token（ADR-0012）。
	MemoryTokenBudget int
	// TransientRetryDelay：模型调用在输出第一段文字之前遇到瞬时失败（网络、限流、服务端错误）时，重发之前等多久。
	// 服务端给了 Retry-After 时取两者中较长的。
	TransientRetryDelay time.Duration
	// MaxRetryAfter：愿意让用户等的 Retry-After 上限。服务端要求等得更久时不重发，把错误交给用户。
	MaxRetryAfter time.Duration
	// Sleep 是重发之前的等待。可注入：测试不真的等。必须响应 ctx 的取消。为 nil 时用计时器。
	Sleep func(ctx context.Context, d time.Duration) error
	// Now 是可注入的时钟；为 nil 时用 time.Now。
	Now func() time.Time

	// MaxSessions：Hub 同时持有多少段对话的状态。超过时回收最久没有用过的（它的文字可以从对话记录恢复）。
	MaxSessions int
	// SessionIdleTimeout：一段对话空闲这么久之后回收。
	SessionIdleTimeout time.Duration
}

// DefaultConfig 的前七项与 Swift 相同：2048 token、温度 0.3、历史 80,000 字符、准备好的上下文 600 秒、
// 记忆预算 4096 token、瞬时失败等 1 秒、Retry-After 最多等 10 秒。
func DefaultConfig() Config {
	return Config{
		MaxTokens: llm.DefaultMaxTokens, Temperature: llm.DefaultTemperature, MaxHistoryCharacters: 80_000,
		PreparedContextMaxAge: 600 * time.Second, MemoryTokenBudget: DefaultTokenBudget,
		TransientRetryDelay: time.Second, MaxRetryAfter: 10 * time.Second,
		MaxSessions: 8, SessionIdleTimeout: 30 * time.Minute,
	}
}

// Timings 是最近一轮各阶段的耗时（性能检查与日志用）。对应 AssistantSession.Timings。
type Timings struct {
	// PreparationMs：从提交到开始调用模型——确认屏幕上下文、检索记忆、组装提示词。
	PreparationMs int
	// MemoryMs：其中记忆检索花的时间。
	MemoryMs int
	// FirstTextMs：从提交到模型输出第一段文字；没有输出时为 nil。
	FirstTextMs         *int
	UsedPreparedContext bool
	// ModelRetries：这一轮的模型调用重发了几次（0 或 1）。
	ModelRetries int
}

// Options 是 Service 的可选部分。
type Options struct {
	// Config 的零值表示 DefaultConfig。
	Config *Config
	// Chat 是对话记录；为 nil 时不保存记录（助手照常可用）。
	Chat *store.ChatSessions
	// Logger 为 nil 时用 slog.Default()。
	Logger *slog.Logger
}

// ErrTooManySessions：全部会话都在生成，没有可以回收的。
var ErrTooManySessions = errors.New("assistant: too many conversations in progress")

// pendingEmbedder 是记忆来源里"给新增的记忆补算向量"的能力（DatabaseSource 有）。
type pendingEmbedder interface {
	EmbedPending(ctx context.Context, limit int, now time.Time) (int, error)
}

// Service 是内置助手的后端：按会话标识持有对话状态，完成每一轮的流水线。
// 对应 AssistantSession（每段对话一个 actor）与 AssistantController / ChatViewModel 里与界面无关的部分
// （装配、补算向量的触发、对话记录的保存时机）。可以并发使用；同一段对话同时只进行一轮。
//
// 访问授权或模型配置变化时，由装配方重新创建 Service（与 Swift 的 AssistantController.rebuild 相同）：
// 有没有记忆决定了固定的 system 提示词，中途改变会让缓存失效。
type Service struct {
	model   llm.Model
	recall  *MemoryRecall
	embeds  pendingEmbedder
	builder ContextBuilder
	config  Config
	system  string
	chat    *store.ChatSessions
	log     *slog.Logger

	mu       sync.Mutex
	sessions map[string]*session

	background context.Context
	stop       context.CancelFunc
	tasks      sync.WaitGroup
	embedding  atomic.Bool
}

// session 是一段对话的状态。对应 AssistantSession 的成员。
type session struct {
	mu sync.Mutex
	// transcript 是发给模型的消息（含上下文块与记忆块）。只追加。
	transcript  []llm.Message
	lastTimings Timings
	busy        bool
	// 上一轮带过的屏幕文字。
	lastScreenText    string
	hasLastScreenText bool
	lastRecentSeen    time.Time
	hasLastRecentSeen bool
	lastQuestion      string
	// lastDays 是最近一个提到日期的问题指向的日期（下一个问题说"那天"时沿用）。
	lastDays []string
	// shownMemory 是这段对话里已经放进过提示词的记忆。
	shownMemory map[string]bool
	// prepared 是面板唤出时准备好的上下文；preparedInput 是它的来源（Node 交来的屏幕上下文）。
	prepared      *collected
	preparedInput *ScreenContext
	// generation：每次 Prepare 或发送都加一。较早的 Prepare 发现自己过期，就不再往下做。
	generation int
	lastUsed   time.Time
}

// collected 是整理好的一份屏幕上下文，以及采用它之后要记下的状态。
type collected struct {
	context       LiveContext
	summary       TurnContextSummary
	block         string
	screenText    string
	hasScreenText bool
	recentSeen    time.Time
	hasRecentSeen bool
}

// NewService 装配助手。对应 AssistantController.rebuild。
//
//   - model 是用户为助手选定的对话模型（本地推理服务或云端）。这里给它装上外发闸门（llm.NewGatedModel）：
//     system 在内容会离开本机时做凭据替换；消息的文字已经由 ContextBuilder 逐段处理（屏幕上下文与记忆强制做 L4 检测，
//     用户的输入按 builder.ScreensUserInput），到了模型出口不再整段替换，否则"不检查我输入的内容"的设置会失效；
//     截图已由 Node 在设备上涂黑（ScreenAttachment 的约定），图像过滤器原样放行。
//   - source 是记忆来源；为 nil 或没有任何授权时，助手不检索记忆，system 提示词也不提记忆。
func NewService(model llm.Model, source RecallSource, builder ContextBuilder, options Options) *Service {
	config := DefaultConfig()
	if options.Config != nil {
		config = *options.Config
	}
	if config.Sleep == nil {
		config.Sleep = sleepContext
	}
	if config.Now == nil {
		config.Now = time.Now
	}
	if config.MaxSessions <= 0 {
		config.MaxSessions = 1
	}
	logger := options.Logger
	if logger == nil {
		logger = slog.Default()
	}
	gated := llm.NewGatedModel(model,
		llm.WithGate(builder.Gate),
		llm.WithoutMessageTextScreening(),
		llm.WithImageFilter(func(_ context.Context, image llm.Image) (llm.Image, bool) { return image, true }),
	)
	s := &Service{model: gated, builder: builder, config: config, chat: options.Chat, log: logger, sessions: map[string]*session{}}
	if source != nil {
		if recall := NewMemoryRecall(source, builder.Location, config.MemoryTokenBudget); recall.IsEnabled() {
			s.recall = recall
			s.embeds, _ = source.(pendingEmbedder)
		}
	}
	s.system = builder.SystemPrompt(s.recall != nil)
	s.background, s.stop = context.WithCancel(context.Background())
	logger.Info("assistant ready", "model", model.Identifier(), "off_device", model.SendsDataOffDevice(), "memory", s.recall != nil)
	return s
}

// Close 停止后台任务（补算向量）并等它们结束。
func (s *Service) Close() {
	s.stop()
	s.tasks.Wait()
}

// ModelIdentifier 是助手所用模型的标识。
func (s *Service) ModelIdentifier() string { return s.model.Identifier() }

// SendsDataOffDevice 报告助手的模型是否会把内容发出本机。
func (s *Service) SendsDataOffDevice() bool { return s.model.SendsDataOffDevice() }

// SupportsImages 报告模型能不能看图。不能时 Node 不必截图上传：截图会被忽略，回答只依据上下文里的屏幕文字。
func (s *Service) SupportsImages() bool { return s.model.SupportsImages() }

// HasMemory 报告助手是否检索记忆（有记忆来源，并且至少有一个范围的授权）。
func (s *Service) HasMemory() bool { return s.recall != nil }

func (s *Service) request(messages []llm.Message) llm.Request {
	return llm.Request{System: s.system, Messages: messages, MaxTokens: s.config.MaxTokens, Temperature: s.config.Temperature}
}

// MARK: 会话

// session 取得（必要时创建）一段对话的状态。新建时先回收空闲过久的，再在超出上限时回收最久没有用过的；
// 对话记录里有这段对话时，从记录恢复文字（会话被回收之后继续聊，历史不丢）。
func (s *Service) session(ctx context.Context, id string) (*session, error) {
	now := s.config.Now()
	s.mu.Lock()
	if existing, ok := s.sessions[id]; ok {
		existing.touch(now)
		s.mu.Unlock()
		return existing, nil
	}
	for key, candidate := range s.sessions {
		if idle, busy := candidate.idleSince(); !busy && s.config.SessionIdleTimeout > 0 && now.Sub(idle) > s.config.SessionIdleTimeout {
			delete(s.sessions, key)
		}
	}
	for len(s.sessions) >= s.config.MaxSessions {
		oldestKey, found := "", false
		var oldest time.Time
		for key, candidate := range s.sessions {
			if idle, busy := candidate.idleSince(); !busy && (!found || idle.Before(oldest)) {
				oldestKey, oldest, found = key, idle, true
			}
		}
		if !found {
			s.mu.Unlock()
			return nil, ErrTooManySessions
		}
		delete(s.sessions, oldestKey)
	}
	created := &session{shownMemory: map[string]bool{}, lastUsed: now}
	s.sessions[id] = created
	s.mu.Unlock()

	if s.chat != nil {
		if saved, err := s.History(ctx, id); err != nil {
			s.log.Warn("chat history unavailable", "error_type", fmt.Sprintf("%T", err))
		} else if len(saved) > 0 {
			s.restore(ctx, created, saved)
		}
	}
	return created, nil
}

func (c *session) touch(now time.Time) {
	c.mu.Lock()
	c.lastUsed = now
	c.mu.Unlock()
}

func (c *session) idleSince() (time.Time, bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.lastUsed, c.busy
}

// SessionCount 返回 Hub 当前持有状态的对话数。
func (s *Service) SessionCount() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	return len(s.sessions)
}

// EndSession 丢掉一段对话在 Hub 上的状态（对话记录不受影响）。
func (s *Service) EndSession(sessionID string) {
	s.mu.Lock()
	delete(s.sessions, sessionID)
	s.mu.Unlock()
}

// Transcript 返回一段对话发给模型的消息（含上下文块与记忆块）。没有这段对话时为空。
func (s *Service) Transcript(sessionID string) []llm.Message {
	s.mu.Lock()
	c := s.sessions[sessionID]
	s.mu.Unlock()
	if c == nil {
		return nil
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	return slices.Clone(c.transcript)
}

// LastTimings 返回一段对话最近一轮的耗时。
func (s *Service) LastTimings(sessionID string) Timings {
	s.mu.Lock()
	c := s.sessions[sessionID]
	s.mu.Unlock()
	if c == nil {
		return Timings{}
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.lastTimings
}

// Restore 从保存的会话恢复：只恢复用户与助手的文字（当时的上下文块与记忆块不保存）。对应 AssistantSession.restore。
func (s *Service) Restore(ctx context.Context, sessionID string, messages []DisplayMessage) error {
	c, err := s.session(ctx, sessionID)
	if err != nil {
		return err
	}
	s.restore(ctx, c, messages)
	return nil
}

func (s *Service) restore(ctx context.Context, c *session, messages []DisplayMessage) {
	c.mu.Lock()
	c.transcript = nil
	c.lastQuestion = ""
	for _, message := range messages {
		if message.Role == RoleUser {
			c.transcript = append(c.transcript, llm.UserMessage(message.Text))
			c.lastQuestion = message.Text
		} else {
			c.transcript = append(c.transcript, llm.AssistantMessage(message.Text))
		}
	}
	c.clearTurnState()
	c.mu.Unlock()
	s.model.Reset(ctx)
}

// Reset 开始新对话，释放与旧对话绑定的缓存。对应 AssistantSession.reset。
func (s *Service) Reset(ctx context.Context, sessionID string) error {
	c, err := s.session(ctx, sessionID)
	if err != nil {
		return err
	}
	c.mu.Lock()
	c.transcript = nil
	c.lastQuestion = ""
	c.clearTurnState()
	c.mu.Unlock()
	s.model.Reset(ctx)
	return nil
}

// clearTurnState 要求持有 c.mu。
func (c *session) clearTurnState() {
	c.generation++
	c.prepared, c.preparedInput = nil, nil
	c.lastScreenText, c.hasLastScreenText = "", false
	c.lastRecentSeen, c.hasLastRecentSeen = time.Time{}, false
	c.lastDays = nil
	c.shownMemory = map[string]bool{}
}

// MARK: Prepare

// Prepare 在用户提交问题之前做好能做的事。面板唤出、用户换了窗口、上一轮结束后调用；可以反复调用。
// 对应 AssistantSession.prepare 与 AssistantController.prepareSession。
//
// 同时开始：让模型加载并预热系统提示词与历史（本地模型经推理客户端的 Prepare 把前缀算进 KV cache）；
// 更新记忆索引、预热向量模型；在后台给新增的记忆补算向量。屏幕上下文（Node 已经读好交来）整理成上下文块之后，
// 再把它预先算进模型的缓存。返回这份上下文的摘要（界面上显示"正在看…"）；这段对话正在生成时返回 nil。
func (s *Service) Prepare(ctx context.Context, sessionID string, screen *ScreenContext) (*TurnContextSummary, error) {
	c, err := s.session(ctx, sessionID)
	if err != nil {
		return nil, err
	}
	c.mu.Lock()
	if c.busy {
		c.mu.Unlock()
		return nil, nil
	}
	c.generation++
	mine := c.generation
	history := slices.Clone(c.transcript)
	c.mu.Unlock()

	var warm sync.WaitGroup
	warm.Go(func() { s.model.Prepare(ctx, s.request(history)) })
	warm.Go(func() {
		if s.recall != nil {
			s.recall.Prepare(ctx)
		}
	})
	s.embedPendingMemory()

	c.mu.Lock()
	ready := s.collect(c, screen, nil, s.config.Now())
	if mine == c.generation && !c.busy {
		c.prepared, c.preparedInput = &ready, screen
	}
	c.mu.Unlock()
	warm.Wait()

	c.mu.Lock()
	current := mine == c.generation && !c.busy
	c.mu.Unlock()
	if current {
		s.model.Prepare(ctx, s.request(append(history, llm.UserMessage(ready.block))))
	}
	return &ready.summary, nil
}

// embedPendingMemory 给还没有向量的记忆块补算向量。后台进行，同一时间只跑一个。
// 对应 AssistantController.embedPendingMemory。
func (s *Service) embedPendingMemory() {
	if s.embeds == nil || s.background.Err() != nil || !s.embedding.CompareAndSwap(false, true) {
		return
	}
	s.tasks.Go(func() {
		defer s.embedding.Store(false)
		count, err := s.embeds.EmbedPending(s.background, 0, s.config.Now())
		if err != nil && !errors.Is(err, context.Canceled) {
			s.log.Warn("embedding pending memory failed", "error_type", fmt.Sprintf("%T", err))
		}
		if count > 0 {
			s.log.Info("embedded memory chunks", "count", count)
		}
	})
}

// collect 把 Node 交来的屏幕上下文整理成这一轮要带的内容。任何一项没有都只是缺这一项。
// 不修改会话状态：采用与否由调用方决定。要求持有 c.mu。对应 AssistantSession.collect。
//
// screen 为 nil 对应 Swift 里没有 LiveContextReading 的情形：只有时间与（给出的）焦点。
func (s *Service) collect(c *session, screen *ScreenContext, given *Focus, now time.Time) collected {
	context := LiveContext{Time: now}
	if screen == nil {
		context.Focus = given
		return collected{context: context, block: s.builder.ContextBlock(context)}
	}
	focus := screen.Focus
	if given != nil {
		focus = *given
	}
	context.Focus = &focus
	result := collected{}
	result.summary.AppName = focus.AppName
	result.summary.WindowTitle = focus.WindowTitle
	result.summary.HasSelection = focus.SelectedText != ""

	switch {
	case screen.BlockedReason != "":
		context.BlockedReason = screen.BlockedReason
		result.summary.BlockedReason = screen.BlockedReason
	case screen.ScreenText != nil:
		text := *screen.ScreenText
		if c.hasLastScreenText && IsSameScreenText(c.lastScreenText, text, SameScreenThreshold) {
			context.ScreenUnchanged = true
		} else if text != "" {
			context.ScreenText = text
			result.screenText, result.hasScreenText = text, true
			result.summary.IncludesScreenText = true
		}
	}

	// 最近状态：只带上一轮之后新出现的，并去掉与当前屏幕基本相同的那个。
	current := context.ScreenText
	if current == "" && c.hasLastScreenText {
		current = c.lastScreenText
	}
	for _, state := range screen.Recent {
		if c.hasLastRecentSeen && !state.LastSeen.After(c.lastRecentSeen) {
			continue
		}
		if IsSameScreenText(state.Text, current, 0.7) {
			continue
		}
		context.Recent = append(context.Recent, state)
		if !result.hasRecentSeen || state.LastSeen.After(result.recentSeen) {
			result.recentSeen, result.hasRecentSeen = state.LastSeen, true
		}
	}
	result.summary.RecentStateCount = min(len(context.Recent), MaxRecentStates)
	result.context = context
	result.block = s.builder.ContextBlock(context)
	return result
}

// MARK: Ask

// AskRequest 是一轮对话的请求。零值的开关对应 Swift 的默认行为（带屏幕上下文、检索记忆）。
// 对应 AssistantSession.send 的参数与 TurnOptions。
type AskRequest struct {
	SessionID string
	Question  string
	// Screen 是这一轮的屏幕上下文（Node 提交时再读一次做确认）。
	Screen *ScreenContext
	// ReusePreparedScreen：Node 确认屏幕与 Prepare 时交来的那一份相同，不再重复上传；Hub 用保存的那一份。
	// Screen 不为 nil 时忽略。这段对话没有准备过时返回 ErrNoPreparedScreen。
	ReusePreparedScreen bool
	// SkipScreenContext：不带实时上下文（应用、选区、屏幕文字、最近状态），只带时间与 Focus。对应 includeLiveContext = false。
	SkipScreenContext bool
	// Focus 是已经读好的焦点信息（打开面板时经复制读到的选区：面板出现前就读了）。不为 nil 时取代 Screen.Focus。
	Focus *Focus
	// Attachment：用户明确要求随这条消息带上屏幕截图。
	Attachment *ScreenAttachment
	// SkipMemory：不检索记忆。翻译、润色这类只处理选中文字的请求不需要记忆，检索只会带来无关的来源。
	SkipMemory bool
	// Regenerate：撤回最后一条回答，把会话退回到那个问题之前，再问一次同样的问题（Question 被忽略）。
	// 需要对话记录；最后一条不是已完成的回答时返回 ErrNothingToRegenerate。
	Regenerate bool
}

// LogValue 不输出问题与屏幕内容。
func (AskRequest) LogValue() slog.Value { return slog.StringValue(redactedLogValue) }

// errStopped：调用方停止了对事件流的迭代。按取消处理（整轮撤回），不再向它发任何东西。
var errStopped = errors.New("assistant: the caller stopped reading the stream")

// Ask 发送一条消息，流式返回事件：ContextEvent → 若干 TextEvent → FinishedEvent。
//
// 取消：取消 ctx，或停止迭代。出错或取消时这一轮从历史中撤回，流以一次 (nil, err) 结束。
// 模型调用在输出第一段文字之前遇到瞬时失败时自动重发一次；已经开始输出之后的失败不重发。
// 对应 AssistantSession.send；对话记录的保存时机对应 ChatViewModel（问题在发送时保存，回答只在完整结束时保存）。
func (s *Service) Ask(ctx context.Context, request AskRequest) iter.Seq2[Event, error] {
	return func(yield func(Event, error) bool) {
		ctx, cancel := context.WithCancel(ctx)
		defer cancel()
		stopped := false
		emit := func(event Event) bool {
			if stopped || !yield(event, nil) {
				stopped = true
				cancel()
			}
			return !stopped
		}
		if err := s.runTurn(ctx, request, emit); err != nil && !stopped {
			yield(nil, err)
		}
	}
}

func (s *Service) runTurn(ctx context.Context, request AskRequest, emit func(Event) bool) error {
	c, err := s.session(ctx, request.SessionID)
	if err != nil {
		return err
	}
	question := trimWhitespace(request.Question)
	saveQuestion := true
	if request.Regenerate {
		if question, err = s.rewind(ctx, request.SessionID, c); err != nil {
			return err
		}
		saveQuestion = false
	}
	if question == "" {
		return ErrEmptyMessage
	}

	c.mu.Lock()
	if c.busy {
		c.mu.Unlock()
		return ErrBusy
	}
	if request.Screen == nil && request.ReusePreparedScreen && !request.SkipScreenContext && c.preparedInput == nil {
		c.mu.Unlock()
		return ErrNoPreparedScreen
	}
	c.busy = true
	c.generation++
	checkpoint := c.checkpoint()
	c.mu.Unlock()
	defer func() {
		c.mu.Lock()
		c.busy = false
		c.lastUsed = s.config.Now()
		c.mu.Unlock()
	}()

	userMessageID := ""
	if saveQuestion {
		userMessageID = s.saveMessage(ctx, request.SessionID, RoleUser, question, nil, question)
	}
	answer, sources, err := s.turn(ctx, c, question, request, userMessageID, emit)
	if err != nil {
		// 这一轮没有完整结束：撤回，保持历史与界面上保存的内容一致。本地缓存由模型实现按实际内容对齐。
		c.mu.Lock()
		c.rollback(checkpoint)
		c.mu.Unlock()
		return err
	}
	// 只有完整结束的回答才写入记录。
	messageID := ""
	if answer != "" {
		// 标题只在这段对话还没有记录时用上（问题没能保存）：与 Swift 一样取这条消息本身的文字。
		messageID = s.saveMessage(ctx, request.SessionID, RoleAssistant, answer, sources, answer)
		s.pruneSessions(ctx)
	}
	emit(FinishedEvent{Text: answer, Sources: sources, MessageID: messageID})
	return nil
}

type checkpoint struct {
	transcript        []llm.Message
	lastScreenText    string
	hasLastScreenText bool
	lastRecentSeen    time.Time
	hasLastRecentSeen bool
	lastQuestion      string
	shownMemory       map[string]bool
	lastDays          []string
}

// checkpoint、rollback 要求持有 c.mu。
func (c *session) checkpoint() checkpoint {
	return checkpoint{
		transcript: slices.Clone(c.transcript), lastScreenText: c.lastScreenText, hasLastScreenText: c.hasLastScreenText,
		lastRecentSeen: c.lastRecentSeen, hasLastRecentSeen: c.hasLastRecentSeen, lastQuestion: c.lastQuestion,
		shownMemory: maps.Clone(c.shownMemory), lastDays: slices.Clone(c.lastDays),
	}
}

func (c *session) rollback(saved checkpoint) {
	c.transcript = saved.transcript
	c.lastScreenText, c.hasLastScreenText = saved.lastScreenText, saved.hasLastScreenText
	c.lastRecentSeen, c.hasLastRecentSeen = saved.lastRecentSeen, saved.hasLastRecentSeen
	c.lastQuestion = saved.lastQuestion
	c.shownMemory = saved.shownMemory
	c.lastDays = saved.lastDays
}

type recallOutcome struct {
	memory *RecalledMemory
	ms     int
}

func (s *Service) turn(
	ctx context.Context, c *session, question string, request AskRequest, userMessageID string, emit func(Event) bool,
) (answer string, sources []MemorySource, err error) {
	started := time.Now()
	var timings Timings
	now := s.config.Now()

	c.mu.Lock()
	c.trimHistory(s.config.MaxHistoryCharacters)
	// 旧消息里的截图不再发送：屏幕早就变了，留着只会占上下文。
	for index := range c.transcript {
		c.transcript[index].Images = nil
	}
	previous, days, shown := c.lastQuestion, slices.Clone(c.lastDays), maps.Clone(c.shownMemory)
	ahead := c.prepared
	c.prepared = nil

	// 记忆检索与屏幕上下文的确认同时进行。
	recalling := make(chan recallOutcome, 1)
	go func() {
		recallStarted := time.Now()
		var memory *RecalledMemory
		if s.recall != nil && !request.SkipMemory {
			memory = s.recall.Recall(ctx, question, previous, days, shown, now)
		}
		recalling <- recallOutcome{memory, int(time.Since(recallStarted).Milliseconds())}
	}()

	var ready collected
	if !request.SkipScreenContext {
		input := request.Screen
		if input == nil && request.ReusePreparedScreen {
			input = c.preparedInput
		}
		// 提交时的这一份与准备好的那一份相同时，沿用准备好的——它的文字已经在模型的缓存里了。
		fresh := s.collect(c, input, request.Focus, now)
		if ahead != nil && ahead.context.showsSameScreen(fresh.context) && now.Sub(ahead.context.Time) <= s.config.PreparedContextMaxAge {
			ready = *ahead
			ready.summary.UsedPreparedContext = true
		} else {
			ready = fresh
		}
	} else {
		context := LiveContext{Time: now, Focus: request.Focus}
		ready = collected{context: context, block: s.builder.ContextBlock(context)}
		if request.Focus != nil {
			ready.summary.AppName = request.Focus.AppName
			ready.summary.HasSelection = request.Focus.SelectedText != ""
		}
	}
	c.mu.Unlock()

	var images []llm.Image
	screenNote := ""
	if attachment := request.Attachment; attachment != nil {
		// 模型不能看图时不带截图，回答只依据上下文里的屏幕文字（ScreenLook.look）。
		if s.model.SupportsImages() {
			if attachment.Image != nil {
				images = []llm.Image{*attachment.Image}
			} else {
				screenNote = screenshotNote(attachment.Failure, attachment.BlockReason)
			}
		}
		ready.summary.IncludesScreenshot = true
	}

	recalled := <-recalling
	if err := ctx.Err(); err != nil {
		return "", nil, err
	}
	memoryText := ""
	if recalled.memory != nil {
		sources = recalled.memory.Sources
		memoryText = recalled.memory.Text
	}
	ready.summary.MemorySourceCount = len(sources)
	timings.MemoryMs = recalled.ms
	timings.UsedPreparedContext = ready.summary.UsedPreparedContext

	c.mu.Lock()
	if ready.hasScreenText {
		c.lastScreenText, c.hasLastScreenText = ready.screenText, true
	}
	if ready.hasRecentSeen {
		c.lastRecentSeen, c.hasLastRecentSeen = ready.recentSeen, true
	}
	if recalled.memory != nil {
		for key := range recalled.memory.Keys {
			c.shownMemory[key] = true
		}
		if len(recalled.memory.Days) > 0 {
			c.lastDays = recalled.memory.Days
		}
	}
	c.lastQuestion = question
	c.transcript = append(c.transcript, llm.UserMessage(s.builder.UserMessage(ready.block, memoryText, screenNote, question), images...))
	chatRequest := s.request(slices.Clone(c.transcript))
	c.mu.Unlock()
	timings.PreparationMs = int(time.Since(started).Milliseconds())
	if !emit(ContextEvent{Summary: ready.summary, UserMessageID: userMessageID}) {
		return "", nil, errStopped
	}

	// 是否已经向界面输出过文字。输出过之后的失败不重发：重放会让已经显示的文字重复出现。
	producedText := false
	for {
		var failure error
		for event, err := range s.model.Stream(ctx, chatRequest) {
			if err != nil {
				failure = err
				break
			}
			delta, ok := event.(llm.TextDelta)
			if !ok {
				continue
			}
			if timings.FirstTextMs == nil {
				ms := int(time.Since(started).Milliseconds())
				timings.FirstTextMs = &ms
			}
			producedText = true
			answer += delta.Text
			if !emit(TextEvent{Text: delta.Text}) {
				return "", nil, errStopped
			}
		}
		if failure == nil {
			break
		}
		// 只在第一段文字之前、只重发一次；其余的失败照旧交给用户（这一轮整轮撤回）。
		if producedText || timings.ModelRetries != 0 || ctx.Err() != nil {
			return "", nil, failure
		}
		wait, retry := retryWait(failure, s.config)
		if !retry {
			return "", nil, failure
		}
		timings.ModelRetries++
		if err := s.config.Sleep(ctx, wait); err != nil {
			return "", nil, err
		}
	}
	if err := ctx.Err(); err != nil {
		return "", nil, err
	}
	c.mu.Lock()
	c.lastTimings = timings
	c.transcript = append(c.transcript, llm.AssistantMessage(answer))
	c.mu.Unlock()
	s.log.Info("assistant turn finished",
		"preparation_ms", timings.PreparationMs, "memory_ms", timings.MemoryMs, "sources", len(sources),
		"used_prepared_context", timings.UsedPreparedContext, "model_retries", timings.ModelRetries)
	return trimWhitespace(answer), sources, nil
}

// retryWait：模型调用失败后要不要重发、重发之前等多久。ok 为 false 表示不重发：
// 不是瞬时失败（鉴权、参数、内容被拒等），或者服务端要求等的时间超过了愿意让用户等的上限。
// 对应 AssistantSession.retryWait。
func retryWait(err error, config Config) (wait time.Duration, ok bool) {
	failure := llm.ClassifyRetry(err)
	if !failure.Retryable {
		return 0, false
	}
	if failure.After == 0 {
		return config.TransientRetryDelay, true
	}
	if failure.After <= config.MaxRetryAfter {
		return max(failure.After, config.TransientRetryDelay), true
	}
	return 0, false
}

// trimHistory：历史过长时丢掉最早的完整轮次（从一条 user 消息到下一条 user 消息之前）。要求持有 c.mu。
func (c *session) trimHistory(maxCharacters int) {
	size := func() int {
		total := 0
		for _, message := range c.transcript {
			total += characterCount(message.Text)
		}
		return total
	}
	trimmed := false
	for size() > maxCharacters {
		next := -1
		for index := 1; index < len(c.transcript); index++ {
			if c.transcript[index].Role == llm.RoleUser {
				next = index
				break
			}
		}
		if next < 0 {
			break
		}
		c.transcript = slices.Clone(c.transcript[next:])
		trimmed = true
	}
	// 被丢掉的轮次里可能有之前给过的记忆：清空记录，需要时重新给。
	if trimmed {
		c.shownMemory = map[string]bool{}
	}
}

func sleepContext(ctx context.Context, d time.Duration) error {
	timer := time.NewTimer(d)
	defer timer.Stop()
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-timer.C:
		return nil
	}
}
