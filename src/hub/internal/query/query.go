// Package query 是 Host 面向 Client 的查询与管理服务（阶段 4，docs/host-client-architecture.md §5.3）：
// 感知数据、活动、记忆、笔记、人物、证据、隐私与授权、设置、运行状态与变更、导出，以及图像的 HTTP 端点。
//
// 它取代 Swift 界面里约 70 个直接绑定 AmaiDatabase 的闭包（MemoryManagementEnvironment、PeopleEnvironment、
// ObservationBrowserEnvironment、PrivacySettingsEnvironment）。契约在 proto/amai/v1，对照表见 proto/README.md。
//
// 访问主体：每个方法从 context 取主体（Principals，由 transport 注入实现），请求里没有主体字段，伪造不了。
// 读取把主体原样交给存储层，过滤在那里完成；写入与管理类方法只有 owner 能调用。按标识读取一条记录时，
// 不存在与无权读取都返回 NOT_FOUND。
//
// 日志只记方法名、错误类别与数量，不记任何内容字段。
package query

import (
	"context"
	"encoding/base64"
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"strconv"
	"strings"
	"time"

	"connectrpc.com/connect"

	amaiv1 "github.com/Penrose0v0/Amai/src/hub/gen/amai/v1"
	"github.com/Penrose0v0/Amai/src/hub/gen/amai/v1/amaiv1connect"
	"github.com/Penrose0v0/Amai/src/hub/internal/agentmcp"
	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm/chatgptplan"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm/modelconfig"
	"github.com/Penrose0v0/Amai/src/hub/internal/secrets"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// Principals 从请求的 context 里取出访问主体。由 transport 按连接的认证注入实现（同机的对端凭据、设备令牌）。
// ok 为 false 表示请求没有通过认证。
type Principals interface {
	PrincipalFrom(ctx context.Context) (principal domain.Principal, ok bool)
}

// PrincipalFunc 让普通函数满足 Principals。
type PrincipalFunc func(ctx context.Context) (domain.Principal, bool)

// PrincipalFrom 实现 Principals。
func (f PrincipalFunc) PrincipalFrom(ctx context.Context) (domain.Principal, bool) { return f(ctx) }

// Deps 是服务的依赖。Store 与 Principals 必须给出；其余可选。
type Deps struct {
	Store      *store.Store
	Principals Principals
	// Secrets 是 API Key 的存储；为 nil 时 SettingsService 的密钥方法返回 UNAVAILABLE。
	Secrets secrets.Store
	// IdentifyPeople 接到记忆生成的"识别人物"；为 nil 时 PeopleService.IdentifyPeople 返回 UNIMPLEMENTED。
	IdentifyPeople func(ctx context.Context) (amaiv1.IdentifyPeopleResult, error)
	// GenerationRunning 报告此刻是否正在运行记忆生成；为 nil 时按没有运行。
	GenerationRunning func() bool
	// SettingsChanged 在设置保存之后调用（例如让新的保留期限立即生效）。在请求的 goroutine 里调用，应尽快返回。
	SettingsChanged func(store.SettingsSnapshot)
	// Now 为 nil 时用 time.Now。
	Now func() time.Time
	// Logger 为 nil 时用 slog.Default()。
	Logger *slog.Logger
	// WatchInterval 是 WatchChanges 检查新变更的间隔；为 0 时取 500 毫秒。
	WatchInterval time.Duration

	// ChatGPT 是 Host 里唯一的 ChatGPT 会话（ModelAccountService）；为 nil 时那几个方法返回 UNAVAILABLE。
	ChatGPT *chatgptplan.Session
	// DetectClaudeCode 在 Host 所在机器上查找 Claude Code 并读取登录状态；为 nil 时用 DefaultClaudeCodeDetector（临时目录）。
	DetectClaudeCode func(ctx context.Context, configuredPath string) (agentmcp.Status, error)
	// ModelDependencies 是测试连接构造模型用的依赖；为 nil 时只有 Secrets 与 ChatGPT。
	ModelDependencies func() modelconfig.Dependencies
	// GenerationReport 给出 GetStatus 里记忆生成引擎的可用性与运行计数；为 nil（或 ok 为 false）时这几项不设置。
	GenerationReport func(ctx context.Context) (GenerationReport, bool)
	// AssistantStatus 给出按这份设置助手能不能用（GetSettings / UpdateSettings 的 assistant_status）；为 nil 时不设置。
	AssistantStatus func(ctx context.Context, settings store.HostSettings) *amaiv1.AssistantStatus
	// Backup 是 Host 启动配置里的备份目录与定时备份的缺省（设置表里没有设置过的项取它）。GetSettings 给出生效的取值。
	Backup BackupDefaults
}

// BackupDefaults 是启动配置给出的备份目录与定时备份的缺省策略。
type BackupDefaults struct {
	// Directory：备份目录；为空表示没有配置（定时与手动备份都不可用）。
	Directory string
	// Policy：设置表里没有设置过的项取的值；份数与间隔为 0 时取 store.DefaultBackupPolicy。
	Policy store.BackupPolicy
}

// GenerationReport 是记忆生成调度器的报告（StatusService.GetStatus 的 memory_generation 的后几项）。只有状态与数量。
type GenerationReport struct {
	Readiness           amaiv1.MemoryEngineReadiness
	AgentRuns           int
	FallbackRuns        int
	ConsecutiveFailures int
	LastRunAt           *time.Time
}

// server 是全部服务的实现，共用依赖。
type server struct {
	store      *store.Store
	principals Principals
	secrets    secrets.Store
	identify   func(ctx context.Context) (amaiv1.IdentifyPeopleResult, error)
	running    func() bool
	changed    func(store.SettingsSnapshot)
	now        func() time.Time
	log        *slog.Logger
	interval   time.Duration
	chatgpt    *chatgptplan.Session
	claudeCode func(ctx context.Context, configuredPath string) (agentmcp.Status, error)
	modelDeps  func() modelconfig.Dependencies
	report     func(ctx context.Context) (GenerationReport, bool)
	assistant  func(ctx context.Context, settings store.HostSettings) *amaiv1.AssistantStatus
	backup     BackupDefaults
}

func newServer(deps Deps) (*server, error) {
	if deps.Store == nil || deps.Principals == nil {
		return nil, errors.New("query: Store and Principals are required")
	}
	s := &server{
		store: deps.Store, principals: deps.Principals, secrets: deps.Secrets,
		identify: deps.IdentifyPeople, running: deps.GenerationRunning, changed: deps.SettingsChanged,
		now: deps.Now, log: deps.Logger, interval: deps.WatchInterval,
		chatgpt: deps.ChatGPT, claudeCode: deps.DetectClaudeCode, modelDeps: deps.ModelDependencies, report: deps.GenerationReport,
		assistant: deps.AssistantStatus, backup: deps.Backup,
	}
	if s.now == nil {
		s.now = time.Now
	}
	if s.log == nil {
		s.log = slog.Default()
	}
	if s.interval <= 0 {
		s.interval = 500 * time.Millisecond
	}
	return s, nil
}

// Register 把全部查询与管理服务、以及图像的 HTTP 端点挂到 mux 上。AssistantService 不在这里（由另一个包实现）。
// opts 是 connect 的处理器选项（拦截器、压缩、读写上限等），由 transport 统一给出。
func Register(mux *http.ServeMux, deps Deps, opts ...connect.HandlerOption) error {
	s, err := newServer(deps)
	if err != nil {
		return err
	}
	handlers := []func() (string, http.Handler){
		func() (string, http.Handler) {
			return amaiv1connect.NewObservationServiceHandler(observationService{s}, opts...)
		},
		func() (string, http.Handler) {
			return amaiv1connect.NewActivityServiceHandler(activityService{s}, opts...)
		},
		func() (string, http.Handler) { return amaiv1connect.NewMemoryServiceHandler(memoryService{s}, opts...) },
		func() (string, http.Handler) { return amaiv1connect.NewNoteServiceHandler(noteService{s}, opts...) },
		func() (string, http.Handler) {
			return amaiv1connect.NewEvidenceServiceHandler(evidenceService{s}, opts...)
		},
		func() (string, http.Handler) { return amaiv1connect.NewPeopleServiceHandler(peopleService{s}, opts...) },
		func() (string, http.Handler) {
			return amaiv1connect.NewPrivacyServiceHandler(privacyService{s}, opts...)
		},
		func() (string, http.Handler) {
			return amaiv1connect.NewSettingsServiceHandler(settingsService{s}, opts...)
		},
		func() (string, http.Handler) { return amaiv1connect.NewStatusServiceHandler(statusService{s}, opts...) },
		func() (string, http.Handler) { return amaiv1connect.NewExportServiceHandler(exportService{s}, opts...) },
		func() (string, http.Handler) {
			return amaiv1connect.NewModelAccountServiceHandler(modelAccountService{s}, opts...)
		},
	}
	for _, h := range handlers {
		path, handler := h()
		mux.Handle(path, handler)
	}
	mux.Handle("GET "+ImagePathPrefix+"{id}/image", imageHandler{s})
	return nil
}

// MARK: 主体

// principal 取出请求的主体；没有通过认证时 UNAUTHENTICATED。
func (s *server) principal(ctx context.Context) (domain.Principal, error) {
	p, ok := s.principals.PrincipalFrom(ctx)
	if !ok || !p.IsValid() {
		return domain.Principal{}, connect.NewError(connect.CodeUnauthenticated, errors.New("not authenticated"))
	}
	return p, nil
}

// owner 要求请求的主体是用户本人（写入与管理类方法）。
func (s *server) owner(ctx context.Context) error {
	p, err := s.principal(ctx)
	if err != nil {
		return err
	}
	if !p.IsOwner() {
		return connect.NewError(connect.CodePermissionDenied, errors.New("only the owner can call this method"))
	}
	return nil
}

// MARK: 错误

// fail 把存储层的错误映射成 connect 的错误码。说明只有类别、字段名与标识（domain.Error 的文字），不含内容；
// 不认识的错误只记类型，对外一律是 internal（底层错误的文字可能带 SQL 片段）。
func (s *server) fail(method string, err error) error {
	if err == nil {
		return nil
	}
	var ce *connect.Error
	if errors.As(err, &ce) {
		return err
	}
	switch {
	case errors.Is(err, context.Canceled):
		return connect.NewError(connect.CodeCanceled, errors.New("canceled"))
	case errors.Is(err, context.DeadlineExceeded):
		return connect.NewError(connect.CodeDeadlineExceeded, errors.New("deadline exceeded"))
	case errors.Is(err, domain.ErrNotFound), errors.Is(err, domain.ErrLinkTargetMissing):
		return connect.NewError(connect.CodeNotFound, publicError(err))
	case errors.Is(err, domain.ErrAccessDenied):
		return connect.NewError(connect.CodePermissionDenied, errors.New("access denied"))
	case errors.Is(err, domain.ErrInvalidGrant), errors.Is(err, domain.ErrInvalidWrite), errors.Is(err, store.ErrInvalidSettings):
		return connect.NewError(connect.CodeInvalidArgument, publicError(err))
	case errors.Is(err, domain.ErrUserProtected):
		return connect.NewError(connect.CodeFailedPrecondition, publicError(err))
	case errors.Is(err, store.ErrSettingsVersionConflict):
		return connect.NewError(connect.CodeAborted, errors.New("settings were changed by someone else; read them again"))
	case errors.Is(err, domain.ErrUnusable):
		return connect.NewError(connect.CodeUnavailable, errors.New("store unavailable"))
	case errors.Is(err, domain.ErrResidueNotCleared):
		return connect.NewError(connect.CodeInternal, publicError(err))
	}
	s.log.Error("query: request failed", "method", method, "error_type", errorType(err))
	return connect.NewError(connect.CodeInternal, errors.New("internal error"))
}

// publicError 只保留 domain.Error 的文字（标识、字段名与原因类别），去掉底层原因。
func publicError(err error) error {
	var de *domain.Error
	if errors.As(err, &de) {
		return errors.New(de.Error())
	}
	if errors.Is(err, store.ErrInvalidSettings) {
		return errors.New("invalid settings")
	}
	return errors.New("request failed")
}

// errorType 是最底层错误的类型名：日志里只记它，不记错误的文字（可能带 SQL 片段或标识之外的东西）。
func errorType(err error) string {
	for u := errors.Unwrap(err); u != nil; u = errors.Unwrap(err) {
		err = u
	}
	return fmt.Sprintf("%T", err)
}

func invalid(message string) error {
	return connect.NewError(connect.CodeInvalidArgument, errors.New(message))
}

func notFound(kind, id string) error {
	return connect.NewError(connect.CodeNotFound, errors.New(kind+" "+id+" not found"))
}

// readOne 处理按标识读取的结果：不存在与无权读取（domain.ErrAccessDenied）一律 NOT_FOUND。
func (s *server) readOne(method, kind, id string, found bool, err error) error {
	if err != nil {
		if errors.Is(err, domain.ErrAccessDenied) {
			return notFound(kind, id)
		}
		return s.fail(method, err)
	}
	if !found {
		return notFound(kind, id)
	}
	return nil
}

// MARK: 分页

// 游标是不透明的：base64url("o<偏移>")。Client 不得解析它。
const pageTokenPrefix = "o"

func encodePageToken(offset int) string {
	return base64.RawURLEncoding.EncodeToString([]byte(pageTokenPrefix + strconv.Itoa(offset)))
}

func decodePageToken(token string) (int, error) {
	if token == "" {
		return 0, nil
	}
	raw, err := base64.RawURLEncoding.DecodeString(token)
	if err != nil {
		return 0, invalid("page_token is malformed")
	}
	value, ok := strings.CutPrefix(string(raw), pageTokenPrefix)
	if !ok {
		return 0, invalid("page_token is malformed")
	}
	offset, err := strconv.Atoi(value)
	if err != nil || offset < 0 {
		return 0, invalid("page_token is malformed")
	}
	return offset, nil
}

// pageSize 把请求的每页条数规整到 [1, max]；0 取 fallback。
func pageSize(requested int32, fallback, maximum int) (int, error) {
	if requested < 0 {
		return 0, invalid("page_size must not be negative")
	}
	if requested == 0 {
		return fallback, nil
	}
	return min(int(requested), maximum), nil
}

// page 用"多取一条"判断是否还有下一页。
func page[T any](items []T, offset, size int) ([]T, string) {
	if len(items) > size {
		return items[:size], encodePageToken(offset + size)
	}
	return items, ""
}

func connectResponse[T any](msg *T) *connect.Response[T] { return connect.NewResponse(msg) }
