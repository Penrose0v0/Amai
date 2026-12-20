package claudecode

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"iter"
	"os"
	"sort"
	"strings"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
	"github.com/Penrose0v0/Amai/src/hub/internal/toolloop"
)

// 用用户本机已登录的 Claude Code CLI（`claude -p`）调用 Claude 订阅模型（ADR-0005）。
// 对应 Sources/AmaiCloud/ClaudeCodeClient.swift（一次性调用）、SubscriptionChat.swift 的 Claude 一节（流式对话）
// 与 ClaudeCodeSchemaChatModel.swift（把一次性调用包成对话模型）。

// 失败的具体原因，挂在 llm.CallError.Err 上，用 errors.Is 判断。CallError 本身只带类别。
var (
	// 需要在终端运行 claude 并执行 /login。对应 CloudError.signInRequired。
	ErrSignInRequired = errors.New("agentmcp: claude is not signed in")
	// 订阅额度用尽。对应 CloudError.planUsageLimit。
	ErrUsageLimit = errors.New("agentmcp: claude plan usage limit reached")
	// 模型不可用（名称不认识）。
	ErrModelUnavailable = errors.New("agentmcp: claude model unavailable")
	// 没有设置模型。对应 CloudError.missingModel。
	ErrMissingModel = errors.New("agentmcp: claude model not set")
	// 超过时限没有返回。
	ErrTimedOut = errors.New("agentmcp: claude timed out")
)

// ExitError：子进程结束了，但没有给出结果。对应 CloudError.local("Claude Code 退出码 N")。
type ExitError struct{ Status int }

func (e *ExitError) Error() string { return "agentmcp: claude exited without a result" }

func callError(kind llm.ErrorKind, cause error) *llm.CallError {
	return &llm.CallError{Kind: kind, Err: cause}
}

// DefaultTimeout 是一次调用的默认时限。对应 ClaudeCodeClient 的 timeout 缺省值。
const DefaultTimeout = 300 * time.Second

// ClaudeCodeClient 是 `claude -p` 的客户端。它本身实现 llm.Model（流式对话，供助手使用）；
// 一次性调用用 Generate，或者包成 OneShotModel。可以并发使用：每次调用启动一个子进程。
type ClaudeCodeClient struct {
	Executable string
	// `claude --model` 的取值（如 `opus`、`sonnet`）。
	Model string
	// 子进程的工作目录；不存在时创建。
	WorkingDirectory string
	// 一次调用的时限；零值用 DefaultTimeout。
	Timeout time.Duration

	runner   runner
	streamer streamer
}

// NewClaudeCodeClient 创建客户端。
func NewClaudeCodeClient(executable, model, workingDirectory string) *ClaudeCodeClient {
	return &ClaudeCodeClient{Executable: executable, Model: model, WorkingDirectory: workingDirectory}
}

func (c *ClaudeCodeClient) timeout() time.Duration {
	if c.Timeout > 0 {
		return c.Timeout
	}
	return DefaultTimeout
}

func (c *ClaudeCodeClient) processRunner() runner {
	if c.runner != nil {
		return c.runner
	}
	return systemRunner{}
}

func (c *ClaudeCodeClient) processStreamer() streamer {
	if c.streamer != nil {
		return c.streamer
	}
	return systemStreamer{}
}

// Identifier 是 `claude-code:<模型>`。
func (c *ClaudeCodeClient) Identifier() string { return "claude-code:" + c.Model }

func (c *ClaudeCodeClient) SendsDataOffDevice() bool { return true }
func (c *ClaudeCodeClient) SupportsImages() bool     { return true }
func (c *ClaudeCodeClient) SupportsTools() bool      { return false }

// Prepare 实现 llm.Model：没有可以预先做的事。
func (c *ClaudeCodeClient) Prepare(context.Context, llm.Request) {}

// Reset 实现 llm.Model：没有会话状态。
func (c *ClaudeCodeClient) Reset(context.Context) {}

func (c *ClaudeCodeClient) prepare() error {
	if strings.Trim(c.Model, " \t") == "" {
		return callError(llm.KindBadRequest, ErrMissingModel)
	}
	return os.MkdirAll(c.WorkingDirectory, 0o700)
}

// MARK: 一次性调用

// GenerateRequest 是一次性调用的输入。对应 CloudRequest（maxTokens 与 schemaName 在这条路径上没有用到）。
type GenerateRequest struct {
	System string
	User   string
	// 非空时用 `--json-schema` 约束输出。
	SchemaJSON string
}

// GenerateResponse 对应 CloudResponse。
type GenerateResponse struct {
	Text string
	// CLI 报告的实际模型；没有报告时是请求的别名。
	Model string
	Usage llm.Usage
}

// generateArguments：关闭工具、不加载用户全局设置 / 钩子 / MCP / 技能，只生成文字。对应 ClaudeCodeClient.arguments(for:)。
func (c *ClaudeCodeClient) generateArguments(request GenerateRequest) []string {
	arguments := []string{
		"-p",
		"--output-format", "json",
		"--model", c.Model,
		"--system-prompt", request.System,
		"--tools", "",
		"--no-session-persistence",
		"--setting-sources", "project",
		"--strict-mcp-config",
		"--disable-slash-commands",
	}
	if request.SchemaJSON != "" {
		arguments = append(arguments, "--json-schema", request.SchemaJSON)
	}
	return arguments
}

// Generate 运行一次 `claude -p`：提示词经标准输入给出，返回完整的结果。ctx 取消时子进程被结束。
func (c *ClaudeCodeClient) Generate(ctx context.Context, request GenerateRequest) (GenerateResponse, error) {
	if err := c.prepare(); err != nil {
		return GenerateResponse{}, err
	}
	result, err := c.processRunner().run(ctx, runSpec{
		executable: c.Executable, arguments: c.generateArguments(request),
		environment: Environment(c.Executable, nil), directory: c.WorkingDirectory,
		stdin: []byte(request.User), timeout: c.timeout(),
	})
	if err != nil {
		return GenerateResponse{}, wrapRunError(err)
	}
	if result.timedOut {
		return GenerateResponse{}, callError(llm.KindNetwork, ErrTimedOut)
	}
	return parseGenerateResult(result, c.Model)
}

func wrapRunError(err error) error {
	if errors.Is(err, context.Canceled) || errors.Is(err, context.DeadlineExceeded) {
		return err
	}
	var call *llm.CallError
	if errors.As(err, &call) {
		return err
	}
	return callError(llm.KindOther, err)
}

// parseGenerateResult 对应 ClaudeCodeClient.parse。
func parseGenerateResult(result runResult, model string) (GenerateResponse, error) {
	stdout := string(result.stdout)
	// 输出的最后一个 JSON 对象行是结果；前面可能有诊断行。
	var root map[string]toolloop.Value
	lines := strings.Split(stdout, "\n")
	for i := len(lines) - 1; i >= 0; i-- {
		if !strings.HasPrefix(strings.Trim(lines[i], " \t"), "{") {
			continue
		}
		if parsed, err := toolloop.ParseJSON(lines[i]); err == nil {
			root, _ = parsed.ObjectValue()
		}
		break
	}
	if root == nil {
		message := result.stderr
		if message == "" {
			message = stdout
		}
		return GenerateResponse{}, classifyCLIMessage(message, callError(llm.KindOther, &ExitError{Status: result.status}))
	}
	resultText, _ := stringField(root, "result")
	if boolField(root, "is_error") {
		return GenerateResponse{}, classifyCLIMessage(resultText+"\n"+result.stderr, callError(llm.KindBadRequest, nil))
	}
	var text string
	structured, hasStructured := root["structured_output"]
	switch {
	case hasStructured && (structured.Kind() == toolloop.KindObject || structured.Kind() == toolloop.KindArray):
		text = structured.CanonicalJSON()
	case resultText != "":
		text = resultText
	default:
		return GenerateResponse{}, callError(llm.KindInvalidResponse, nil)
	}
	response := GenerateResponse{Text: text, Model: model}
	if usage, ok := root["modelUsage"]; ok {
		if models, ok := usage.ObjectValue(); ok && len(models) > 0 {
			// Swift 取字典的"第一个"键（顺序不确定）；这里取排序后的第一个，结果是确定的。
			names := make([]string, 0, len(models))
			valid := true
			for name, entry := range models {
				if _, isObject := entry.ObjectValue(); !isObject {
					valid = false
				}
				names = append(names, name)
			}
			if valid {
				sort.Strings(names)
				entry, _ := models[names[0]].ObjectValue()
				cached, _ := intField(entry, "cacheReadInputTokens")
				input, _ := intField(entry, "inputTokens")
				creation, _ := intField(entry, "cacheCreationInputTokens")
				output, _ := intField(entry, "outputTokens")
				response.Model = names[0]
				response.Usage = llm.Usage{InputTokens: input + creation + cached, OutputTokens: output, CachedInputTokens: cached}
			}
		}
	}
	return response, nil
}

// classifyCLIMessage 根据 CLI 的（英文）错误文字归类。错误文字本身不保留：它可能带有请求的片段。
// 对应 ClaudeCodeClient.classify。
func classifyCLIMessage(message string, fallback *llm.CallError) error {
	lowered := strings.ToLower(message)
	contains := func(needles ...string) bool {
		for _, needle := range needles {
			if strings.Contains(lowered, needle) {
				return true
			}
		}
		return false
	}
	switch {
	case contains("not logged in", "/login", "invalid api key", "oauth token"):
		return callError(llm.KindUnauthorized, ErrSignInRequired)
	case contains("usage limit", "limit reached", "rate limit", "out of extra usage"):
		return callError(llm.KindUsageLimit, ErrUsageLimit)
	case contains("unrecognized_model", "model not found", "invalid model"):
		return callError(llm.KindBadRequest, ErrModelUnavailable)
	}
	return fallback
}

// MARK: 流式对话

// chatArguments：与一次性调用相同的隔离方式（无工具、不加载用户全局设置 / MCP / 技能），只是改用流式的输入输出格式。
func (c *ClaudeCodeClient) chatArguments(system string) []string {
	return []string{
		"-p",
		"--input-format", "stream-json",
		"--output-format", "stream-json",
		"--verbose",
		"--include-partial-messages",
		"--model", c.Model,
		"--system-prompt", system,
		"--tools", "",
		"--no-session-persistence",
		"--setting-sources", "project",
		"--strict-mcp-config",
		"--disable-slash-commands",
	}
}

// chatInput 是标准输入的内容：一行 JSON，一条用户消息。最后一条消息带的截图放在文字前面。
func chatInput(messages []llm.Message) []byte {
	content := []map[string]any{}
	if len(messages) > 0 {
		for _, image := range messages[len(messages)-1].Images {
			content = append(content, map[string]any{
				"type":   "image",
				"source": map[string]any{"type": "base64", "media_type": "image/jpeg", "data": base64.StdEncoding.EncodeToString(image.JPEG)},
			})
		}
	}
	content = append(content, map[string]any{"type": "text", "text": Transcript(messages)})
	message := map[string]any{"type": "user", "message": map[string]any{"role": "user", "content": content}}
	var buffer bytes.Buffer
	encoder := json.NewEncoder(&buffer)
	encoder.SetEscapeHTML(false)
	_ = encoder.Encode(message) // Encode 在末尾写一个换行
	return buffer.Bytes()
}

// Transcript 是交给 CLI 的那一条消息的文字。只有一条消息时原样发送；多轮时标出说话人，最后一条是要回答的内容。
//
// CLI 会对输入里的每条用户消息各生成一次回答，不能把历史当作多条消息回放，所以多轮对话拼成一份文字稿。
// 对应 ClaudeCodeClient.transcript（逐字节一致）。
func Transcript(messages []llm.Message) string {
	if len(messages) <= 1 {
		if len(messages) == 0 {
			return ""
		}
		return messages[0].Text
	}
	lines := []string{"Conversation so far (reply to the last user message only):", ""}
	for _, message := range messages {
		switch message.Role {
		case llm.RoleUser:
			lines = append(lines, "[User]\n"+message.Text+"\n")
		case llm.RoleAssistant:
			if message.Text != "" {
				lines = append(lines, "[Assistant]\n"+message.Text+"\n")
			}
		case llm.RoleTool:
			name := message.ToolName
			if name == "" {
				name = "tool"
			}
			lines = append(lines, "[Tool result: "+name+"]\n"+message.Text+"\n")
		}
	}
	return strings.Join(lines, "\n")
}

// errStopIteration：调用方停止了迭代。
var errStopIteration = errors.New("agentmcp: iteration stopped")

// Stream 实现 llm.Model：每次提问启动一次 `claude -p`，用 stream-json 收发。没有工具：
// 需要查记忆时由调用方先检索、再把结果放进提示词。停止迭代或取消 ctx 时子进程被结束。
func (c *ClaudeCodeClient) Stream(ctx context.Context, request llm.Request) iter.Seq2[llm.Event, error] {
	return func(yield func(llm.Event, error) bool) {
		if err := c.prepare(); err != nil {
			yield(nil, err)
			return
		}
		var parser chatStreamParser
		result, err := c.processStreamer().stream(ctx, runSpec{
			executable: c.Executable, arguments: c.chatArguments(request.System),
			environment: Environment(c.Executable, nil), directory: c.WorkingDirectory,
			stdin: chatInput(request.Messages), timeout: c.timeout(),
		}, func(line string) error {
			events, err := parser.consume(line)
			if err != nil {
				return err
			}
			for _, event := range events {
				if !yield(event, nil) {
					return errStopIteration
				}
			}
			return nil
		})
		switch {
		case errors.Is(err, errStopIteration):
		case err != nil:
			yield(nil, wrapRunError(err))
		case result.timedOut:
			yield(nil, callError(llm.KindNetwork, ErrTimedOut))
		default:
			if err := parser.finish(result.status, result.stderr); err != nil {
				yield(nil, err)
			}
		}
	}
}

// chatStreamParser 把 `claude -p --output-format stream-json` 的输出行转成 llm.Event。对应 ClaudeCodeStreamParser。
type chatStreamParser struct {
	sawText  bool
	finished bool
}

func (p *chatStreamParser) consume(line string) ([]llm.Event, error) {
	if !strings.HasPrefix(line, "{") {
		return nil, nil
	}
	parsed, err := toolloop.ParseJSON(line)
	if err != nil {
		return nil, nil
	}
	root, ok := parsed.ObjectValue()
	if !ok {
		return nil, nil
	}
	kind, _ := stringField(root, "type")
	switch kind {
	case "stream_event":
		event, ok := object(parsed, "event")
		if !ok {
			return nil, nil
		}
		if eventType, _ := stringField(event, "type"); eventType != "content_block_delta" {
			return nil, nil
		}
		delta, ok := object(toolloop.Object(event), "delta")
		if !ok {
			return nil, nil
		}
		if deltaType, _ := stringField(delta, "type"); deltaType != "text_delta" {
			return nil, nil
		}
		text, ok := stringField(delta, "text")
		if !ok || text == "" {
			return nil, nil
		}
		p.sawText = true
		return []llm.Event{llm.TextDelta{Text: text}}, nil
	case "result":
		text, _ := stringField(root, "result")
		if boolField(root, "is_error") {
			return nil, classifyCLIMessage(text, callError(llm.KindBadRequest, nil))
		}
		p.finished = true
		var events []llm.Event
		// 没有收到逐段输出时（旧版本 CLI），用结果里的整段文字。
		if !p.sawText {
			if text == "" {
				return nil, callError(llm.KindInvalidResponse, nil)
			}
			events = append(events, llm.TextDelta{Text: text})
		}
		var usage llm.Usage
		if members, ok := object(parsed, "usage"); ok {
			input, _ := intField(members, "input_tokens")
			creation, _ := intField(members, "cache_creation_input_tokens")
			read, _ := intField(members, "cache_read_input_tokens")
			usage.InputTokens = input + creation + read
			usage.OutputTokens, _ = intField(members, "output_tokens")
		}
		return append(events, llm.Finished{Usage: usage}), nil
	default:
		return nil, nil
	}
}

// finish：进程结束时还没有收到结果，按错误输出归类。
func (p *chatStreamParser) finish(status int, stderr string) error {
	if p.finished {
		return nil
	}
	return classifyCLIMessage(stderr, callError(llm.KindOther, &ExitError{Status: status}))
}

// MARK: 一次性调用包成对话模型

// OneShotModel 把一次性调用（`claude -p --output-format json`）包成 llm.Model：没有工具与会话，一次给出全文。
// 只取最后一条用户消息作为请求正文：调用方是单轮的（L0–L3 隐私分类器）。对应 ClaudeCodeSchemaChatModel。
type OneShotModel struct {
	Client *ClaudeCodeClient
	// 非空时用 `--json-schema` 约束输出；生产路径不约束（E11：约束与否差别不大），只有评测对照时使用。
	SchemaJSON string
}

func (m *OneShotModel) Identifier() string                   { return m.Client.Identifier() }
func (m *OneShotModel) SendsDataOffDevice() bool             { return true }
func (m *OneShotModel) SupportsImages() bool                 { return false }
func (m *OneShotModel) SupportsTools() bool                  { return false }
func (m *OneShotModel) Prepare(context.Context, llm.Request) {}
func (m *OneShotModel) Reset(context.Context)                {}

// Stream 实现 llm.Model。
func (m *OneShotModel) Stream(ctx context.Context, request llm.Request) iter.Seq2[llm.Event, error] {
	return func(yield func(llm.Event, error) bool) {
		user := ""
		for i := len(request.Messages) - 1; i >= 0; i-- {
			if request.Messages[i].Role == llm.RoleUser {
				user = request.Messages[i].Text
				break
			}
		}
		response, err := m.Client.Generate(ctx, GenerateRequest{System: request.System, User: user, SchemaJSON: m.SchemaJSON})
		if err != nil {
			yield(nil, err)
			return
		}
		if !yield(llm.TextDelta{Text: response.Text}, nil) {
			return
		}
		yield(llm.Finished{Usage: response.Usage}, nil)
	}
}

var (
	_ llm.Model = (*ClaudeCodeClient)(nil)
	_ llm.Model = (*OneShotModel)(nil)
)
