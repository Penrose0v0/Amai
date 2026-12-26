package memorygen

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"golang.org/x/text/cases"
	"golang.org/x/text/language"
	"golang.org/x/text/unicode/norm"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
	"github.com/Penrose0v0/Amai/src/hub/internal/toolloop"
)

// MARK: - 结果

// WriteRejection 是写入被校验拒绝。Code 进入审计记录，只能是稳定的短代码；Message 交给模型，说明原因与怎么改。
// Message 里只有规则、上限、Amai 自己生成的标识与小节名，不回显被拒绝的文字。
// 对应 WriteRejection（MemoryWriter.swift:11-19）。
type WriteRejection struct {
	Code    string
	Message string
}

func (r *WriteRejection) Error() string { return "write rejected: " + r.Code }

func reject(code, message string) *WriteRejection {
	return &WriteRejection{Code: code, Message: message}
}

// WriteOutcome 是一次写入的结果。对应 MemoryWriteOutcome（MemoryWriter.swift:22-41）。
type WriteOutcome struct {
	// 已写入时：实际改动的对象；被拒绝时：这次调用想改动的对象。
	Target toolloop.WriteTarget
	// 已写入时给模型的说明：标识、是新建还是并入了已有的一条、实际生效的等级。
	Message string
	// 非 nil 表示被拒绝。
	Rejection *WriteRejection
}

// IsAccepted 报告这次写入是否生效。
func (o WriteOutcome) IsAccepted() bool { return o.Rejection == nil }

// ToolOutput 是工具的返回值（MemoryWriter.swift:33-40）。
func (o WriteOutcome) ToolOutput() toolloop.Output {
	target := o.Target
	if o.Rejection != nil {
		return toolloop.FailureOutput("没有写入："+o.Rejection.Message, o.Rejection.Code, &target)
	}
	return toolloop.TextOutput(o.Message, &target)
}

// MARK: - 写入意图

// ActivityDraft 对应 ActivityDraft（MemoryWriter.swift:64-94）。
type ActivityDraft struct {
	// 要更新的活动；nil 表示新建。
	ID *string
	// 起止时间。nil 表示模型给的时间认不出来（由 Writer 拒绝并记入审计）。
	Start *time.Time
	End   *time.Time
	Title string
	// 可以为空。
	Summary string
	// 活动不再按主题分类（用户决定，2026-11-28）：Agent 的工具不再提供这一项，nil 时更新保持原值、新建记为 other。
	// 给出时仍须是活动分类之一（规则写的空闲时段用 idle）。
	Category *string
	// 空：新建时为 closed，更新时保持原状。
	Status       store.ActivityStatus
	PrivacyLevel int
	Evidence     []string
	// 模型确认与这条活动同时进行、但是另一件事的已有活动（见 checkActivityDuplicate）。
	Alongside []string
}

// MemoryFacts 是 Health / Finance 需要的声明与财务条目的结构化字段。nil 表示没有给。
// 对应 MemoryFacts（MemoryWriter.swift:97-117）。
type MemoryFacts struct {
	// 这条内容说的是谁：self | third_party | unclear。
	Subject  *string
	Amount   *string
	Currency *string
	Date     *string
	// transaction | as_of
	DateType *string
}

func deref(value *string) string {
	if value == nil {
		return ""
	}
	return *value
}

// hasFinanceFields 对应 MemoryFacts.hasFinanceFields（MemoryWriter.swift:114-116）。
func (f MemoryFacts) hasFinanceFields() bool {
	return deref(f.Amount) != "" || deref(f.Currency) != "" || deref(f.Date) != "" || deref(f.DateType) != ""
}

// MemoryDraft 对应 MemoryDraft（MemoryWriter.swift:119-135）。
type MemoryDraft struct {
	Category     string
	Section      string
	Text         string
	PrivacyLevel int
	Evidence     []string
	Facts        MemoryFacts
}

// MemoryRevisionDraft 对应 MemoryRevisionDraft（MemoryWriter.swift:137-155）。
type MemoryRevisionDraft struct {
	ID string
	// nil 表示不改文字。
	Text *string
	// nil 表示不换小节。
	Section      *string
	PrivacyLevel int
	Evidence     []string
	Facts        MemoryFacts
}

// ClassificationItem 对应 ClassificationItem（MemoryWriter.swift:157-166）。
type ClassificationItem struct {
	// `b:123`，或 `o:<标识>`（这条感知数据的窗口元数据：应用与窗口标题）。
	Ref   string
	Level int
}

// MARK: - Writer

// WriterOptions 是创建 Writer 的参数。
type WriterOptions struct {
	Store    *store.Store
	Run      RunScope
	Evidence *RunEvidenceIndex
	Language Language
	// nil 按 time.Local。
	Location *time.Location
	Policy   Policy
	// 写入结果里提示模型给引用的未分类内容块定级；读到的数据自动分类时不提示。
	SuggestsClassification bool
	// 时钟；nil 按 time.Now。
	Now func() time.Time
	// 日志；nil 按 slog.Default()。
	Logger *slog.Logger
}

// Writer 是带校验的写入（方案 §5.4）：位于写入工具与存储层之间，一次运行一个实例。
// 对应 actor MemoryWriter（MemoryWriter.swift:181-595）。
//
// 每个写入意图先过全部校验，通过后才调用存储层；不通过时返回原因代码与给模型看的说明，数据库没有任何改动，
// 审计表里留下一条不含内容的记录。规则的出处、判定方式与阈值见 Policy、text.go 与各检查处的注释。
//
// 三件事由它保证，不依赖工具或模型自觉：
//   - **访问主体**：存储层的写入接口不带访问主体。所以每个被引用、被修改的对象都先带着这次运行的主体去读一遍——
//     读不到的证据不能引用，读不到的记忆与活动不能修改。
//   - **等级**：模型声明 L0–L3。声明的等级作为下限交给存储层，存储层再与关键证据的等级取高；
//     模型给不出比证据更低的等级，写入后把实际生效的等级告诉它。
//   - **一次只有一个写入在进行，并且在提交点之前检查取消**：见 perform。
//
// 并发：Swift 靠 actor 串行加上 busy / waiters 队列；这里是一把先到先得的锁（acquire / release），
// 贯穿"校验 → 提交点 → 提交 → 审计 → 更新累计状态"。同一个 Writer 的全部方法可以并发调用：
// 写入按到达的先后一个一个进行，"先查重、再写入"不会与同一个 Writer 上的另一次写入交错，
// 一次运行内的累计上限（新建项目、新建人物、撤下 / 合并）不会被并发的调用突破。
//
// 同一个数据库上的不同 Writer（例如定时运行与"识别人物"同时进行）之间还有一把按数据库共用的锁（storeWriteLock），
// 同样贯穿"校验 → 提交 → 审计"：不依赖调度器保证同时只有一个运行。Swift 由 `agentBusy` 在调度器里保证
// 两种运行互斥（审计 H.2）；Hub 上运行的来源更多，这里在本包里明确互斥，算法与判定不变。
// 用户在界面上的写入与运行并发时，存储层自己的保护（用户修改保护、墓碑、逐字节查重）在提交时仍然生效。
type Writer struct {
	database               *store.Store
	run                    RunScope
	evidence               *RunEvidenceIndex
	language               Language
	location               *time.Location
	policy                 Policy
	suggestsClassification bool
	clock                  func() time.Time
	logger                 *slog.Logger

	// 写入一个一个进行。宿主也让工具串行，但它在工具超时后立即放开下一个调用，而超时的那次处理可能还没有结束；
	// 这里保证后一个写入等前一个真正结束（已提交或已放弃）之后才开始（MemoryWriter.swift:216-255）。
	queue   sync.Mutex
	busy    bool
	waiters []chan struct{}

	// 以下状态只在持有写入锁（acquire 之后）时读写。
	// 一次运行内累计的状态。进程重启后重跑同一段时从零开始，所以它们只是"单次运行"的上限。
	// 这次运行撤下 / 合并掉的记忆数，按分区。
	removedByCategory map[string]int
	// 各分区在这次运行第一次撤下 / 合并之前的有效条目数（防大量丢失的基数）。
	removalBaseline map[string]int
	// 这次运行新建的 Work 项目（规范化后的名称）。
	newProjects map[string]bool
	// 已有的 Work 项目：规范化后的名称 → 实际写法。第一次用到时读取；nil 表示还没有读。
	workProjects map[string]string
	// 这次运行新建的人物数。
	newPeople int
	// 这次运行新建的活动的标识。
	newActivities map[string]bool

	accepted atomic.Int64
	rejected atomic.Int64

	// 测试用：刚过提交点时调用，用来验证"过了提交点之后被取消，写入照样完成"。正式代码不设置它。
	// 只在没有写入进行时设置（setAfterCommitPoint 会等）。
	afterCommitPoint func()
}

// NewWriter 创建一次运行的 Writer。
func NewWriter(options WriterOptions) *Writer {
	location := options.Location
	if location == nil {
		location = time.Local
	}
	clock := options.Now
	if clock == nil {
		clock = time.Now
	}
	logger := options.Logger
	if logger == nil {
		logger = slog.Default()
	}
	evidence := options.Evidence
	if evidence == nil {
		evidence = NewRunEvidenceIndex()
	}
	return &Writer{
		database: options.Store, run: options.Run, evidence: evidence, language: options.Language,
		location: location, policy: options.Policy, suggestsClassification: options.SuggestsClassification,
		clock: clock, logger: logger.With("component", "memory-writer"),
		removedByCategory: map[string]int{}, removalBaseline: map[string]int{}, newProjects: map[string]bool{},
	}
}

// author 是这次运行的写入者（MemoryWriter.swift:192）。
func (w *Writer) author() domain.WriteAuthor { return domain.AuthorAgent(w.run.ID) }

// AcceptedCount 是被接受的写入次数。
func (w *Writer) AcceptedCount() int { return int(w.accepted.Load()) }

// RejectedCount 是被拒绝的写入次数。
func (w *Writer) RejectedCount() int { return int(w.rejected.Load()) }

// Quiesce 等正在进行的写入结束（已提交或已放弃）。运行收尾（写 FinishRun）之前调用：
// 宿主可能已经因为超时或取消返回，而最后一次写入还在提交。对应 quiesce（MemoryWriter.swift:236-239）。
func (w *Writer) Quiesce() {
	w.acquire()
	w.release()
}

// setAfterCommitPoint 设置测试钩子（MemoryWriter.swift:212-214）。
func (w *Writer) setAfterCommitPoint(hook func()) {
	w.acquire()
	w.afterCommitPoint = hook
	w.release()
}

// acquire 排队取得写入锁：先到先得。不响应取消——排在后面的写入等前一个真正结束，再自己检查取消。
func (w *Writer) acquire() {
	w.queue.Lock()
	if !w.busy {
		w.busy = true
		w.queue.Unlock()
		return
	}
	turn := make(chan struct{})
	w.waiters = append(w.waiters, turn)
	w.queue.Unlock()
	<-turn
}

// release 把锁交给排在最前面的等待者；没有等待者时放开。
func (w *Writer) release() {
	w.queue.Lock()
	if len(w.waiters) == 0 {
		w.busy = false
		w.queue.Unlock()
		return
	}
	next := w.waiters[0]
	w.waiters = w.waiters[1:]
	w.queue.Unlock()
	close(next)
}

// storeWriteLocks：每个数据库一把写入锁，同一个数据库上的全部 Writer 共用（键是 *store.Store）。
// 条目不删除：一个进程里打开的数据库只有一两个。
var storeWriteLocks sync.Map

func storeWriteLock(database *store.Store) *sync.Mutex {
	lock, _ := storeWriteLocks.LoadOrStore(database, &sync.Mutex{})
	return lock.(*sync.Mutex)
}

// MARK: - 执行框架

// committed 是提交的结果（MemoryWriter.swift:266-270）。
type committed struct {
	target  toolloop.WriteTarget
	message string
	effects []effect
}

// effect 是提交成功之后要记到这次运行的累计状态里的事（MemoryWriter.swift:273-277）。
type effect struct {
	kind     effectKind
	category string
	count    int
	name     string
}

type effectKind int

const (
	effectRemoved effectKind = iota + 1
	effectWorkProject
	effectPersonCreated
)

// commitFunc 是校验通过之后要做的事：调用存储层并给出结果。ctx 不受这次调用的取消影响。
// 存储层自己的拒绝（用户修改保护、墓碑、证据在校验之后被删除）在这里变成 *WriteRejection。
// 对应 Plan.commit（MemoryWriter.swift:260-264）。
type commitFunc func(ctx context.Context) (committed, error)

// perform 是一次写入的完整过程：排队 → 校验 → **提交点** → 提交与审计。对应 perform（MemoryWriter.swift:286-339）。
//
// 宿主在工具超时或运行被取消时取消处理函数的 ctx，并且不等它返回（agent 包的 boundedCall）。这里的约定是：
//   - 提交点之前 ctx 被取消：什么都不写，审计记为 cancelled，返回 ctx 的错误。
//   - 过了提交点：提交、审计、读回等级用不受取消影响的 ctx 做完——要么整次写入都生效，要么都没有，
//     审计表里的记录与实际结果一致（宿主那边记的可能是"超时，结果未知"，以审计表为准）。
//
// 每次进入校验的写入在审计表里恰好留下一条记录。整个过程持有写入锁。
func (w *Writer) perform(
	ctx context.Context, target toolloop.WriteTarget, prepare func(ctx context.Context) (commitFunc, error),
) (WriteOutcome, error) {
	w.acquire()
	defer w.release()
	// 先排本 Writer 的队（先到先得），再取数据库的锁：顺序固定，不会死锁。
	shared := storeWriteLock(w.database)
	shared.Lock()
	defer shared.Unlock()
	// 提交、审计与读回等级不受取消影响。
	durable := context.WithoutCancel(ctx)

	commit, err := prepare(ctx)
	if err == nil {
		// Task.checkCancellation()
		err = ctx.Err()
	}
	if err != nil {
		var rejection *WriteRejection
		switch {
		case errors.As(err, &rejection):
			return w.reject(durable, target, rejection), nil
		case errors.Is(err, domain.ErrAccessDenied):
			return w.reject(durable, target, reject("access_denied", "这次运行没有读取相关数据的授权，不能完成这次写入。不要重试。")), nil
		case ctx.Err() != nil || errors.Is(err, context.Canceled) || errors.Is(err, context.DeadlineExceeded):
			// 存储层在 ctx 被取消时返回的错误（包着 ctx 的错误，或驱动的"被中断"）也算取消：什么都没有写。
			w.audit(durable, target, false, "cancelled")
			if cause := ctx.Err(); cause != nil {
				return WriteOutcome{}, cause
			}
			return WriteOutcome{}, err
		default:
			w.audit(durable, target, false, "internal_error")
			w.logger.Error("write failed before commit",
				"kind", target.Kind, "operation", target.Operation, "error", fmt.Sprintf("%T", err))
			return WriteOutcome{}, err
		}
	}
	// —— 提交点 ——
	if w.afterCommitPoint != nil {
		w.afterCommitPoint()
	}

	// 不继承取消：过了提交点就做完。
	result, err := commit(durable)
	if err != nil {
		var rejection *WriteRejection
		if errors.As(err, &rejection) {
			return w.reject(durable, target, rejection), nil
		}
		w.audit(durable, target, false, "internal_error")
		w.logger.Error("write failed at commit",
			"kind", target.Kind, "operation", target.Operation, "error", fmt.Sprintf("%T", err))
		return WriteOutcome{}, err
	}
	w.record(durable, result.target, true, "")
	for _, e := range result.effects {
		w.apply(e)
	}
	w.accepted.Add(1)
	w.logger.Info("write accepted", "kind", result.target.Kind, "operation", result.target.Operation)
	return WriteOutcome{Target: result.target, Message: result.message}, nil
}

func (w *Writer) reject(ctx context.Context, target toolloop.WriteTarget, rejection *WriteRejection) WriteOutcome {
	w.audit(ctx, target, false, rejection.Code)
	w.rejected.Add(1)
	w.logger.Info("write rejected", "kind", target.Kind, "operation", target.Operation, "code", rejection.Code)
	return WriteOutcome{Target: target, Rejection: rejection}
}

// apply 把一次提交的结果记进累计状态（MemoryWriter.swift:348-361）。
func (w *Writer) apply(e effect) {
	switch e.kind {
	case effectRemoved:
		w.removedByCategory[e.category] += e.count
	case effectWorkProject:
		key := projectKey(e.name)
		// Swift：`workProjects?[key] == nil` 在还没有读过已有项目时也成立。
		if _, known := w.workProjects[key]; !known {
			if w.workProjects != nil {
				w.workProjects[key] = e.name
			}
			w.newProjects[key] = true
		}
	case effectPersonCreated:
		w.newPeople++
	}
}

// audit 记一条被拒绝（或被取消、出错）的写入（MemoryWriter.swift:363-371）。
func (w *Writer) audit(ctx context.Context, target toolloop.WriteTarget, accepted bool, reason string) {
	w.record(ctx, target, accepted, reason)
}

// record 写一条审计记录。写不进去只记日志（类型名，不含内容）：审计失败不应让已经生效的写入看起来像失败。
// 对应 record（MemoryWriter.swift:374-380）。ctx 必须不受这次调用的取消影响。
func (w *Writer) record(ctx context.Context, target toolloop.WriteTarget, accepted bool, reason string) {
	write := store.AgentRunWrite{TargetKind: target.Kind, Operation: target.Operation, Accepted: accepted}
	if target.ID != "" {
		id := target.ID
		write.TargetID = &id
	}
	if reason != "" {
		write.RejectReason = &reason
	}
	if err := w.database.RecordRunWrite(ctx, w.run.ID, write, w.clock()); err != nil {
		w.logger.Error("audit record failed", "error", fmt.Sprintf("%T", err))
	}
}

// translating 把存储层的拒绝变成给模型的说明。存储层的 Reason 只含标识与原因，不含内容。
// 对应 translating（MemoryWriter.swift:383-395）；其余的错误原样返回。
func translating(err error) error {
	var storeError *domain.Error
	if err == nil || !errors.As(err, &storeError) {
		return err
	}
	switch storeError.Kind {
	case domain.KindUserProtected:
		return reject("user_protected", userProtectedMessage(storeError.ID))
	case domain.KindLinkTargetMissing:
		return reject("evidence_not_found", "引用的证据（"+storeError.RecordKind+"）已经不存在，可能刚被删除。去掉它，或换成仍然存在的证据。")
	case domain.KindNotFound:
		return reject("not_found", "要修改的对象（"+storeError.RecordKind+"）已经不存在。")
	case domain.KindInvalidWrite:
		return reject("store_rejected", "存储层拒绝了这次写入："+storeError.Reason+"。")
	default:
		return err
	}
}

// userProtectedMessage 对应 userProtectedMessage（MemoryWriter.swift:397-403）。
func userProtectedMessage(id string) string {
	return "[" + id + "] 是用户亲手写的、改过的或确认过的，你不能改写、撤下或合并它。不要重试。如果你认为它已经过时或与新证据矛盾，用 create_memory 另写一条说明新情况；只想为它补充证据时，调用 update_memory 并且只给 id、privacy_level 与 evidence。"
}

// MARK: - 等级

// declaredLevel 检查模型声明的等级：必须在 L0–L3 之内。等级与分区无关（Health / Finance 同样可以是 L0、L1）。
// 对应 declaredLevel（MemoryWriter.swift:409-414）。
func (w *Writer) declaredLevel(raw int) (domain.PrivacyLevel, error) {
	level, valid := domain.LevelFromInt(int64(raw))
	if raw < w.policy.MinDeclarableLevel || raw > w.policy.MaxDeclarableLevel || !valid {
		return 0, reject("invalid_privacy_level", "privacy_level 必须是 0、1、2、3 之一。")
	}
	return level, nil
}

// floorPrivacy 把声明的等级作为下限（MemoryWriter.swift:416-418）。
func floorPrivacy(level domain.PrivacyLevel) store.DerivedPrivacy {
	return store.InheritedPrivacy(store.Floor(level))
}

// levelNote 是写入之后实际生效的等级说明。visible 为 false 表示这个主体已经读不到这条记录；
// stored 为 nil 表示记录没有等级。对应 levelNote（MemoryWriter.swift:422-435）。
func levelNote(declared domain.PrivacyLevel, visible bool, stored *domain.PrivacyLevel) string {
	if !visible {
		return "它的实际等级高于你可以读取的范围（引用的证据里有等级更高的内容），之后你读不到它。"
	}
	if stored == nil {
		// 现在的存储层在关键证据未分类时不给等级；按 2026-11-27 的新规则改过之后不会再走到这里。
		return "它目前还没有等级：引用的关键证据尚未分类。用 classify_content 给这些证据定级。"
	}
	effective := *stored
	if effective == declared {
		return "等级 L" + levelDigit(effective) + "。"
	}
	if effective > declared {
		return "实际生效的等级是 L" + levelDigit(effective) + "，高于你声明的 L" + levelDigit(declared) + "：引用的证据或原有内容的等级更高。"
	}
	return "等级保持 L" + levelDigit(effective) + "：这次没有改动内容，你声明的 L" + levelDigit(declared) + " 没有生效。"
}

func levelDigit(level domain.PrivacyLevel) string { return strconv.Itoa(int(level)) }

// classificationHint 对应 classificationHint（MemoryWriter.swift:437-441）。
func (w *Writer) classificationHint(blocks []int64) string {
	if !w.suggestsClassification || len(blocks) == 0 {
		return ""
	}
	shown := blocks
	if len(shown) > 10 {
		shown = shown[:10]
	}
	labels := make([]string, len(shown))
	for i, id := range shown {
		labels[i] = "b:" + strconv.FormatInt(id, 10)
	}
	more := ""
	if len(blocks) > 10 {
		more = " 等 " + strconv.Itoa(len(blocks)) + " 个"
	}
	return " 你引用的内容块里还没有等级的：" + strings.Join(labels, "、") + more + "。请用 classify_content 给它们定级。"
}

// MARK: - 文字

// checkedText 清理并检查一段要写入的文字：不得为空（除非允许）、不得有控制字符、不得超长、不得含凭据。
// 对应 checkedText（MemoryWriter.swift:446-462）。
func (w *Writer) checkedText(raw, field string, limit int, allowEmpty bool) (string, error) {
	text := FlattenText(raw)
	if text == "" {
		if allowEmpty {
			return text, nil
		}
		return "", reject("empty_text", field+" 不能为空。")
	}
	if HasForbiddenCharacters(text) {
		return "", reject("invalid_text", field+" 里有控制字符或改变文字方向的不可见字符。去掉它们，只保留正常的文字。")
	}
	if count := CharacterCount(text); count > limit {
		return "", reject("text_too_long", field+" 过长：最多 "+strconv.Itoa(limit)+" 个字符，现在是 "+strconv.Itoa(count)+" 个。保留关键的名称、数字与结论，缩短后再写。")
	}
	if ContainsSecret(text) {
		return "", reject("contains_secret", field+" 里有形似密码、密钥、令牌或银行卡号的内容。这类内容不得写入，去掉后再写。")
	}
	return text, nil
}

// checkNotCopied：不得大段照抄证据原文。对应 checkNotCopied（MemoryWriter.swift:465-474）。
func (w *Writer) checkNotCopied(text, field string, sources []string) error {
	if CharacterCount(text) < w.policy.VerbatimMinimumLength || len(sources) == 0 {
		return nil
	}
	if VerbatimFraction(text, sources, w.policy.VerbatimRunLength) >= w.policy.VerbatimFraction {
		return reject(
			"copies_evidence",
			field+" 的大部分是从证据原文里逐字抄来的。记录应当是整理后的陈述：用自己的话概括，只保留必要的名称、数字与期限。",
		)
	}
	return nil
}

// MARK: - 与 Swift 的值语义对齐的小工具

func (w *Writer) now() time.Time { return w.clock() }

// unixSeconds 是一个时刻的秒数（浮点），与存储层保存时间的换算相同。
// Swift 的 Date 就是一个 Double，入库、读回都不变；Go 的 time.Time 精确到纳秒，入库再读回会落到最近的浮点数上。
// 所以凡是把"运行范围"与"读回来的活动时间"放在一起比较的地方都换成这个秒数再比，结果与 Swift 相同。
func unixSeconds(t time.Time) float64 {
	return float64(t.Unix()) + float64(t.Nanosecond())/1e9
}

// swiftEqual 对应 Swift 的 String ==：按 Unicode 规范等价比较（预组合与分解的写法算相同）。
func swiftEqual(a, b string) bool {
	if a == b {
		return true
	}
	// 两边都是 ASCII 时没有别的等价写法。只有一边是 ASCII 时仍要规范化：有的字符分解后就是 ASCII（U+212A KELVIN SIGN → K）。
	if isASCII(a) && isASCII(b) {
		return false
	}
	return norm.NFD.String(a) == norm.NFD.String(b)
}

func isASCII(s string) bool {
	for i := 0; i < len(s); i++ {
		if s[i] >= 0x80 {
			return false
		}
	}
	return true
}

// swiftUppercased 对应 String.uppercased()：不依赖区域设置的完整大写映射（ß → SS）。
func swiftUppercased(s string) string {
	if isASCII(s) {
		return strings.ToUpper(s)
	}
	return cases.Upper(language.Und).String(s)
}

// hasCharacterPrefix 对应 String.hasPrefix：按字符（字形簇）比较，前缀的最后一个字符后面紧跟组合符号时不算。
func hasCharacterPrefix(s, prefix string) bool {
	if !strings.HasPrefix(s, prefix) {
		return false
	}
	want := characters(prefix)
	got := characters(s)
	if len(got) < len(want) {
		return false
	}
	for i := range want {
		if got[i] != want[i] {
			return false
		}
	}
	return true
}

// hasCharacterSuffix 对应 String.hasSuffix（按字符比较）。
func hasCharacterSuffix(s, suffix string) bool {
	if !strings.HasSuffix(s, suffix) {
		return false
	}
	want := characters(suffix)
	got := characters(s)
	if len(got) < len(want) {
		return false
	}
	for i := range want {
		if got[len(got)-len(want)+i] != want[i] {
			return false
		}
	}
	return true
}

// dropCharacters 去掉开头的 first 个与结尾的 last 个字符（String.dropFirst / dropLast）。
func dropCharacters(s string, first, last int) string {
	chars := characters(s)
	if first+last >= len(chars) {
		return ""
	}
	return strings.Join(chars[first:len(chars)-last], "")
}

// projectKey 是 Work 项目名比较用的键：规范化（只留字母与数字、转小写），再统一成 NFC——
// Swift 的字典按规范等价比较键。
func projectKey(name string) string {
	key := NormalizeText(name)
	if isASCII(key) {
		return key
	}
	return norm.NFC.String(key)
}
