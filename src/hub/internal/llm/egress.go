package llm

import (
	"context"
	"errors"
	"iter"
	"strings"

	"github.com/Penrose0v0/Amai/src/hub/internal/textrules"
)

// 外发闸门（ADR-0015）：内容交给模型之前经过的最后一个检查点。对应 Sources/AmaiCore/EgressGate.swift。
//
// 两类检查，对应两种内容：
//   - 任何文字（提示词、用户亲手输入的问题、对话历史）：凭据替换。只认形态固定的密钥，不会误伤正常的指令与提问。
//   - 数据段（屏幕文字、选中的文字、检索到的记忆、证据清单）：在凭据替换之外，逐行做本地的 L4 检测，
//     命中的行不交出去，原位留下一行占位说明。
//
// 哪些文字是"数据段"由拼装内容的一方决定：它对数据段调用 ScreenData / ScreenedData。
// GatedModel 到了模型出口已经分不清数据与用户自己的话，只做凭据替换。
//
// 任何一步失败都返回错误（fail closed）：调用方不得把未经检查的原文发出去。
// 规则本身在 internal/textrules，这里不另写。

// WithheldLine 是被拦下的行原位留下的说明。模型据此知道这里有内容但没有给它，不会去猜。
const WithheldLine = "[withheld by Amai's privacy rules]"

// WithheldImageNote 是图像被拦下时附在那条消息末尾的说明。
const WithheldImageNote = "[A screenshot was withheld by Amai's privacy rules and is not attached.]"

// ErrRedactionFailed 表示凭据替换没有完成。对应 EgressGate.Failure.redactionFailed。
var ErrRedactionFailed = errors.New("llm: credential redaction failed")

// PrivacyContext 是一段内容所处的上下文。Swift 的 PrivacyContext 还有应用名、窗口标题等字段，
// L4 规则只用到 bundle id。
type PrivacyContext struct {
	// 这段内容来自哪个应用（已知时）。来自密码管理器的内容整段拦下。
	BundleID string
}

// Redactor 是凭据替换。失败必须返回错误：调用方据此不发出该段文字，而不是退回未替换的原文。
// 对应 TextRedacting。
type Redactor interface {
	Redact(text string) (redacted string, count int, err error)
}

// Detector 是本地的 L4 检测。对应 CloudProhibitionDetecting。
type Detector interface {
	IsCloudProhibited(text string, context PrivacyContext) bool
}

// RuleRedactor 是默认的凭据替换：textrules.Redact。对应 RuleTextRedactor。
type RuleRedactor struct{}

// Redact 实现 Redactor。
func (RuleRedactor) Redact(text string) (string, int, error) {
	redacted, count := textrules.Redact(text)
	return redacted, count, nil
}

// RuleDetector 是默认的 L4 检测：textrules.IsCloudProhibited。对应 RuleCloudProhibitionDetector。
type RuleDetector struct {
	// 用户追加的"内容一律按 L4 处理"的应用（bundle id；以 `.` 结尾的是前缀）。
	AdditionalApps []string
}

// IsCloudProhibited 实现 Detector。
func (d RuleDetector) IsCloudProhibited(text string, context PrivacyContext) bool {
	return textrules.IsCloudProhibited(text, context.BundleID, d.AdditionalApps)
}

// EgressGate 是内容过滤器，不是授权判定：主体的授权与数据的等级由存储层执行。
// 零值可用，等于 StandardGate。
type EgressGate struct {
	// nil 时用 RuleRedactor。
	Redactor Redactor
	// nil 时用 RuleDetector。
	Detector Detector
}

// StandardGate 用默认的规则。对应 EgressGate.standard。
var StandardGate = EgressGate{}

// Screened 是一次检查的结果。
type Screened struct {
	Text string
	// 被替换掉的凭据数。
	Redactions int
	// 被拦下的行数。
	WithheldLines int
}

func (g EgressGate) redactor() Redactor {
	if g.Redactor != nil {
		return g.Redactor
	}
	return RuleRedactor{}
}

func (g EgressGate) detector() Detector {
	if g.Detector != nil {
		return g.Detector
	}
	return RuleDetector{}
}

// Screen 用于任何文字：只做凭据替换。对应 EgressGate.screen。
func (g EgressGate) Screen(text string) (Screened, error) {
	if text == "" {
		return Screened{Text: text}, nil
	}
	redacted, count, err := g.redactor().Redact(text)
	if err != nil {
		return Screened{}, ErrRedactionFailed
	}
	return Screened{Text: redacted, Redactions: count}, nil
}

// ScreenedData 是数据段的不返回错误的版本：检查本身失败时整段换成一行占位说明（fail closed），不交出原文。
// 对应 EgressGate.screenedData。
func (g EgressGate) ScreenedData(text string, context PrivacyContext) string {
	screened, err := g.ScreenData(text, context)
	if err != nil {
		return WithheldLine
	}
	return screened.Text
}

// ScreenData 用于数据段：凭据替换之后逐行做 L4 检测。连续被拦下的行合并成一行占位说明；
// 没有命中时文字逐字节不变。对应 EgressGate.screenData。
func (g EgressGate) ScreenData(text string, context PrivacyContext) (Screened, error) {
	screened, err := g.Screen(text)
	if err != nil {
		return Screened{}, err
	}
	if screened.Text == "" {
		return screened, nil
	}
	detector := g.detector()
	var kept []string
	lastWasWithheld := false
	// 与入库时一致：检测在凭据替换之后的文字上做。
	for _, line := range splitLines(screened.Text) {
		if detector.IsCloudProhibited(line, context) {
			screened.WithheldLines++
			if !lastWasWithheld {
				kept = append(kept, WithheldLine)
			}
			lastWasWithheld = true
		} else {
			kept = append(kept, line)
			lastWasWithheld = false
		}
	}
	if screened.WithheldLines > 0 {
		screened.Text = strings.Join(kept, "\n")
	}
	return screened, nil
}

// splitLines 按 "\n" 切行，保留空行。
//
// Swift 的 `split(separator: "\n")` 按 Character（字形簇）比较，而 "\r\n" 是一个字形簇、不等于 "\n"：
// 紧跟在 "\r" 后面的 "\n" 不是分隔符。其他字符都不会与 "\n" 合成一个字形簇（UAX #29 GB3–GB5）。
func splitLines(text string) []string {
	var lines []string
	start := 0
	for i := 0; i < len(text); i++ {
		if text[i] == '\n' && (i == 0 || text[i-1] != '\r') {
			lines = append(lines, text[start:i])
			start = i + 1
		}
	}
	return append(lines, text[start:])
}

// ImageFilter 返回可以发出的图像；第二个返回值为 false 表示这张图不能发。
type ImageFilter func(ctx context.Context, image Image) (Image, bool)

// GatedModel 把闸门装在 Model 的出口上：包住一个模型，发给它的每个请求先经过闸门。对应 GatedChatModel。
//
//   - 内容会离开本机的模型：system 与全部消息的文字做凭据替换；图像必须经过图像过滤器（遮挡后放行或拦下），
//     没有配置过滤器时图像一律不发——图像外发需要单独的处理，缺省关闭。
//   - 本机模型：文字原样通过（内容不离开设备；数据段的 L4 检测由拼装数据的一方用 ScreenData 完成）。
//     配置了图像过滤器时图像同样经过它：L4 本机模型也不能读，截图上的 L4 内容要遮住。
//
// 只处理 system、消息的文字与图像；不处理工具调用的参数、ProviderState 与工具说明（与 Swift 相同）。
// 替换是确定性的：同一段历史每一轮得到相同的结果，前缀缓存照常命中。
type GatedModel struct {
	base               Model
	gate               EgressGate
	screensMessageText bool
	imageFilter        ImageFilter
}

// GateOption 配置 GatedModel。
type GateOption func(*GatedModel)

// WithGate 换用指定的闸门（默认 StandardGate）。
func WithGate(gate EgressGate) GateOption { return func(m *GatedModel) { m.gate = gate } }

// WithoutMessageTextScreening 让消息的文字不在这里再过一遍凭据替换（对应 screensMessageText: false）。
// 调用方已经逐段处理过（数据段做了 L4 检测，用户的话按用户的设置处理）时使用：到了这一层已经分不清哪段是用户自己的话，
// 再替换一遍会让"不检查我输入的内容"的设置失效。system 与图像照常处理。
func WithoutMessageTextScreening() GateOption {
	return func(m *GatedModel) { m.screensMessageText = false }
}

// WithImageFilter 配置图像过滤器。
func WithImageFilter(filter ImageFilter) GateOption {
	return func(m *GatedModel) { m.imageFilter = filter }
}

// NewGatedModel 包住 base。
func NewGatedModel(base Model, options ...GateOption) *GatedModel {
	m := &GatedModel{base: base, gate: StandardGate, screensMessageText: true}
	for _, option := range options {
		option(m)
	}
	return m
}

func (m *GatedModel) Identifier() string       { return m.base.Identifier() }
func (m *GatedModel) SendsDataOffDevice() bool { return m.base.SendsDataOffDevice() }
func (m *GatedModel) SupportsImages() bool     { return m.base.SupportsImages() }
func (m *GatedModel) SupportsTools() bool      { return m.base.SupportsTools() }

// gated 给出经过闸门的请求。不改动传入的请求。对应 GatedChatModel.gated。
func (m *GatedModel) gated(ctx context.Context, request Request) (Request, error) {
	offDevice := m.base.SendsDataOffDevice()
	safe := request
	if offDevice {
		screened, err := m.gate.Screen(request.System)
		if err != nil {
			return Request{}, err
		}
		safe.System = screened.Text
	}
	safe.Messages = make([]Message, len(request.Messages))
	for index, message := range request.Messages {
		if offDevice && m.screensMessageText {
			screened, err := m.gate.Screen(message.Text)
			if err != nil {
				return Request{}, err
			}
			message.Text = screened.Text
		}
		if len(message.Images) > 0 {
			var passed []Image
			for _, image := range message.Images {
				if m.imageFilter == nil {
					continue
				}
				if filtered, ok := m.imageFilter(ctx, image); ok {
					passed = append(passed, filtered)
				}
			}
			if len(passed) < len(message.Images) {
				if message.Text != "" {
					message.Text += "\n\n"
				}
				message.Text += WithheldImageNote
			}
			message.Images = passed
		}
		safe.Messages[index] = message
	}
	return safe, nil
}

// 本机模型、没有图像过滤器、或请求里没有图像时，本机请求不需要经过闸门。
func (m *GatedModel) passesThrough(request Request) bool {
	if m.base.SendsDataOffDevice() {
		return false
	}
	if m.imageFilter == nil {
		return true
	}
	for _, message := range request.Messages {
		if len(message.Images) > 0 {
			return false
		}
	}
	return true
}

// Stream 实现 Model。闸门失败时流以错误结束，请求不发出。
func (m *GatedModel) Stream(ctx context.Context, request Request) iter.Seq2[Event, error] {
	if m.passesThrough(request) {
		return m.base.Stream(ctx, request)
	}
	return func(yield func(Event, error) bool) {
		safe, err := m.gated(ctx, request)
		if err != nil {
			yield(nil, err)
			return
		}
		for event, err := range m.base.Stream(ctx, safe) {
			if !yield(event, err) {
				return
			}
		}
	}
}

// Reset 实现 Model。
func (m *GatedModel) Reset(ctx context.Context) { m.base.Reset(ctx) }

// Prepare 实现 Model。预热用的前缀必须与之后真正发出的一致，所以同样先过闸门；过不了就不预热。
func (m *GatedModel) Prepare(ctx context.Context, request Request) {
	if m.passesThrough(request) {
		m.base.Prepare(ctx, request)
		return
	}
	safe, err := m.gated(ctx, request)
	if err != nil {
		return
	}
	m.base.Prepare(ctx, safe)
}
