//go:build amai_testcontrol

package testcontrol

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"connectrpc.com/connect"

	amaiv1 "github.com/Penrose0v0/Amai/src/hub/gen/amai/v1"
	"github.com/Penrose0v0/Amai/src/hub/internal/assistant"
	"github.com/Penrose0v0/Amai/src/hub/internal/claudecode"
	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
	"github.com/Penrose0v0/Amai/src/hub/internal/retrieval"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
	tcv1 "github.com/Penrose0v0/Amai/src/hub/internal/testcontrol/gen/amai/v1"
)

// 助手问答的测试入口。与进程内驱动（InProcessSUT.assistant / ask，AssistantSessionResponder）同样的装配：
//
//	进程内驱动                                                         这里
//	AssistantSession（作答模型、记忆来源、ContextBuilder、固定的时钟）   assistant.Service（Hub 的助手后端，AssistantSession 的移植）
//	DatabaseMemorySource(principal: .assistant, 默认授权的分区,         assistant.NewDatabaseSource(助手主体, RecallCategories(DefaultAssistantAccess), 屏幕历史, 没有向量)
//	  screenHistory: true, embedder: nil)
//	MemoryIndex（评测的临时目录）                                       store.OpenRecallIndex（请求给的工作目录）
//	ClaudeCodeClient(claude, 模型, answer-cwd)                          claudecode.NewClaudeCodeClient（Hub 的助手选 Claude 订阅时用的同一个客户端）
//	两个会话（提供 / 不提供 Amai 上下文），共用一个作答模型               两个 Service，共用一个模型
//	prepare → send → lastTimings / transcript                           Prepare → Ask → LastTimings / Transcript
//
// 不经 AssistantService（正式的 RPC）：它按 Hub 的设置选模型、用真实时钟，也不返回发给模型的消息原文。正式的 RPC 由
// internal/assistantrpc 与 Swift 一侧的 HubAssistantTests 覆盖。
//
// 作答模型只接受 `claude-code:<模型>`（内置的本机模型已移除），其他的返回 FAILED_PRECONDITION。
// 测试构建设了 EnvAssistantModel=scripted 时用 ScriptedAssistantModel，不管请求的模型。

// assistantSessionID 是评测用的会话标识（每种条件一个 Service，各自只有这一段对话）。
const assistantSessionID = "amai-bench"

type assistantSessions struct {
	with, bare *assistant.Service
	recall     *store.RecallIndex
}

type assistantState struct {
	mu   sync.Mutex
	made *assistantSessions
}

func (s *service) answerModel(model, work string) (llm.Model, error) {
	if s.fakes.assistant {
		return ScriptedAssistantModel{}, nil
	}
	name, ok := strings.CutPrefix(model, "claude-code:")
	if !ok {
		return nil, connect.NewError(connect.CodeFailedPrecondition, errors.New("the answer model needs claude-code:<model>, not "+model))
	}
	executable, found := claudecode.Locate("", "")
	if !found {
		return nil, connect.NewError(connect.CodeFailedPrecondition, errors.New("claude not found"))
	}
	directory := filepath.Join(work, "answer-cwd")
	if err := os.MkdirAll(directory, 0o700); err != nil {
		return nil, connect.NewError(connect.CodeInternal, errors.New("cannot create the answer working directory"))
	}
	return claudecode.NewClaudeCodeClient(executable, strings.Trim(name, " \t"), directory), nil
}

// sessions 在第一次提问时建好两个会话（进程内驱动同样只建一次，时钟固定在第一次提问的"现在"）。
func (s *service) sessions(ctx context.Context, m *tcv1.AskAssistantRequest) (*assistantSessions, error) {
	s.assistant.mu.Lock()
	defer s.assistant.mu.Unlock()
	if s.assistant.made != nil {
		return s.assistant.made, nil
	}
	now, err := requireTime(m.GetNow(), "now")
	if err != nil {
		return nil, err
	}
	location, err := time.LoadLocation(m.GetTimeZone())
	if err != nil || m.GetTimeZone() == "" {
		return nil, invalid("time_zone is not a time zone")
	}
	promptLocation := location
	if zone := m.GetPromptTimeZone(); zone != "" {
		if promptLocation, err = time.LoadLocation(zone); err != nil {
			return nil, invalid("prompt_time_zone is not a time zone")
		}
	}
	work := m.GetWorkDirectory()
	if work == "" || !filepath.IsAbs(work) {
		return nil, invalid("work_directory must be an absolute path")
	}
	if err := os.MkdirAll(work, 0o700); err != nil {
		return nil, connect.NewError(connect.CodeInternal, errors.New("cannot create the work directory"))
	}
	model, err := s.answerModel(m.GetModel(), work)
	if err != nil {
		return nil, err
	}
	recall, err := store.OpenRecallIndex(ctx, filepath.Join(work, "recall.sqlite"), store.RecallIndexOptions{Logger: s.logger})
	if err != nil {
		return nil, connect.NewError(connect.CodeInternal, errors.New("cannot open the recall index"))
	}
	clock := func() time.Time { return now }
	// 与产品相同：助手读到没有定级、没有判定类别的内容时，由记忆模型先分类。
	var classification assistant.Classification
	s.generation.mu.Lock()
	reader := s.generation.latest
	s.generation.mu.Unlock()
	if reader != nil {
		classification = assistant.ServiceClassification{Service: reader.service, Resolve: reader.resolve, Store: s.hub.Store}
	}
	source := assistant.NewDatabaseSource(
		s.hub.Store, retrieval.NewIndex(recall, s.logger), assistant.RecallCategories(domain.DefaultAssistantAccess()), true,
		assistant.DatabaseSourceOptions{Classification: classification, Location: location, Now: clock, Logger: s.logger},
	)
	builder := assistant.NewContextBuilder(m.GetLanguage(), promptLocation)
	config := assistant.DefaultConfig()
	config.Now = clock
	options := assistant.Options{Config: &config, Logger: s.logger}
	made := &assistantSessions{
		with:   assistant.NewService(model, source, builder, options),
		bare:   assistant.NewService(model, nil, builder, options),
		recall: recall,
	}
	s.assistant.made = made
	return made, nil
}

func milliseconds(d time.Duration) int32 { return int32(d.Milliseconds()) }

func (s *service) AskAssistant(ctx context.Context, req *connect.Request[tcv1.AskAssistantRequest]) (*connect.Response[tcv1.AskAssistantResponse], error) {
	if err := requireOwner(ctx); err != nil {
		return nil, err
	}
	m := req.Msg
	made, err := s.sessions(ctx, m)
	if err != nil {
		return nil, err
	}
	session := made.bare
	if m.GetWithMemory() {
		session = made.with
	}
	out := &tcv1.AskAssistantResponse{}
	if m.GetStartsConversation() {
		if err := session.Reset(ctx, assistantSessionID); err != nil {
			return nil, fail(err)
		}
	}
	prepareStarted := time.Now()
	if _, err := session.Prepare(ctx, assistantSessionID, nil); err != nil {
		return nil, fail(err)
	}
	out.PrepareMs = milliseconds(time.Since(prepareStarted))
	started := time.Now()
	// 默认选项：与界面提交一致。没有屏幕上下文，上下文块里只有时间。
	for event, err := range session.Ask(ctx, assistant.AskRequest{SessionID: assistantSessionID, Question: m.GetQuestion()}) {
		if err != nil {
			out.Error = errorTypeName(err)
			break
		}
		if finished, ok := event.(assistant.FinishedEvent); ok {
			out.Answer = finished.Text
			for _, source := range finished.Sources {
				ref := &amaiv1.AssistantMemorySource{Category: string(source.Category), File: source.File}
				if source.Section != "" {
					ref.Section = &source.Section
				}
				if source.Date != "" {
					ref.Date = &source.Date
				}
				out.Sources = append(out.Sources, ref)
			}
		}
	}
	out.TotalMs = milliseconds(time.Since(started))
	if out.Error == "" {
		timings := session.LastTimings(assistantSessionID)
		out.PreparationMs = int32(timings.PreparationMs)
		out.MemoryMs = int32(timings.MemoryMs)
		if timings.FirstTextMs != nil {
			first := int32(*timings.FirstTextMs)
			out.FirstTextMs = &first
		}
		transcript := session.Transcript(assistantSessionID)
		for i := len(transcript) - 1; i >= 0; i-- {
			if transcript[i].Role == llm.RoleUser {
				out.Prompt = transcript[i].Text
				break
			}
		}
	}
	return connect.NewResponse(out), nil
}
