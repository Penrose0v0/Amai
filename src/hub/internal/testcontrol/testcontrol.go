//go:build amai_testcontrol

// Package testcontrol 是只在测试构建里存在的 Hub 部件（构建标签 amai_testcontrol）：统一 Benchmark 经协议驱动 Hub 时
// "只有测试需要的入口"（proto/amai/v1/testcontrol.proto，docs/host-client-architecture.md §9.6）。
//
// 它做三件事：
//   - 注册 TestControlService（摆放、结构化概览、计数与字节、资源读数，以及记忆生成、助手问答与隐私分类的测试入口：
//     generation.go、assistant.go、classification.go）；
//   - 在正式装配的查询服务上加读取主体的切换与服务端耗时（评测经查询服务读取）；
//   - 在摄入服务与存储之间插一层计数（评测的入库统计）。
//
// 另外识别请求头 Amai-Test-Principal：owner 的请求可以借它以另一个访问主体的身份读取（访问矩阵逐主体读取）。
// 正式构建里没有这个包，也就没有这个请求头的处理。
//
// 正式构建的二进制里不含这个包的任何符号：cmd/amai-hub 的 TestProductionBinaryHasNoTestControl 构建两种二进制并用 go tool nm 检查。
package testcontrol

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"os"
	"strconv"
	"strings"
	"time"

	"connectrpc.com/connect"

	"github.com/Penrose0v0/Amai/src/hub/internal/app"
	"github.com/Penrose0v0/Amai/src/hub/internal/auth"
	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/ingest"
	"github.com/Penrose0v0/Amai/src/hub/internal/privacy"
	"github.com/Penrose0v0/Amai/src/hub/internal/testcontrol/gen/amai/v1/testcontrolv1connect"
)

// PrincipalHeader 是测试构建里切换读取主体的请求头。取值是授权表里的主体标识：owner、device:<名>、engine:<名>、external:<名>、assistant。
const PrincipalHeader = "Amai-Test-Principal"

// ServerTimeHeader 是测试构建在查询与测试控制服务的一元响应上加的响应头：处理器自己的耗时（毫秒，不含编解码与传输）。
// 评测的检索耗时用它，与进程内驱动量的是同一段（存储层的检索）。
const ServerTimeHeader = "Amai-Test-Server-Milliseconds"

// Enabled 报告这个二进制是不是测试构建（带 amai_testcontrol 时为 true）。
const Enabled = true

// Install 把测试控制装进 Hub 的启动配置：摄入计数与服务注册。cmd/amai-hub 的测试构建在 serve 时调用它。
func Install(cfg *app.Config) {
	counting := &countingStore{}
	inner := cfg.WrapIngestStore
	cfg.WrapIngestStore = func(st ingest.Store) ingest.Store {
		if inner != nil {
			st = inner(st)
		}
		counting.Store = st
		return counting
	}
	if model := assistantModelFromEnv(os.Getenv); model != nil {
		cfg.AssistantModel = model
	}
	fakes := fakesFromEnv(os.Getenv)
	override := principalOverride{}
	mcpNow, err := mcpClockFromEnv(os.Getenv)
	if err != nil {
		// 评测给错了时钟：照常启动会让外部 Agent 在真实日期上提问，结果悄悄不可比。宁可起不来。
		panic(err)
	}
	calls := &modelCallCounter{}
	var classifier func() privacy.Availability
	if fakes.mcpClassifier {
		classifier = calls.scripted
	}
	cfg.TestBuild = &app.TestBuildHooks{
		MCPNow:              mcpNow,
		WrapClassifierModel: calls.wrap,
		Classifier:          classifier,
		Principal:           overriddenPrincipal,
		QueryInterceptors:   []connect.Interceptor{override},
		Register: func(h *app.Hub, mux *http.ServeMux, options connect.HandlerOption) error {
			logger := cfg.Logger
			if logger == nil {
				logger = slog.Default()
			}
			svc := &service{hub: h, counting: counting, dataDir: cfg.DataDir, logger: logger, fakes: fakes, onDemandCalls: calls}
			mux.Handle(testcontrolv1connect.NewTestControlServiceHandler(svc, options, connect.WithInterceptors(override)))
			return nil
		},
	}
}

// testFakes 是测试构建里不调用模型的替身，由环境变量选择（只在测试构建里被读取）：
//
//	AMAI_HUB_TEST_GENERATION_ENGINE=scripted   记忆生成用 BenchScriptExecutor
//	AMAI_HUB_TEST_ASSISTANT_MODEL=scripted     助手（正式的 AssistantService 与 AskAssistant）用 ScriptedAssistantModel
//	AMAI_HUB_TEST_CLASSIFIER=scripted          隐私分类（DrainClassificationQueue、读后分类）用 ScriptedClassifier
//	AMAI_HUB_TEST_MCP_CLASSIFIER=scripted      正式的按需分类（对外 MCP 读取之前的分类）用 ScriptedClassifier
//
// 都不设置时，测试控制服务按请求里的模型调用本机的 Claude Code（与进程内驱动相同的来源）。
type testFakes struct {
	generation, assistant, classifier, mcpClassifier bool
}

func fakesFromEnv(getenv func(string) string) testFakes {
	return testFakes{
		generation: getenv(EnvGenerationEngine) == "scripted",
		assistant:  getenv(EnvAssistantModel) == "scripted",
		classifier: getenv(EnvClassifier) == "scripted",

		mcpClassifier: getenv(EnvMCPClassifier) == "scripted",
	}
}

// EnvMCPNow 固定对外 MCP 的"现在"（RFC 3339）。外部 Agent 的问答评测（docs/benchmark.md §7.8）在合成场景的时间上提问：
// 与助手问答的固定时钟相同，`today` 与检索的时间衰减按场景结束后的时刻算，而不是运行评测的真实日期。只影响对外 MCP。
const EnvMCPNow = "AMAI_HUB_TEST_MCP_NOW"

// mcpClockFromEnv 读 EnvMCPNow；没有设置时为 nil（对外 MCP 用 Hub 的时钟）。
func mcpClockFromEnv(getenv func(string) string) (func() time.Time, error) {
	text := strings.TrimSpace(getenv(EnvMCPNow))
	if text == "" {
		return nil, nil
	}
	at, err := time.Parse(time.RFC3339, text)
	if err != nil {
		return nil, fmt.Errorf("testcontrol: %s is not an RFC 3339 time: %q", EnvMCPNow, text)
	}
	return func() time.Time { return at }, nil
}

// MARK: 访问主体

type overrideKey struct{}

// overriddenPrincipal 是请求头切换过的读取主体；没有切换时 ok=false，查询服务用正式的判定。
func overriddenPrincipal(ctx context.Context) (domain.Principal, bool) {
	p, ok := ctx.Value(overrideKey{}).(domain.Principal)
	return p, ok
}

// effectivePrincipal 是测试控制服务自己读取用的主体：请求头切换过的那个，否则是认证得出的。
func effectivePrincipal(ctx context.Context) (domain.Principal, bool) {
	if p, ok := overriddenPrincipal(ctx); ok {
		return p, true
	}
	caller, ok := auth.CallerFrom(ctx)
	if !ok {
		return domain.Principal{}, false
	}
	if caller.HasPrincipal {
		return caller.Principal, true
	}
	return caller.Device.Principal()
}

// callerIsOwner 报告认证得出的调用方（不看请求头）是不是用户本人。
func callerIsOwner(ctx context.Context) bool {
	caller, ok := auth.CallerFrom(ctx)
	if !ok {
		return false
	}
	if caller.HasPrincipal && caller.Principal.IsOwner() {
		return true
	}
	p, ok := caller.Device.Principal()
	return ok && p.IsOwner()
}

// ParsePrincipal 把主体标识变回主体。
func ParsePrincipal(identifier string) (domain.Principal, bool) {
	switch {
	case identifier == "owner":
		return domain.Owner(), true
	case identifier == "assistant":
		return domain.Assistant(), true
	}
	kind, name, ok := strings.Cut(identifier, ":")
	if !ok || name == "" {
		return domain.Principal{}, false
	}
	switch kind {
	case "device":
		return domain.OnDevice(name), true
	case "engine":
		return domain.CloudEngine(name), true
	case "external":
		return domain.External(name), true
	}
	return domain.Principal{}, false
}

// principalOverride 识别 Amai-Test-Principal，并在一元响应上加处理耗时（ServerTimeHeader）。它在传输层的认证拦截器之后运行（调用方已在 context 里），
// 只接受 owner 的请求：别的调用方带这个请求头一律 PERMISSION_DENIED。
type principalOverride struct{}

func (principalOverride) apply(ctx context.Context, header http.Header) (context.Context, error) {
	value := header.Get(PrincipalHeader)
	if value == "" {
		return ctx, nil
	}
	if !callerIsOwner(ctx) {
		return ctx, connect.NewError(connect.CodePermissionDenied, errors.New("only the owner can switch the reading principal"))
	}
	p, ok := ParsePrincipal(value)
	if !ok {
		return ctx, connect.NewError(connect.CodeInvalidArgument, errors.New("the "+PrincipalHeader+" header is not a principal identifier"))
	}
	return context.WithValue(ctx, overrideKey{}, p), nil
}

func (o principalOverride) WrapUnary(next connect.UnaryFunc) connect.UnaryFunc {
	return func(ctx context.Context, req connect.AnyRequest) (connect.AnyResponse, error) {
		ctx, err := o.apply(ctx, req.Header())
		if err != nil {
			return nil, err
		}
		started := time.Now()
		res, err := next(ctx, req)
		if res != nil {
			res.Header().Set(ServerTimeHeader, strconv.FormatFloat(float64(time.Since(started).Nanoseconds())/1e6, 'f', 3, 64))
		}
		return res, err
	}
}

func (principalOverride) WrapStreamingClient(next connect.StreamingClientFunc) connect.StreamingClientFunc {
	return next
}

func (o principalOverride) WrapStreamingHandler(next connect.StreamingHandlerFunc) connect.StreamingHandlerFunc {
	return func(ctx context.Context, conn connect.StreamingHandlerConn) error {
		ctx, err := o.apply(ctx, conn.RequestHeader())
		if err != nil {
			return err
		}
		return next(ctx, conn)
	}
}
