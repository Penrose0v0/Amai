// 只按需导入：AmaiCore 的 `Observation` 类型会与 @Observable 宏依赖的 Observation 模块同名冲突。
import struct AmaiCore.ActivitySegment
import enum AmaiCore.AmaiLog
import enum AmaiCore.MemoryLanguage
import struct AmaiCore.AmaiPaths
import struct AmaiCore.Evidence
import enum AmaiCore.FrameAvailability
import protocol AmaiCore.PerceptionReading
import struct AmaiCore.PrivacyContext
import struct AmaiCore.TimeRange
import AmaiAssistant
import AmaiBridge
import AmaiPrivacy
import AmaiCloud
import AmaiExtraction
import AmaiMemory
import AmaiMemoryUI
import struct AmaiMemoryAgent.ReadClassification
import AmaiMemoryMigration
import AmaiPerception
import AmaiStore
import AppKit
import Foundation
import Observation

/// 菜单栏与检查器的状态源。只调用各层的公开接口。
@MainActor
@Observable
final class AppModel {
    private(set) var status: PerceptionStatus?
    private(set) var extractionStatus: ExtractionStatus?
    private(set) var startupError: String?
    /// 记忆迁移（Schema v1）失败的原因。失败时旧文件原样保留，暂停记忆整理，daily 同步照常。
    private(set) var migrationError: String?
    private(set) var configWarning: String?
    private(set) var modelInstalled = true
    private(set) var memoryStatus: MemorySync.Status?
    private(set) var consolidationStatus: Consolidator.Status?
    /// 主数据库里感知数据的数量与大小（运行状态窗口显示）。
    private(set) var observationStatistics: StoreStatistics?
    /// 主数据库打不开的原因。此时屏幕文字不保存，其余功能照常；原数据库文件原样保留。
    private(set) var observationStoreError: String?
    private var lastObservationScan = Date.distantPast
    /// 记忆目录中最近一次文件修改的时间（菜单显示"记忆更新于…"）。
    private(set) var lastMemoryUpdate: Date?
    private var lastMemoryScan = Date.distantPast
    /// 当前整理模型配置。修改通过 `applyConsolidationModel` 进行。
    private(set) var consolidationModel: ConsolidationModelConfiguration
    let keychain = KeychainStore()
    /// ChatGPT 订阅会话（SIWC）。令牌在钥匙串中，由会话自己管理刷新。
    let chatGPT: ChatGPTSession
    private(set) var chatGPTStatus: ChatGPTSession.Status?
    private let claudeWorkdir: URL
    private var configuration: AppConfiguration
    /// 设置界面只读展示用（截图间隔、原始数据保留、排除的应用）。这些项在配置文件中修改，重启后生效。
    var perceptionConfiguration: PerceptionConfiguration { configuration.perception }
    private let localModel: MLXModelProvider?
    /// 本次启动实际使用的本地模型。设置中改选后写入配置，重启后生效。
    let modelTag: String
    /// 配置中选定的本地模型（可能与 `modelTag` 不同，等待重启）。
    var selectedModelTag: String { configuration.extraction.modelTag }
    /// 正在进行的模型下载：标签 → 进度（nil 表示准备中）。
    private(set) var modelDownloads: [String: Double?] = [:]
    private(set) var modelDownloadErrors: [String: String] = [:]
    /// 已安装状态的版本号：下载完成后递增，让设置页重新检查磁盘。
    private(set) var installedModelsVersion = 0
    private var downloadTasks: [String: Task<Void, Never>] = [:]
    /// 递增时打开设置窗口（开发预览的截图流程、助手面板里的"打开设置"）。
    var settingsRequests = 0
    /// 递增时打开主窗口（助手回答里的记忆来源被点击）。
    var mainWindowRequests = 0
    /// 内置助手（对话面板、全局快捷键）。预览模式与初始化失败时为 nil。
    private(set) var assistant: AssistantController?
    /// 当前的助手配置。修改通过 `applyAssistant` 进行。
    var assistantConfiguration: AssistantConfiguration { configuration.assistant }
    /// 新版本提示与 Homebrew 升级。
    let updates = UpdateController()
    let memoryRoot: URL

    private let paths: AmaiPaths?
    private let coordinator: PerceptionCoordinator?
    let reader: (any PerceptionReading)?
    let extractionStore: ExtractionStore?
    private let pipeline: ExtractionPipeline?
    private let memorySync: MemorySync?
    private let memoryStore: MemoryStore?
    private let consolidator: Consolidator?
    /// 主数据库（ADR-0014）。P1 只保存感知数据；打不开时为 nil。
    let observationStore: AmaiDatabase?
    private let observationFeeder: LegacySpoolFeeder?
    /// 数据来源为 `windows` 时接到感知层的下游（批次由采集器直接推送）：Bridge 入库文字，画面在有界队列里永久脱敏后入库。
    /// `spool` 时为 nil。
    private let windowIngest: WindowBatchIngest?
    /// 切换到 `windows` 之前留在旧原始缓冲里的画面由它读完（读到切换时刻为止）。读完或不需要时为 nil。
    private var spoolDrain: LegacySpoolFeeder?
    /// 事后识别：省电、助手占用或识别积压时推迟的窗口文字，等允许做重活时从旧原始缓冲补上。
    private let deferredRecognizer: DeferredRecognizer?
    /// 记忆生成任务的定时运行（P5 影子模式）。主数据库可用时创建；只有 `memoryGeneration.enabled` 时运行（默认关闭）。
    @ObservationIgnored private var memoryGeneration: MemoryGenerationRunner?
    private var memoryGenerationRunning = false
    /// 最近一次同步引擎授权失败的原因（设置页显示）。
    private(set) var memoryGenerationError: String?
    /// 按需的 L0–L3 隐私分类（ADR-0015 第三次调整）：记忆生成每次运行前对输入分类，用 Memory 层配置的模型；
    /// 云端模型只在它有引擎授权时调用。Bridge 不做 LLM 分类。主数据库可用时创建。
    @ObservationIgnored private var privacyClassification: PrivacyClassificationService?
    /// 切换之后（数据库是记忆的真相）定期把数据库导出到记忆目录。切换之前为 nil。
    @ObservationIgnored private var memoryExportTask: Task<Void, Never>?
    private var retentionTask: Task<Void, Never>?
    private var imageRetentionTask: Task<Void, Never>?
    let memoryIndex: MemoryIndex?
    /// 记忆语义检索用的本地向量模型（可选，用户在「助手」设置里下载后生效）。
    let memoryEmbedder = MLXTextEmbedder()
    private var pollTask: Task<Void, Never>?

    /// 开发用的隔离预览模式（`--memory-preview <目录>`）：只打开记忆窗口浏览该目录下的 memory/，
    /// 时间线读取 support/extracted/ 中的合成片段。
    let isMemoryPreview: Bool
    /// 隔离预览正在往它自己的主数据库里写合成数据；写完之前主窗口只显示进度。
    private(set) var isPreparingPreview = false

    private enum PreviewMode: Error { case ready }

    /// 隔离预览：第一次在这个目录里打开时写入合成数据。同一个目录再次打开时沿用上次的内容（包括在预览里做的修改）。
    private func preparePreviewDatabase(_ database: AmaiDatabase) async {
        defer { isPreparingPreview = false }
        do {
            guard try database.memoryTruthSwitchedAt() == nil else { return }
            let language = Locale.preferredLanguages.first.flatMap(MemoryLanguage.init(languageTag:)) ?? .default
            // `--preview-scale empty|large`：空库与数据很多时的排版。
            let args = CommandLine.arguments
            let scale = args.firstIndex(of: "--preview-scale").flatMap { $0 + 1 < args.count ? PreviewDatabaseSeed.Scale(rawValue: args[$0 + 1]) : nil }
            try await PreviewDatabaseSeed.populate(
                database, language: PreviewDatabaseSeed.Language(rawValue: language.rawValue) ?? .zhHans, scale: scale ?? .normal
            )
            try await database.markMemoryTruthDatabase()
        } catch {
            AmaiLog.logger("app").error("preview seed failed: \(String(describing: error), privacy: .public)")
        }
    }

    private static func memoryPreviewDirectory() -> URL? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--memory-preview"), i + 1 < args.count else { return nil }
        return URL(fileURLWithPath: (args[i + 1] as NSString).expandingTildeInPath, isDirectory: true)
    }

    init() {
        var paths: AmaiPaths?
        var coordinator: PerceptionCoordinator?
        var reader: SpoolReader?
        var store: ExtractionStore?
        var pipeline: ExtractionPipeline?
        var memorySync: MemorySync?
        var store_: MemoryStore?
        var memoryIndex: MemoryIndex?
        var consolidator: Consolidator?
        var localModel: MLXModelProvider?
        var observationStore: AmaiDatabase?
        var observationFeeder: LegacySpoolFeeder?
        var observationBridge: ObservationBridge?
        var windowIngest: WindowBatchIngest?
        var deferredRecognizer: DeferredRecognizer?
        var spoolDrainOptions = LegacySpoolFeeder.Options()
        // 能否做重活（省电档、用户正在用助手时不做）。各条后台流程共用；初始化失败或预览时为 nil。
        var heavyWork: (@Sendable () -> Bool)?
        var observationStoreError: String?
        let keychain = KeychainStore()
        // 浏览器授权：用系统默认浏览器打开 OpenAI 授权页。预览模式不读钥匙串。
        let chatGPT = ChatGPTSession(store: Self.memoryPreviewDirectory() == nil ? keychain : InMemorySecretStore(), openURL: { url in
            await MainActor.run { _ = NSWorkspace.shared.open(url) }
        })
        var claudeWorkdir = FileManager.default.temporaryDirectory.appendingPathComponent("amai-claude-cli")
        var configWarning: String?
        var startupError: String?
        var migrationError: String?
        var config = AppConfiguration.default
        let preview = Self.memoryPreviewDirectory()
        do {
            if let preview {
                // 隔离预览：只浏览给定目录中的记忆。不读真实配置，不创建采集、抽取、同步、整理与任何模型客户端。
                let resolved = AmaiPaths(root: preview.appendingPathComponent("support", isDirectory: true))
                try resolved.ensureDirectories()
                paths = resolved
                config.memory = MemoryConfiguration(root: preview.appendingPathComponent("memory", isDirectory: true).path)
                memoryIndex = MemoryIndex(
                    root: config.memory.rootURL,
                    database: try MemoryIndexDatabase(path: resolved.index.appendingPathComponent("memory.sqlite").path)
                )
                // 只读取预览目录中已有的合成片段供旧时间线展示；没有抽取流水线写入。
                store = try ExtractionStore(root: resolved.extracted)
                // 主窗口读主数据库：预览目录里建一个独立的库，稍后写入合成数据（`PreviewDatabaseSeed`）。
                // `--memory-preview-legacy` 不建库，用来检查还没有切换时的旧窗口（Markdown 样本与合成时间线片段）。
                if !CommandLine.arguments.contains("--memory-preview-legacy") {
                    observationStore = try AmaiDatabase(directory: resolved.store)
                }
                throw PreviewMode.ready
            }
            let resolved = try AmaiPaths.standard()
            try resolved.ensureDirectories()
            let loaded = ConfigStore.load(from: resolved.config)
            config = loaded.configuration
            configWarning = loaded.error
            // 首次启动：记忆语言按系统首选语言设定一次并保存，之后不再跟随系统。配置读取出错时不写，避免覆盖原文件。
            if !config.memory.languageIsExplicit, loaded.error == nil {
                config.memory.language = MemoryLanguage.initial(preferredLanguages: Locale.preferredLanguages)
                try? ConfigStore.save(config, to: resolved.config)
            }
            paths = resolved
            claudeWorkdir = resolved.root.appendingPathComponent("claude-cli", isDirectory: true)

            let perception = try PerceptionCoordinator(paths: resolved, configuration: config.perception)
            coordinator = perception
            let spoolReader = SpoolReader(spool: perception.spool)
            reader = spoolReader
            let extractedStore = try ExtractionStore(root: resolved.extracted)
            store = extractedStore
            // 抽取与记忆整理共用一个本地模型实例，避免重复加载权重。
            let model = MLXModelProvider(modelTag: config.extraction.modelTag)
            localModel = model
            // 电池低于 40%、低电量模式或过热时推迟推理，插电后追赶。
            // 用户正在用助手时后台任务也整批推迟：交互式推理优先，不与它争 GPU 和内存。
            let heavyWorkAllowed: @Sendable () -> Bool = { [perception] in
                if InferenceGate.shared.interactiveRecentlyActive() { return false }
                switch perception.currentPowerProfile {
                case .performance, .balanced: return true
                case .saver, .paused: return false
                }
            }
            heavyWork = heavyWorkAllowed
            // 感知数据的持久化（ADR-0013）：从原始缓冲读取画面 → 识别文字 → 脱敏 → 主数据库。不经过任何模型：
            // 模型没装、出错都不影响它；它自己打不开数据库时只是不保存屏幕文字，其余功能照常。
            if config.observations.enabled {
                do {
                    let database = try AmaiDatabase(directory: resolved.store)
                    observationStore = database
                    var options = LegacySpoolFeeder.Options()
                    options.backfill = TimeInterval(config.observations.backfillHours) * 3600
                    options.dutyCycle = config.observations.ocrDutyCycle
                    options.storesImages = config.observations.storesImages
                    let bridge: ObservationBridge
                    switch config.observations.source {
                    case .spool:
                        bridge = ObservationBridge(store: database, origin: LegacySpoolFeeder.origin)
                        observationFeeder = LegacySpoolFeeder(
                            dependencies: .init(
                                reader: spoolReader,
                                ocr: VisionTextRecognizer(),
                                bridge: bridge,
                                store: database,
                                // 文字识别同样耗电，也会用到 GPU / 神经网络引擎：省电档、用户正在用助手时推迟，
                                // 画面留在原始缓冲里，之后补上。
                                shouldRun: heavyWorkAllowed
                            ),
                            options: options
                        )
                    case .windows:
                        // 窗口级采集（ADR-0013）：采集时逐窗口识别文字、读辅助功能，批次由感知层直接推给 Bridge。
                        // 不创建常驻的旧缓冲供数；切换之前留在旧缓冲里的画面在启动时读完（见下方 `spoolDrain`）。
                        bridge = ObservationBridge(store: database, origin: ObservationBridge.batchOrigin)
                        var ingestOptions = WindowBatchIngest.Options()
                        ingestOptions.storesImages = config.observations.storesImages
                        windowIngest = WindowBatchIngest(bridge: bridge, options: ingestOptions)
                        spoolDrainOptions = options
                    }
                    observationBridge = bridge
                    // 事后识别：两种来源都启动（`spool` 时补完之前以 `windows` 运行时留下的待识别记录；没有就什么都不做）。
                    // 与供数共用"能否做重活"的判断。按现在的窗口级排除规则已被排除的窗口不再补识别（规则改后重启生效）。
                    var deferredOptions = DeferredRecognizer.Options()
                    deferredOptions.dutyCycle = config.observations.ocrDutyCycle
                    let windowPolicy = config.perception.exclusions.windowPolicy(
                        ownBundleIds: Bundle.main.bundleIdentifier.map { [$0] } ?? []
                    )
                    deferredRecognizer = DeferredRecognizer(
                        dependencies: .init(
                            reader: spoolReader,
                            ocr: VisionTextRecognizer(),
                            bridge: bridge,
                            store: database,
                            shouldRun: heavyWorkAllowed,
                            isExcluded: { (context: PrivacyContext) in
                                windowPolicy.decision(
                                    isOwnerKnown: true, bundleId: context.bundleId, appName: context.appName, title: context.windowTitle
                                ) != .allowed
                            },
                            // 补做识别后用同一张裁出的画面与它的识别结果永久脱敏、入库（与实时的窗口画面同一条路径）。
                            storesImages: config.observations.storesImages
                        ),
                        options: deferredOptions
                    )
                } catch {
                    observationStoreError = String(localized: "感知数据的数据库无法打开，屏幕文字暂时不会保存。原文件已原样保留")
                    AmaiLog.logger("app").error("observation store unavailable: \(String(describing: error), privacy: .public)")
                }
            }
            var extractionOptions = ExtractionPipeline.Options()
            extractionOptions.language = config.memory.language
            let built = ExtractionPipeline(dependencies: .init(
                reader: spoolReader,
                model: model,
                ocr: VisionTextRecognizer(),
                store: extractedStore,
                shouldRun: heavyWorkAllowed
            ), options: extractionOptions)
            pipeline = built

            // 先把旧布局（summary.md、work/ 等）迁移到 Schema v1，再启动同步与整理，避免整理读写到一半迁移的文件。
            do {
                let migrated = try SchemaMigration(root: config.memory.rootURL).migrate()
                if !migrated.migrated.isEmpty {
                    AmaiLog.logger("app").info("memory schema v1 migration: \(migrated.migrated.count) files, \(migrated.itemsCarried) items")
                }
            } catch {
                migrationError = String(localized: "记忆迁移未完成，旧文件已原样保留：\(String(describing: error))")
                AmaiLog.logger("app").error("memory migration failed: \(String(describing: error), privacy: .public)")
            }
            let memoryStore = try MemoryStore(root: config.memory.rootURL, language: config.memory.language)
            store_ = memoryStore
            let index = MemoryIndex(
                root: config.memory.rootURL,
                database: try MemoryIndexDatabase(path: resolved.index.appendingPathComponent("memory.sqlite").path)
            )
            memoryIndex = index
            memorySync = MemorySync(
                source: ExtractionSegmentSource(store: extractedStore),
                store: memoryStore,
                index: index,
                stateURL: resolved.index.appendingPathComponent("memory-sync.json")
            )
            var consolidationOptions = Consolidator.Options()
            consolidationOptions.language = config.memory.language
            consolidator = Consolidator(
                store: memoryStore,
                source: ExtractionSegmentSource(store: extractedStore),
                model: ConsolidationModelFactory.make(config.consolidationModel, context: ConsolidationModelContext(
                    local: model, keychain: keychain, chatGPT: chatGPT,
                    claudeWorkdir: resolved.root.appendingPathComponent("claude-cli", isDirectory: true)
                )),
                snapshots: SnapshotStore(root: resolved.root.appendingPathComponent("snapshots", isDirectory: true)),
                stateURL: resolved.index.appendingPathComponent("consolidation.json"),
                options: consolidationOptions,
                shouldRun: heavyWorkAllowed
            )
        } catch PreviewMode.ready {
            AmaiLog.logger("app").info("memory preview mode")
        } catch {
            startupError = String(localized: "初始化失败：\(String(describing: error))")
            AmaiLog.logger("app").error("startup failed: \(String(describing: error), privacy: .public)")
        }
        // 记忆的真相（ADR-0014，切换由 `amai-store memory-switch execute` 在用户确认后执行，标记在数据库里）。
        // 切换之后旧的抽取、同步与整理都不再启动：它们只为写 Markdown 记忆服务，而 Markdown 现在是数据库的导出。
        // 隔离预览里的库只有合成数据，直接当作已经切换。
        let truthIsDatabase = preview != nil
            ? observationStore != nil
            : ((try? observationStore?.memoryTruthSwitchedAt()) ?? nil) != nil
        if truthIsDatabase {
            pipeline = nil
            memorySync = nil
            consolidator = nil
            AmaiLog.logger("app").info("memory truth is the database; legacy extraction and consolidation are not started")
        }
        self.memoryTruthIsDatabase = truthIsDatabase
        self.paths = paths
        self.coordinator = coordinator
        self.reader = reader
        self.extractionStore = store
        self.pipeline = pipeline
        self.memorySync = memorySync
        self.memoryStore = store_
        self.memoryIndex = memoryIndex
        self.consolidator = consolidator
        self.observationStore = observationStore
        self.observationFeeder = observationFeeder
        self.windowIngest = windowIngest
        self.deferredRecognizer = deferredRecognizer
        self.observationStoreError = observationStoreError
        self.localModel = localModel
        self.chatGPT = chatGPT
        self.claudeWorkdir = claudeWorkdir
        self.configuration = config
        self.consolidationModel = config.consolidationModel
        self.memoryRoot = config.memory.rootURL
        self.configWarning = configWarning
        self.startupError = startupError
        self.migrationError = migrationError
        self.modelTag = config.extraction.modelTag
        self.modelInstalled = LocalInferenceBackend.isInstalled(tag: config.extraction.modelTag)
        self.isMemoryPreview = preview != nil
        self.isPreparingPreview = preview != nil && observationStore != nil
        self.showsOnboarding = preview == nil
            ? startupError == nil && Self.needsOnboarding()
            : CommandLine.arguments.contains("--onboarding-tour")

        if let pipeline {
            let extraction = config.extraction
            Task {
                await pipeline.apply(extraction)
                await pipeline.start()
            }
        }
        if let memorySync {
            Task { await memorySync.start() }
        }
        if let observationFeeder, let observationStore {
            Task {
                // 之前以 `windows` 运行过：旧缓冲的水位前移到窗口级批次最后写到的时间，那之前的画面不再以整屏形式重复入库。
                do {
                    try await ObservationSourceHandoff.beginSpoolSource(store: observationStore)
                } catch {
                    AmaiLog.logger("app").error("spool source handoff failed: \(String(describing: type(of: error)), privacy: .public)")
                }
                await observationFeeder.start()
            }
        }
        if let deferredRecognizer {
            Task { await deferredRecognizer.start() }
        }
        if truthIsDatabase, preview == nil, let observationStore {
            startMemoryExport(observationStore, root: config.memory.rootURL, language: config.memory.language)
        }
        // 预览里的库不做后台维护：按保留期限清理会把合成数据里"很久以前"的那几条删掉。
        if let observationStore, preview == nil {
            startObservationMaintenance(observationStore, bridge: observationBridge, retentionDays: config.observations.textRetentionDays)
        }
        if preview != nil, let observationStore {
            Task { await self.preparePreviewDatabase(observationStore) }
        }
        // 迁移失败时不启动整理：整理会写 general.md / work.md，而旧文件还没搬完。
        if let consolidator, migrationError == nil {
            Task { await consolidator.start() }
        }
        // 先恢复异常退出残留的分段，再恢复采集，避免新分段被误当成残留处理。
        if let coordinator {
            let windowSource = windowIngest.flatMap { ingest in observationStore.map { (ingest, $0) } }
        let attachesImages = config.observations.storesImages
            let spoolReader = reader
            let drainOptions = spoolDrainOptions
            let shouldRecognize = heavyWork ?? { true }
            Task {
                await coordinator.recoverInterruptedSegments()
                var cutover: Date?
                if case let (ingest, database)? = windowSource {
                    // 数据来源为 `windows`：在开始采集之前记下切换时刻，并把批次的下游接到感知层。
                    // 省电、用户正在用助手时不做文字识别，窗口照常入库、记为待事后识别（`DeferredRecognizer` 补上）；辅助功能照常读取。
                    do {
                        cutover = try await ObservationSourceHandoff.beginWindowsSource(store: database)
                    } catch {
                        AmaiLog.logger("app").error("windows source handoff failed: \(String(describing: type(of: error)), privacy: .public)")
                    }
                    await coordinator.setBatchSink(ingest, shouldRecognize: shouldRecognize, attachesImages: attachesImages)
                }
                self.restoreCaptureState()
                if let cutover, let spoolReader, let database = windowSource?.1 {
                    await self.drainSpool(until: cutover, reader: spoolReader, store: database, options: drainOptions, shouldRun: shouldRecognize)
                }
            }
        }
        if preview == nil, startupError == nil, let paths {
            let assistant = AssistantController(
                configuration: config.assistant,
                environment: AssistantController.Environment(
                    live: coordinator?.live,
                    memoryRoot: config.memory.rootURL,
                    memoryIndex: memoryIndex,
                    // 切换之后助手从主数据库检索（ADR-0014）；检索索引是它自己的、可重建的缓存。切换之前仍读记忆目录。
                    database: memoryTruthIsDatabase ? observationStore : nil,
                    recallIndex: memoryTruthIsDatabase ? (try? MemoryIndexDatabase(path: paths.index.appendingPathComponent("assistant-recall.sqlite").path))
                        .map { MemoryIndex(root: config.memory.rootURL, database: $0) } : nil,
                    embedder: memoryEmbedder,
                    keychain: keychain,
                    chatGPT: chatGPT,
                    claudeWorkdir: claudeWorkdir,
                    storeURL: paths.index.appendingPathComponent("assistant.sqlite"),
                    language: { [weak self] in self?.memoryLanguage ?? .default },
                    openSource: { [weak self] source in self?.openMemorySource(source) },
                    openSettings: { [weak self] in self?.requestSettings(tab: .assistant) }
                )
            )
            self.assistant = assistant
            // 引导完成之前不注册快捷键。
            if !showsOnboarding { assistant.registerHotKeys() }
            if let coordinator {
                Task { await coordinator.startInteractiveTracking() }
            }
        }
        // 记忆生成任务（P5 影子模式）：只在主数据库可用时创建，按设置决定是否运行（默认关闭）。
        // 切换之前 Markdown 是真相：它写的活动与记忆只在主数据库里作对照，不被任何对外功能读取。
        if preview == nil, startupError == nil, let observationStore {
            var options = MemoryGenerationRunner.Options()
            options.initialBackfill = TimeInterval(config.memoryGeneration.initialBackfillHours) * 3600
            let source = config.observations.source
            let classification = PrivacyClassificationService(store: observationStore) { [weak self] in
                await self?.privacyClassifierAvailability() ?? .unavailable("app shutting down")
            }
            privacyClassification = classification
            memoryGeneration = MemoryGenerationRunner(
                dependencies: .init(
                    database: observationStore,
                    language: { [weak self] in await self?.memoryLanguage ?? .default },
                    engine: { [weak self] in await self?.memoryGenerationEngine() ?? .fallback(reason: "app shutting down") },
                    // 与抽取、整理、事后识别共用"能否做重活"的判断（省电档、用户正在用助手时推迟）。
                    shouldRun: heavyWork ?? { false },
                    ingestedUntil: { [weak self] in
                        // 已经入库到哪里：旧缓冲供数看它的水位；窗口级采集是实时的，但切换前留下的旧缓冲还没读完时看旧缓冲的水位。
                        if source == .windows, await self?.isDrainingSpool() != true { return Date() }
                        if source == .windows { AmaiLog.logger("memory-agent.schedule").notice("ingested-until waits for the legacy spool drain") }
                        return try await observationStore.cursor(LegacySpoolFeeder.cursorName) ?? .distantPast
                    },
                    // 只分类运行中实际读到的感知数据（ADR-0015，2026-11-28）。没有可用的分类器（本机模式）时不自动分类，
                    // 由模型用 classify_content 定级。
                    readClassification: { [weak self] in
                        guard case .available = await self?.privacyClassifierAvailability() else { return nil }
                        return ReadClassification(
                            observations: { ids in await classification.classify(observations: ids, trigger: "memory-agent:read", principal: nil) },
                            blocks: { ids in await classification.classify(blocks: ids, trigger: "memory-agent:overview") }
                        )
                    }
                ),
                options: options
            )
            Task { await self.syncMemoryGeneration() }
        }
        startPolling()
        // 预览模式不联网检查更新；`--preview-update <版本>` 只用来在预览中查看"有新版本"时的菜单栏与菜单。
        if preview == nil {
            updates.start()
        } else if let i = CommandLine.arguments.firstIndex(of: "--preview-update"), i + 1 < CommandLine.arguments.count {
            updates.showAvailableForPreview(CommandLine.arguments[i + 1])
        }

        // 开发用启动参数：open .build/Amai.app --args --consolidate-today [--update-general]
        let args = CommandLine.arguments
        if migrationError == nil, args.contains("--consolidate-today") || args.contains("--update-general") {
            Task { [weak self] in
                guard let self, let consolidator = self.consolidator, let memorySync = self.memorySync else { return }
                await memorySync.syncOnce()
                if args.contains("--consolidate-today") { _ = try? await consolidator.consolidateDay(Date()) }
                if args.contains("--update-general") { _ = try? await consolidator.updateGeneral() }
                await memorySync.syncOnce()
                await self.refresh()
            }
        }
        if isMemoryPreview, let i = args.firstIndex(of: "--memory-preview-tour"), i + 1 < args.count {
            let output = URL(fileURLWithPath: args[i + 1], isDirectory: true)
            Task { await MemoryPreviewTour.run(model: self, output: output) }
        }
        if isMemoryPreview, let i = args.firstIndex(of: "--menubar-tour"), i + 1 < args.count {
            let output = URL(fileURLWithPath: args[i + 1], isDirectory: true)
            Task { await MemoryPreviewTour.runMenuBar(output: output) }
        }
        if isMemoryPreview, let i = args.firstIndex(of: "--onboarding-tour"), i + 1 < args.count {
            let output = URL(fileURLWithPath: args[i + 1], isDirectory: true)
            Task { await MemoryPreviewTour.runOnboarding(model: self, output: output) }
        }
        if isMemoryPreview, let i = args.firstIndex(of: "--inference-check"), i + 1 < args.count {
            let output = URL(fileURLWithPath: args[i + 1], isDirectory: true)
            let tag = args.firstIndex(of: "--inference-model").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
            let download = args.contains("--inference-download")
            Task { await MemoryPreviewTour.runInferenceCheck(output: output, modelTag: tag, download: download) }
        }
        // 开发用：助手的端到端检查（合成记忆 + 本地模型），见 AssistantCheck。
        if isMemoryPreview, let i = args.firstIndex(of: "--assistant-check"), i + 1 < args.count {
            let output = URL(fileURLWithPath: args[i + 1], isDirectory: true)
            let tag = args.firstIndex(of: "--assistant-model").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
            let store = args.firstIndex(of: "--assistant-store").flatMap { $0 + 1 < args.count ? URL(fileURLWithPath: args[$0 + 1], isDirectory: true) : nil }
            Task { await AssistantCheck.run(model: self, output: output, modelTag: tag, storeDirectory: store) }
        }
        // 开发用：用合成场景评测记忆整理，只在临时目录中运行，不读写真实记忆。
        // open .build/Amai.app --args --memory-eval <scenarios.json> --eval-output <目录> [--eval-local]
        if let i = args.firstIndex(of: "--memory-eval"), i + 1 < args.count, let context = modelContext {
            let scenarios = URL(fileURLWithPath: args[i + 1])
            let output = args.firstIndex(of: "--eval-output").flatMap { $0 + 1 < args.count ? URL(fileURLWithPath: args[$0 + 1]) : nil }
                ?? FileManager.default.temporaryDirectory.appendingPathComponent("amai-memory-eval")
            var config = consolidationModel
            if args.contains("--eval-local") { config.mode = .local }
            let model = ConsolidationModelFactory.make(config, context: context)
            Task.detached {
                await MemoryEvalCommand.run(scenarios: scenarios, output: output, model: model)
            }
        }
    }

    /// 切换到 `windows` 之前留在旧原始缓冲里、还没读完的画面：只读到切换时刻为止（之后的画面归窗口级采集），
    /// 读不了的（分段还在写入、识别失败待重试、不允许做重活）过一会儿再读，直到读完。
    private func drainSpool(
        until cutover: Date, reader: any PerceptionReading, store: AmaiDatabase,
        options: LegacySpoolFeeder.Options, shouldRun: @escaping @Sendable () -> Bool
    ) async {
        let drain = LegacySpoolFeeder(
            dependencies: .init(
                reader: BoundedPerceptionReader(base: reader, until: cutover),
                ocr: VisionTextRecognizer(),
                // 这些是旧缓冲的整屏画面：按旧缓冲的来源入库。
                bridge: ObservationBridge(store: store, origin: LegacySpoolFeeder.origin),
                store: store,
                shouldRun: shouldRun
            ),
            options: options
        )
        spoolDrain = drain
        while !(await ObservationSourceHandoff.drainSpool(drain)) {
            try? await Task.sleep(for: .seconds(options.interval))
        }
        spoolDrain = nil
    }

    // MARK: - Perception actions

    /// 用户最后一次选择的采集状态。退出应用不改变它，下次启动时恢复：
    /// 采集始终由用户显式开启，应用只是记住这个选择。
    private enum CaptureIntent: String {
        case running, paused
    }

    private static let captureIntentKey = "amai.captureIntent"

    private var captureIntent: CaptureIntent? {
        get { UserDefaults.standard.string(forKey: Self.captureIntentKey).flatMap(CaptureIntent.init(rawValue:)) }
        set { UserDefaults.standard.set(newValue?.rawValue, forKey: Self.captureIntentKey) }
    }

    private func restoreCaptureState() {
        guard let coordinator, let intent = captureIntent else { return }
        Task {
            await coordinator.start()
            if intent == .paused { await coordinator.pause() }
            await refresh()
        }
    }

    func start() {
        captureIntent = .running
        Task { await coordinator?.start(); await refresh() }
    }

    func pause() {
        captureIntent = .paused
        Task { await coordinator?.pause(); await refresh() }
    }

    func resume() {
        captureIntent = .running
        Task { await coordinator?.resume(); await refresh() }
    }

    /// 退出前先停止采集，让写入中的视频分段正常收尾。
    func quit() {
        Task {
            await stopServices()
            NSApplication.shared.terminate(nil)
        }
    }

    /// 退出、重新启动与升级前共用的收尾：停止记忆生成、整理、同步、抽取与采集。
    private func stopServices() async {
        // 进行中的记忆生成被取消：以 cancelled 写完运行记录，游标不动，下次启动重跑这一段。
        await memoryGeneration?.stop()
        memoryGenerationRunning = false
        // 进行中的分类被取消、不写回；那些内容保持未分类，下次需要时再分。
        await privacyClassification?.cancelAll()
        // 进行中的事后识别被取消、不写入；那条记录仍在等待，下次启动后补上。
        await deferredRecognizer?.stop()
        // 旧缓冲供数（与切换前的读完）：停下后水位停在已写入的位置，下次启动续读。
        await observationFeeder?.stop()
        await spoolDrain?.stop()
        memoryExportTask?.cancel()
        await consolidator?.stop()
        await memorySync?.stop()
        await pipeline?.stop()
        await coordinator?.stop()
        // 采集停了之后再停图像队列：还没脱敏的画面随之丢弃（文字已经入库，那些感知数据没有图像）。
        await windowIngest?.stop()
    }

    /// 菜单中的"更新到 vX"。Homebrew 安装的副本：确认后收尾退出，由独立的 shell 升级并重新打开；
    /// 其他副本（开发构建、手动下载）无法原地升级，打开下载页面。
    func installUpdate() {
        guard let target = updates.availableVersion, !isMemoryPreview else { return }
        guard let brew = updates.brewForThisInstall else {
            updates.openReleasesPage()
            return
        }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = String(localized: "更新到 Amai v\(target)？")
        alert.informativeText = String(localized: "Amai 会先退出，用 Homebrew 安装新版本后自动重新打开，通常一分钟内完成。这段时间不会记录屏幕，记忆与设置保持不变。")
        alert.addButton(withTitle: String(localized: "更新"))
        alert.addButton(withTitle: String(localized: "取消"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let bundlePath = Bundle.main.bundlePath
        Task {
            await stopServices()
            do {
                try updates.launchUpgrade(brew: brew, target: target)
            } catch {
                // 升级没能启动（极少见）：照常重新打开，升级记录会让菜单显示"更新失败"。
                AmaiLog.logger("update").error("could not start upgrade: \(String(describing: error), privacy: .public)")
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/bin/sh")
                process.arguments = ["-c", "sleep 1; /usr/bin/open \"$0\"", bundlePath]
                try? process.run()
            }
            NSApplication.shared.terminate(nil)
        }
    }

    /// 重新启动 Amai：先像退出时一样收尾，再由一个短命的 shell 在本进程退出后重新打开 App。
    /// macOS 的屏幕录制授权只在 App 重新启动后生效。
    func relaunch() {
        let bundlePath = Bundle.main.bundlePath
        Task {
            await stopServices()
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", "sleep 1; /usr/bin/open \"$0\"", bundlePath]
            try? process.run()
            NSApplication.shared.terminate(nil)
        }
    }

    // MARK: - Onboarding

    private static let onboardingCompletedKey = "amai.onboardingCompleted"

    /// 只有从未开始过记录的新用户才需要引导；在引导出现之前就用过 Amai 的用户（记录过采集状态）直接视为已完成。
    private static func needsOnboarding() -> Bool {
        let defaults = UserDefaults.standard
        if defaults.bool(forKey: onboardingCompletedKey) { return false }
        if defaults.string(forKey: captureIntentKey) != nil {
            defaults.set(true, forKey: onboardingCompletedKey)
            return false
        }
        return true
    }

    let onboarding = OnboardingState()
    /// 引导未完成：菜单只保留"继续设置"与"退出"，也不开始记录。
    private(set) var showsOnboarding: Bool
    private let screenRecordingGrantedAtLaunch = ScreenRecordingPermission.isGranted()

    /// 引导中的选择有些要重启才生效：新授予的屏幕录制权限、改选的本地模型。界面语言即时生效。
    var onboardingNeedsRelaunch: Bool {
        guard !isMemoryPreview else { return false }
        return (onboarding.screenRecordingGranted && !screenRecordingGrantedAtLaunch)
            || selectedModelTag != modelTag
    }

    /// 配置中选定的本地模型是否已下载（下载完成后重新检查）。
    var selectedModelInstalled: Bool {
        _ = installedModelsVersion
        return LocalInferenceBackend.isInstalled(tag: selectedModelTag)
    }

    /// 从设置中重新打开引导。已在记录的用户完成时保持原来的记录状态。
    func reopenOnboarding() {
        onboarding.step = .welcome
        onboarding.memoryModelApplied = false
        showsOnboarding = true
    }

    /// 完成引导并开始记录；需要重启时只记下"开始记录"，由重启后的恢复流程开始采集。
    func finishOnboarding() {
        showsOnboarding = false
        guard !isMemoryPreview else { return }
        UserDefaults.standard.set(true, forKey: Self.onboardingCompletedKey)
        assistant?.registerHotKeys()
        if onboardingNeedsRelaunch {
            if captureIntent == nil { captureIntent = .running }
            relaunch()
        } else if captureIntent == nil {
            start()
        }
    }

    func requestScreenRecording() {
        guard !isMemoryPreview else { return }
        if !ScreenRecordingPermission.request() {
            ScreenRecordingPermission.openSystemSettings()
        }
    }

    func openSystemSettings() {
        ScreenRecordingPermission.openSystemSettings()
    }

    func revealRawFolder() {
        guard let paths else { return }
        NSWorkspace.shared.activateFileViewerSelecting([paths.raw])
    }

    func revealConfig() {
        guard let paths else { return }
        NSWorkspace.shared.activateFileViewerSelecting([paths.config])
    }

    func openMemoryFolder() {
        try? FileManager.default.createDirectory(at: memoryRoot, withIntermediateDirectories: true)
        NSWorkspace.shared.open(memoryRoot)
    }

    // MARK: - Memory browser

    /// 主窗口（记忆已经切换到主数据库时）：活动、记忆、屏幕记录三个页面与它们之间的跳转。
    /// 还没有切换的安装为 nil，主窗口仍是旧的 Markdown 浏览窗口（`memoryBrowser`）。
    @ObservationIgnored private(set) lazy var mainWindow: MainWindowModel? = {
        guard memoryTruthIsDatabase, let activityRecords, let memoryItems, let observationBrowser else { return nil }
        return MainWindowModel(activity: activityRecords, memory: memoryItems, screen: observationBrowser)
    }()

    /// 旧主窗口的界面状态（当前页面、日期、搜索等）。只在还没有切换到主数据库时使用。
    let memoryBrowser = MemoryBrowserController()

    /// 从菜单打开主窗口：回到默认页面（新窗口是「记忆」，旧窗口是「综合」）。
    func showDefaultPage() {
        mainWindow?.showDefault()
        memoryBrowser.showDefault()
    }

    /// 记忆窗口使用的只读接口（与今后的外部 Agent 接入共用）。
    var memoryLibrary: MemoryLibrary {
        MemoryLibrary(root: memoryRoot, index: memoryIndex)
    }

    var memoryBrowserEnvironment: MemoryBrowserEnvironment {
        let index = memoryIndex
        let library = memoryLibrary
        return MemoryBrowserEnvironment(
            library: library,
            search: { query in
                guard let index else { return [] }
                // 先增量刷新索引，纳入用户刚在编辑器里做的修改。
                _ = try? await index.refresh()
                return (try? await library.search(query, limit: 40)) ?? []
            },
            openFile: { [weak self] url in self?.openMemoryFile(url) },
            reveal: { [weak self] url in self?.revealInFinder(url) }
        )
    }

    /// 用默认应用打开记忆文件（Markdown 编辑器）。
    func openMemoryFile(_ url: URL) {
        NSWorkspace.shared.open(url)
    }

    /// 在访达中显示记忆文件或文件夹。
    func revealInFinder(_ url: URL?) {
        let target = url.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil } ?? memoryRoot
        NSWorkspace.shared.activateFileViewerSelecting([target])
    }

    /// 手动整理今天：生成今天的日终摘要并整理路由到的分区（不影响凌晨的正式整理）。
    func consolidateToday() {
        guard let consolidator, let memorySync, migrationError == nil else { return }
        Task {
            await memorySync.syncOnce()
            _ = try? await consolidator.consolidateDay(Date())
            await memorySync.syncOnce()
            await refresh()
        }
    }

    func updateGeneralNow() {
        guard let consolidator, let memorySync, migrationError == nil else { return }
        Task {
            _ = try? await consolidator.updateGeneral()
            await memorySync.syncOnce()
            await refresh()
        }
    }

    // MARK: - Consolidation model

    var consolidationModelLabel: String {
        ConsolidationModelFactory.label(consolidationModel, localIdentifier: localModel?.identifier ?? String(localized: "本地模型"))
    }

    private var modelContext: ConsolidationModelContext? {
        guard let localModel else { return nil }
        return ConsolidationModelContext(local: localModel, keychain: keychain, chatGPT: chatGPT, claudeWorkdir: claudeWorkdir)
    }

    /// 保存整理模型配置并立即切换。返回错误说明（成功为 nil）。
    func applyConsolidationModel(_ new: ConsolidationModelConfiguration) async -> String? {
        guard let paths, let context = modelContext, let consolidator else { return String(localized: "应用未正确初始化") }
        var updated = configuration
        updated.consolidationModel = new
        do {
            try ConfigStore.save(updated, to: paths.config)
        } catch {
            return String(localized: "保存配置失败：\(String(describing: error))")
        }
        configuration = updated
        consolidationModel = new
        await consolidator.setModel(ConsolidationModelFactory.make(new, context: context))
        AmaiLog.logger("app").info("consolidation model switched to \(new.mode.rawValue, privacy: .public)")
        // 记忆生成沿用这个模型：换掉的云端引擎的授权随之撤销（新的云端模型要重新确认发送范围）。
        await syncMemoryGeneration()
        return nil
    }

    // MARK: - Memory generation (P5 shadow)

    private var memoryEngineContext: MemoryGenerationEngineFactory.Context {
        MemoryGenerationEngineFactory.Context(
            keychain: keychain, chatGPT: chatGPT, localModelTag: modelTag, relay: MemoryGenerationEngineFactory.bundledRelay()
        )
    }

    /// 调度方每次运行前取一次。云端模型没有确认过发送范围时不给执行器（改跑兜底时间线）：存储层也没有它的授权。
    func memoryGenerationEngine() -> MemoryGenerationRunner.Engine {
        MemoryGenerationEngineFactory.engine(
            consolidationModel, confirmed: configuration.memoryGeneration.confirmedCloudEngine, context: memoryEngineContext
        )
    }

    var memoryGenerationConfiguration: MemoryGenerationConfiguration { configuration.memoryGeneration }

    /// 当前的记忆整理模型作为记忆生成引擎时会把内容发往云端：它的主体名（确认用）与服务名（说明用）。本机模型为 nil。
    var memoryGenerationCloudEngine: (principal: String, service: String)? {
        guard consolidationModel.mode.isCloud,
              let engine = MemoryGenerationEngineFactory.principal(consolidationModel, context: memoryEngineContext),
              engine.sendsDataOffDevice
        else { return nil }
        return (engine.name, consolidationModel.serviceName)
    }

    /// 最近一次运行的状态（设置页显示）。
    func memoryGenerationStatus() async -> MemoryGenerationRunner.Status? {
        await memoryGeneration?.status
    }

    private func isDrainingSpool() -> Bool { spoolDrain != nil }

    /// 保存记忆生成的设置并立即生效。`confirmCloudEngine` 是用户刚确认发送范围的那个云端引擎的主体名。
    func applyMemoryGeneration(enabled: Bool, confirmCloudEngine: String? = nil) async -> String? {
        guard let paths, !isMemoryPreview else { return String(localized: "预览模式不能修改设置") }
        var updated = configuration
        updated.memoryGeneration.enabled = enabled
        if let confirmCloudEngine { updated.memoryGeneration.confirmedCloudEngine = confirmCloudEngine }
        do {
            try ConfigStore.save(updated, to: paths.config)
        } catch {
            return String(localized: "保存配置失败：\(String(describing: error))")
        }
        configuration = updated
        return await syncMemoryGeneration()
    }

    /// 让云端引擎的授权记录与运行状态和设置一致（启动时、改了这一项、记忆整理模型、图像开关之后）。
    /// 授权只在三条都满足时写下：已开启、选的是这个云端模型、对它确认过发送范围；其余情况撤销（`CloudEngineGrant`）。
    @discardableResult
    private func syncMemoryGeneration() async -> String? {
        guard let observationStore, let scheduler = memoryGeneration else { return nil }
        let settings = configuration.memoryGeneration
        do {
            let revoked = try await MemoryGenerationEngineFactory.syncGrant(
                observationStore, enabled: settings.enabled, cloudEngine: memoryGenerationCloudEngine?.principal,
                confirmed: settings.confirmedCloudEngine, allowsImages: configuration.observations.cloudEngineImages,
                assistant: assistant?.cloudPrincipal
            )
            if !revoked.isEmpty { AmaiLog.logger("app").info("revoked \(revoked.count) cloud engine grant(s)") }
            memoryGenerationError = nil
        } catch {
            memoryGenerationError = String(localized: "记忆生成引擎的授权没有更新：\(String(describing: type(of: error)))")
            AmaiLog.logger("app").error("cloud engine grant sync failed: \(String(describing: type(of: error)), privacy: .public)")
        }
        if settings.enabled, !memoryGenerationRunning {
            memoryGenerationRunning = true
            await scheduler.start()
        } else if !settings.enabled, memoryGenerationRunning {
            memoryGenerationRunning = false
            await scheduler.stop()
        }
        return memoryGenerationError
    }

    /// 用户在社交页发起：让记忆生成的模型把已有的记忆关联到人物（ADR-0016）。成功返回 nil，否则返回给用户看的说明。
    ///
    /// 用的是记忆生成的同一个引擎：记忆生成没有开启时不运行（云端引擎的授权也只在开启时存在）。
    func identifyPeople() async -> String? {
        guard !isMemoryPreview, configuration.memoryGeneration.enabled, let memoryGeneration else {
            return String(localized: "记忆生成没有开启。在设置里开启之后才能识别人物。")
        }
        switch await memoryGeneration.identifyPeople() {
        case .finished(let completed, _, _, _):
            return completed ? nil : String(localized: "这次识别没有做完，已经关联的部分保留着。可以再运行一次继续。")
        case .busy:
            return String(localized: "Amai 正在整理记忆，稍后再试。")
        case .unavailable:
            return String(localized: "记忆生成的模型现在不可用。请在设置里检查模型。")
        case .failed:
            return String(localized: "识别人物没有成功。")
        }
    }

    /// 按需分类的分类器：Memory 层配置的模型（`MemoryEngineClassifierFactory`）。本机模型下没有合格的本地分类器，不可用。
    func privacyClassifierAvailability() -> PrivacyClassificationService.Availability {
        MemoryEngineClassifierFactory.make(consolidationModel, context: .init(keychain: keychain, chatGPT: chatGPT))
    }

    // MARK: - Assistant

    /// 保存助手配置并立即生效。返回错误说明（成功为 nil）。
    func applyAssistant(_ new: AssistantConfiguration) -> String? {
        guard let paths, !isMemoryPreview else { return String(localized: "预览模式不能修改设置") }
        var updated = configuration
        updated.assistant = new
        do {
            try ConfigStore.save(updated, to: paths.config)
        } catch {
            return String(localized: "保存配置失败：\(String(describing: error))")
        }
        configuration = updated
        assistant?.apply(new)
        // 助手换成（或不再用）云端模型时，它读主数据库的引擎授权跟着变。
        Task { await self.syncMemoryGeneration() }
        return nil
    }

    /// 助手回答里的记忆来源被点击：在主窗口打开对应的分类，或那一天的活动。
    func openMemorySource(_ source: MemorySource) {
        if let mainWindow {
            Task {
                if source.category == .daily, let date = source.date {
                    await mainWindow.showActivity(day: date)
                } else {
                    await mainWindow.showMemory(category: source.category == .daily ? nil : source.category.rawValue)
                }
            }
        } else if source.category == .daily, let date = source.date {
            memoryBrowser.show(.timeline, dayName: date)
        } else {
            memoryBrowser.clearSearch()
            memoryBrowser.presentedSource = nil
            memoryBrowser.selection = .category(source.category)
        }
        mainWindowRequests += 1
    }

    func requestSettings(tab: SettingsTab) {
        UserDefaults.standard.set(tab.rawValue, forKey: SettingsTab.storageKey)
        settingsRequests += 1
    }

    // MARK: - Local model

    /// 保存选定的本地模型。模型实例由抽取与本地整理共用，启动时创建，所以重启后生效。返回错误说明（成功为 nil）。
    // MARK: - Interface language

    /// 界面语言。写入本应用偏好中的 AppleLanguages（与系统设置里"按 App 设置语言"是同一个设置），
    /// 并立即生效：文字查找经 `InterfaceLanguageBundle` 转到所选语言，各界面按 `interfaceLocale` 重建。
    enum InterfaceLanguage: String, CaseIterable {
        case system, zhHans = "zh-Hans", en, ja

        var title: String {
            switch self {
            case .system: String(localized: "跟随系统")
            case .zhHans: "简体中文"
            case .en: "English"
            case .ja: "日本語"
            }
        }
    }

    /// 当前界面语言对应的 App 本地化（"zh-Hans"、"en"、"ja"）。跟随系统时取系统语言列表里 App 支持的第一个。
    static func activeLocalization(for language: InterfaceLanguage) -> String {
        if language != .system { return language.rawValue }
        let global = UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)?["AppleLanguages"] as? [String]
        let available = Bundle.main.localizations.filter { $0 != "Base" }
        return Bundle.preferredLocalizations(from: available, forPreferences: global ?? Locale.preferredLanguages).first
            ?? "zh-Hans"
    }

    /// 启动时（创建 AppModel 之前）调用：让文字查找跟随所选界面语言，之后切换语言不必重启。
    @MainActor
    static func applyInterfaceLanguageAtLaunch() {
        // 用本次进程实际生效的语言：它已经综合了保存的界面语言、系统语言与启动参数
        //（开发截图用 `-AppleLanguages '(ja)'` 指定语言，不能被保存的设置盖掉）。
        let launch = Bundle.main.preferredLocalizations.first ?? activeLocalization(for: storedInterfaceLanguage())
        InterfaceLanguageBundle.install()
        InterfaceLanguageState.shared.apply(launch)
    }

    var interfaceLanguage: InterfaceLanguage {
        get { access(keyPath: \.interfaceLanguage); return Self.storedInterfaceLanguage() }
        set {
            withMutation(keyPath: \.interfaceLanguage) {
                if newValue == .system {
                    UserDefaults.standard.removeObject(forKey: "AppleLanguages")
                } else {
                    UserDefaults.standard.set([newValue.rawValue], forKey: "AppleLanguages")
                }
                InterfaceLanguageState.shared.apply(Self.activeLocalization(for: newValue))
            }
        }
    }

    /// 只看本应用自己的偏好，不看全局语言列表（全局列表总是存在，无法区分"跟随系统"）。
    private static func storedInterfaceLanguage() -> InterfaceLanguage {
        let domain = Bundle.main.bundleIdentifier.flatMap { UserDefaults.standard.persistentDomain(forName: $0) }
        // 系统设置的"按 App 设置语言"可能写入带地区的标签（例如 ja-JP），归一后再匹配。
        guard let code = (domain?["AppleLanguages"] as? [String])?.first,
              let language = MemoryLanguage(languageTag: code)
        else { return .system }
        return InterfaceLanguage(rawValue: language.rawValue) ?? .system
    }

    // MARK: - Memory language

    /// 记忆语言（之后新写入或修改的记忆内容使用的语言）。
    var memoryLanguage: MemoryLanguage { configuration.memory.language }

    /// 切换记忆语言：保存到配置，立即对之后的抽取与整理生效；已写入的内容不变。
    func setMemoryLanguage(_ language: MemoryLanguage) -> String? {
        guard let paths, !isMemoryPreview else { return String(localized: "预览模式不能修改设置") }
        guard language != configuration.memory.language else { return nil }
        var updated = configuration
        updated.memory.language = language
        do {
            try ConfigStore.save(updated, to: paths.config)
        } catch {
            return String(localized: "保存配置失败：\(String(describing: error))")
        }
        configuration = updated
        let (pipeline, consolidator, store) = (pipeline, consolidator, memoryStore)
        Task {
            await pipeline?.setLanguage(language)
            await consolidator?.setLanguage(language)
            await store?.setLanguage(language)
        }
        AmaiLog.logger("app").info("memory language set to \(language.rawValue, privacy: .public)")
        return nil
    }

    func selectLocalModel(_ tag: String) -> String? {
        guard let paths, !isMemoryPreview else { return String(localized: "预览模式不能修改设置") }
        var updated = configuration
        updated.extraction.modelTag = tag
        do {
            try ConfigStore.save(updated, to: paths.config)
        } catch {
            return String(localized: "保存配置失败：\(String(describing: error))")
        }
        configuration = updated
        AmaiLog.logger("app").info("local model selected: \(tag, privacy: .public)")
        return nil
    }

    func downloadLocalModel(_ tag: String) {
        guard downloadTasks[tag] == nil else { return }
        modelDownloads[tag] = .some(nil)
        modelDownloadErrors[tag] = nil
        downloadTasks[tag] = Task { [weak self] in
            do {
                for try await event in LocalModelDownloader.download(tag: tag) {
                    switch event {
                    case .preparing: self?.modelDownloads[tag] = .some(nil)
                    case .downloading(let fraction): self?.modelDownloads[tag] = fraction
                    case .finished: break
                    }
                }
            } catch {
                self?.modelDownloadErrors[tag] = String(localized: "下载失败：\(error.localizedDescription)")
            }
            guard let self else { return }
            self.modelDownloads[tag] = nil
            self.downloadTasks[tag] = nil
            self.installedModelsVersion += 1
            self.assistant?.refresh()
            if tag == self.modelTag { self.modelInstalled = LocalInferenceBackend.isInstalled(tag: tag) }
        }
    }

    /// 取消后已下载的部分留在缓存中，再次下载时继续。
    func cancelLocalModelDownload(_ tag: String) {
        downloadTasks[tag]?.cancel()
    }

    /// 用一个极小的请求测试连接，不发送任何记忆内容。
    func testConnection(_ config: ConsolidationModelConfiguration, apiKey: String?) async -> String {
        guard let context = modelContext else { return String(localized: "应用未正确初始化") }
        let client: any CloudTextClient
        if config.mode == .apiKey, let key = apiKey, !key.isEmpty {
            client = config.apiKeyClient(apiKey: key)
        } else {
            switch ConsolidationModelFactory.client(config, context: context) {
            case .success(let c): client = c
            case .failure(let error): return String(localized: "连接失败：\(error.description)")
            }
        }
        do {
            let response = try await client.generate(CloudRequest(system: "Reply with the single word OK.", user: "ping", maxTokens: 16))
            return String(localized: "连接成功：\(response.model)，用量 \(response.inputTokens) / \(response.outputTokens) token")
        } catch let error as CloudError {
            return String(localized: "连接失败：\(error.description)")
        } catch {
            return String(localized: "连接失败：\(error.localizedDescription)")
        }
    }

    // MARK: - ChatGPT subscription (SIWC)

    func refreshChatGPTStatus() async {
        chatGPTStatus = await chatGPT.status
    }

    /// 浏览器登录。成功返回 nil，失败返回原因。
    func signInChatGPT() async -> String? {
        defer { Task { await refreshChatGPTStatus() } }
        do {
            try await chatGPT.signIn()
            return nil
        } catch let error as CloudError {
            return error.description
        } catch {
            return String(localized: "登录失败：\(error.localizedDescription)")
        }
    }

    /// 退出登录。撤销未确认时返回提示。
    func signOutChatGPT() async -> String? {
        let revoked = await chatGPT.signOut()
        await refreshChatGPTStatus()
        if consolidationModel.mode == .chatgptPlan { _ = await applyConsolidationModel(consolidationModel) }
        return revoked ? nil : String(localized: "未能确认撤销授权，请到 ChatGPT 设置中断开 Amai。本地令牌已清除。")
    }

    func chatGPTModels() async -> Result<[ChatGPTModel], CloudError> {
        do {
            return .success(try await chatGPT.listModels())
        } catch let error as CloudError {
            return .failure(error)
        } catch {
            return .failure(.network(error.localizedDescription))
        }
    }

    func markChatGPTWelcomed() async {
        try? await chatGPT.markWelcomed()
        await refreshChatGPTStatus()
    }

    func openChatGPTUsage() {
        NSWorkspace.shared.open(chatGPTUsageURL)
    }

    let chatGPTUsageURL = SIWCConfiguration().manageUsageURL

    // MARK: - Claude subscription (Claude Code CLI)

    func claudeCodeStatus(configuredPath: String) async -> Result<ClaudeCodeStatus, CloudError> {
        guard let exe = ClaudeCodeLocator.locate(configured: configuredPath) else {
            return .failure(.toolNotFound(configuredPath.isEmpty ? String(localized: "未在常见位置找到 claude") : configuredPath))
        }
        do {
            return .success(try await ClaudeCodeClient.status(executable: exe, workingDirectory: claudeWorkdir))
        } catch let error as CloudError {
            return .failure(error)
        } catch {
            return .failure(.local(error.localizedDescription))
        }
    }

    func syncMemoryNow() {
        guard let memorySync else { return }
        Task {
            await memorySync.syncOnce()
            await refresh()
        }
    }

    /// 删除时间段内的全部数据：原始截图与索引、抽取结果，daily 中对应的时间线条目，
    /// 以及受影响日期的日终摘要与 daily 快照（docs/memory.md §7）。区块外用户手写的内容不受影响。
    /// 正在进行的抽取与整理在提交时丢弃落在这段时间内的结果（ExtractionStore 的墓碑、Consolidator.forgetDay）。
    func eraseData(from start: Date, to end: Date) async -> String {
        guard end > start else { return String(localized: "结束时间必须晚于开始时间") }
        var notes: [String] = []
        do {
            _ = try await eraseEverything(from: start, to: end, notes: &notes)
            return notes.joined(separator: "，")
        } catch {
            return String(localized: "删除未完成：\(String(describing: error))。") + notes.joined(separator: "，")
        }
    }

    /// 删除一个时间段在所有存储里的数据。时间线上的"删除时间段"与感知数据页的删除都走这里：
    /// 用户删的是"这段时间"，不该出现一处删了、另一处还留着的情况。返回主数据库的删除结果。
    @discardableResult
    private func eraseEverything(from start: Date, to end: Date, notes: inout [String]) async throws -> EraseReport {
        if let coordinator {
            let files = try await coordinator.erase(from: start, to: end)
            notes.append(String(localized: "删除原始视频分段 \(files) 个"))
        }
        var report = EraseReport()
        if let observationStore {
            // 进行中的记忆生成先停下（取消，游标不动）：它不应在删除的同时读到、引用将被删除的数据。删完再按设置恢复。
            let resumeGeneration = memoryGenerationRunning
            if resumeGeneration {
                await memoryGeneration?.stop()
                memoryGenerationRunning = false
            }
            // 进行中的分类同理：取消，不把将被删除的内容的等级写回。
            await privacyClassification?.cancelAll()
            defer { if resumeGeneration { Task { await self.syncMemoryGeneration() } } }
            // 先丢掉供数流程内存里沿用的识别结果、图像队列里还没脱敏的画面，再删库并留下墓碑：正在处理的批次提交时会被丢弃。
            await observationFeeder?.forget()
            await spoolDrain?.forget()
            await windowIngest?.forget()
            // 等待事后识别的记录随感知数据一起删除；正在进行的那次识别完成时找不到它们，不会写回。
            let erased = try await observationStore.erase(from: start, to: end)
            report = erased.report
            notes.append(String(localized: "删除感知数据 \(erased.observations) 条"))
        }
        let days = try await extractionStore?.deleteData(overlapping: TimeRange(start: start, end: end)) ?? []
        notes.append(String(localized: "影响 \(days.count) 天的抽取结果"))
        for day in days { try await consolidator?.forgetDay(day) }
        if let memorySync {
            for day in days { try await memorySync.rewrite(day: day) }
            await memorySync.syncOnce()
        }
        return report
    }

    // MARK: - Observation browser & privacy settings

    /// 主窗口"屏幕记录"页的模型。隔离预览里只有带合成数据库时才有（`--memory-preview-legacy` 没有）。
    @ObservationIgnored private(set) lazy var observationBrowser: ObservationBrowserModel? = {
        if isMemoryPreview, observationStore == nil { return nil }
        guard let database = observationStore else {
            return ObservationBrowserModel(env: .unavailable(configuration.observations.enabled ? .unusable : .disabled))
        }
        var env = ObservationBrowserEnvironment.database(database)
        env.erase = { [weak self] from, to in
            guard let self else { return EraseReport() }
            return try await self.eraseFromBrowser(from: from, to: to)
        }
        // 删除前的预览：哪些活动记录与记忆会被一并删除，哪些因为还有别的证据而保留。
        env.derivedImpact = { from, to in
            let preview = try await database.previewErase(from: from, to: to, as: .owner)
            return ObservationEraseImpact(
                removed: (preview.deletedActivities + preview.deletedMemories).map(\.text),
                retained: (preview.retainedActivities + preview.retainedMemories).map(\.text),
                removedPeople: preview.deletedPeople.map(\.text)
            )
        }
        return ObservationBrowserModel(env: env)
    }()

    /// 切换之后：每 10 分钟把数据库导出到记忆目录一次（没有变化的文件不重写；被外部修改过的文件不覆盖，记为冲突）。
    /// 导出失败只记日志，数据库里的内容不受影响，下一次再导。
    private func startMemoryExport(_ database: AmaiDatabase, root: URL, language: MemoryLanguage) {
        let log = AmaiLog.logger("memory.export")
        memoryExportTask = Task.detached(priority: .utility) {
            let ledger = MemoryMigrationLedger(database: database)
            while !Task.isCancelled {
                do {
                    let report = try await MemoryExporter(database: database, root: root, language: language, ledger: ledger).run()
                    if !report.written.isEmpty || !report.conflicts.isEmpty {
                        log.info("memory export: wrote \(report.written.count) files, \(report.conflicts.count) conflicts")
                    }
                } catch {
                    log.error("memory export failed: \(String(describing: type(of: error)), privacy: .public)")
                }
                try? await Task.sleep(for: .seconds(600))
            }
        }
    }

    /// 主数据库是不是记忆的真相（ADR-0014 的切换是否已经执行）。为真时主窗口是 `MainWindowView`，读主数据库；
    /// 否则记忆仍以 Markdown 为准，主窗口是旧的 Markdown 浏览窗口。
    let memoryTruthIsDatabase: Bool

    @ObservationIgnored private(set) lazy var memoryManagementEnvironment: MemoryManagementEnvironment? = {
        if isMemoryPreview, observationStore == nil { return nil }
        guard let database = observationStore else {
            return .unavailable(configuration.observations.enabled ? .unusable : .disabled, isPreview: true)
        }
        var env = MemoryManagementEnvironment.database(
            database, isPreview: !memoryTruthIsDatabase, markdownLanguage: memoryLanguage,
            reservedExportDirectories: [memoryRoot],
            openEvidence: { [weak self] destination in self?.openEvidence(destination) }
        )
        env.recordingStatus = { [weak self] in await self?.recordingStatus() }
        // 人物的读写（`env.people`）由 `MemoryManagementEnvironment.database` 包好，一律以用户本人的身份。
        // "识别人物"（`env.people?.identify`）交给记忆生成的 Agent 去跑（`identifyPeople`）；隔离预览里是一个不调用模型的替身。
        if isMemoryPreview {
            env.people?.identify = Self.previewIdentify()
        } else {
            env.people?.identify = { [weak self] in await self?.identifyPeople() }
        }
        return env
    }()

    /// 隔离预览里"识别人物"的替身：不调用任何模型，只等一会儿，让界面的确认、进行中与结果几种状态看得到。
    /// `--preview-identify fail` 时返回一句失败说明。
    private static func previewIdentify() -> @Sendable () async -> String? {
        let fails = CommandLine.arguments.firstIndex(of: "--preview-identify")
            .flatMap { $0 + 1 < CommandLine.arguments.count ? CommandLine.arguments[$0 + 1] : nil } == "fail"
        return {
            try? await Task.sleep(for: .milliseconds(1800))
            return fails ? String(localized: "预览里没有可用的模型。") : nil
        }
    }

    @ObservationIgnored private(set) lazy var memoryItems: MemoryPageModel? = memoryManagementEnvironment.map { MemoryPageModel(env: $0) }
    @ObservationIgnored private(set) lazy var activityRecords: ActivityPageModel? = memoryManagementEnvironment.map { ActivityPageModel(env: $0) }

    /// 从记忆或活动的证据跳到对应的活动或屏幕记录。
    private func openEvidence(_ destination: EvidenceDestination) {
        guard let mainWindow else { return }
        Task { await mainWindow.open(destination) }
    }

    /// 活动页用来区分"已暂停记录""还没整理完""记忆生成没有开启"的运行状态。只有状态与时刻。
    private func recordingStatus() async -> RecordingStatus? {
        if isMemoryPreview {
            // 预览里没有采集与记忆生成：默认当作在正常运行；`--preview-recording paused|generation-off` 用来检查另外两种状态。
            let args = CommandLine.arguments
            let mode = args.firstIndex(of: "--preview-recording").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
            return RecordingStatus(isPaused: mode == "paused", generationEnabled: mode != "generation-off")
        }
        guard let observationStore else { return nil }
        let isPaused: Bool
        switch status?.state {
        case .paused, .stopped, .permissionMissing: isPaused = true
        // 还在启动时不下结论。
        case .running, .error, nil: isPaused = false
        }
        var processed: Date?
        for cursor in [MemoryGenerationRunner.incrementalCursor, MemoryGenerationRunner.fallbackIncrementalCursor] {
            if let time = try? await observationStore.cursor(cursor) { processed = max(processed ?? time, time) }
        }
        return RecordingStatus(isPaused: isPaused, generationEnabled: configuration.memoryGeneration.enabled, processedUntil: processed)
    }

    private func eraseFromBrowser(from start: Date, to end: Date) async throws -> EraseReport {
        var notes: [String] = []
        return try await eraseEverything(from: start, to: end, notes: &notes)
    }

    /// 设置窗口"隐私"页的模型。
    @ObservationIgnored private(set) lazy var privacySettings: PrivacySettingsModel = {
        let loadRetention: @Sendable () async throws -> Int? = { [weak self] in await self?.configuration.observations.textRetentionDays }
        let saveRetention: @Sendable (Int?) async throws -> Void = { [weak self] days in try await self?.applyTextRetention(days) }
        let engine: @Sendable () async -> MemoryEngineKind? = { [weak self] in await self?.memoryEngineKind }
        let loadImages: @Sendable () async throws -> Bool = { [weak self] in await self?.configuration.observations.cloudEngineImages ?? false }
        let saveImages: @Sendable (Bool) async throws -> Void = { [weak self] allowed in try await self?.applyCloudEngineImages(allowed) }
        guard let database = observationStore else {
            return PrivacySettingsModel(env: .unavailable(
                configuration.observations.enabled ? .unusable : .disabled,
                loadTextRetentionDays: loadRetention, saveTextRetentionDays: saveRetention,
                memoryEngine: engine, loadCloudEngineImages: loadImages, saveCloudEngineImages: saveImages
            ))
        }
        return PrivacySettingsModel(env: .database(
            database, loadTextRetentionDays: loadRetention, saveTextRetentionDays: saveRetention,
            memoryEngine: engine, loadCloudEngineImages: loadImages, saveCloudEngineImages: saveImages
        ))
    }()

    /// 记忆生成用的是本机模型还是云端模型（设置页据此说明数据会不会离开这台 Mac）。
    private var memoryEngineKind: MemoryEngineKind {
        consolidationModel.mode.isCloud ? .cloud(name: consolidationModel.mode.title) : .onDevice
    }

    private func saveObservationConfiguration(_ change: (inout ObservationConfiguration) -> Void) throws {
        guard let paths, !isMemoryPreview else { throw CocoaError(.fileWriteNoPermission) }
        var updated = configuration
        change(&updated.observations)
        try updated.observations.validate()
        try ConfigStore.save(updated, to: paths.config)
        configuration = updated
    }

    private func applyTextRetention(_ days: Int?) throws {
        try saveObservationConfiguration { $0.textRetentionDays = days }
        // 新期限立即生效：重启按期限清理的循环。
        retentionTask?.cancel()
        if let observationStore { startRetention(observationStore, retentionDays: days) }
    }

    private func applyCloudEngineImages(_ allowed: Bool) throws {
        try saveObservationConfiguration { $0.cloudEngineImages = allowed }
        // 引擎授权里带着图像开关：同步一次。
        Task { await syncMemoryGeneration() }
    }

    // MARK: - Observation store

    /// 主数据库的后台维护：启动时做一次完整性检查与本地检测的补做，然后开始按保留期限清理。
    private func startObservationMaintenance(_ store: AmaiDatabase, bridge: ObservationBridge?, retentionDays: Int?) {
        Task.detached(priority: .utility) {
            let log = AmaiLog.logger("app")
            do {
                let problems = try await store.integrityProblems()
                if !problems.isEmpty { log.error("observation store integrity check reported \(problems.count) problem(s)") }
            } catch {
                log.error("observation store integrity check failed: \(String(describing: type(of: error)), privacy: .public)")
            }
            // 本地 L4 检测的规则升级后，旧内容不应继续按旧结论对模型可见：启动时把由旧版本检测的、以及没检测过的内容重新检测一遍。
            do {
                let rechecked = try await bridge?.recheckCloudProhibition() ?? 0
                if rechecked > 0 { log.info("re-ran the local cloud-prohibition check on \(rechecked) item(s)") }
            } catch {
                log.error("cloud-prohibition recheck failed: \(String(describing: type(of: error)), privacy: .public)")
            }
            // 上次退出前没删完的图像文件、写到一半的临时文件：清扫掉。只动图像目录里自己格式的文件。
            do {
                let swept = try await store.sweepBlobs()
                if swept.orphanFiles + swept.trashedFiles + swept.missingFiles > 0 {
                    log.info("image store sweep: \(swept.orphanFiles) orphan, \(swept.trashedFiles) trashed, \(swept.missingFiles) missing")
                }
            } catch {
                log.error("image store sweep failed: \(String(describing: type(of: error)), privacy: .public)")
            }
        }
        startRetention(store, retentionDays: retentionDays)
        startImageRetention(store, retentionDays: configuration.observations.imageRetentionDays)
    }

    /// 按图像的保留期限清理过期的画面（每小时一次）。只删图像，文字不动（D2、D8：文本与图像分别设置）。
    private func startImageRetention(_ store: AmaiDatabase, retentionDays: Int?) {
        imageRetentionTask?.cancel()
        guard let retentionDays else {
            imageRetentionTask = nil
            return
        }
        imageRetentionTask = Task.detached(priority: .utility) {
            let log = AmaiLog.logger("app")
            while !Task.isCancelled {
                do {
                    let outcome = try await store.purgeImages(olderThan: Date().addingTimeInterval(-Double(retentionDays) * 86_400))
                    if outcome.images > 0 { log.info("image retention removed \(outcome.images) image(s)") }
                    if outcome.filesNotRemoved > 0 { log.error("image retention could not remove \(outcome.filesNotRemoved) file(s)") }
                } catch {
                    log.error("image retention purge failed: \(String(describing: type(of: error)), privacy: .public)")
                }
                try? await Task.sleep(for: .seconds(3600))
            }
        }
    }

    /// 按保留期限清理过期的感知文本（每小时一次）。清理只看时间，与抽取、记忆生成是否完成无关。
    private func startRetention(_ store: AmaiDatabase, retentionDays: Int?) {
        guard let retentionDays else {
            retentionTask = nil
            return
        }
        retentionTask = Task.detached(priority: .utility) {
            let log = AmaiLog.logger("app")
            while !Task.isCancelled {
                let cutoff = Date().addingTimeInterval(-Double(retentionDays) * 86_400)
                do {
                    let report = try await store.purgeObservations(before: cutoff)
                    if report.captures > 0 { log.info("observation retention removed \(report.captures) capture(s)") }
                } catch {
                    // 清理失败意味着数据会超过用户设定的期限留存：不能无声。
                    log.error("observation retention purge failed: \(String(describing: type(of: error)), privacy: .public)")
                }
                try? await Task.sleep(for: .seconds(3600))
            }
        }
    }

    // MARK: - Extraction actions

    /// 手动触发一轮抽取，忽略电源档位限制。
    func runExtractionNow() {
        guard let pipeline else { return }
        Task {
            _ = await pipeline.runOnce(force: true)
            await refresh()
        }
    }

    func segments(on day: Date) async -> [ActivitySegment] {
        await extractionStore?.segments(on: day) ?? []
    }

    func search(_ query: String, endingOn day: Date) async -> [ActivitySegment] {
        await extractionStore?.search(query, endingOn: day) ?? []
    }

    func observations(for segment: ActivitySegment) async -> [AmaiCoreObservation] {
        guard let store = extractionStore else { return [] }
        return await store.observations(ids: Set(segment.observations), on: segment.timeRange.start)
            .sorted { $0.timeRange.start < $1.timeRange.start }
    }

    func deleteSegment(_ segment: ActivitySegment) async {
        try? await extractionStore?.deleteSegment(id: segment.id, on: segment.timeRange.start)
        // 片段删除后立即重渲染当天的时间线区块。
        try? await memorySync?.rewrite(day: segment.timeRange.start)
    }


    func thumbnail(for evidence: Evidence, maxHeight: Int = 360) async -> NSImage? {
        guard let reader else { return nil }
        if case .available(let data) = await reader.frame(for: evidence, maxHeight: maxHeight) {
            return NSImage(data: data)
        }
        return nil
    }

    // MARK: - Polling

    private func startPolling() {
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    /// 菜单里的"立即同步"：处理积压的活动，再把结果写入记忆。忽略电源节流。
    func syncNow() {
        Task {
            _ = await pipeline?.runOnce(force: true)
            await memorySync?.syncOnce()
            lastMemoryScan = .distantPast
            await refresh()
        }
    }

    /// 只在异常时出现在菜单里的问题，每个都附带建议操作。正常运行时为空。
    var issues: [AppIssue] {
        var list: [AppIssue] = []
        if let startupError {
            list.append(AppIssue(id: "startup", message: startupError, action: nil))
            return list
        }
        if let warning = configWarning {
            list.append(AppIssue(id: "config", message: warning, action: .revealConfig))
        }
        if let observationStoreError {
            list.append(AppIssue(id: "observations", message: observationStoreError, action: .openStatus))
        }
        if let status {
            switch status.state {
            case .permissionMissing:
                list.append(AppIssue(
                    id: "permission",
                    message: String(localized: "需要屏幕录制权限才能记录。在系统设置中允许后，需要重新启动 Amai 才会生效"),
                    actions: [.grantScreenRecording, .relaunch]
                ))
            case .error:
                let detail = status.screen.lastError.map { "（\($0)）" } ?? ""
                list.append(AppIssue(id: "capture", message: String(localized: "截图连续失败\(detail)，稍后会自动重试"), action: .openStatus))
            default:
                break
            }
        }
        if !modelInstalled {
            list.append(AppIssue(id: "model", message: String(localized: "本地模型未安装，无法整理屏幕活动"), action: .openLocalModels))
        } else if let e = extractionStatus {
            switch e.state {
            case .modelUnavailable:
                list.append(AppIssue(id: "model", message: e.lastError ?? String(localized: "本地模型不可用"), action: .openLocalModels))
            case .retrying:
                list.append(AppIssue(id: "extraction", message: String(localized: "处理屏幕活动时出错，稍后会自动重试"), action: .openStatus))
            default:
                break
            }
        }
        if let migrationError {
            list.append(AppIssue(id: "migration", message: migrationError, action: nil))
        }
        if let err = memoryStatus?.lastError {
            list.append(AppIssue(id: "memory", message: err, action: .openStatus))
        }
        if let err = consolidationStatus?.lastError {
            list.append(AppIssue(id: "consolidation", message: err, action: .openSettings))
        }
        return list
    }

    /// 记忆目录中最新的文件修改时间。文件很少，扫描很便宜；每 15 秒最多一次。
    private func scanMemoryUpdate() {
        guard Date().timeIntervalSince(lastMemoryScan) > 15 else { return }
        lastMemoryScan = Date()
        let root = memoryRoot
        guard let enumerator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]
        ) else { return }
        var newest: Date?
        for case let url as URL in enumerator where url.pathExtension == "md" {
            if let d = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
               newest.map({ d > $0 }) ?? true {
                newest = d
            }
        }
        lastMemoryUpdate = newest
    }

    private func refresh() async {
        scanMemoryUpdate()
        if let coordinator { status = await coordinator.status() }
        if let pipeline { extractionStatus = await pipeline.status }
        if let memorySync { memoryStatus = await memorySync.status }
        if let consolidator { consolidationStatus = await consolidator.status }
        // 统计要数表，不必每 2 秒做一次。
        if let observationStore, Date().timeIntervalSince(lastObservationScan) > 30 {
            lastObservationScan = Date()
            observationStatistics = try? await observationStore.statistics()
        }
        // 预览模式不读取钥匙串中的账号信息。
        if !isMemoryPreview { chatGPTStatus = await chatGPT.status }
    }
}

/// 菜单中显示的异常及建议操作。
struct AppIssue: Identifiable, Equatable {
    enum Action: Equatable {
        case grantScreenRecording
        case openSettings
        case openLocalModels
        case openStatus
        case revealConfig
        case relaunch

        var title: String {
            switch self {
            case .grantScreenRecording: String(localized: "打开屏幕录制设置…")
            case .openSettings: String(localized: "打开设置…")
            case .openLocalModels: String(localized: "选择本地模型…")
            case .openStatus: String(localized: "查看运行状态…")
            case .revealConfig: String(localized: "显示配置文件")
            case .relaunch: String(localized: "重新启动 Amai")
            }
        }
    }

    let id: String
    let message: String
    let actions: [Action]

    init(id: String, message: String, action: Action?) {
        self.init(id: id, message: message, actions: action.map { [$0] } ?? [])
    }

    init(id: String, message: String, actions: [Action]) {
        self.id = id
        self.message = message
        self.actions = actions
    }
}
