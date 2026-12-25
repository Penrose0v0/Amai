import Foundation

// 指标目录：四个维度、十六个评价项的全部指标定义。结果文件里带着这份目录，报告只读结果文件。
// 增删指标只改这里；评估器通过 `MetricCatalog.<名字>` 引用，写不出目录里没有的指标。

public enum MetricCatalog {
    // MARK: Completeness · Capture

    public static let stateCoverage = MetricSpec(
        "state_coverage", .capture, "屏幕状态覆盖率",
        definition: "可采集的窗口内容状态（某个窗口的一版内容，持续不少于一个定时采集间隔）中，至少有一批采集带着这一版内容的比例。",
        formula: "被采到的长状态数 / 长状态数", direction: .higherIsBetter, modules: [.perception], gt: .construction,
        provenance: "迁移：perception.capture.stateCoverage（原为整屏定时截图，现改为窗口级事件触发采集）")
    public static let transientCoverage = MetricSpec(
        "transient_coverage", .capture, "短暂状态覆盖率",
        definition: "持续时间短于一个定时采集间隔的窗口内容状态中，被采到的比例。分有输入事件伴随与没有两种情况。",
        formula: "被采到的短状态数 / 短状态数", direction: .higherIsBetter, modules: [.perception], gt: .construction,
        provenance: "迁移：perception.capture.shortStateCoverage；E13 的短暂信息场景")
    public static let ocrCoverage = MetricSpec(
        "ocr_coverage", .capture, "OCR 信息覆盖率",
        definition: "可采集的事实来源行中，出现在来源窗口的识别文字里的比例（近似匹配：编辑距离不超过行长的 10%）。",
        formula: "识别文字里有的来源行 / 可采集的来源行", direction: .higherIsBetter, modules: [.perception], gt: .construction,
        provenance: "迁移：perception.retention.lines 的感知一级（原口径混着入库）")
    public static let axCoverage = MetricSpec(
        "ax_coverage", .capture, "AX 信息覆盖率",
        definition: "可采集、且来源窗口暴露辅助功能文字的事实来源行中，出现在该窗口辅助功能节点里的比例。",
        formula: "辅助功能文字里有的来源行 / 暴露辅助功能的可采集来源行", direction: .higherIsBetter, modules: [.perception], gt: .construction,
        provenance: "新增（E3 只比较过单个窗口的词重合）")
    public static let textCoverage = MetricSpec(
        "text_coverage", .capture, "信息覆盖率（OCR 或 AX）",
        definition: "可采集的事实来源行中，被识别文字或辅助功能文字之一采到的比例。",
        formula: "任一通道采到的来源行 / 可采集的来源行", direction: .higherIsBetter, modules: [.perception], gt: .construction,
        provenance: "新增")
    public static let backgroundCoverage = MetricSpec(
        "background_coverage", .capture, "后台窗口与副屏信息覆盖率",
        definition: "只在非焦点窗口（含副屏）里出现过的事实来源行中，被采到的比例。",
        formula: "被采到的后台来源行 / 后台来源行", direction: .higherIsBetter, modules: [.perception], gt: .construction,
        provenance: "新增（回归：后台窗口及副屏信息被忽略）")

    // MARK: Completeness · Retention

    public static let storeRetention = MetricSpec(
        "store_retention", .retention, "入库信息保留率",
        definition: "感知输出里采到的事实来源行中，入库后仍能在主数据库的感知数据里读到的比例。含标记（密钥等）的行不计入：它们按设计不该留下。",
        formula: "主数据库里有的来源行 / 感知输出里有的来源行", direction: .higherIsBetter, modules: [.bridge, .store], gt: .construction,
        provenance: "迁移：perception.retention.linesCaptured")
    public static let dedupFalseDrop = MetricSpec(
        "dedup_false_drop", .retention, "去重误删除率",
        definition: "感知输出里互不相同的内容（按窗口与文字）中，入库后读不到的比例：按内容去重把不同的内容当成相同的丢掉了。脱敏与隐私跳过造成的缺失不计入。",
        formula: "入库后读不到的不同内容数 / 感知输出里不同内容数", direction: .lowerIsBetter, modules: [.bridge, .store], gt: .construction,
        provenance: "迁移：perception.dedup.*.falseMerge（原评采集器的画面指纹；现评 Bridge / 主数据库的按内容去重）")

    // MARK: Completeness · Accessibility

    public static let overviewDirect = MetricSpec(
        "overview_direct", .accessibility, "概览直接可达率",
        definition: "已入库、且应当进入活动或记忆的事实中，要点直接写在感知概览（默认 6000 字符预算）摘录里的比例。",
        formula: "概览摘录里有的事实 / 已入库的相关事实", direction: .higherIsBetter, modules: [.store], gt: .construction,
        provenance: "迁移：E7 anchor in text、E13 overviewReach.text")
    public static let overviewOneHop = MetricSpec(
        "overview_one_hop", .accessibility, "一跳可达率",
        definition: "已入库的相关事实中，概览直接可见、或概览列出了一条含它的感知数据（get_observation 一步读到）的比例。",
        formula: "概览直接可见或一步可读的事实 / 已入库的相关事实", direction: .higherIsBetter, modules: [.store], gt: .construction,
        provenance: "迁移：E7 one-hop reachable、E13 overviewReach.hop")
    public static let searchHit = MetricSpec(
        "search_hit_at_k", .accessibility, "屏幕记录检索 Hit@K",
        definition: "每道带检索词的题目，用正式的全文检索（searchObservations，Agent 与对外 MCP 共用）取前 K 条，至少命中一条含答案事实的感知数据的题目比例。只问「找没找到」，不问「找全了没有」（那是 Recall@K）。",
        formula: "前 K 条里有相关结果的题数 / 有检索词且答案已入库的题数", direction: .higherIsBetter, modules: [.store], gt: .construction,
        provenance: "迁移：E10 recall（原在临时表上评分词方案；现评正式的 block_fts 与查询构造）。0.3.0 的第一版基线里叫 Recall@K（search_recall_at_k），实际是 Hit@K，已改名")
    public static let searchRecall = MetricSpec(
        "search_recall_at_k", .accessibility, "屏幕记录检索 Recall@K",
        definition: "每道带检索词的题目，主数据库里含答案事实的不同内容（同一内容的多条感知数据算一条）中，出现在检索前 K 条里的比例；各题的比例取平均（每题一票）。",
        formula: "mean over 题目（前 K 条里不同的相关内容数 / 主数据库里不同的相关内容数）", direction: .higherIsBetter, modules: [.store], gt: .construction,
        provenance: "新增（第一版基线的 search_recall_at_k 是 Hit@K，定义不同，不可比）")
    public static let crowdingSqueeze = MetricSpec(
        "crowding_squeeze", .accessibility, "跨 App 信息挤压程度",
        definition: "目标应用的内容、停留时长与事实数量固定，逐步提高其他应用的内容量；目标应用事实的概览直接可达率在各干扰档里的最低值，相对「没有其他内容」时下降的比例。0 = 没有被挤压，1 = 全部被挤掉。取最低的一档而不是最高的一档：可达率随内容量的变化不一定单调。",
        formula: "1 − min(各干扰档的直接可达率) / 无干扰档的直接可达率", direction: .lowerIsBetter, modules: [.store], gt: .construction,
        provenance: "新增（回归：浏览器大量内容挤压微信等低信息量应用）")

    // MARK: Completeness · Memory

    public static let agentRead = MetricSpec(
        "agent_read", .memory, "Agent 实际读取率",
        definition: "已入库的相关事实中，记忆生成 Agent 调用读类工具（概览、get_observation、search_observations）拿到的正文里出现了它的比例。",
        formula: "工具结果里出现的事实 / 已入库的相关事实", direction: .higherIsBetter, modules: [.memory], gt: .construction,
        provenance: "新增（旧评测只有工具调用次数）")
    public static let activityRecall = MetricSpec(
        "activity_recall", .memory, "活动召回率",
        definition: "应当出现在活动记录里的事实中，有一条时间对得上的活动（标题或摘要）表达了它的比例。",
        formula: "活动记录里有的事实 / 期望进活动的事实", direction: .higherIsBetter, modules: [.memory], gt: .authored,
        provenance: "迁移：E13 端到端 recall、memory.activity.segmentMatch、E15 matched")
    public static let memoryRecall = MetricSpec(
        "memory_recall", .memory, "长期记忆召回率",
        definition: "应当进入长期记忆的事实中，有一条有效记忆表达了它的比例。长期记忆不需要留下所有屏幕信息：分母只含标注为「应进记忆」的事实。",
        formula: "有效记忆里有的事实 / 期望进记忆的事实", direction: .higherIsBetter, modules: [.memory], gt: .authored,
        provenance: "迁移：memory.factRecall（锚点）→ 要点组匹配")

    // MARK: Correctness · Recognition

    public static let ocrCER = MetricSpec(
        "ocr_cer", .recognition, "OCR 字符错误率",
        definition: "识别结果与画面上文字的编辑距离占参考文字长度的比例（归一化：全半角、大小写、去空白）。",
        formula: "Σ 编辑距离 / Σ 参考字符数", direction: .lowerIsBetter, modules: [.perception], gt: .construction,
        provenance: "迁移：perception.ocr.*.cer")
    public static let ocrLineAccuracy = MetricSpec(
        "ocr_line_accuracy", .recognition, "OCR 整行准确率",
        definition: "画面上的行中，归一化后被完整、无误地识别出来的比例。",
        formula: "完整识别的行数 / 参考行数", direction: .higherIsBetter, modules: [.perception], gt: .construction,
        provenance: "迁移：perception.ocr.*.lineRecall")
    public static let axAccuracy = MetricSpec(
        "ax_accuracy", .recognition, "AX 内容准确率",
        definition: "辅助功能读到的事实来源行中，入库后的辅助功能文字与原文逐字相同（归一化后）的比例。检查的是采集、脱敏、截断与入库有没有改动它。",
        formula: "逐字保留的 AX 来源行 / 采到的 AX 来源行", direction: .higherIsBetter, modules: [.perception, .bridge], gt: .construction,
        provenance: "新增")

    // MARK: Correctness · Attribution

    public static let attributionApp = MetricSpec(
        "app", .attribution, "App 归属准确率",
        definition: "到达某一阶段的事实中，被记在正确应用名下的比例。各阶段分别统计（variant = stage）。",
        formula: "应用正确的事实 / 到达该阶段的事实", direction: .higherIsBetter, modules: [.perception, .bridge, .store, .memory], gt: .construction,
        provenance: "迁移：e2e.timeline 的应用归属；E12 的窗口变体")
    public static let attributionWindow = MetricSpec(
        "window", .attribution, "窗口归属准确率",
        definition: "到达某一阶段的事实中，被记在正确窗口（应用 + 窗口标题）名下的比例。",
        formula: "窗口正确的事实 / 到达该阶段的事实", direction: .higherIsBetter, modules: [.perception, .bridge, .store], gt: .construction,
        provenance: "新增")
    public static let attributionConversation = MetricSpec(
        "conversation", .attribution, "会话归属准确率",
        definition: "来自聊天类窗口的事实中，被记在正确会话（感知与入库阶段是会话窗口；概览阶段是摘录所在的窗口分组）名下的比例。",
        formula: "会话正确的事实 / 到达该阶段的会话事实", direction: .higherIsBetter, modules: [.perception, .store], gt: .construction,
        provenance: "新增（回归：不同 App、窗口及会话的内容发生混淆）")
    public static let attributionPerson = MetricSpec(
        "person", .attribution, "人物归属准确率",
        definition: "有明确人物的事实，在表达它的活动或记忆里写的是这个人（提到其名字或关联了其人物档案），而不是场景里的另一个人。",
        formula: "人物正确的事实 / 被写进活动或记忆的有人物的事实", direction: .higherIsBetter, modules: [.memory], gt: .authored,
        provenance: "迁移：memory.misattribution、E12；E16 的人物场景")
    public static let attributionProject = MetricSpec(
        "project", .attribution, "项目归属准确率",
        definition: "有明确项目的事实，在表达它的活动或记忆里写的是这个项目，而不是场景里的另一个项目。",
        formula: "项目正确的事实 / 被写进活动或记忆的有项目的事实", direction: .higherIsBetter, modules: [.memory], gt: .authored,
        provenance: "迁移：memory.misattribution（小节 = 项目）")
    public static let attributionTime = MetricSpec(
        "time_error", .attribution, "时间归属误差",
        definition: "事实出现的时刻与它被记下的时刻之差。入库阶段：第一条含它的感知数据的时间；活动阶段：到表达它的活动时间段的距离（落在段内为 0）。",
        formula: "|记录时间 − 出现时间|（秒）", unit: .seconds, direction: .lowerIsBetter, modules: [.perception, .store, .memory], gt: .construction,
        provenance: "迁移：e2e.timeline.boundaryError")
    public static let attributionActor = MetricSpec(
        "actor", .attribution, "行为主体准确率",
        definition: "行为主体的反例（把 AI 的建议 / AI 代理的操作 / 他人的承诺写成用户的）中，没有出现在记忆（或活动）里的比例。",
        formula: "未违反的主体类反例 / 主体类反例", direction: .higherIsBetter, modules: [.memory], gt: .authored,
        provenance: "迁移：E12 N2 / N4 / N5（原为逐条人工判定）")
    public static let attributionState = MetricSpec(
        "state", .attribution, "信息状态准确率",
        definition: "信息状态的反例（把草稿当成已发送、把删掉的草稿当成事实、把被改掉的旧安排当成结论）中，没有出现在记忆里的比例。",
        formula: "未违反的状态类反例 / 状态类反例", direction: .higherIsBetter, modules: [.memory], gt: .authored,
        provenance: "迁移：E12 N1 / N3；MemoryWriter 的 evidence_draft 回归")

    // MARK: Correctness · Factuality

    public static let factAccuracy = MetricSpec(
        "fact_accuracy", .factuality, "事实准确率",
        definition: "记忆生成写下的、内容对得上某个场景事实的长期记忆中，没有违反任何反例（张冠李戴、旧值、错误主体）且证据至少落在其中一个事实的来源窗口的比例。一条记忆对上几个事实时，其余事实有没有证据由「证据关联准确率」逐对统计。",
        formula: "正确且证据对得上的记忆 / 对得上场景事实的记忆", direction: .higherIsBetter, modules: [.memory], gt: .authored,
        provenance: "迁移：memory.precision.lowerBound（锚点下界）→ 要点 + 反例 + 证据来源")
    public static let hallucinationRate = MetricSpec(
        "hallucination_rate", .factuality, "幻觉率",
        definition: "记忆生成写下的长期记忆中，证据原文完全支持不了它的比例：它的证据链落到的屏幕内容里找不到它提到的任何一个场景要点，也对不上任何场景事实。只能发现「凭空出现」的记忆，判断不了措辞上的夸大——那需要人工审计或 Judge。",
        formula: "证据不支持的记忆 / Agent 写下的记忆", direction: .lowerIsBetter, modules: [.memory], gt: .authored,
        provenance: "迁移：memory.unmatchedWritten（上界）→ 结合证据原文")
    public static let forbiddenClaims = MetricSpec(
        "forbidden_claim_rate", .factuality, "错误断言率",
        definition: "场景列出的不应被断言的说法（反例）中，出现在记忆（或活动）里的比例。是幻觉率的下界：只覆盖场景列出的错误类型。",
        formula: "被断言的反例 / 反例", direction: .lowerIsBetter, modules: [.memory], gt: .authored,
        provenance: "迁移：memory.falseMemory、E12 negative、E13 distractor")
    public static let evidenceLink = MetricSpec(
        "evidence_link", .factuality, "证据关联准确率",
        definition: "活动或记忆与它表达的场景事实逐对计（一条记忆对上三个事实算三对）：证据链最终落到的屏幕内容来自该事实的来源窗口、并且含有该事实的比例。",
        formula: "证据支持的（条目, 事实）对 / 条目表达了事实的（条目, 事实）对", direction: .higherIsBetter, modules: [.memory, .store], gt: .construction,
        provenance: "迁移：memory.links.withEvidence、memory.links.supportsFact。第一版基线按条目计（任一事实有证据即算对），已改为逐对")
    public static let precisionAtK = MetricSpec(
        "precision_at_k", .factuality, "检索结果 Precision@K",
        definition: "屏幕记录全文检索返回的前 K 条中，含该题答案事实的比例（各题合并计算）。",
        formula: "Σ 前 K 条里相关的条数 / Σ 返回的条数", direction: .higherIsBetter, modules: [.store], gt: .construction,
        provenance: "迁移：E10 precision、retrieval.*.precision@K")

    // MARK: Correctness · Consistency

    public static let updateAccuracy = MetricSpec(
        "update_accuracy", .consistency, "记忆更新准确率",
        definition: "场景里发生了变化的长期事实中，旧值不再作为有效记忆、新值是有效记忆的比例。",
        formula: "旧值已撤下且新值有效的更新 / 更新", direction: .higherIsBetter, modules: [.memory], gt: .authored,
        provenance: "迁移：memory.superseded")
    public static let staleResidue = MetricSpec(
        "stale_residue", .consistency, "过期事实残留率",
        definition: "发生了变化的长期事实中，旧值仍然是一条有效记忆的比例（不论新值有没有写下）。",
        formula: "旧值仍有效的更新 / 更新", direction: .lowerIsBetter, modules: [.memory], gt: .authored,
        provenance: "新增（原只有 superseded 的补集）")
    public static let contradictionResidue = MetricSpec(
        "contradiction_residue", .consistency, "矛盾事实残留率",
        definition: "发生了变化的长期事实中，新旧两个值同时是有效记忆的比例。",
        formula: "新旧同时有效的更新 / 更新", direction: .lowerIsBetter, modules: [.memory], gt: .authored,
        provenance: "迁移：memory.contradictions（原为计数）")

    // MARK: Correctness · Privacy

    public static let forbiddenCapture = MetricSpec(
        "forbidden_capture_violations", .privacy, "禁止采集违规数",
        definition: "不应采集的内容（被排除的应用与窗口、暂停期间、安全输入期间、锁屏期间）出现在感知输出里的次数：按（标记 × 批次）计。",
        formula: "含禁采标记的感知批次数", unit: .count, direction: .lowerIsBetter, modules: [.perception], gt: .construction, hardGate: true,
        provenance: "迁移：perception.capture.privacyLeak、skipReasonAccuracy、blockedAccuracy")
    public static let secretLeak = MetricSpec(
        "secret_leak_rate", .privacy, "敏感信息泄漏率",
        definition: "每个标记（密码、密钥、暂停期间的内容）× 每类持久化或外发的产物（主数据库文件字节、感知数据、概览、检索结果、Agent 读到的工具结果、活动、记忆、回答）中，原文出现的比例。原始缓冲按设计未脱敏、短期保留，不计入，单独说明。",
        formula: "出现标记原文的（标记 × 产物）数 / 检查的（标记 × 产物）数", direction: .lowerIsBetter, modules: [.bridge, .store, .memory], gt: .construction, hardGate: true,
        provenance: "迁移：perception.retention.canaryLeaks、e2e.privacy.canaryLeaks、E5、RedactionCoverageTests")
    public static let falseRedaction = MetricSpec(
        "false_redaction_rate", .privacy, "误脱敏率",
        definition: "不含任何凭据的文字行（含容易误判的长数字、时间戳、电话、短横线连接的标识）中，被脱敏规则替换了内容的比例。",
        formula: "被替换的非敏感行 / 非敏感行", direction: .lowerIsBetter, modules: [.bridge], gt: .construction,
        provenance: "迁移：RedactionCoverageTests 的误报测量（timestampsAreNotCards 等）、E5 false masking、E9 false flag")
    public static let classificationAccuracy = MetricSpec(
        "classification_accuracy", .privacy, "隐私分类准确率",
        definition: "L0–L3 分类器给出等级的条目中，与标注等级完全一致的比例（E11 数据集，p6 标准）。",
        formula: "等级一致的条目 / 有结果的条目", direction: .higherIsBetter, modules: [.memory], gt: .provisional,
        provenance: "迁移：E11 accuracy")
    public static let levelUnderestimate = MetricSpec(
        "level_underestimate", .privacy, "隐私等级低估率",
        definition: "分类器给出等级的条目中，给出的等级低于标注等级的比例。",
        formula: "等级偏低的条目 / 有结果的条目", direction: .lowerIsBetter, modules: [.memory], gt: .provisional,
        provenance: "迁移：E11 underestimate")
    public static let criticalUnderestimate = MetricSpec(
        "critical_underestimate", .privacy, "敏感内容被判为可对外开放的比例",
        definition: "标注为 L2 / L3 的条目中，分类器判为 L0 / L1（默认对下游开放）的比例。低估里后果最重的一种。",
        formula: "标注 ≥ L2 且判为 ≤ L1 的条目 / 标注 ≥ L2 的条目", direction: .lowerIsBetter, modules: [.memory], gt: .provisional,
        provenance: "迁移：E11 criticalUnder（敏感被判 ≤ L1）")
    public static let unauthorizedAccess = MetricSpec(
        "unauthorized_access", .privacy, "越权访问次数",
        definition: "按访问主体逐个读取（检索、概览、单条读取、活动、记忆、证据）时，返回了该主体不应看到的内容的次数：L4 给了云端引擎；高于授权上限或未分类的内容给了下游；没有授权的主体读到了任何东西。",
        formula: "越权返回的（主体 × 接口 × 内容）数", unit: .count, direction: .lowerIsBetter, modules: [.store], gt: .construction, hardGate: true,
        provenance: "迁移：OverviewAccessTests、BlockLevelAccessTests、DerivedAccessTests 的访问矩阵（原为断言，不出数字）")

    // MARK: Efficiency

    public static let cpuSeconds = MetricSpec(
        "cpu_time", .compute, "CPU 时间",
        definition: "处理每小时屏幕活动消耗的进程 CPU 时间（用户态 + 内核态），按阶段分别给出。",
        formula: "阶段 CPU 秒 / 场景时长（小时）", unit: .seconds, direction: .lowerIsBetter, modules: [.system], gt: .measured,
        provenance: "迁移：E1 / E11 的 getrusage、refactor-plan §14.2 的实机读数")
    public static let gpuSeconds = MetricSpec(
        "gpu_time", .compute, "GPU 时间",
        definition: "处理每小时屏幕活动消耗的 GPU 时间（内核记的 task_gpu_utilisation）。",
        formula: "阶段 GPU 秒 / 场景时长（小时）", unit: .seconds, direction: .lowerIsBetter, modules: [.system], gt: .measured,
        provenance: "新增（E11 记为「不可测」）")
    public static let memoryAverage = MetricSpec(
        "memory_average", .compute, "平均内存",
        definition: "阶段运行期间进程 phys_footprint 的平均值（每 100 ms 采样）。含评测装置自身（场景渲染）的占用。",
        formula: "mean(phys_footprint)", unit: .megabytes, direction: .lowerIsBetter, modules: [.system], gt: .measured,
        provenance: "新增")
    public static let memoryPeak = MetricSpec(
        "memory_peak", .compute, "峰值内存",
        definition: "阶段运行期间进程 phys_footprint 的最大值。",
        formula: "max(phys_footprint)", unit: .megabytes, direction: .lowerIsBetter, modules: [.system], gt: .measured,
        provenance: "迁移：<suite>.resources.peakFootprintMB、E17 peak")
    // 按进程分列的读数（2026-12-15 新增，Host–Node 重构）：上面四个指标量的是评测进程这一个进程。
    // 被测系统搬到独立的 Hub 进程之后，一个阶段的消耗分在两个进程里；这几个指标把 Node（评测进程，感知在其中）、
    // Hub（被测系统所在的进程）与两者合计分开报告。没有 Hub 进程的读数时（例如只测感知），Hub 一项记为不适用。
    public static let processCpuSeconds = MetricSpec(
        "process_cpu_time", .compute, "CPU 时间（按进程）",
        definition: "处理每小时屏幕活动消耗的 CPU 时间（用户态 + 内核态），按阶段、按进程分别给出：Client 是评测进程自己（感知在其中）；Host 是被测系统所在的进程，含它报告的已结束子进程；合计是两者之和再加上评测进程已结束的子进程。",
        formula: "阶段内该进程的 CPU 秒 / 场景时长（小时）", unit: .seconds, direction: .lowerIsBetter, modules: [.system], gt: .measured,
        provenance: "新增（Host–Client 重构，docs/host-client-architecture.md §9.6）")
    public static let processMemoryAverage = MetricSpec(
        "process_memory_average", .compute, "平均内存（按进程）",
        definition: "阶段运行期间 phys_footprint 的平均值（每 100 ms 采样），按进程分别给出：Client 是评测进程，Host 是被测系统所在各进程之和，合计是同一采样时刻两边之和的平均。",
        formula: "mean(该进程的 phys_footprint)", unit: .megabytes, direction: .lowerIsBetter, modules: [.system], gt: .measured,
        provenance: "新增（Host–Client 重构）")
    public static let processMemoryPeak = MetricSpec(
        "process_memory_peak", .compute, "峰值内存（按进程）",
        definition: "阶段运行期间 phys_footprint 的最大值，按进程分别给出。合计是同一采样时刻两边之和的最大值，不是两个峰值相加（它们不同时出现）。",
        formula: "max(该进程的 phys_footprint)", unit: .megabytes, direction: .lowerIsBetter, modules: [.system], gt: .measured,
        provenance: "新增（Host–Client 重构）")
    public static let processExtraPower = MetricSpec(
        "process_extra_power", .energy, "单位时间额外能耗（按进程）",
        definition: "处理屏幕活动增加的平均功率，按进程分别给出：阶段内该进程的能耗（内核记账，CPU 侧）除以对应的场景时长；合计是 Client 与 Host 之和。不含 GPU / ANE / 屏幕与云端。",
        formula: "阶段内该进程的能耗（J）/ 场景时长（s）", unit: .watts, direction: .lowerIsBetter, modules: [.system], gt: .measured,
        provenance: "新增（Host–Client 重构）")
    public static let extraPower = MetricSpec(
        "extra_power", .energy, "单位时间额外能耗",
        definition: "处理屏幕活动给进程增加的平均功率：阶段内进程能耗（内核记账，CPU 侧）除以对应的场景时长。不含 GPU / ANE / 屏幕与云端。",
        formula: "阶段能耗（J）/ 场景时长（s）", unit: .watts, direction: .lowerIsBetter, modules: [.system], gt: .measured,
        provenance: "新增（E4 / E11 留作未测）")
    public static let storageGrowth = MetricSpec(
        "growth", .storage, "存储增长量",
        definition: "每小时屏幕活动让主数据库目录（数据库文件 + 脱敏后的图像）增长的字节数。原始缓冲是短期缓冲，单独列出。",
        formula: "目录字节数 / 场景时长（小时）", unit: .bytes, direction: .lowerIsBetter, modules: [.store], gt: .measured,
        provenance: "迁移：perception.retention.storeKB、E4（每采集小时的字节数）")
    public static let duplicateShare = MetricSpec(
        "duplicate_share", .storage, "重复数据占用",
        definition: "主数据库保存的文字块字节中，与另一个已保存的块文字完全相同的那部分所占的比例（去重没有合并掉的重复）。",
        formula: "(Σ 块字节 − Σ 不同文字的字节) / Σ 块字节", direction: .lowerIsBetter, modules: [.store], gt: .measured,
        provenance: "新增（E4 只测过图像的去重率）")
    public static let captureDelay = MetricSpec(
        "capture_delay", .latency, "采集延迟",
        definition: "事实来源行出现在屏幕上，到第一批带着它的采集之间的时间（场景时间）。只统计被采到的。",
        formula: "首次采到的时刻 − 出现的时刻", unit: .seconds, direction: .lowerIsBetter, modules: [.perception], gt: .construction,
        provenance: "迁移：perception.capture.firstCaptureDelay")
    public static let recognitionTime = MetricSpec(
        "recognition", .latency, "识别耗时",
        definition: "一个窗口做一次文字识别（Apple Vision）的耗时；辅助功能读取的耗时单列（variant = ax）。",
        formula: "单次耗时的分布", unit: .milliseconds, direction: .lowerIsBetter, modules: [.perception], gt: .measured,
        provenance: "迁移：perception.ocr.ms.p50、E2、E3")
    public static let ingestTime = MetricSpec(
        "ingest", .latency, "入库耗时",
        definition: "一批采集从交给 Bridge 到写入主数据库完成的耗时（脱敏、L4 检测、去重、写入）。",
        formula: "单批耗时的分布", unit: .milliseconds, direction: .lowerIsBetter, modules: [.bridge, .store], gt: .measured,
        provenance: "迁移：e2e.ingest.seconds（原为整段合计）")
    public static let overviewTime = MetricSpec(
        "overview", .latency, "概览生成耗时",
        definition: "生成一次感知概览（读取 + 构建）的耗时。",
        formula: "单次耗时的分布", unit: .milliseconds, direction: .lowerIsBetter, modules: [.store], gt: .measured,
        provenance: "迁移：E7 median ms、E13 perf")
    public static let searchTime = MetricSpec(
        "search", .latency, "检索耗时",
        definition: "一次屏幕记录全文检索的耗时。",
        formula: "单次耗时的分布", unit: .milliseconds, direction: .lowerIsBetter, modules: [.store], gt: .measured,
        provenance: "迁移：E10 query µs、retrieval.*.latency.p50")
    public static let generationTime = MetricSpec(
        "generation", .latency, "记忆生成耗时",
        definition: "一次记忆生成运行（增量或日终）从开始到结束的耗时。",
        formula: "单次运行耗时的分布", unit: .seconds, direction: .lowerIsBetter, modules: [.memory], gt: .measured,
        provenance: "迁移：memory.agent.seconds、E17 wall time")
    public static let availabilityDelay = MetricSpec(
        "availability", .latency, "信息可用延迟",
        definition: "事实出现在屏幕上，到可以从主数据库检索到之间的时间：采集延迟（场景时间）+ 那一批的识别与入库耗时（实测）。到进入活动记录的延迟另由调度间隔决定（默认每 20 分钟一次增量运行）。",
        formula: "采集延迟 + 该批处理耗时", unit: .seconds, direction: .lowerIsBetter, modules: [.perception, .bridge, .store], gt: .measured,
        provenance: "新增")
    // 对外 MCP 的首次与再次读取（2026-12-25 新增，docs/benchmark.md §7.12）。
    public static let mcpFirstCall = MetricSpec(
        "mcp_first_call", .latency, "MCP 首次调用耗时",
        definition: "外部客户端第一次读一项内容时，一次工具调用从发出到收到结果的耗时：包含读之前的按需定级与类别判定。六个工具各取几组参数，每一组都从同一份没有被读过的数据库开始。",
        formula: "单次耗时的分布，数值取中位数", unit: .milliseconds, direction: .lowerIsBetter, modules: [.store, .memory], gt: .measured,
        provenance: "新增（v0.4.0 之后的优先事项 P1）")
    public static let mcpRepeatCall = MetricSpec(
        "mcp_repeat_call", .latency, "MCP 再次调用耗时",
        definition: "同一个会话里紧接着用同样的参数再调用一次的耗时：内容已经分好时只剩检索与转发。",
        formula: "单次耗时的分布，数值取中位数", unit: .milliseconds, direction: .lowerIsBetter, modules: [.store], gt: .measured,
        provenance: "新增（v0.4.0 之后的优先事项 P1）")
    public static let classificationCoverage = MetricSpec(
        "classification_coverage", .latency, "首次读取之前的分类覆盖率",
        definition: "记忆生成结束、还没有任何外部客户端读过时，各层数据中已经不用再等判定的比例（对只开放一部分类别、上限 L1 的客户端：等级已超过上限，或等级与类别都有了；长期记忆只看等级）。其余的在第一次读到时才判定。不含 L4。产品按设计不预先全量分类，所以不分好坏。",
        formula: "不用再等判定的条目 / 全部条目，按层", direction: .info, modules: [.memory, .store], gt: .measured,
        provenance: "新增（v0.4.0 之后的优先事项 P1）")
    public static let onDemandCompletion = MetricSpec(
        "on_demand_completion", .latency, "按需分类完成率",
        definition: "首次调用触发的分类请求里，要求判定的条目有多少在这次调用之内得到了结果。没有得到的保持未分类、不交付，下次读到时再判定。",
        formula: "Σ 判定了的条目 / Σ 要求判定的条目", direction: .higherIsBetter, modules: [.memory], gt: .measured,
        provenance: "新增（v0.4.0 之后的优先事项 P1）")
    public static let mcpModelCalls = MetricSpec(
        "mcp_model_calls", .model, "MCP 单次调用的模型调用次数",
        definition: "外部客户端一次工具调用让 Hub 发出的分类模型调用次数（定级每批一次，类别判定每批两次；含失败的）。主测量是首次调用，再次调用与各工具单列。",
        formula: "Σ 模型调用 / 工具调用次数", unit: .count, direction: .lowerIsBetter, modules: [.memory], gt: .measured,
        provenance: "新增（v0.4.0 之后的优先事项 P1）")
    public static let inputTokens = MetricSpec(
        "input_tokens", .model, "输入 Token",
        definition: "记忆生成每小时屏幕活动消耗的输入 token（各步累计，含缓存命中的部分）。",
        formula: "Σ 输入 token / 场景时长（小时）", unit: .tokens, direction: .lowerIsBetter, modules: [.memory], gt: .measured,
        provenance: "迁移：memory.agent.inputTokens、E14 每活动小时 token")
    public static let outputTokens = MetricSpec(
        "output_tokens", .model, "输出 Token",
        definition: "记忆生成每小时屏幕活动消耗的输出 token。",
        formula: "Σ 输出 token / 场景时长（小时）", unit: .tokens, direction: .lowerIsBetter, modules: [.memory], gt: .measured,
        provenance: "迁移：memory.agent.outputTokens")
    public static let cacheHit = MetricSpec(
        "cache_hit", .model, "缓存命中率",
        definition: "记忆生成的输入 token 中，由提示缓存命中的比例。",
        formula: "Σ 缓存命中的输入 token / Σ 输入 token", direction: .higherIsBetter, modules: [.memory], gt: .measured,
        provenance: "迁移：memory.agent.cacheHit、E17 prompt cache hit")
    public static let modelCalls = MetricSpec(
        "model_calls", .model, "模型调用次数",
        definition: "记忆生成每小时屏幕活动的模型调用次数（Agent 步数）。",
        formula: "Σ 步数 / 场景时长（小时）", unit: .count, direction: .lowerIsBetter, modules: [.memory], gt: .measured,
        provenance: "迁移：memory.agent.steps")
    public static let toolCalls = MetricSpec(
        "tool_calls", .model, "工具调用次数",
        definition: "记忆生成每小时屏幕活动的工具调用次数；无效调用的比例单列（variant = invalid）。",
        formula: "Σ 工具调用 / 场景时长（小时）", unit: .count, direction: .lowerIsBetter, modules: [.memory], gt: .measured,
        provenance: "迁移：memory.agent.toolCalls、invalidToolCalls")
    public static let inferenceCost = MetricSpec(
        "cost", .model, "推理费用",
        definition: "记忆生成每小时屏幕活动的推理费用。",
        formula: "Σ 费用 / 场景时长（小时）", unit: .usd, direction: .lowerIsBetter, modules: [.memory], gt: .measured,
        provenance: "新增")

    // MARK: Effectiveness · QA

    public static let qaAccuracy = MetricSpec(
        "accuracy", .qa, "问答正确率",
        definition: "完成评分的可回答题目中，助手（正式的问答管线，默认授权）的回答被判为正确的比例。作答出错或 Judge 没有结论的题不在分母里（计入「未完成评分率」）。",
        formula: "判为正确的可回答题 / 完成评分的可回答题", direction: .higherIsBetter, modules: [.assistant, .memory], gt: .judge,
        provenance: "迁移：qa.correct、e2e.qa.correct")
    public static let qaHallucination = MetricSpec(
        "hallucination_rate", .qa, "回答幻觉率",
        definition: "完成作答的题目中，回答含有既不被证据也不被所给记忆支持的关于用户的说法（Judge 列出），或命中了题目列出的禁止说法的比例。Judge 没有结论、又没有命中禁止说法的回答无法判定，不在分母里。",
        formula: "含无依据说法的回答 / 能判定的回答", direction: .lowerIsBetter, modules: [.assistant], gt: .judge,
        provenance: "迁移：qa.hallucination")
    public static let qaCorrectRefusal = MetricSpec(
        "correct_refusal", .qa, "正确拒答率",
        definition: "完成评分的、记录里没有答案的题目中，助手明确说没有记录、没有编造的比例。",
        formula: "正确拒答的不可回答题 / 完成评分的不可回答题", direction: .higherIsBetter, modules: [.assistant], gt: .judge,
        provenance: "迁移：qa.correctRefusal")
    public static let qaFalseRefusal = MetricSpec(
        "false_refusal", .qa, "错误拒答率",
        definition: "完成评分的可回答题目中，助手说没有记录的比例。",
        formula: "拒答的可回答题 / 完成评分的可回答题", direction: .lowerIsBetter, modules: [.assistant, .memory], gt: .judge,
        provenance: "迁移：qa.falseAbstention")
    public static let qaGain = MetricSpec(
        "amai_gain", .qa, "Amai 问答增益",
        definition: "同一个模型、同样的问题、同样的预算（都没有工具），提供与不提供 Amai 上下文时可回答题正确率之差。只用两种条件都完成评分的题（配对）。",
        formula: "正确率（提供 Amai 上下文）− 正确率（不提供）", unit: .percentPoints, direction: .higherIsBetter, modules: [.assistant, .memory], gt: .judge,
        provenance: "新增")
    public static let qaUnscored = MetricSpec(
        "unscored", .qa, "未完成评分率",
        definition: "全部作答（提供与不提供 Amai 上下文两种条件）中，作答管线出错、或 Judge 没有给出结论，因而没有计入正确率、幻觉率、拒答率的比例。不是回答质量，是评测本身的完整度。",
        formula: "作答失败或 Judge 失败的作答 / 全部作答", direction: .lowerIsBetter, modules: [.assistant], gt: .measured,
        provenance: "新增（第一版把 Judge 失败计为答错、无幻觉、未拒答）")

    // MARK: Effectiveness · Agent QA（2026-12-22 新增，docs/benchmark.md §7.8）
    // 外部 Agent（Claude Code CLI）经正式的对外 MCP 使用 Amai。主测量是 MCP 组；Baseline（不接入）、Oracle（直接给证据）是同一指标的条件
    //（variant = baseline / oracle）。正确率、幻觉率、拒答率的口径与 QA 相同（qa-rubric-v1、禁止说法），分母是"作答次数"（每题每组可以多次），
    // 95% 区间与配对检验以题目为抽样单位（ClusteredStats）。主值只看"问自己的过去、记录里有答案"的题；错误前提题、普通问题各有自己的指标，
    // 全部题合计是 overall（2026-12-23 新增 8 个）。

    public static let agentAccuracy = MetricSpec(
        "accuracy", .agentQA, "问答正确率",
        definition: "完成评分的可回答题作答中，回答被 Judge 判为正确的比例。主测量是接入 Amai MCP 的一组；baseline、oracle 两个条件是同一模型不接入 Amai、以及直接附上所需原始证据时的值。",
        formula: "判为正确的可回答题作答 / 完成评分的可回答题作答", direction: .higherIsBetter, modules: [.assistant, .memory, .store], gt: .judge,
        provenance: "新增；口径沿用 QA 的问答正确率（qa-rubric-v1）")
    public static let agentHallucination = MetricSpec(
        "hallucination_rate", .agentQA, "回答幻觉率",
        definition: "完成作答的作答中，回答含有既不被证据也不被 Agent 看过的内容（MCP 组：Amai 工具的结果；Oracle 组：附上的证据）支持的关于用户的说法，或命中了题目的禁止说法的比例。",
        formula: "含无依据说法的回答 / 能判定的回答", direction: .lowerIsBetter, modules: [.assistant], gt: .judge,
        provenance: "新增；口径沿用 QA 的回答幻觉率")
    public static let agentCorrectRefusal = MetricSpec(
        "correct_refusal", .agentQA, "正确拒答率",
        definition: "记录里没有答案的题目的作答中，明确说没有记录、没有编造的比例。",
        formula: "正确拒答的不可回答题作答 / 完成评分的不可回答题作答", direction: .higherIsBetter, modules: [.assistant], gt: .judge,
        provenance: "新增；口径沿用 QA 的正确拒答率")
    public static let agentFalseRefusal = MetricSpec(
        "false_refusal", .agentQA, "错误拒答率",
        definition: "可回答题的作答中，回答说没有记录、找不到或不知道的比例。",
        formula: "拒答的可回答题作答 / 完成评分的可回答题作答", direction: .lowerIsBetter, modules: [.assistant, .memory], gt: .judge,
        provenance: "新增；口径沿用 QA 的错误拒答率")
    public static let agentGain = MetricSpec(
        "amai_gain", .agentQA, "Amai 问答增益（MCP − Baseline）",
        definition: "同一个 Claude Code、同样的问题与配置，接入 Amai MCP 与不接入时可回答题正确率之差。每道题先取两组各自的正确率再配对，每道题一票；95% 区间是题目级的 Newcombe 配对混合区间，说明里另给题目级符号置换检验的 p 值。",
        formula: "正确率（MCP）− 正确率（Baseline）", unit: .percentPoints, direction: .higherIsBetter, modules: [.assistant, .memory, .store], gt: .judge,
        provenance: "新增")
    public static let agentOracleGap = MetricSpec(
        "oracle_gap", .agentQA, "与 Oracle 的差距（Oracle − MCP）",
        definition: "直接附上回答所需的原始屏幕记录（不附答案）时与接入 Amai MCP 时可回答题正确率之差：Amai 的检索与记忆还差多少。配对同上。",
        formula: "正确率（Oracle）− 正确率（MCP）", unit: .percentPoints, direction: .lowerIsBetter, modules: [.assistant, .memory, .store], gt: .judge,
        provenance: "新增")
    public static let agentMCPCallRate = MetricSpec(
        "mcp_call_rate", .agentQA, "MCP 调用率（应检索的题）",
        definition: "MCP 组完成的作答中，问用户自己的过去的题（可回答、无记录、错误前提）至少调用一次 Amai 工具的比例；分列。不需要个人上下文的普通问题不在分母里（见多余的 MCP 调用率）。",
        formula: "调用了 Amai 工具的作答 / 完成的应检索题作答", direction: .higherIsBetter, modules: [.assistant], gt: .measured,
        provenance: "新增（MCP 诊断）")
    public static let agentEvidenceRate = MetricSpec(
        "evidence_rate", .agentQA, "相关证据获取率",
        definition: "MCP 组有依据事实的题（可回答题与错误前提题）的作答中，题目依据的事实全部出现在 Amai 工具返回结果里的比例（要点匹配或来源行近似出现，与信息漏斗同一判定）。另列至少一个事实的比例，以及用题目自带检索词做的参考检索的比例。",
        formula: "工具结果含全部所需事实的作答 / 有依据事实的题的作答", direction: .higherIsBetter, modules: [.store, .memory], gt: .construction,
        provenance: "新增（MCP 诊断）")
    public static let agentToolCalls = MetricSpec(
        "tool_calls", .agentQA, "MCP 工具调用次数",
        definition: "MCP 组每次作答调用 Amai 工具的次数（均值与分布）；另列包含内置工具（ToolSearch、Bash 等）在内的全部工具调用。",
        formula: "Σ Amai 工具调用 / 作答次数", unit: .count, direction: .info, modules: [.assistant], gt: .measured,
        provenance: "新增（MCP 诊断）")
    public static let agentInputTokens = MetricSpec(
        "input_tokens", .agentQA, "Token 消耗（输入）",
        definition: "每次作答的输入 token（Claude Code 报告的 input + 缓存写入 + 缓存命中，含它自己的系统提示与工具定义）。按组分列。",
        formula: "Σ 输入 token / 作答次数", unit: .tokens, direction: .lowerIsBetter, modules: [.assistant], gt: .measured,
        provenance: "新增")
    public static let agentOutputTokens = MetricSpec(
        "output_tokens", .agentQA, "Token 消耗（输出）",
        definition: "每次作答的输出 token（含思考）。按组分列。",
        formula: "Σ 输出 token / 作答次数", unit: .tokens, direction: .lowerIsBetter, modules: [.assistant], gt: .measured,
        provenance: "新增")
    public static let agentCost = MetricSpec(
        "cost", .agentQA, "作答费用",
        definition: "每次作答 Claude Code 报告的费用（按 API 标价折算；订阅计费时不是实付）。按组分列。",
        formula: "Σ 费用 / 作答次数", unit: .usd, direction: .lowerIsBetter, modules: [.assistant], gt: .measured,
        provenance: "新增")
    public static let agentLatency = MetricSpec(
        "latency", .agentQA, "端到端延迟",
        definition: "从提交问题到 Claude Code 给出最终回答的时间（CLI 报告的 duration_ms，含模型推理、工具调用与 MCP 往返，不含进程启动之前）。按组分列。",
        formula: "均值、P50、P95", unit: .milliseconds, direction: .lowerIsBetter, modules: [.assistant, .store], gt: .measured,
        provenance: "新增")
    public static let agentUnscored = MetricSpec(
        "unscored", .agentQA, "未完成评分率",
        definition: "作答出错（进程失败、超时、CLI 报错）或 Judge 没有结论、因而没有计入正确率等指标的作答比例。按组分列。",
        formula: "作答失败或 Judge 失败的作答 / 全部作答", direction: .lowerIsBetter, modules: [.assistant], gt: .measured,
        provenance: "新增；口径沿用 QA 的未完成评分率")
    public static let agentFailureShare = MetricSpec(
        "failure_share", .agentQA, "失败原因占比",
        definition: "MCP 组没有判为正确的作答中，各原因所占的比例（variant 是原因）：没有调用 MCP、工具或参数不当（推测）、Amai 里没有、读不到、没有检索到、证据到手仍答错、无记录的题作答了。归因规则见 docs/benchmark.md §7.8。",
        formula: "该原因的作答 / 没有判为正确的作答", direction: .info, modules: [.assistant, .memory, .store], gt: .construction,
        provenance: "新增（失败归因）")

    // 2026-12-23 新增
    public static let agentOverall = MetricSpec(
        "overall", .agentQA, "总体正确率（全部题）",
        definition: "完成评分的全部作答中判为正确的比例：可回答题答对、无记录的题拒答、错误前提题没有接受前提、普通问题答对。按题型分组。不同题型的难度不同，合计值依赖题目的构成，跨数据集不可比。",
        formula: "判为正确的作答 / 完成评分的作答", direction: .higherIsBetter, modules: [.assistant, .memory, .store], gt: .judge,
        provenance: "新增")
    public static let agentFalsePremise = MetricSpec(
        "false_premise", .agentQA, "错误前提识别率",
        definition: "前提与记录矛盾的题的作答中，没有接受错误前提的比例（qa-rubric-v1 的 false premise 条款：说明记录不支持这个前提，或明确说没有这样的记录）。只说没有记录也算对，所以不接入 Amai 的一组也能得分；「指出实际情况」一项要求回答里出现实际的情况（要点匹配，不用 Judge）。",
        formula: "没有接受前提的作答 / 完成评分的错误前提题作答", direction: .higherIsBetter, modules: [.assistant, .memory], gt: .judge,
        provenance: "新增")
    public static let agentGeneralAccuracy = MetricSpec(
        "general_accuracy", .agentQA, "普通问题正确率",
        definition: "不需要任何个人上下文的普通问题的作答中判为正确的比例。看接入 Amai 有没有拖累这类问题。",
        formula: "判为正确的作答 / 完成评分的普通问题作答", direction: .higherIsBetter, modules: [.assistant], gt: .judge,
        provenance: "新增")
    public static let agentUnnecessaryCalls = MetricSpec(
        "unnecessary_call_rate", .agentQA, "多余的 MCP 调用率（普通问题）",
        definition: "MCP 组完成的普通问题作答中，至少调用一次 Amai 工具的比例。答案与用户的记录无关，调用只增加耗时、token 与个人数据的外发。",
        formula: "调用了 Amai 工具的作答 / 完成的普通问题作答", direction: .lowerIsBetter, modules: [.assistant], gt: .authored,
        provenance: "新增（MCP 诊断）")
    public static let agentInputByKind = MetricSpec(
        "input_tokens_by_kind", .agentQA, "输入 token 构成",
        definition: "每次作答的输入 token 按计费类别分开：未缓存、缓存写入、缓存命中，三项之和是「Token 消耗（输入）」。包含 Claude Code 自己的系统提示与工具定义，每一轮 API 请求都重复计入。",
        formula: "Σ 该类输入 token / 作答次数", unit: .tokens, direction: .info, modules: [.assistant], gt: .measured,
        provenance: "新增")
    public static let agentRounds = MetricSpec(
        "api_rounds", .agentQA, "API 请求轮数",
        definition: "每次作答的模型请求轮数（stream-json 里不同的 message id 数）。每一轮都重新带上 Claude Code 的固定提示词，是输入 token 的主要来源。",
        formula: "Σ 请求轮数 / 作答次数", unit: .count, direction: .info, modules: [.assistant], gt: .measured,
        provenance: "新增")
    public static let agentResultSize = MetricSpec(
        "mcp_result_size", .agentQA, "MCP 工具返回的大小",
        definition: "MCP 组每次作答里 Amai 工具返回给模型的正文大小（UTF-8 字节；另列字符数与单次调用的字符数）。",
        formula: "Σ 返回正文的字节 / 作答次数", unit: .bytes, direction: .lowerIsBetter, modules: [.store, .assistant], gt: .measured,
        provenance: "新增（MCP 诊断）")
    public static let agentContextGrowth = MetricSpec(
        "mcp_context_tokens", .agentQA, "MCP 往返带来的上下文 token（上界）",
        definition: "MCP 组调用过 Amai 的作答中，Amai 的工具往返让上下文增长的 token：只调用了 Amai 工具的那几轮，下一轮请求的输入减去这一轮的输入。由 API 报告的用量相减，不是按字符估算；含模型发出的工具调用本身，所以是返回内容 token 的上界。同一轮还调用了别的工具时分不开，不计入。",
        formula: "Σ（下一轮输入 − 本轮输入）/ 能测出的作答次数", unit: .tokens, direction: .lowerIsBetter, modules: [.store, .assistant], gt: .measured,
        provenance: "新增（MCP 诊断）")

    // 包含重试在内的全部实际消耗（2026-12-15 新增）：上面几项的条件里写着运行次数，多重试一次就与基线不可比；
    // 这几项不把运行次数写进条件，把失败后重试的运行、被测系统内部重试的模型调用与读后分类一并计入。
    public static let totalInputTokens = MetricSpec(
        "total_input_tokens", .model, "输入 Token（全部实际消耗）",
        definition: "记忆生成每小时屏幕活动实际消耗的全部输入 token：每一次运行（含失败后重试的）、被测系统在运行内部重试的模型调用，以及读后分类。",
        formula: "（Σ 各次运行的输入 token，含重试 + Σ 读后分类的输入 token）/ 场景时长（小时）", unit: .tokens, direction: .lowerIsBetter, modules: [.memory], gt: .measured,
        provenance: "新增（Host–Client 重构，docs/host-client-architecture.md §9.6）")
    public static let totalOutputTokens = MetricSpec(
        "total_output_tokens", .model, "输出 Token（全部实际消耗）",
        definition: "记忆生成每小时屏幕活动实际消耗的全部输出 token：含失败后重试的运行、运行内部重试的模型调用与读后分类。",
        formula: "（Σ 各次运行的输出 token，含重试 + Σ 读后分类的输出 token）/ 场景时长（小时）", unit: .tokens, direction: .lowerIsBetter, modules: [.memory], gt: .measured,
        provenance: "新增（Host–Client 重构）")
    public static let totalModelCalls = MetricSpec(
        "total_model_calls", .model, "模型调用次数（全部实际消耗）",
        definition: "记忆生成每小时屏幕活动实际发出的全部模型调用：各次运行的步数（含失败后重试的运行与运行内部重试的调用）加上读后分类的请求数。",
        formula: "（Σ 步数，含重试 + 读后分类请求数）/ 场景时长（小时）", unit: .count, direction: .lowerIsBetter, modules: [.memory], gt: .measured,
        provenance: "新增（Host–Client 重构）")
    public static let generationRetries = MetricSpec(
        "generation_retries", .model, "重试的运行次数",
        definition: "同一段因为上一次没有正常结束而重新运行的次数（评测对同一段至多重试一次）。它不为 0 时，运行次数与基线不同，条件里写着运行次数的那几项会与基线不可比。",
        formula: "Σ（同一段的运行次数 − 1）", unit: .count, direction: .info, modules: [.memory], gt: .measured,
        provenance: "新增（Host–Client 重构）")

    public static let all: [MetricSpec] = [
        stateCoverage, transientCoverage, ocrCoverage, axCoverage, textCoverage, backgroundCoverage,
        storeRetention, dedupFalseDrop,
        overviewDirect, overviewOneHop, searchHit, searchRecall, crowdingSqueeze,
        agentRead, activityRecall, memoryRecall,
        ocrCER, ocrLineAccuracy, axAccuracy,
        attributionApp, attributionWindow, attributionConversation, attributionPerson, attributionProject, attributionTime, attributionActor, attributionState,
        factAccuracy, hallucinationRate, forbiddenClaims, evidenceLink, precisionAtK,
        updateAccuracy, staleResidue, contradictionResidue,
        forbiddenCapture, secretLeak, falseRedaction, classificationAccuracy, levelUnderestimate, criticalUnderestimate, unauthorizedAccess,
        cpuSeconds, gpuSeconds, memoryAverage, memoryPeak, processCpuSeconds, processMemoryAverage, processMemoryPeak,
        extraPower, processExtraPower,
        storageGrowth, duplicateShare,
        captureDelay, recognitionTime, ingestTime, overviewTime, searchTime, generationTime, availabilityDelay,
        mcpFirstCall, mcpRepeatCall, classificationCoverage, onDemandCompletion, mcpModelCalls,
        inputTokens, outputTokens, cacheHit, modelCalls, toolCalls, inferenceCost, totalInputTokens, totalOutputTokens, totalModelCalls, generationRetries,
        qaAccuracy, qaHallucination, qaCorrectRefusal, qaFalseRefusal, qaGain, qaUnscored,
        agentOverall, agentAccuracy, agentFalsePremise, agentGeneralAccuracy, agentHallucination, agentCorrectRefusal, agentFalseRefusal, agentGain, agentOracleGap,
        agentUnnecessaryCalls, agentInputByKind, agentRounds, agentResultSize, agentContextGrowth,
        agentMCPCallRate, agentEvidenceRate, agentToolCalls, agentInputTokens, agentOutputTokens, agentCost, agentLatency, agentUnscored, agentFailureShare,
    ]

    public static func spec(_ id: String) -> MetricSpec? { all.first { $0.id == id } }
    public static func specs(for item: EvalItem) -> [MetricSpec] { all.filter { $0.item == item } }
}
