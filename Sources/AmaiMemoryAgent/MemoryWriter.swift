import AmaiAgent
import AmaiCore
import AmaiStore
import Foundation
import os

// MARK: - 结果

/// 写入被校验拒绝。`code` 进入审计记录，只能是稳定的短代码；`message` 交给模型，说明原因与怎么改。
/// `message` 里只有规则、上限、Amai 自己生成的标识与小节名，不回显被拒绝的文字。
public struct WriteRejection: Error, Sendable, Equatable {
    public let code: String
    public let message: String

    init(_ code: String, _ message: String) {
        self.code = code
        self.message = message
    }
}

/// 一次写入的结果。
public enum MemoryWriteOutcome: Sendable, Equatable {
    /// 已写入。`message` 告诉模型结果：标识、是新建还是并入了已有的一条、实际生效的等级。
    case accepted(target: WriteTarget, message: String)
    case rejected(target: WriteTarget, WriteRejection)

    public var isAccepted: Bool {
        if case .accepted = self { return true }
        return false
    }

    /// 工具的返回值。
    public var toolOutput: ToolOutput {
        switch self {
        case .accepted(let target, let message):
            .text(message, writeTarget: target)
        case .rejected(let target, let rejection):
            .failure("没有写入：\(rejection.message)", code: rejection.code, writeTarget: target)
        }
    }
}

/// 一次运行的范围。写入的作者、时间范围的边界、分类依据里的模型标识都取自它。
public struct RunScope: Sendable, Equatable {
    /// `agent_run.id`。必须已经 `beginRun`：审计记录按它入库。
    public let id: String
    public let mode: GenerationMode
    public let start: Date
    public let end: Date
    /// 执行器所用模型的标识（`AgentExecutor.modelIdentifier`），写进 `classify_content` 的分类依据。
    public let model: String

    public init(id: String, mode: GenerationMode, start: Date, end: Date, model: String) {
        self.id = id
        self.mode = mode
        self.start = start
        self.end = end
        self.model = model
    }
}

// MARK: - 写入意图

public struct ActivityDraft: Sendable, Equatable {
    /// 要更新的活动；nil 表示新建。
    public var id: String?
    /// 起止时间。nil 表示模型给的时间认不出来（由 `MemoryWriter` 拒绝并记入审计）。
    public var start: Date?
    public var end: Date?
    public var title: String
    public var summary: String
    /// 活动不再按主题分类（用户决定，2026-11-28）：Agent 的工具不再提供这一项，nil 时更新保持原值、新建记为 `other`。
    /// 给出时仍须是 `ActivityCategory` 之一（规则写的空闲时段用 `idle`）。
    public var category: String?
    /// nil：新建时为 closed，更新时保持原状。
    public var status: ActivityStatus?
    public var privacyLevel: Int
    public var evidence: [String]

    public init(
        id: String? = nil, start: Date?, end: Date?, title: String, summary: String = "", category: String? = nil,
        status: ActivityStatus? = nil, privacyLevel: Int, evidence: [String] = []
    ) {
        self.id = id
        self.start = start
        self.end = end
        self.title = title
        self.summary = summary
        self.category = category
        self.status = status
        self.privacyLevel = privacyLevel
        self.evidence = evidence
    }
}

/// Health / Finance 需要的声明与财务条目的结构化字段。
public struct MemoryFacts: Sendable, Equatable {
    /// 这条内容说的是谁：self | third_party | unclear。
    public var subject: String?
    public var amount: String?
    public var currency: String?
    public var date: String?
    /// transaction | as_of
    public var dateType: String?

    public init(subject: String? = nil, amount: String? = nil, currency: String? = nil, date: String? = nil, dateType: String? = nil) {
        self.subject = subject
        self.amount = amount
        self.currency = currency
        self.date = date
        self.dateType = dateType
    }

    var hasFinanceFields: Bool {
        [amount, currency, date, dateType].contains { !($0 ?? "").isEmpty }
    }
}

public struct MemoryDraft: Sendable, Equatable {
    public var category: String
    public var section: String
    public var text: String
    public var privacyLevel: Int
    public var evidence: [String]
    public var facts: MemoryFacts

    public init(category: String, section: String, text: String, privacyLevel: Int, evidence: [String], facts: MemoryFacts = MemoryFacts()) {
        self.category = category
        self.section = section
        self.text = text
        self.privacyLevel = privacyLevel
        self.evidence = evidence
        self.facts = facts
    }
}

public struct MemoryRevisionDraft: Sendable, Equatable {
    public var id: String
    /// nil 表示不改文字。
    public var text: String?
    /// nil 表示不换小节。
    public var section: String?
    public var privacyLevel: Int
    public var evidence: [String]
    public var facts: MemoryFacts

    public init(id: String, text: String? = nil, section: String? = nil, privacyLevel: Int, evidence: [String] = [], facts: MemoryFacts = MemoryFacts()) {
        self.id = id
        self.text = text
        self.section = section
        self.privacyLevel = privacyLevel
        self.evidence = evidence
        self.facts = facts
    }
}

public struct ClassificationItem: Sendable, Equatable {
    /// `b:123`，或 `o:<标识>`（这条感知数据的窗口元数据：应用与窗口标题）。
    public var ref: String
    public var level: Int

    public init(ref: String, level: Int) {
        self.ref = ref
        self.level = level
    }
}

// MARK: - MemoryWriter

/// 带校验的写入（方案 §5.4）：位于写入工具与存储层之间，一次运行一个实例。
///
/// 每个写入意图先过全部校验，通过后才调用存储层；不通过时返回原因代码与给模型看的说明，数据库没有任何改动，
/// 审计表里留下一条不含内容的记录。规则的出处、判定方式与阈值见 `MemoryPolicy`、`MemoryText` 与各检查处的注释。
///
/// 三件事由它保证，不依赖工具或模型自觉：
/// - **访问主体**：存储层的写入接口不带访问主体。所以每个被引用、被修改的对象都先带着这次运行的主体去读一遍——
///   读不到的证据不能引用，读不到的记忆与活动不能修改。
/// - **等级**：模型声明 L0–L3（2026-11-27 确认的分工：语义分级交给记忆生成的模型）。声明的等级作为下限交给存储层，
///   存储层再与关键证据的等级取高；模型给不出比证据更低的等级，写入后把实际生效的等级告诉它。
/// - **一次只有一个写入在进行，并且在提交点之前检查取消**：见 `perform`。
public actor MemoryWriter {
    let database: AmaiDatabase
    let run: RunScope
    let evidence: RunEvidenceIndex
    let language: MemoryLanguage
    let timeZone: TimeZone
    let policy: MemoryPolicy
    /// 写入结果里提示模型给引用的未分类内容块定级。读到的数据自动分类时（`RunReadClassifier`）不提示，避免模型重复做同一件事。
    let suggestsClassification: Bool
    let logger = AmaiLog.logger("memory-writer")

    var author: WriteAuthor { .agent(run: run.id) }

    // 一次运行内累计的状态。进程重启后重跑同一段时从零开始，所以它们只是"单次运行"的上限。
    /// 这次运行撤下 / 合并掉的记忆数，按分区。
    var removedByCategory: [String: Int] = [:]
    /// 各分区在这次运行第一次撤下 / 合并之前的有效条目数（防大量丢失的基数）。
    var removalBaseline: [String: Int] = [:]
    /// 这次运行新建的 Work 项目（规范化后的名称）。
    var newProjects: Set<String> = []
    /// 已有的 Work 项目：规范化后的名称 → 实际写法。第一次用到时读取。
    var workProjects: [String: String]?
    /// 这次运行新建的人物数。
    var newPeople = 0

    public private(set) var acceptedCount = 0
    public private(set) var rejectedCount = 0

    /// 测试用：刚过提交点时调用，用来验证"过了提交点之后被取消，写入照样完成"。正式代码不设置它。
    var afterCommitPoint: (@Sendable () async -> Void)?

    func setAfterCommitPoint(_ hook: (@Sendable () async -> Void)?) {
        afterCommitPoint = hook
    }

    // 写入一个一个进行。宿主也让工具串行，但它在工具超时后立即放开下一个调用，而超时的那次处理可能还没有结束；
    // 这里保证后一个写入等前一个真正结束（已提交或已放弃）之后才开始，"先查重、再写入"不会与另一次写入交错。
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init(
        database: AmaiDatabase, run: RunScope, evidence: RunEvidenceIndex,
        language: MemoryLanguage, timeZone: TimeZone = .current, policy: MemoryPolicy = MemoryPolicy(),
        suggestsClassification: Bool = true
    ) {
        self.suggestsClassification = suggestsClassification
        self.database = database
        self.run = run
        self.evidence = evidence
        self.language = language
        self.timeZone = timeZone
        self.policy = policy
    }

    /// 等正在进行的写入结束。运行收尾（写 `finishRun`）之前调用：宿主可能已经因为超时或取消返回，而最后一次写入还在提交。
    public func quiesce() async {
        await acquire()
        release()
    }

    private func acquire() async {
        if !busy {
            busy = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    private func release() {
        if waiters.isEmpty {
            busy = false
        } else {
            waiters.removeFirst().resume()
        }
    }

    // MARK: - 执行框架

    /// 校验通过之后要做的事。
    struct Plan: Sendable {
        /// 提交：调用存储层并给出结果。在不受取消影响的任务里运行，不访问 `MemoryWriter` 的状态。
        /// 存储层自己的拒绝（用户修改保护、墓碑、证据在校验之后被删除）在这里变成 `WriteRejection`。
        var commit: @Sendable () async throws -> Committed
    }

    struct Committed: Sendable {
        var target: WriteTarget
        var message: String
        var effects: [Effect] = []
    }

    /// 提交成功之后要记到这次运行的累计状态里的事。
    enum Effect: Sendable {
        case removed(category: String, count: Int)
        case workProject(name: String)
        case personCreated
    }

    /// 一次写入的完整过程：排队 → 校验 → **提交点** → 提交与审计。
    ///
    /// 宿主在工具超时或运行被取消时取消处理函数所在的任务，并且不等它返回（`BoundedCall`）。这里的约定是：
    /// - 提交点之前被取消：什么都不写，审计记为 `cancelled`，抛出取消。
    /// - 过了提交点：提交、审计、读回等级在一个不受取消影响的任务里做完——要么整次写入都生效，要么都没有，
    ///   审计表里的记录与实际结果一致（宿主那边记的可能是"超时，结果未知"，以审计表为准）。
    /// 每次进入校验的写入在审计表里恰好留下一条记录。
    func perform(_ target: WriteTarget, _ prepare: () async throws -> Plan) async throws -> MemoryWriteOutcome {
        await acquire()
        defer { release() }

        let plan: Plan
        do {
            plan = try await prepare()
            try Task.checkCancellation()
            // —— 提交点 ——
            await afterCommitPoint?()
        } catch let rejection as WriteRejection {
            return await reject(target, rejection)
        } catch StoreError.accessDenied {
            return await reject(target, WriteRejection("access_denied", "这次运行没有读取相关数据的授权，不能完成这次写入。不要重试。"))
        } catch is CancellationError {
            await audit(target, accepted: false, reason: "cancelled")
            throw CancellationError()
        } catch {
            await audit(target, accepted: false, reason: "internal_error")
            logger.error("write failed before commit kind=\(target.kind, privacy: .public) operation=\(target.operation, privacy: .public) error=\(String(describing: type(of: error)), privacy: .public)")
            throw error
        }

        let commit = plan.commit
        let database = database
        let runID = run.id
        // 不继承取消：过了提交点就做完。
        let result = await Task { () -> Result<Committed, any Error> in
            do {
                let committed = try await commit()
                await Self.record(
                    AgentRunWrite(targetKind: committed.target.kind, targetId: committed.target.id, operation: committed.target.operation, accepted: true),
                    runID: runID, database: database
                )
                return .success(committed)
            } catch {
                return .failure(error)
            }
        }.value

        switch result {
        case .success(let committed):
            for effect in committed.effects { apply(effect) }
            acceptedCount += 1
            logger.info("write accepted kind=\(committed.target.kind, privacy: .public) operation=\(committed.target.operation, privacy: .public)")
            return .accepted(target: committed.target, message: committed.message)
        case .failure(let rejection as WriteRejection):
            return await reject(target, rejection)
        case .failure(let error):
            await audit(target, accepted: false, reason: "internal_error")
            logger.error("write failed at commit kind=\(target.kind, privacy: .public) operation=\(target.operation, privacy: .public) error=\(String(describing: type(of: error)), privacy: .public)")
            throw error
        }
    }

    private func reject(_ target: WriteTarget, _ rejection: WriteRejection) async -> MemoryWriteOutcome {
        await audit(target, accepted: false, reason: rejection.code)
        rejectedCount += 1
        logger.info("write rejected kind=\(target.kind, privacy: .public) operation=\(target.operation, privacy: .public) code=\(rejection.code, privacy: .public)")
        return .rejected(target: target, rejection)
    }

    private func apply(_ effect: Effect) {
        switch effect {
        case .removed(let category, let count):
            removedByCategory[category, default: 0] += count
        case .workProject(let name):
            let key = MemoryText.normalize(name)
            if workProjects?[key] == nil {
                workProjects?[key] = name
                newProjects.insert(key)
            }
        case .personCreated:
            newPeople += 1
        }
    }

    private func audit(_ target: WriteTarget, accepted: Bool, reason: String?) async {
        let write = AgentRunWrite(
            targetKind: target.kind, targetId: target.id, operation: target.operation, accepted: accepted, rejectReason: reason
        )
        let database = database
        let runID = run.id
        // 审计不能因为这次调用已被取消而丢掉。
        await Task { await Self.record(write, runID: runID, database: database) }.value
    }

    /// 写一条审计记录。写不进去只记日志（类型名，不含内容）：审计失败不应让已经生效的写入看起来像失败。
    private static func record(_ write: AgentRunWrite, runID: String, database: AmaiDatabase) async {
        do {
            try await database.recordRunWrite(runId: runID, write)
        } catch {
            AmaiLog.logger("memory-writer").error("audit record failed error=\(String(describing: type(of: error)), privacy: .public)")
        }
    }

    /// 把存储层的拒绝变成给模型的说明。存储层的 `reason` 只含标识与原因，不含内容。
    static func translating<Value>(_ body: () async throws -> Value) async throws -> Value {
        do {
            return try await body()
        } catch StoreError.userProtected(let id, _) {
            throw WriteRejection("user_protected", userProtectedMessage(id: id))
        } catch StoreError.linkTargetMissing(let kind, _) {
            throw WriteRejection("evidence_not_found", "引用的证据（\(kind)）已经不存在，可能刚被删除。去掉它，或换成仍然存在的证据。")
        } catch StoreError.notFound(let kind, _) {
            throw WriteRejection("not_found", "要修改的对象（\(kind)）已经不存在。")
        } catch StoreError.invalidWrite(let reason) {
            throw WriteRejection("store_rejected", "存储层拒绝了这次写入：\(reason)。")
        }
    }

    static func userProtectedMessage(id: String) -> String {
        """
        [\(id)] 是用户亲手写的、改过的或确认过的，你不能改写、撤下或合并它。不要重试。\
        如果你认为它已经过时或与新证据矛盾，用 create_memory 另写一条说明新情况；\
        只想为它补充证据时，调用 update_memory 并且只给 id、privacy_level 与 evidence。
        """
    }

    // MARK: - 等级

    /// 模型声明的等级：必须在 L0–L3 之内。等级与分区无关（Health / Finance 同样可以是 L0、L1）。
    /// `category` 保留以兼容调用方，不参与判断。
    func declaredLevel(_ raw: Int, category: String? = nil) throws -> PrivacyLevel {
        guard policy.declarableLevels.contains(raw), let level = PrivacyLevel(rawValue: raw) else {
            throw WriteRejection("invalid_privacy_level", "privacy_level 必须是 0、1、2、3 之一。")
        }
        return level
    }

    static func floor(_ level: PrivacyLevel) -> PrivacyFloor {
        PrivacyFloor(level: level, unclassified: false)
    }

    /// 写入之后实际生效的等级说明。`stored` 是带着访问主体读回来的记录的等级：
    /// 外层 nil 表示这个主体已经读不到这条记录，内层 nil 表示记录没有等级。
    static func levelNote(declared: PrivacyLevel, stored: PrivacyLevel??) -> String {
        guard let visible = stored else {
            return "它的实际等级高于你可以读取的范围（引用的证据里有等级更高的内容），之后你读不到它。"
        }
        guard let effective = visible else {
            // 现在的存储层在关键证据未分类时不给等级；按 2026-11-27 的新规则改过之后不会再走到这里。
            return "它目前还没有等级：引用的关键证据尚未分类。用 classify_content 给这些证据定级。"
        }
        if effective == declared { return "等级 L\(effective.rawValue)。" }
        if effective > declared {
            return "实际生效的等级是 L\(effective.rawValue)，高于你声明的 L\(declared.rawValue)：引用的证据或原有内容的等级更高。"
        }
        return "等级保持 L\(effective.rawValue)：这次没有改动内容，你声明的 L\(declared.rawValue) 没有生效。"
    }

    func classificationHint(_ blocks: [Int64]) -> String {
        guard suggestsClassification, !blocks.isEmpty else { return "" }
        let listed = blocks.prefix(10).map { "b:\($0)" }.joined(separator: "、")
        return " 你引用的内容块里还没有等级的：\(listed)\(blocks.count > 10 ? " 等 \(blocks.count) 个" : "")。请用 classify_content 给它们定级。"
    }

    // MARK: - 文字

    /// 清理并检查一段要写入的文字：不得为空（除非允许）、不得有控制字符、不得超长、不得含凭据。
    func checkedText(_ raw: String, field: String, limit: Int, allowEmpty: Bool = false) throws -> String {
        let text = MemoryText.flatten(raw)
        if text.isEmpty {
            if allowEmpty { return text }
            throw WriteRejection("empty_text", "\(field) 不能为空。")
        }
        if MemoryText.hasForbiddenCharacters(text) {
            throw WriteRejection("invalid_text", "\(field) 里有控制字符或改变文字方向的不可见字符。去掉它们，只保留正常的文字。")
        }
        if text.count > limit {
            throw WriteRejection("text_too_long", "\(field) 过长：最多 \(limit) 个字符，现在是 \(text.count) 个。保留关键的名称、数字与结论，缩短后再写。")
        }
        if MemoryText.containsSecret(text) {
            throw WriteRejection("contains_secret", "\(field) 里有形似密码、密钥、令牌或银行卡号的内容。这类内容不得写入，去掉后再写。")
        }
        return text
    }

    /// 不得大段照抄证据原文。
    func checkNotCopied(_ text: String, field: String, from sources: [String]) throws {
        guard text.count >= policy.verbatimMinimumLength, !sources.isEmpty else { return }
        let fraction = MemoryText.verbatimFraction(of: text, in: sources, runLength: policy.verbatimRunLength)
        if fraction >= policy.verbatimFraction {
            throw WriteRejection(
                "copies_evidence",
                "\(field) 的大部分是从证据原文里逐字抄来的。记录应当是整理后的陈述：用自己的话概括，只保留必要的名称、数字与期限。"
            )
        }
    }

    // MARK: - 证据

    struct ResolvedEvidence: Sendable {
        var links: [LinkWrite] = []
        /// 被引用的原文：照抄判定用。
        var sourceTexts: [String] = []
        /// 证据涉及的应用，按出现顺序。
        var bundleIds: [String] = []
        /// 被引用的内容块里还没有等级的。
        var unclassifiedBlocks: [Int64] = []
        var activities: [ActivityRecord] = []
        /// 引用了屏幕内容（内容块或感知数据）。
        var citesScreen = false
        /// 引用的内容块里，在所在的感知数据中是输入框里的草稿（尚未发送 / 提交）的个数（辅助功能给出了输入框时才认得出）。
        var draftBlocks = 0

        var isEmpty: Bool { links.isEmpty }
    }

    /// 解析并核对模型给出的证据。**带着访问主体去读**：不存在与无权读取得到同一句话。
    ///
    /// - 感知数据（`o:`）：这个主体读得到；其中有它读不到的内容时不能整条引用（改为引用具体的内容块）。
    ///   整条引用会让派生数据继承整条的等级，包括模型没有看到的部分。
    /// - 内容块（`b:`）：必须先在这次运行里被确认过在哪条感知数据里（见 `RunEvidenceIndex`），并且此刻仍然读得到。
    ///   同时给出了它所在的感知数据时，那条感知数据只用来定位，关联只落在内容块上。
    /// - 活动（`a:`）：这个主体读得到。活动不能引用活动（存储层只允许 记忆 → 活动）。
    func resolveEvidence(
        _ raws: [String], as principal: AccessPrincipal, citingActivities: Bool
    ) async throws -> ResolvedEvidence {
        var refs: [EvidenceRef] = []
        for (position, raw) in raws.enumerated() {
            guard let ref = EvidenceRef(parsing: raw) else {
                throw WriteRejection(
                    "invalid_evidence_ref",
                    "evidence 的第 \(position + 1) 项不是合法的证据标识。写成 b:数字（内容块）、o:标识（感知数据）或 a:标识（活动记录），标识原样取自读取工具的结果。"
                )
            }
            if !refs.contains(ref) { refs.append(ref) }
        }

        var details: [String: ObservationDetail] = [:]
        func missing(_ ref: EvidenceRef) -> WriteRejection {
            WriteRejection("evidence_not_found", "证据 \(ref.label) 不存在，或者你无权读取它。只引用你在这次运行里通过读取工具看到的标识。")
        }

        var resolved = ResolvedEvidence()
        var citedObservations: [String] = []
        for case .observation(let id) in refs {
            guard let detail = try await loadObservation(id, as: principal, into: &details) else { throw missing(.observation(id)) }
            citedObservations.append(detail.id)
        }

        var anchoring = Set<String>()
        for case .block(let id) in refs {
            guard let observationID = await evidence.observation(containing: id) else {
                throw WriteRejection(
                    "evidence_unverified",
                    "无法确认内容块 b:\(id)：它不在这次运行已经核对过的感知数据里。把它所在的那条感知数据（get_observation 时用的 o:… 标识）一起写进 evidence。"
                )
            }
            guard let detail = try await loadObservation(observationID, as: principal, into: &details),
                  let block = (detail.blocks + detail.axBlocks).first(where: { $0.id == id })
            else {
                throw missing(.block(id))
            }
            anchoring.insert(detail.id)
            resolved.links.append(LinkWrite(.block(id)))
            resolved.sourceTexts.append(block.text)
            if block.privacyLevel == nil { resolved.unclassifiedBlocks.append(id) }
            if AttributionMarks.isDraft(block, in: detail) { resolved.draftBlocks += 1 }
            if let bundle = detail.bundleId, !resolved.bundleIds.contains(bundle) { resolved.bundleIds.append(bundle) }
            resolved.citesScreen = true
        }

        for id in citedObservations {
            guard let detail = details[id] else { continue }
            if let bundle = detail.bundleId, !resolved.bundleIds.contains(bundle) { resolved.bundleIds.append(bundle) }
            // 已经引用了其中的内容块：这条感知数据只是定位用的。
            if anchoring.contains(id) { continue }
            if detail.isPartial {
                throw WriteRejection(
                    "evidence_partially_hidden",
                    "感知数据 o:\(id) 里有你无权读取的内容，不能整条引用。改为引用其中你读到的具体内容块（b:…），并保留 o:\(id) 用来定位。"
                )
            }
            resolved.links.append(LinkWrite(.observation(id)))
            resolved.sourceTexts.append(contentsOf: (detail.blocks + detail.axBlocks).map(\.text))
            resolved.citesScreen = true
        }

        for case .activity(let id) in refs {
            guard citingActivities else {
                throw WriteRejection("evidence_kind_not_allowed", "活动记录不能引用另一条活动记录。活动的证据只能是内容块（b:…）或感知数据（o:…）。")
            }
            guard let activity = try await database.activity(id: id, as: principal) else { throw missing(.activity(id)) }
            if FallbackTimeline.isPlaceholder(activity) {
                throw WriteRejection(
                    "evidence_kind_not_allowed",
                    "[a:\(activity.id)] 是没有模型时自动生成的占位记录，不是证据。引用它背后的感知数据（o:…）或内容块（b:…）。"
                )
            }
            resolved.links.append(LinkWrite(.activity(activity.id)))
            resolved.activities.append(activity)
        }
        return resolved
    }

    /// 带着访问主体读一条感知数据（一次写入里同一条只读一次），并把其中可见的内容块记到 `RunEvidenceIndex`。
    func loadObservation(
        _ id: String, as principal: AccessPrincipal, into details: inout [String: ObservationDetail]
    ) async throws -> ObservationDetail? {
        if let known = details[id] { return known }
        guard let detail = try await database.observation(id: id, as: principal) else { return nil }
        // 模型可以写短标识（唯一前缀）：按它写的与完整标识都记下，之后按完整标识找得到。
        details[id] = detail
        details[detail.id] = detail
        await evidence.note(detail)
        return detail
    }
}
