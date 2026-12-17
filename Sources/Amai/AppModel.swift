// 只按需导入：AmaiCore 的 `Observation` 类型会与 @Observable 宏依赖的 Observation 模块同名冲突。
import enum AmaiCore.AmaiLog
import enum AmaiCore.MemoryLanguage
import struct AmaiCore.AmaiPaths
import struct AmaiCore.AmaiInstance
import protocol AmaiCore.PerceptionReading
import struct AmaiCore.PrivacyContext
import enum AmaiCore.ScreenScope
import struct AmaiCore.ScreenImage
import enum AmaiCore.LiveContextError
import enum AmaiCore.AccessPrincipal
import protocol AmaiCore.RecognitionCompletionSink
import AmaiAssistant
import AmaiBridge
import AmaiPrivacy
import AmaiCloud
import AmaiHostClient
import AmaiHostIngest
import AmaiHostReadPath
import AmaiHostSupervisor
import AmaiInference
import AmaiMemory
import AmaiMemoryUI
import struct AmaiMemoryAgent.ReadClassification
import AmaiMemoryMigration
import AmaiPerception
import AmaiSealing
import AmaiStore
import AmaiUpgrade
import AppKit
import Foundation
import Observation

/// 菜单栏与检查器的状态源。只调用各层的公开接口。
///
/// v0.3.0 起只有一套架构：窗口级感知 → Bridge → 主数据库 → 记忆生成 Agent，Markdown 是导出。
/// 启动时先判定安装状态（`InstallationState`）：全新安装直接建库；旧版（v0.2.1 及更早）留下的 Markdown 记忆
/// 要先经应用内迁移（`UpgradeController`），迁移完成之前不创建采集、主数据库与任何后台流程。
@MainActor
@Observable
final class AppModel {
    private(set) var status: PerceptionStatus?
    private(set) var startupError: String?
    private(set) var configWarning: String?
    /// 配置中选定的本地模型是否已下载。只在记忆模型的来源是「本地模型」时才有意义。
    private(set) var modelInstalled = true
    /// 主数据库里感知数据的数量与大小（运行状态窗口显示）。
    private(set) var observationStatistics: StoreStatistics?
    private var lastObservationScan = Date.distantPast
    /// 记忆目录（Markdown 导出）中最近一次文件修改的时间。
    private(set) var lastMemoryUpdate: Date?
    private var lastMemoryScan = Date.distantPast
    /// 记忆生成的运行状态（菜单、运行状态页与问题提示用）。只有状态与时刻。
    private(set) var memoryGenerationState: MemoryGenerationState?
    private var lastGenerationScan = Date.distantPast
    /// 当前的记忆模型配置。修改通过 `applyConsolidationModel` 进行。
    /// （类型名与配置键 `consolidationModel` 来自旧架构的"记忆整理"，为兼容已有配置文件保留。）
    /// 开关 hostReadPath 打开时以 Host 为准（记忆生成归 Host，ADR-0019）：读 Host 设置的镜像，本机配置文件里的这一项不用、也不改。
    var consolidationModel: ConsolidationModelConfiguration { hostModelSettings?.memoryModel ?? localConsolidationModel }
    private var localConsolidationModel: ConsolidationModelConfiguration
    /// Host 上的记忆模型与记忆生成设置在这台设备上的镜像（开关打开时；启动后、每 10 秒、每次修改之后更新）。
    private(set) var hostModelSettings: HostModelSettings? {
        didSet { if let stores = hostModelSettings?.storesImages { hostImagePolicy.update(stores) } }
    }
    /// 经 Host 时"保存画面"的开关（以 Host 为准；Host 不可达时沿用最近一次已知的值，从未连上过时不保存）。
    @ObservationIgnored let hostImagePolicy: HostImagePolicy
    /// Host 上已保存的 API Key 的掩码（开关打开时）。
    private(set) var hostAPIKeys: [CloudProvider: String] = [:]
    /// 开关打开时最近一次没能写到 Host 的设置（菜单的问题提示）。
    private(set) var hostSettingsError: String?
    let keychain = KeychainStore(servicePrefix: AppModel.keychainServicePrefix)
    /// ChatGPT 订阅会话（SIWC）。令牌在钥匙串中，由会话自己管理刷新。
    let chatGPT: ChatGPTSession
    private(set) var chatGPTStatus: ChatGPTSession.Status?
    private let claudeWorkdir: URL
    private var configuration: AppConfiguration
    /// 设置界面只读展示用（截图间隔、原始数据保留、排除的应用）。这些项在配置文件中修改，重启后生效。
    var perceptionConfiguration: PerceptionConfiguration { configuration.perception }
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
    /// 内置助手（对话面板、全局快捷键）。预览模式、等待升级与初始化失败时为 nil。
    private(set) var assistant: AssistantController?
    /// 助手的检索索引的清理入口与文件位置。主数据库可用时总是有，与助手是否启用无关。
    @ObservationIgnored private var recallIndexCleaner: RecallIndexCleaner?
    @ObservationIgnored private var recallIndexURL: URL?
    /// 当前的助手配置。修改通过 `applyAssistant` 进行。
    /// 开关 hostReadPath 打开时助手在 Host（ADR-0019）：助手模型、云端确认与用户输入的检测开关以 Host 为准（Host 设置的镜像；
    /// 连不上 Host 时按"没有选模型"），访问授权与快捷键仍在这台设备的配置里。本机配置文件里的那三项不读也不改。
    var assistantConfiguration: AssistantConfiguration {
        guard hostReadPath != nil else { return configuration.assistant }
        var merged = configuration.assistant
        let host = hostModelSettings?.assistant
        merged.agent = host?.model.map { AssistantModelChoice(source: $0, localModelTag: host?.localModelTag ?? "") }
        merged.cloudAcknowledged = host?.cloudAcknowledged ?? false
        merged.screenUserInput = host?.screenUserInput ?? AssistantConfiguration.default.screenUserInput
        return merged
    }
    /// 新版本提示与 Homebrew 升级。
    let updates = UpdateController()
    let memoryRoot: URL

    /// 启动时判定的安装状态。预览模式下固定为 `.fresh`。
    let installation: InstallationState
    /// 旧版数据的应用内迁移。只在 `installation` 是 `.needsMigration` 时创建。
    let upgrade: UpgradeController?

    private let paths: AmaiPaths?
    private let upgradePaths: UpgradePaths?
    private let coordinator: PerceptionCoordinator?
    /// 原始缓冲的读取：事后识别与升级时读完旧缓冲在用。
    private let reader: (any PerceptionReading)?
    /// 主数据库（ADR-0014）：感知数据、活动记录与长期记忆。等待升级、打不开时为 nil。
    let observationStore: AmaiDatabase?
    /// 接到感知层的下游（批次由采集器直接推送）：Bridge 入库文字，画面在有界队列里永久脱敏后入库。
    private let windowIngest: WindowBatchIngest?
    /// 升级前留在原始缓冲里的整屏画面由它读完（读到升级后第一次启动的时刻为止）。读完或不需要时为 nil。
    private var spoolDrain: LegacySpoolFeeder?
    /// 事后识别：省电、助手占用或识别积压时推迟的窗口文字，等允许做重活时从原始缓冲补上。
    private let deferredRecognizer: DeferredRecognizer?
    /// 阶段 5（开关 `hostReadPath` 打开时）：采集经封装 → 发件箱 → `IngestService` 交给 Host，本机主数据库不写感知数据；
    /// 等待事后识别的任务也在发件箱里。开关关闭时为 nil，走上面的进程内路径（`windowIngest`）。
    private let hostIngest: HostIngestPipeline?
    /// 记忆生成任务的定时运行。主数据库可用时创建；只有 `memoryGeneration.enabled` 时运行。
    @ObservationIgnored private var memoryGeneration: MemoryGenerationRunner?
    private var memoryGenerationRunning = false
    /// 最近一次同步引擎授权失败的原因（设置页显示）。
    private(set) var memoryGenerationError: String?
    /// 按需的 L0–L3 隐私分类（ADR-0015 第三次调整）：记忆生成每次运行前对输入分类，用记忆模型；
    /// 云端模型只在它有引擎授权时调用。Bridge 不做 LLM 分类。主数据库可用时创建。
    @ObservationIgnored private var privacyClassification: PrivacyClassificationService?
    /// 定期把数据库导出到记忆目录（Markdown 是导出，ADR-0014）。
    @ObservationIgnored private var memoryExportTask: Task<Void, Never>?
    private var retentionTask: Task<Void, Never>?
    private var imageRetentionTask: Task<Void, Never>?
    /// 隔离预览里助手检查（`--assistant-check`）读合成 Markdown 记忆用的索引。正常运行时为 nil：助手从主数据库检索。
    let memoryIndex: MemoryIndex?
    /// 记忆语义检索用的本地向量模型（可选，用户在「助手」设置里下载后生效）。
    let memoryEmbedder = MLXTextEmbedder()
    private var pollTask: Task<Void, Never>?

    /// 阶段 4 的读路径（开关 `hostReadPath`，默认关闭，`HostReadPathSetting`）：打开时主窗口、隐私设置页、助手面板、
    /// 记忆模型与记忆生成的设置和状态经协议读写同机的 Go Host，本机不运行记忆生成；采集经发件箱提交给 Host（阶段 5，`hostIngest`）。
    /// 关闭时为 nil，全部走进程内的实现。
    let hostReadPath: HostReadPath?
    /// Host 的数据目录（开关打开时）：`amai-mcp` 在它下面的 `mcp-tokens` 里找外部 MCP 客户端的令牌。
    private let hostDataDirectory: URL?

    /// 阶段 5 的一体形态（`hostLaunch` 为 managed，开关打开时的缺省）：App 启动并监管包里的 amai-host 与 amai-inference
    ///（`HostSupervisor`，子进程；docs/host-client-architecture.md §8.8）。Host 原地接管并持有 `store/`，App 不再打开主数据库。
    /// 外部启动的 Host（`external`）、开关关闭、预览模式时为 nil。
    @ObservationIgnored private(set) var hostSupervisor: HostSupervisor?
    /// Host 进程的状态（菜单里的问题提示）。
    private(set) var hostProcessPhase: HostSupervisor.Phase = .idle
    /// 开关打开时：Host 每次就绪之后要做一遍的同步（凭据导入、设置镜像、助手授权），失败带退避重试到成功
    ///（docs/host-client-architecture.md §8.8）。一体形态下随监管器的就绪信号；外部启动的 Host 在启动时开始。
    @ObservationIgnored private var hostReadySync: HostReadySync?

    /// 开发用的隔离预览模式（`--memory-preview <目录>`）：只打开主窗口浏览该目录下自己的主数据库（合成数据）。
    let isMemoryPreview: Bool
    /// 隔离预览正在往它自己的主数据库里写合成数据；写完之前主窗口只显示进度。
    private(set) var isPreparingPreview = false

    /// 初始化时提前结束的几种情况（不是错误）。
    private enum Startup: Error { case preview, awaitingUpgrade, databaseUnusable }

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

    /// 钥匙串条目的前缀。正式的包固定是 `com.amai.app`；发布前在隔离环境里验证安装与升级用的变体包
    ///（包标识符形如 `com.amai.app.verify`，见 `scripts/verify-instance.sh`）与开发变体（`com.amai.app.dev`，`AmaiInstance`）
    /// 用自己的前缀（就是包标识符），不读写正式安装保存的 API Key 与登录令牌。
    private static let keychainServicePrefix: String = {
        let identifier = Bundle.main.bundleIdentifier ?? ""
        return identifier.hasPrefix("com.amai.app.") ? identifier : "com.amai.app"
    }()

    private static func memoryPreviewDirectory() -> URL? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--memory-preview"), i + 1 < args.count else { return nil }
        return URL(fileURLWithPath: (args[i + 1] as NSString).expandingTildeInPath, isDirectory: true)
    }

    init() {
        var paths: AmaiPaths?
        var coordinator: PerceptionCoordinator?
        var reader: SpoolReader?
        var memoryIndex: MemoryIndex?
        var observationStore: AmaiDatabase?
        var observationBridge: ObservationBridge?
        var windowIngest: WindowBatchIngest?
        var deferredRecognizer: DeferredRecognizer?
        var hostIngest: HostIngestPipeline?
        var spoolDrainOptions = LegacySpoolFeeder.Options()
        // 能否做重活（省电档、用户正在用助手时不做）。各条后台流程共用；初始化失败或预览时为 nil。
        var heavyWork: (@Sendable () -> Bool)?
        let keychain = KeychainStore(servicePrefix: Self.keychainServicePrefix)
        // 浏览器授权：用系统默认浏览器打开 OpenAI 授权页。预览模式不读钥匙串。
        let chatGPT = ChatGPTSession(store: Self.memoryPreviewDirectory() == nil ? keychain : InMemorySecretStore(), openURL: { url in
            await MainActor.run { _ = NSWorkspace.shared.open(url) }
        })
        var claudeWorkdir = FileManager.default.temporaryDirectory.appendingPathComponent("amai-claude-cli")
        var configWarning: String?
        var startupError: String?
        var config = AppConfiguration.default
        var installation = InstallationState.fresh
        var upgradePaths: UpgradePaths?
        let preview = Self.memoryPreviewDirectory()
        // 开关 hostReadPath（阶段 4 的读路径与阶段 5 的采集入库共用）。不连接：第一次调用时才连。
        let hostSetting = HostReadPathSetting.load()
        let hostReadPath = hostSetting?.makeReadPath()
        let hostImagePolicy = HostImagePolicy()
        // 一体形态：主数据库由 App 启动的 Host 持有（阶段 5）。预览模式不启动任何进程。
        let hostConnection = preview == nil ? hostSetting?.connection : nil
        let managedHost = hostConnection?.launch == .managed
        do {
            if let preview {
                // 隔离预览：不读真实配置，不创建采集、记忆生成与任何模型客户端。
                let resolved = AmaiPaths(root: preview.appendingPathComponent("support", isDirectory: true))
                try resolved.ensureDirectories()
                paths = resolved
                config.memory = MemoryConfiguration(root: preview.appendingPathComponent("memory", isDirectory: true).path)
                memoryIndex = MemoryIndex(
                    root: config.memory.rootURL,
                    database: try MemoryIndexDatabase(path: resolved.index.appendingPathComponent("memory.sqlite").path)
                )
                // 主窗口读主数据库：预览目录里建一个独立的库，稍后写入合成数据（`PreviewDatabaseSeed`）。
                observationStore = try AmaiDatabase(directory: resolved.store)
                throw Startup.preview
            }
            let resolved = try AmaiPaths.standard()
            try resolved.ensureDirectories()
            // 先只读不写：还不知道这份安装要不要迁移。等待迁移的安装在迁移成功之前，磁盘上的一切都保持旧版本可以直接使用的样子。
            let loaded = ConfigStore.load(from: resolved.config, rewrite: false)
            config = loaded.configuration
            configWarning = loaded.error
            if !config.memory.languageIsExplicit {
                config.memory.language = MemoryLanguage.initial(preferredLanguages: Locale.preferredLanguages)
            }
            paths = resolved
            claudeWorkdir = resolved.root.appendingPathComponent("claude-cli", isDirectory: true)

            // 安装状态。有旧版数据还没迁移、或主数据库打不开时到此为止：不采集、不建库、不启动任何后台流程。
            let upgrade = UpgradePaths(paths: resolved, memory: config.memory.rootURL)
            upgradePaths = upgrade
            // 上一次迁移在途中被打断（退出或崩溃）：数据库可能停在半路，先不打开它，直接进入升级流程，
            // 由 `UpgradeController` 把现场恢复干净之后再迁移。
            if UpgradeMigration.lastRun(paths: upgrade)?.state == .interrupted {
                installation = .needsMigration(LegacyData.scan(memory: upgrade.memory, extracted: upgrade.extracted))
                throw Startup.awaitingUpgrade
            }
            let detected = InstallationState.detect(upgrade)
            installation = detected.state
            switch detected.state {
            case .needsMigration: throw Startup.awaitingUpgrade
            case .databaseUnusable: throw Startup.databaseUnusable
            case .fresh, .current: break
            }
            // 开关 hostReadPath 打开时（阶段 5）：主数据库归 Host（一体形态下 Host 原地接管并持有 `store/`；外部启动的 Host 有它自己的库），
            // App 一律不打开本机主数据库——同一个文件不能同时由两个进程写。采集照常，经发件箱交给 Host（下面）。
            // 旧版（v0.2.x）数据的迁移仍由上面的 Swift 升级流程先完成。
            var database: AmaiDatabase?
            if hostReadPath == nil {
                // 按当前格式重写配置文件（补上新增的段；首次启动时记下按系统首选语言定的记忆语言，之后不再跟随系统）。
                // 配置读取出错时不写，避免覆盖原文件。
                if loaded.error == nil { try? ConfigStore.save(config, to: resolved.config) }
                let opened = try detected.database ?? AmaiDatabase(directory: resolved.store)
                // 全新安装：数据库从一开始就是记忆的真相。必须先于任何会写记忆目录的流程（见该方法的说明）。
                try opened.markMemoryTruthDatabaseIfUnset()
                observationStore = opened
                database = opened
            } else {
                AmaiLog.logger("app").notice("the main database belongs to the Amai Host; not opening it in the app")
            }

            let perception = try PerceptionCoordinator(paths: resolved, configuration: config.perception)
            coordinator = perception
            let spoolReader = SpoolReader(spool: perception.spool)
            reader = spoolReader
            // 能否做重活：电源档位与助手是否在用（`HeavyWorkPolicy`）。发布前的隔离验证总是允许。
            let heavyWorkAllowed = HeavyWorkPolicy(
                alwaysAllow: VerifyRun.allowsHeavyWork,
                interactiveRecentlyActive: { InferenceGate.shared.interactiveRecentlyActive() },
                powerProfile: { [perception] in perception.currentPowerProfile }
            ).predicate
            heavyWork = heavyWorkAllowed

            // 补写交到哪里、用哪套封装规则（必须与这些感知数据入库时相同）。
            let recognitionSink: any RecognitionCompletionSink
            let recognitionSealer: Sealer
            if let hostReadPath, let paths {
                // 阶段 5：采集 → 封装 → 发件箱（只存已封装的内容，`<数据目录>/outbox`）→ 经 IngestService 交给 Host。
                // 本机主数据库不写感知数据；Host 下发墓碑时清掉这台设备上那段时间的原始缓冲。
                let pipeline = try HostIngestPipeline(
                    directory: paths.root.appendingPathComponent("outbox", isDirectory: true), client: hostReadPath.client,
                    storesImages: { [hostImagePolicy] in hostImagePolicy.storesImages },
                    purgeDevice: { [perception] start, end in _ = try await perception.erase(from: start, to: end) }
                )
                hostIngest = pipeline
                recognitionSink = pipeline.recognitions
                recognitionSealer = pipeline.sealer
            } else {
                // 感知数据的持久化（ADR-0013）：采集时逐窗口识别文字、读辅助功能，批次由感知层直接推给 Bridge，
                // 脱敏后写入主数据库。不经过任何模型：模型没配、出错都不影响它。
                guard let database else { throw CocoaError(.fileReadUnknown) }
                let bridge = ObservationBridge(store: database, origin: ObservationBridge.batchOrigin)
                observationBridge = bridge
                var ingestOptions = WindowBatchIngest.Options()
                ingestOptions.storesImages = config.observations.storesImages
                windowIngest = WindowBatchIngest(bridge: bridge, options: ingestOptions)
                recognitionSink = bridge
                recognitionSealer = bridge.sealer
            }
            // 升级前留在原始缓冲里的整屏画面在启动时读完（见 `drainSpool`）。
            spoolDrainOptions.backfill = TimeInterval(config.observations.backfillHours) * 3600
            spoolDrainOptions.dutyCycle = config.observations.ocrDutyCycle
            spoolDrainOptions.storesImages = config.observations.storesImages
            // 事后识别：文字识别同样耗电，也会用到 GPU / 神经网络引擎，与其他后台流程共用"能否做重活"的判断。
            // 按现在的窗口级排除规则已被排除的窗口不再补识别（规则改后重启生效）。
            var deferredOptions = DeferredRecognizer.Options()
            deferredOptions.dutyCycle = config.observations.ocrDutyCycle
            let windowPolicy = config.perception.exclusions.windowPolicy(
                ownBundleIds: Bundle.main.bundleIdentifier.map { [$0] } ?? []
            )
            deferredRecognizer = DeferredRecognizer(
                dependencies: .init(
                    reader: spoolReader,
                    ocr: VisionTextRecognizer(),
                    // 补写经 Bridge 入库（开关打开时进发件箱），封装规则与这些感知数据入库时相同。
                    sink: recognitionSink,
                    sealer: recognitionSealer,
                    shouldRun: heavyWorkAllowed,
                    isExcluded: { (context: PrivacyContext) in
                        windowPolicy.decision(
                            isOwnerKnown: true, bundleId: context.bundleId, appName: context.appName, title: context.windowTitle
                        ) != .allowed
                    },
                    // 补做识别后用同一张裁出的画面与它的识别结果永久脱敏、入库（与实时的窗口画面同一条路径）。
                    // 经 Host 时总是交出，由发件箱按 Host 的 `stores_images` 现决定（`HostImagePolicy`）。
                    storesImages: hostReadPath != nil || config.observations.storesImages
                ),
                options: deferredOptions
            )
        } catch Startup.preview {
            AmaiLog.logger("app").info("memory preview mode")
        } catch Startup.awaitingUpgrade {
            AmaiLog.logger("app").notice("legacy data found; waiting for the in-app upgrade before starting any service")
        } catch Startup.databaseUnusable {
            startupError = String(localized: "主数据库无法打开，Amai 暂时不能记录。原文件已原样保留，请查看运行状态或重新启动")
            AmaiLog.logger("app").error("main database exists but cannot be opened")
        } catch {
            // 出错时不留半套服务：数据库已经打开而采集没建起来的话，也不启动记忆生成与导出。
            observationStore = nil
            startupError = String(localized: "初始化失败：\(String(describing: error))")
            AmaiLog.logger("app").error("startup failed: \(String(describing: error), privacy: .public)")
        }
        self.installation = installation
        if let preview, CommandLine.arguments.contains("--upgrade-tour") {
            // 隔离预览里检查升级窗口：路径都在预览目录里，截图流程只摆状态，不执行迁移。
            let support = AmaiPaths(root: preview.appendingPathComponent("support", isDirectory: true))
            self.upgrade = UpgradeController(
                paths: UpgradePaths(paths: support, memory: config.memory.rootURL),
                legacy: LegacyData(memoryFiles: 37, extractedDays: 42), language: config.memory.language
            )
        } else if case .needsMigration(let legacy) = installation, let upgradePaths {
            self.upgrade = UpgradeController(paths: upgradePaths, legacy: legacy, language: config.memory.language)
        } else {
            self.upgrade = nil
        }
        self.paths = paths
        self.upgradePaths = upgradePaths
        self.coordinator = coordinator
        self.reader = reader
        self.memoryIndex = memoryIndex
        self.observationStore = observationStore
        self.windowIngest = windowIngest
        self.deferredRecognizer = deferredRecognizer
        self.hostIngest = hostIngest
        self.chatGPT = chatGPT
        self.claudeWorkdir = claudeWorkdir
        self.configuration = config
        self.localConsolidationModel = config.consolidationModel
        self.memoryRoot = config.memory.rootURL
        self.configWarning = configWarning
        self.startupError = startupError
        self.modelTag = config.extraction.modelTag
        self.modelInstalled = LocalInferenceBackend.isInstalled(tag: config.extraction.modelTag)
        self.isMemoryPreview = preview != nil
        self.hostReadPath = hostReadPath
        self.hostImagePolicy = hostImagePolicy
        self.hostDataDirectory = hostSetting?.dataDirectory
        self.isPreparingPreview = preview != nil && observationStore != nil
        // 引导只在服务就绪时出现：等待升级的安装先走升级流程，完成并重新启动之后再判断。
        self.showsOnboarding = preview == nil
            ? startupError == nil && self.upgrade == nil && Self.needsOnboarding()
            : CommandLine.arguments.contains("--onboarding-tour")

        if let deferredRecognizer {
            Task { await deferredRecognizer.start() }
        }
        if preview == nil, let observationStore, let upgradePaths {
            startMemoryExport(observationStore, upgrade: upgradePaths, language: config.memory.language)
        }
        // 预览里的库不做后台维护：按保留期限清理会把合成数据里"很久以前"的那几条删掉。
        // 经 Host 时（阶段 5）完整性检查、L4 重检、孤儿清扫与保留清理归 Host：本机库不再写入感知数据，这里都不运行。
        // 原始缓冲的保留与清理仍在本机（`RawSpool`，与开关无关）。
        if let observationStore, preview == nil, hostIngest == nil {
            startObservationMaintenance(observationStore, bridge: observationBridge, retentionDays: config.observations.textRetentionDays)
        }
        if preview != nil, let observationStore {
            Task { await self.preparePreviewDatabase(observationStore) }
        }
        // 先恢复异常退出残留的分段，再恢复采集，避免新分段被误当成残留处理。
        if let coordinator, let hostIngest {
            // 经 Host：批次的下游是发件箱。本机库里的来源交接与旧缓冲的读完（升级前的整屏画面）都写本机库，这里不做——
            // 还有旧缓冲没读完的安装（v0.2.x 升级上来）先关着开关读完。
            // 画面总是随批次交来（只在内存里），保存与否由发件箱按 Host 的 `stores_images` 每批现定。
            let attachesImages = true
            let shouldRecognize = heavyWork ?? { true }
            Task {
                await coordinator.recoverInterruptedSegments()
                await hostIngest.start()
                await coordinator.setBatchSink(hostIngest.batches, shouldRecognize: shouldRecognize, attachesImages: attachesImages)
                self.restoreCaptureState()
            }
        } else if let coordinator, let windowIngest, let observationStore {
            let attachesImages = config.observations.storesImages
            let spoolReader = reader
            let drainOptions = spoolDrainOptions
            let shouldRecognize = heavyWork ?? { true }
            Task {
                await coordinator.recoverInterruptedSegments()
                // 在开始采集之前记下这次启动的时刻，并把批次的下游接到感知层。
                // 省电、用户正在用助手时不做文字识别，窗口照常入库、记为待事后识别（`DeferredRecognizer` 补上）；辅助功能照常读取。
                var cutover: Date?
                do {
                    cutover = try await ObservationSourceHandoff.beginWindowsSource(store: observationStore)
                } catch {
                    AmaiLog.logger("app").error("windows source handoff failed: \(String(describing: type(of: error)), privacy: .public)")
                }
                await coordinator.setBatchSink(windowIngest, shouldRecognize: shouldRecognize, attachesImages: attachesImages)
                self.restoreCaptureState()
                if let cutover, let spoolReader {
                    await self.drainSpool(until: cutover, reader: spoolReader, store: observationStore, options: drainOptions, shouldRun: shouldRecognize)
                }
            }
        }
        if preview == nil, startupError == nil, let paths, observationStore != nil || hostReadPath != nil {
            // 助手的检索索引。不论助手有没有启用（选没选模型）都打开：用户删除数据之后要清掉其中的正文，
            // 启动时也清一次——索引只在助手被使用时同步，上次运行里被删除、到期清理掉的内容可能还留在里面。
            // 经 Host 时（开关打开）检索与它的索引都在 Host，这里不打开、不清理。
            var recallIndex: MemoryIndex?
            if let observationStore {
                let recallURL = paths.index.appendingPathComponent("assistant-recall.sqlite")
                recallIndex = (try? MemoryIndexDatabase(path: recallURL.path)).map { MemoryIndex(root: config.memory.rootURL, database: $0) }
                recallIndexURL = recallURL
                recallIndexCleaner = recallIndex.map { RecallIndexCleaner(database: observationStore, index: $0) }
                Task(priority: .utility) { [weak self] in
                    do {
                        try await self?.scrubRecallIndex(compactingFile: true)
                    } catch {
                        AmaiLog.logger("app").error("recall index cleanup at launch failed: \(String(describing: type(of: error)), privacy: .public)")
                    }
                }
            }
            let assistant = AssistantController(
                configuration: config.assistant,
                environment: AssistantController.Environment(
                    live: coordinator?.live,
                    memoryRoot: config.memory.rootURL,
                    memoryIndex: nil,
                    // 助手从主数据库检索（ADR-0014）；检索索引是它自己的、可重建的缓存。
                    database: observationStore,
                    recallIndex: recallIndex,
                    embedder: memoryEmbedder,
                    classification: observationStore.map { makeAssistantClassification($0) },
                    keychain: keychain,
                    chatGPT: chatGPT,
                    claudeWorkdir: claudeWorkdir,
                    storeURL: paths.index.appendingPathComponent("assistant.sqlite"),
                    language: { [weak self] in self?.memoryLanguage ?? .default },
                    openSource: { [weak self] source in self?.openMemorySource(source) },
                    openSettings: { [weak self] in self?.requestSettings(tab: .assistant) },
                    // 开关打开时助手面板经 Host 的 AssistantService：屏幕在这台设备上读、经过外发闸门再交出。
                    host: hostReadPath.map { readPath in
                        HostAssistantSession(client: readPath.client, device: .init(
                            live: coordinator?.live, screenshot: Self.hostScreenshot(live: coordinator?.live)
                        ))
                    },
                    hostAssistant: { [weak self] in self?.hostModelSettings?.assistant }
                )
            )
            self.assistant = assistant
            // 引导完成之前不注册快捷键。
            if !showsOnboarding { assistant.registerHotKeys() }
            if let coordinator {
                Task { await coordinator.startInteractiveTracking() }
            }
        }
        // 记忆生成任务：只在主数据库可用时创建，按设置决定是否运行。
        // 开关 hostReadPath 打开时记忆生成归 Host（ADR-0019）：本机不创建调度器与按需分类，不会两边各写一份；
        // 设置与状态都读写 Host（`refreshHostSettings`）。助手授权同步到 Host。
        // 这些调用要等 Host 就绪（一体形态下 Host 由下面的监管器启动，此刻还没起来）：交给 `HostReadySync`，
        // 每次就绪之后做一遍、失败退避重试，不阻塞启动与采集。
        if preview == nil, startupError == nil, hostReadPath != nil {
            let sync = HostReadySync(
                steps: [
                    .init(name: Self.hostSecretsStep) { [weak self] in try await self?.importKeychainSecretsIntoHost() },
                    .init(name: Self.hostSettingsStep) { [weak self] in try await self?.loadHostSettingsMirror() },
                    .init(name: Self.hostGrantsStep) { [weak self] in try await self?.pushAssistantGrantsToHost() },
                ],
                report: { step, attempt, error, retryIn in
                    AmaiLog.logger("app").error(
                        "host sync \(step, privacy: .public) failed (\(String(describing: type(of: error)), privacy: .public), attempt \(attempt)); retrying in \(Int(retryIn.rounded(.up)))s"
                    )
                }
            )
            hostReadySync = sync
            // 外部启动的 Host 没有就绪信号：现在开始，连不上就重试。
            if !managedHost { Task { await sync.hostReady() } }
        }
        if preview == nil, startupError == nil, hostReadPath == nil, let observationStore {
            var options = MemoryGenerationRunner.Options()
            options.initialBackfill = TimeInterval(config.memoryGeneration.initialBackfillHours) * 3600
            let classification = PrivacyClassificationService(store: observationStore) { [weak self] in
                await self?.privacyClassifierAvailability() ?? .unavailable("app shutting down")
            }
            privacyClassification = classification
            memoryGeneration = MemoryGenerationRunner(
                dependencies: .init(
                    database: observationStore,
                    language: { [weak self] in await self?.memoryLanguage ?? .default },
                    engine: { [weak self] in await self?.memoryGenerationEngine() ?? .fallback(reason: "app shutting down") },
                    // 与事后识别共用"能否做重活"的判断（省电档、用户正在用助手时推迟）。
                    shouldRun: heavyWork ?? { false },
                    ingestedUntil: { [weak self] in
                        // 已经入库到哪里：窗口级采集是实时的；升级前留下的旧缓冲还没读完时看旧缓冲的水位。
                        if await self?.isDrainingSpool() != true { return Date() }
                        AmaiLog.logger("memory-agent.schedule").notice("ingested-until waits for the legacy spool drain")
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
            // 调度器还没开始：此刻之前开始的运行都属于上一次进程。
            let startup = Date()
            Task {
                // 上一次进程在运行途中退出时，运行记录停在 running：先收尾，再开始调度（重跑由游标保证）。
                do {
                    let closed = try await observationStore.closeInterruptedRuns(startedBefore: startup)
                    if closed > 0 { AmaiLog.logger("app").notice("closed \(closed) interrupted generation run(s)") }
                } catch {
                    AmaiLog.logger("app").error("could not close interrupted runs: \(String(describing: type(of: error)), privacy: .public)")
                }
                await self.syncMemoryGeneration()
            }
            Task { await self.syncAssistantAccess() }
        }
        startPolling()
        if managedHost, startupError == nil, upgrade == nil, let paths, let layout = hostConnection?.managedLayout {
            startHostSupervisor(layout: layout, paths: paths, memory: config.memory.rootURL)
        }
        // 预览模式不联网检查更新；`--preview-update <版本>` 只用来在预览中查看"有新版本"时的菜单栏与菜单。
        if preview == nil {
            updates.start()
        } else if let i = CommandLine.arguments.firstIndex(of: "--preview-update"), i + 1 < CommandLine.arguments.count {
            updates.showAvailableForPreview(CommandLine.arguments[i + 1])
        }

        // 发布前的隔离验证（只在变体包里生效）。
        VerifyRun.runIfRequested(model: self)

        let args = CommandLine.arguments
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
        if isMemoryPreview, let i = args.firstIndex(of: "--settings-tour"), i + 1 < args.count {
            let output = URL(fileURLWithPath: args[i + 1], isDirectory: true)
            Task { await MemoryPreviewTour.runSettings(model: self, output: output) }
        }
        if isMemoryPreview, let upgrade, let i = args.firstIndex(of: "--upgrade-tour"), i + 1 < args.count {
            let output = URL(fileURLWithPath: args[i + 1], isDirectory: true)
            Task { await MemoryPreviewTour.runUpgrade(upgrade: upgrade, output: output) }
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
        // 开发用：助手的访问控制在真实模型（Claude Code）下的检查，只用合成数据，见 AssistantAccessCheck。
        if isMemoryPreview, let i = args.firstIndex(of: "--assistant-access-check"), i + 1 < args.count {
            let output = URL(fileURLWithPath: args[i + 1], isDirectory: true)
            let claude = args.firstIndex(of: "--assistant-access-model").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } ?? "sonnet"
            Task { await AssistantAccessCheck.run(model: self, output: output, claudeModel: claude) }
        }
    }

    /// 升级前（旧架构只把整屏画面存进原始缓冲）留在缓冲里、还没入库的画面：只读到这次启动的时刻为止
    ///（之后的画面归窗口级采集），读不了的（分段还在写入、识别失败待重试、不允许做重活）过一会儿再读，直到读完。
    /// 全新安装的缓冲是空的，第一轮就结束。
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
        guard !VerifyRun.allowsHeavyWork else { return }
        guard let coordinator, let intent = captureIntent else { return }
        Task {
            await coordinator.start()
            if intent == .paused { await coordinator.pause() }
            await refresh()
        }
    }

    func start() {
        // 隔离验证记忆模型时不允许开始记录（见 `VerifyRun`）：那个实例会沿用终端的屏幕录制授权。
        guard !VerifyRun.allowsHeavyWork else { return }
        captureIntent = .running
        Task { await coordinator?.start(); await refresh() }
    }

    func pause() {
        captureIntent = .paused
        Task { await coordinator?.pause(); await refresh() }
    }

    func resume() {
        guard !VerifyRun.allowsHeavyWork else { return }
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

    /// 退出、重新启动与升级前共用的收尾：停止记忆生成、分类、事后识别、导出与采集。
    private func stopServices() async {
        // 进行中的记忆生成被取消：以 cancelled 写完运行记录，游标不动，下次启动重跑这一段。
        await memoryGeneration?.stop()
        memoryGenerationRunning = false
        // 进行中的分类被取消、不写回；那些内容保持未分类，下次需要时再分。
        await privacyClassification?.cancelAll()
        // 进行中的事后识别被取消、不写入；那条记录仍在等待，下次启动后补上。
        await deferredRecognizer?.stop()
        // 旧缓冲的读完：停下后水位停在已写入的位置，下次启动续读。
        await spoolDrain?.stop()
        memoryExportTask?.cancel()
        await coordinator?.stop()
        // 采集停了之后再停图像队列：还没脱敏的画面随之丢弃（文字已经入库，那些感知数据没有图像）。
        await windowIngest?.stop()
        // 经 Host 时：排着的文字写进发件箱，上传停下（没收到结论的记录留在发件箱里，下次启动续传）。
        await hostIngest?.stop()
        // 最后停 Host 与推理服务（SIGTERM，等它们优雅关闭）：一体形态下退出 App 即停止全部后台处理。
        await hostReadySync?.stop()
        await hostSupervisor?.stop()
    }

    // MARK: - Host 进程（阶段 5，一体形态）

    private func startHostSupervisor(layout: ManagedHostLayout, paths: AmaiPaths, memory: URL) {
        var configuration = HostSupervisor.Configuration(
            layout: layout, executables: .bundled(), swiftRoot: paths.root, memoryDirectory: memory,
            clientVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
        )
        // 发布前验证用的变体包（com.amai.app.verify 等）：Host 的凭据存在它自己的数据目录里，不进系统钥匙串。
        // 开发变体（AmaiInstance.dev）用钥匙串，但前缀是自己的（com.amai.host.dev），子进程也知道自己属于哪个实例。
        let instance = AmaiInstance.current
        configuration.secretsInFile = Self.keychainServicePrefix != "com.amai.app" && instance.isOfficial
        if !instance.isOfficial {
            configuration.hostKeyringPrefix = instance.hostKeyringPrefix
            configuration.environment[AmaiInstance.environmentKey] = instance.variant.rawValue
        }
        let supervisor = HostSupervisor(configuration: configuration) { [weak self] phase in
            Task { @MainActor in self?.hostProcessPhaseChanged(phase) }
        }
        hostSupervisor = supervisor
        // App 被系统终止、来不及走 quit() 的收尾时：至少把 SIGTERM 发出去（Host 自己会优雅关闭）。
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { _ in
            supervisor.terminateNow()
        }
        Task { await supervisor.start() }
    }

    private func hostProcessPhaseChanged(_ phase: HostSupervisor.Phase) {
        hostProcessPhase = phase
        switch phase {
        case .running(let handshake):
            AmaiLog.logger("app").notice("amai-host \(handshake.hostVersion, privacy: .public) is ready (protocol \(handshake.protocolVersion))")
            // 每次就绪（含崩溃重启之后）：导入凭据、读设置镜像、同步助手授权，各自失败重试到成功。
            if let hostReadySync { Task { await hostReadySync.hostReady() } }
        case .failed(let failure):
            AmaiLog.logger("app").error("amai-host is not running: \(String(describing: failure), privacy: .public)")
            if let hostReadySync { Task { await hostReadySync.hostGone() } }
        case .restarting(let attempt, let delay, let reason):
            AmaiLog.logger("app").error("amai-host exited (\(reason, privacy: .public)); restart \(attempt) in \(delay)s")
            if let hostReadySync { Task { await hostReadySync.hostGone() } }
        case .stopped:
            if let hostReadySync { Task { await hostReadySync.hostGone() } }
        default:
            break
        }
    }

    /// 接管之后把这台 Mac 钥匙串里的凭据（API Key、ChatGPT 的登录）交给 Host（docs/host-client-architecture.md §8.4 第 4 步）。
    ///
    /// App 读自己的钥匙串（不需要授权），经本机 socket 上 owner 的管理端点 `POST /v1/admin/secrets/import` 交给 Host；
    /// 不让 Host 去读 App 的钥匙串条目（访问控制属于 Amai.app 的签名，会弹授权框）。Host 只填空、不覆盖自己已有的一项。
    /// 每次接管只做一次：标记记下接管日志的提交时刻（回滚后再次接管会重新做一次）；之后 Host 上删除的 Key 不会被重新导入。
    /// 本机钥匙串里的条目不删除（回滚之后 App 照常使用）。日志里只有数量。
    /// 连不上、Host 暂时不可用时抛出（`HostReadySync` 退避重试）；没有要做的（没有接管、已经导入过）算成功。
    private func importKeychainSecretsIntoHost() async throws {
        guard let hostReadPath, let layout = hostSupervisor?.configuration.layout else { return }
        let journal = layout.dataDirectory.appendingPathComponent("host-adoption.json")
        guard let data = try? Data(contentsOf: journal),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["state"] as? String == "committed"
        else { return }
        let adoption = (object["committed_at"] as? String) ?? (object["started_at"] as? String) ?? "committed"
        let markerKey = "amai.hostSecretsImportedFor"
        guard UserDefaults.standard.string(forKey: markerKey) != adoption else { return }
        let names = [CloudProvider.anthropic.rawValue, CloudProvider.openai.rawValue, ChatGPTSession.credentialName, ChatGPTSession.hostIdName]
        let items: [[String: String]] = names.compactMap { name in
            guard let value = keychain.data(name).flatMap({ String(data: $0, encoding: .utf8) }), !value.isEmpty else { return nil }
            return ["name": name, "value": value]
        }
        if !items.isEmpty {
            let body = try JSONSerialization.data(withJSONObject: ["items": items])
            let response = try await hostReadPath.client.http(
                method: "POST", path: "/v1/admin/secrets/import", contentType: "application/json", body: body
            )
            guard response.status == 200 else {
                // Host 明确拒绝（4xx）时重试也不会变：记日志，等下一次就绪再试；暂时不可用（5xx、429）时抛出、退避重试。
                if (400..<500).contains(response.status), response.status != 408, response.status != 429 {
                    AmaiLog.logger("app").error("secret import into the host failed: HTTP \(response.status)")
                    return
                }
                throw HostCallError.decode(procedure: "POST /v1/admin/secrets/import", status: response.status, body: response.body)
            }
            let imported = ((try? JSONSerialization.jsonObject(with: response.body) as? [String: Any])?["imported"] as? [String])?.count ?? 0
            AmaiLog.logger("app").notice("imported \(imported) of \(items.count) keychain item(s) into the host")
        }
        UserDefaults.standard.set(adoption, forKey: markerKey)
    }

    /// 菜单里的 Host 进程问题。沿用阶段 4 的"连不上 Amai Host"，后面说明原因。
    var hostProcessIssue: String? {
        let unreachable = String(localized: "连不上 Amai Host。")
        switch hostProcessPhase {
        case .idle, .starting, .running, .stopped:
            return nil
        case .adopting:
            return String(localized: "正在把现有的记录交给 Amai Host，完成之前暂时看不到记忆。")
        case .restarting(let attempt, _, _):
            return unreachable + String(localized: "正在重新启动（第 \(attempt) 次）。")
        case .failed(let failure):
            switch failure {
            case .missingExecutable:
                return unreachable + String(localized: "安装不完整，请重新安装 Amai。")
            case .adoption:
                return unreachable + String(localized: "接管现有数据没有完成，数据保持原样。")
            case .databaseInUse:
                return unreachable + String(localized: "主数据库正被其他程序使用（另一个 Amai 或外部 MCP 客户端），退出它们后重新启动 Amai。")
            case .incompatible(let handshake):
                return unreachable + String(localized: "Host 的版本（\(handshake.hostVersion)）与这个 App 不兼容。")
            case .rejected:
                return unreachable + String(localized: "Host 拒绝启动。")
            }
        }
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

    /// 引导中的选择有些要重启才生效：新授予的屏幕录制权限、改选的本地模型。界面语言与辅助功能权限即时生效。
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
        onboarding.memoryModel = .undecided
        showsOnboarding = true
    }

    /// 完成引导并开始记录；需要重启时只记下"开始记录"，由重启后的恢复流程开始采集。
    func finishOnboarding() {
        showsOnboarding = false
        guard !isMemoryPreview else { return }
        UserDefaults.standard.set(true, forKey: Self.onboardingCompletedKey)
        assistant?.registerHotKeys()
        Task { await syncMemoryGeneration() }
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

    /// 辅助功能权限（可选）：有了它，采集时能直接读取窗口里的文字，助手也能读取选中的文字。
    /// 系统的提示只在第一次有效，之后要在系统设置里打开开关。
    func requestAccessibility() {
        guard !isMemoryPreview else { return }
        if !AccessibilityReader.requestTrust() {
            AccessibilityReader.openSystemSettings()
        }
    }

    func openAccessibilitySettings() {
        AccessibilityReader.openSystemSettings()
    }

    /// 应用的数据文件夹（`~/Library/Application Support/Amai`；开发变体是 `Amai-Dev`）。
    func revealDataFolder() {
        guard let paths else { return }
        NSWorkspace.shared.open(paths.root)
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

    /// 主窗口：活动、记忆、屏幕记录三个页面与它们之间的跳转。主数据库不可用（等待升级、启动失败）时为 nil。
    @ObservationIgnored private(set) lazy var mainWindow: MainWindowModel? = {
        guard let activityRecords, let memoryItems, let observationBrowser else { return nil }
        return MainWindowModel(activity: activityRecords, memory: memoryItems, screen: observationBrowser)
    }()

    /// 从菜单打开主窗口：回到默认页面（「记忆」）。
    func showDefaultPage() {
        mainWindow?.showDefault()
    }

    // MARK: - Memory model

    var consolidationModelLabel: String {
        // 开关打开时本机模型指 Host 推理服务上的那一个。
        let local = hostModelSettings.flatMap { $0.localModelTag.isEmpty ? nil : $0.localModelTag } ?? modelTag
        return ConsolidationModelFactory.label(consolidationModel, localIdentifier: local)
    }

    private var modelContext: ConsolidationModelContext {
        ConsolidationModelContext(keychain: keychain, chatGPT: chatGPT, claudeWorkdir: claudeWorkdir)
    }

    /// 保存记忆模型的配置并立即生效。返回错误说明（成功为 nil）。
    ///
    /// 只要配置文件可写就能保存：等待升级时（还没有主数据库与记忆生成任务）也可以选模型，重新启动后生效。
    /// - Parameters:
    ///   - generation: 同时改写"是否生成记忆"（引导与升级流程在用户选好模型时传 true）；nil 表示不动。
    ///   - confirmCloudEngine: 用户在同一步里确认了发送范围的云端引擎的主体名。
    func applyConsolidationModel(
        _ new: ConsolidationModelConfiguration, generation: Bool? = nil, confirmCloudEngine: String? = nil
    ) async -> String? {
        guard let paths, !isMemoryPreview else { return String(localized: "预览模式不能修改设置") }
        if let hostReadPath {
            // 以 Host 为准：写 Host 的设置（Host 保存之后同步云端引擎的授权）。本机配置文件不动。
            do {
                hostModelSettings = try await hostReadPath.setMemoryModel(new, generation: generation, confirmCloudEngine: confirmCloudEngine)
            } catch {
                return String(localized: "保存配置失败：\(String(describing: error))")
            }
            AmaiLog.logger("app").info("host memory model switched to \(new.mode.rawValue, privacy: .public)")
            lastGenerationScan = .distantPast
            return nil
        }
        var updated = configuration
        updated.consolidationModel = new
        if let generation { updated.memoryGeneration.enabled = generation }
        if let confirmCloudEngine { updated.memoryGeneration.confirmedCloudEngine = confirmCloudEngine }
        do {
            try ConfigStore.save(updated, to: paths.config)
        } catch {
            return String(localized: "保存配置失败：\(String(describing: error))")
        }
        configuration = updated
        localConsolidationModel = new
        AmaiLog.logger("app").info("memory model switched to \(new.mode.rawValue, privacy: .public)")
        // 换掉的云端引擎的授权随之撤销（新的云端模型要重新确认发送范围）。
        await syncMemoryGeneration()
        lastGenerationScan = .distantPast
        return nil
    }

    /// 给定的配置作为记忆生成引擎时的主体名与服务名（还没保存的选择也能问：引导里先说明发送范围再保存）。本机模型为 nil。
    /// 开关打开时由 Host 算主体名（与 Host 保存、授权用的是同一个）。
    func cloudEngine(for config: ConsolidationModelConfiguration) async -> (principal: String, service: String)? {
        if let hostReadPath {
            guard config.mode.isCloud else { return nil }
            let engine: HostMemoryEngine
            if let current = hostModelSettings, current.memoryModel == config {
                engine = current.engine
            } else {
                guard let described = try? await hostReadPath.describeMemoryEngine(config, localModelTag: hostModelSettings?.localModelTag ?? "")
                else { return nil }
                engine = described
            }
            return engine.cloud ? (engine.principalName, config.serviceName) : nil
        }
        return localCloudEngine(for: config)
    }

    private func localCloudEngine(for config: ConsolidationModelConfiguration) -> (principal: String, service: String)? {
        guard config.mode.isCloud,
              let engine = MemoryGenerationEngineFactory.principal(config, context: memoryEngineContext),
              engine.sendsDataOffDevice
        else { return nil }
        return (engine.name, config.serviceName)
    }

    // MARK: - Memory generation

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

    /// 记忆生成的设置。开关打开时开关与确认过的云端引擎取 Host 的（其余项仍是本机配置，不经 Host 显示）。
    var memoryGenerationConfiguration: MemoryGenerationConfiguration {
        var settings = configuration.memoryGeneration
        if let host = hostModelSettings {
            settings.enabled = host.memoryGenerationEnabled
            settings.confirmedCloudEngine = host.confirmedCloudEngine
        }
        return settings
    }

    /// 当前的记忆模型作为记忆生成引擎时会把内容发往云端：它的主体名（确认用）与服务名（说明用）。本机模型为 nil。
    /// 开关打开时是 Host 当前设置推出的引擎。
    var memoryGenerationCloudEngine: (principal: String, service: String)? {
        if hostReadPath != nil {
            guard let host = hostModelSettings, host.engine.cloud else { return nil }
            return (host.engine.principalName, host.memoryModel.serviceName)
        }
        return localCloudEngine(for: consolidationModel)
    }

    /// 最近一次运行的状态（设置页显示）。开关打开时本机不运行记忆生成，为 nil（状态见 `memoryGenerationState`）。
    func memoryGenerationStatus() async -> MemoryGenerationRunner.Status? {
        await memoryGeneration?.status
    }

    private func isDrainingSpool() -> Bool { spoolDrain != nil }

    /// 保存记忆生成的设置并立即生效。`confirmCloudEngine` 是用户刚确认发送范围的那个云端引擎的主体名。
    func applyMemoryGeneration(enabled: Bool, confirmCloudEngine: String? = nil) async -> String? {
        guard let paths, !isMemoryPreview else { return String(localized: "预览模式不能修改设置") }
        if let hostReadPath {
            // 以 Host 为准：开关与确认写到 Host，授权的同步与运行的启停由 Host 做。
            do {
                hostModelSettings = try await hostReadPath.setMemoryGeneration(enabled: enabled, confirmCloudEngine: confirmCloudEngine)
            } catch {
                return String(localized: "保存配置失败：\(String(describing: error))")
            }
            lastGenerationScan = .distantPast
            return nil
        }
        var updated = configuration
        updated.memoryGeneration.enabled = enabled
        if let confirmCloudEngine { updated.memoryGeneration.confirmedCloudEngine = confirmCloudEngine }
        do {
            try ConfigStore.save(updated, to: paths.config)
        } catch {
            return String(localized: "保存配置失败：\(String(describing: error))")
        }
        configuration = updated
        lastGenerationScan = .distantPast
        return await syncMemoryGeneration()
    }

    /// 让云端引擎的授权记录与运行状态和设置一致（启动时、改了这一项、记忆模型、图像开关之后）。
    /// 授权只在三条都满足时写下：已开启、选的是这个云端模型、对它确认过发送范围；其余情况撤销（`CloudEngineGrant`）。
    @discardableResult
    private func syncMemoryGeneration() async -> String? {
        guard let observationStore, let scheduler = memoryGeneration else { return nil }
        let settings = configuration.memoryGeneration
        do {
            let revoked = try await MemoryGenerationEngineFactory.syncGrant(
                observationStore, enabled: settings.enabled, cloudEngine: memoryGenerationCloudEngine?.principal,
                confirmed: settings.confirmedCloudEngine, allowsImages: configuration.observations.cloudEngineImages
            )
            if !revoked.isEmpty { AmaiLog.logger("app").info("revoked \(revoked.count) cloud engine grant(s)") }
            memoryGenerationError = nil
        } catch {
            memoryGenerationError = String(localized: "记忆生成引擎的授权没有更新：\(String(describing: type(of: error)))")
            AmaiLog.logger("app").error("cloud engine grant sync failed: \(String(describing: type(of: error)), privacy: .public)")
        }
        // 引导完成之前不生成记忆：用户还没有选模型，也还没有同意开始记录。完成引导时再同步一次。
        let shouldRun = settings.enabled && !showsOnboarding
        if shouldRun, !memoryGenerationRunning {
            memoryGenerationRunning = true
            await scheduler.start()
        } else if !shouldRun, memoryGenerationRunning {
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

    /// 读路径经 Host 时的"识别人物"：由 Host 的记忆生成运行。结论的说法与 `identifyPeople` 相同。
    func identifyPeopleOnHost() async -> String? {
        guard let hostReadPath else { return await identifyPeople() }
        do {
            switch try await hostReadPath.identifyPeople() {
            case .completed: return nil
            case .incomplete: return String(localized: "这次识别没有做完，已经关联的部分保留着。可以再运行一次继续。")
            case .busy: return String(localized: "Amai 正在整理记忆，稍后再试。")
            case .modelUnavailable: return String(localized: "记忆生成的模型现在不可用。请在设置里检查模型。")
            case .generationDisabled: return String(localized: "记忆生成没有开启。在设置里开启之后才能识别人物。")
            case .failed: return String(localized: "识别人物没有成功。")
            }
        } catch {
            return String(localized: "识别人物没有成功。")
        }
    }

    /// 助手读到未分类内容之前的按需分类：与对外 MCP 相同，用 Memory 层的分类器，只在用户授权了这个云端模型时调用（ADR-0015）。
    /// 助手在等回答，单次请求最多等 30 秒；超时、失败的部分保持未分类，助手读不到。
    private func makeAssistantClassification(_ store: AmaiDatabase) -> AssistantClassification {
        Self.assistantClassification(store) { [weak self] in
            await self?.privacyClassifierAvailability() ?? .unavailable("app shutting down")
        }
    }

    /// 同上，分类器由调用方给出（助手的访问检查 `AssistantAccessCheck` 用同一套装配）。
    static func assistantClassification(
        _ store: AmaiDatabase, availability: @escaping @Sendable () async -> PrivacyClassificationService.Availability
    ) -> AssistantClassification {
        var options = PrivacyClassificationService.Options()
        options.requestTimeout = 30
        let service = PrivacyClassificationService(store: store, options: options, resolve: availability)
        let principal = AccessPrincipal.assistant.identifier
        return AssistantClassification(
            isAvailable: {
                guard case .available(let classifier) = await availability() else { return false }
                guard let name = classifier.principalName else { return true }
                return (try? await store.isCloudEngineAuthorized(name)) ?? false
            },
            derived: { targets in _ = await service.classify(derived: targets, trigger: "assistant:recall", principal: principal) },
            blocks: { ids in _ = await service.classify(blocks: ids, trigger: "assistant:recall", principal: principal) }
        )
    }

    /// 按需分类的分类器：Memory 层配置的模型（`MemoryEngineClassifierFactory`）。本机模型下没有合格的本地分类器，不可用。
    func privacyClassifierAvailability() -> PrivacyClassificationService.Availability {
        MemoryEngineClassifierFactory.make(consolidationModel, context: .init(keychain: keychain, chatGPT: chatGPT))
    }

    // MARK: - Assistant

    /// 保存助手配置并立即生效。返回错误说明（成功为 nil）。
    func applyAssistant(_ new: AssistantConfiguration) -> String? {
        guard let paths, !isMemoryPreview else { return String(localized: "预览模式不能修改设置") }
        if let hostReadPath {
            return applyHostAssistant(new, hostReadPath: hostReadPath, configPath: paths.config)
        }
        var updated = configuration
        updated.assistant = new
        do {
            try ConfigStore.save(updated, to: paths.config)
        } catch {
            return String(localized: "保存配置失败：\(String(describing: error))")
        }
        configuration = updated
        assistant?.apply(new)
        // 助手的访问授权写进授权表，由存储层执行。
        Task { await self.syncAssistantAccess() }
        return nil
    }

    /// 开关打开时保存助手设置：助手模型、云端确认、用户输入的检测开关写到 Host（与记忆语言相同：界面先显示新的设置，
    /// 写入失败时恢复原来的并在菜单里提示）；访问授权与快捷键仍保存在这台设备的配置文件里，授权同步到 Host。
    private func applyHostAssistant(_ new: AssistantConfiguration, hostReadPath: HostReadPath, configPath: URL) -> String? {
        guard let current = hostModelSettings else { return String(localized: "连不上 Amai Host。") }
        var updated = configuration
        updated.assistant.memoryAccess = new.memoryAccess
        updated.assistant.chatHotKey = new.chatHotKey
        if updated != configuration {
            do {
                try ConfigStore.save(updated, to: configPath)
            } catch {
                return String(localized: "保存配置失败：\(String(describing: error))")
            }
            configuration = updated
        }
        let section = HostAssistantSettings(
            model: new.agent?.source, localModelTag: new.agent?.localModelTag ?? "",
            cloudAcknowledged: new.cloudAcknowledged, screenUserInput: new.screenUserInput
        )
        let old = current.assistant
        if section.model != old.model || (section.model != nil && section.localModelTag != old.localModelTag)
            || section.cloudAcknowledged != old.cloudAcknowledged || section.screenUserInput != old.screenUserInput {
            hostModelSettings?.assistant = section
            Task {
                do {
                    self.hostModelSettings = try await hostReadPath.setAssistant(section)
                    self.hostSettingsError = nil
                } catch {
                    self.hostModelSettings = current
                    self.hostSettingsError = String(localized: "保存配置失败：\(String(describing: error))")
                }
            }
        }
        assistant?.apply(assistantConfiguration)
        Task { await self.syncAssistantAccess() }
        return nil
    }

    /// 让授权表里助手（主体 `assistant`）的授权与设置一致（启动时、保存助手设置之后）。
    /// 同步失败时授权表保持原样；助手读不到的内容不会因此变多（没写进去的授权等于没有）。
    func syncAssistantAccess() async {
        guard !isMemoryPreview else { return }
        if hostReadPath != nil {
            // 开关打开时助手在 Host：交给 `HostReadySync`（失败退避重试；Host 不在时等下一次就绪，那时会做）。
            await hostReadySync?.rerun(Self.hostGrantsStep)
            return
        }
        guard let observationStore else { return }
        do {
            try await observationStore.syncAssistantGrants(configuration.assistant.memoryAccess)
        } catch {
            AmaiLog.logger("app").error("assistant grant sync failed: \(String(describing: type(of: error)), privacy: .public)")
        }
    }

    /// 授权整体同步到 Host 的授权表（一个事务，幂等）。失败时抛出，由 `HostReadySync` 重试。
    private func pushAssistantGrantsToHost() async throws {
        guard let hostReadPath, !isMemoryPreview else { return }
        try await hostReadPath.syncAssistantGrants(configuration.assistant.memoryAccess)
    }

    static let hostSecretsStep = "keychain-import"
    static let hostSettingsStep = "settings-mirror"
    static let hostGrantsStep = "assistant-grants"

    /// 经 Host 的助手要"带上屏幕"时：在这台设备上截图，并与进程内的助手一样在交出之前检查（识别文字、涂黑凭据与 L4 的行，
    /// 前台是密码管理器时整张不发，`EgressImageScreening`）。不能发时只给一句说明，由 Host 按固定的文字告诉模型。
    nonisolated static func hostScreenshot(live: LiveContextReader?) -> @Sendable (ScreenScope) async -> HostAssistantSession.Screenshot {
        { scope in
            guard let live else { return .init(jpeg: nil, note: "unavailable") }
            let image: ScreenImage
            do {
                image = try await live.screen(scope, maxAge: 2, maxHeight: 1080)
            } catch LiveContextError.blocked {
                return .init(jpeg: nil, note: "blocked")
            } catch LiveContextError.screenRecordingDenied {
                return .init(jpeg: nil, note: "screen recording denied")
            } catch {
                return .init(jpeg: nil, note: "unavailable")
            }
            let focus = await live.focus()
            let context = PrivacyContext(appName: focus.appName, bundleId: focus.bundleId, windowTitle: focus.windowTitle)
            guard let jpeg = await EgressImageScreening.screen(jpeg: image.jpeg, recognizer: VisionTextRecognizer(), context: context) else {
                return .init(jpeg: nil, note: "withheld")
            }
            return .init(jpeg: jpeg)
        }
    }

    /// 助手回答里的记忆来源被点击：在主窗口打开对应的分类，或那一天的活动。
    func openMemorySource(_ source: MemorySource) {
        guard let mainWindow else { return }
        Task {
            if source.category == .daily, let date = source.date {
                await mainWindow.showActivity(day: date)
            } else {
                await mainWindow.showMemory(category: source.category == .daily ? nil : source.category.rawValue)
            }
        }
        mainWindowRequests += 1
    }

    func requestSettings(tab: SettingsTab) {
        UserDefaults.standard.set(tab.rawValue, forKey: SettingsTab.storageKey)
        settingsRequests += 1
    }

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

    /// 记忆语言（之后新写入或修改的记忆内容使用的语言）。开关打开时是 Host 的设置。
    var memoryLanguage: MemoryLanguage {
        hostModelSettings.flatMap { MemoryLanguage(rawValue: $0.memoryLanguage) } ?? configuration.memory.language
    }

    /// 切换记忆语言：保存到配置，对之后生成的活动记录与记忆、以及下一次 Markdown 导出生效；已写入的内容不变。
    /// 开关打开时写到 Host：界面先显示新的选择，写入失败时恢复原来的并在菜单里提示。
    func setMemoryLanguage(_ language: MemoryLanguage) -> String? {
        guard let paths, !isMemoryPreview else { return String(localized: "预览模式不能修改设置") }
        if let hostReadPath {
            guard let current = hostModelSettings else { return String(localized: "连不上 Amai Host。") }
            guard language != memoryLanguage else { return nil }
            hostModelSettings?.memoryLanguage = language.rawValue
            Task {
                do {
                    self.hostModelSettings = try await hostReadPath.setMemoryLanguage(language.rawValue)
                    self.hostSettingsError = nil
                } catch {
                    self.hostModelSettings = current
                    self.hostSettingsError = String(localized: "保存配置失败：\(String(describing: error))")
                }
            }
            return nil
        }
        guard language != configuration.memory.language else { return nil }
        var updated = configuration
        updated.memory.language = language
        do {
            try ConfigStore.save(updated, to: paths.config)
        } catch {
            return String(localized: "保存配置失败：\(String(describing: error))")
        }
        configuration = updated
        AmaiLog.logger("app").info("memory language set to \(language.rawValue, privacy: .public)")
        return nil
    }

    // MARK: - Local model

    /// 保存选定的本地模型。本次启动用的模型标签在启动时确定，所以重启后生效。返回错误说明（成功为 nil）。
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
        if let hostReadPath {
            // 开关打开时在 Host 所在的机器上、用 Host 的凭据测试（还没保存的 Key 随请求带过去，Host 不保存它）。
            do {
                switch try await hostReadPath.testConnection(
                    config, apiKey: apiKey.flatMap { $0.isEmpty ? nil : $0 }, localModelTag: hostModelSettings?.localModelTag ?? ""
                ) {
                case .success(let response):
                    return String(localized: "连接成功：\(response.model)，用量 \(response.inputTokens) / \(response.outputTokens) token")
                case .failure(let error):
                    return String(localized: "连接失败：\(error.description)")
                }
            } catch {
                return String(localized: "连接失败：\(error.localizedDescription)")
            }
        }
        let context = modelContext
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

    // 开关 hostReadPath 打开时 ChatGPT 订阅在 Host 上登录（令牌只在 Host 的凭据存储里），这台设备的钥匙串里的会话不用。
    // Host 在 Host 所在机器的 127.0.0.1 上监听授权回调：只在这台 Mac 就是 Host 所在的机器时可用。

    func refreshChatGPTStatus() async {
        if let hostReadPath {
            if let status = try? await hostReadPath.chatGPTAccount() { chatGPTStatus = status }
            return
        }
        chatGPTStatus = await chatGPT.status
    }

    /// 浏览器登录。成功返回 nil，失败返回原因。
    func signInChatGPT() async -> String? {
        defer { Task { await refreshChatGPTStatus() } }
        do {
            if let hostReadPath {
                chatGPTStatus = try await hostReadPath.signInChatGPT { url in
                    await MainActor.run { _ = NSWorkspace.shared.open(url) }
                }
                return nil
            }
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
        let revoked: Bool
        if let hostReadPath {
            revoked = (try? await hostReadPath.signOutChatGPT()) ?? false
        } else {
            revoked = await chatGPT.signOut()
        }
        await refreshChatGPTStatus()
        if consolidationModel.mode == .chatgptPlan { _ = await applyConsolidationModel(consolidationModel) }
        return revoked ? nil : String(localized: "未能确认撤销授权，请到 ChatGPT 设置中断开 Amai。本地令牌已清除。")
    }

    func chatGPTModels() async -> Result<[ChatGPTModel], CloudError> {
        do {
            if let hostReadPath { return .success(try await hostReadPath.chatGPTModels()) }
            return .success(try await chatGPT.listModels())
        } catch let error as CloudError {
            return .failure(error)
        } catch {
            return .failure(.network(error.localizedDescription))
        }
    }

    func markChatGPTWelcomed() async {
        if let hostReadPath {
            try? await hostReadPath.markChatGPTWelcomed()
        } else {
            try? await chatGPT.markWelcomed()
        }
        await refreshChatGPTStatus()
    }

    func openChatGPTUsage() {
        NSWorkspace.shared.open(chatGPTUsageURL)
    }

    let chatGPTUsageURL = SIWCConfiguration().manageUsageURL

    // MARK: - Claude subscription (Claude Code CLI)

    func claudeCodeStatus(configuredPath: String) async -> Result<ClaudeCodeStatus, CloudError> {
        if let hostReadPath {
            // 开关打开时记忆生成在 Host 上调用 Claude Code：在 Host 所在的机器上查找与检测。
            do {
                return try await hostReadPath.detectClaudeCode(configuredPath: configuredPath)
            } catch {
                return .failure(.local(error.localizedDescription))
            }
        }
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

    // MARK: - API Key

    /// 已保存的 API Key 的掩码，按 Provider。开关打开时是 Host 凭据存储里的（只有掩码，明文不回到这台设备）；
    /// 关闭时读本机钥匙串。预览模式不读钥匙串。
    func storedAPIKeys() async -> [CloudProvider: String] {
        guard !isMemoryPreview else { return [:] }
        if let hostReadPath {
            if let keys = try? await hostReadPath.apiKeys() { hostAPIKeys = keys }
            return hostAPIKeys
        }
        var keys: [CloudProvider: String] = [:]
        for provider in CloudProvider.allCases {
            if let key = keychain.apiKey(for: provider) { keys[provider] = KeychainStore.masked(key) }
        }
        return keys
    }

    /// 是否已保存某个 Provider 的 API Key（助手设置页的说明）。开关打开时看最近一次读到的 Host 的状态。
    func hasAPIKey(for provider: CloudProvider) -> Bool {
        hostReadPath != nil ? hostAPIKeys[provider] != nil : keychain.apiKey(for: provider) != nil
    }

    /// 保存 API Key。开关打开时经契约存进 Host 的凭据存储，不留在这台设备上。
    func saveAPIKey(_ key: String, for provider: CloudProvider) async throws {
        if let hostReadPath {
            hostAPIKeys[provider] = try await hostReadPath.setAPIKey(key, for: provider)
            return
        }
        try keychain.setAPIKey(key, for: provider)
    }

    func deleteAPIKey(for provider: CloudProvider) async {
        if let hostReadPath {
            try? await hostReadPath.deleteAPIKey(for: provider)
            hostAPIKeys[provider] = nil
            return
        }
        try? keychain.deleteAPIKey(for: provider)
    }

    // MARK: - Host settings (hostReadPath)

    /// 重读 Host 的设置镜像、记忆生成的状态、API Key 的掩码与 ChatGPT 的登录状态。读不到时保留上一次的镜像。
    func refreshHostSettings() async {
        try? await loadHostSettingsMirror()
    }

    /// 同上；设置本身读不到时抛出（Host 就绪之后的同步据此重试；之后每 10 秒的轮询照常刷新）。
    private func loadHostSettingsMirror() async throws {
        guard let hostReadPath else { return }
        var failure: (any Error)?
        do { hostModelSettings = try await hostReadPath.modelSettings() } catch { failure = error }
        if let keys = try? await hostReadPath.apiKeys() { hostAPIKeys = keys }
        if let account = try? await hostReadPath.chatGPTAccount() { chatGPTStatus = account }
        if let failure { throw failure }
    }

    /// 删除一个时间段在所有存储里的数据：原始缓冲里的视频分段、主数据库里的感知数据，以及只以它们为证据的活动记录与记忆
    ///（docs/memory.md §7）。下一次 Markdown 导出会把这些内容从记忆目录里去掉。返回主数据库的删除结果。
    /// 升级前的备份与旧数据（`UpgradeRemnants`）是另外保留的副本，不在这里删除，由用户在设置的「高级」里处理。
    @discardableResult
    private func eraseEverything(from start: Date, to end: Date) async throws -> EraseReport {
        // 顺序与失败时的处理在 `EraseCoordinator`；这里只把各存储接上。
        let spoolDrain = spoolDrain, windowIngest = windowIngest, hostIngest = hostIngest, classification = privacyClassification
        var eraseDevice: (@Sendable (Date, Date) async throws -> Void)?
        if let coordinator {
            eraseDevice = { start, end in _ = try await coordinator.erase(from: start, to: end) }
        }
        var eraseStore: (@Sendable (Date, Date) async throws -> EraseReport)?
        if let observationStore {
            eraseStore = { start, end in try await observationStore.erase(from: start, to: end).report }
        }
        if let hostIngest, let hostReadPath {
            // 经 Host（阶段 5）：本机不打开主数据库（`local` 为 nil）；与上传互斥地清掉发件箱里这段时间的记录
            //（换成缺口，不会再补传）、在 Host 上删除。Host 不可达时删除留在发件箱里待执行，补做完之前不发任何记录。
            // 返回 Host 的删除结果：删除不因开关而变弱。
            let local = eraseStore
            eraseStore = { start, end in
                if let local { _ = try await local(start, end) }
                return try await hostIngest.uploader.erase(from: start, to: end) {
                    try await hostReadPath.eraseRange(from: start, to: end)
                }
            }
        }
        let steps = EraseCoordinator.Steps(
            eraseDevice: eraseDevice,
            eraseStore: eraseStore,
            pauseGeneration: { [weak self] in await self?.pauseGenerationForErase() ?? false },
            resumeGeneration: { [weak self] in
                Task { _ = await self?.syncMemoryGeneration() }
            },
            cancelClassification: { await classification?.cancelAll() },
            forgetPending: [{ await spoolDrain?.forget() }, { await windowIngest?.forget() }, { await hostIngest?.batches.forget() }],
            scrubIndexes: { [weak self] in try await self?.scrubRecallIndex() }
        )
        return try await EraseCoordinator(steps: steps).erase(from: start, to: end)
    }

    /// 删除时间段之前停下进行中的记忆生成（取消，游标不动）。返回它原来是否在运行。
    private func pauseGenerationForErase() async -> Bool {
        guard memoryGenerationRunning else { return false }
        await memoryGeneration?.stop()
        memoryGenerationRunning = false
        return true
    }

    /// 把主数据库已经没有的记忆与活动从助手的检索索引里删掉，并清除文件里的残留（`RecallIndexCleaner`）。
    /// 用户删除数据之后与启动时调用；不依赖助手是否启用。
    private func scrubRecallIndex(compactingFile: Bool = false) async throws {
        if let recallIndexCleaner {
            try await recallIndexCleaner.scrubDeleted(compactingFile: compactingFile)
            return
        }
        // 索引打不开（打开失败时已经尝试过删掉重建）：没法清理其中的内容，只能把文件删掉。索引是可重建的。
        guard let recallIndexURL else { return }
        for suffix in ["", "-wal", "-shm"] {
            let path = recallIndexURL.path + suffix
            if FileManager.default.fileExists(atPath: path) { try FileManager.default.removeItem(atPath: path) }
        }
    }

    // MARK: - Data left over from before the upgrade

    /// 升级前的旧数据与备份（`UpgradeRemnants`）。只在已经处于新架构时列出；数目录大小放到后台做。
    func upgradeRemnants() async -> [UpgradeRemnants.Item] {
        guard let upgradePaths, upgrade == nil, !isMemoryPreview else { return [] }
        return await Task.detached(priority: .utility) { UpgradeRemnants.scan(upgradePaths) }.value
    }

    /// 用户确认后删除。返回没能删掉的项目。
    func removeUpgradeRemnants(_ items: [UpgradeRemnants.Item]) async -> [UpgradeRemnants.Item] {
        guard let upgradePaths, upgrade == nil, !isMemoryPreview else { return items }
        let failed = await Task.detached(priority: .utility) { UpgradeRemnants.remove(items, from: upgradePaths) }.value
        AmaiLog.logger("app").notice("removed \(items.count - failed.count) pre-upgrade item(s), \(failed.count) failed")
        return failed
    }

    // MARK: - Observation browser & privacy settings

    /// 主窗口"屏幕记录"页的模型。主数据库不可用时为 nil。
    @ObservationIgnored private(set) lazy var observationBrowser: ObservationBrowserModel? = {
        if let hostReadPath {
            var env = ObservationBrowserEnvironment.host(hostReadPath)
            // 删除：先删这台设备上的（原始缓冲、本机主数据库、助手的检索索引，与开关关闭时相同），再删 Host 上的。
            // 删除从不因为开关而变弱；界面显示 Host 的删除结果。采集经发件箱时（阶段 5），Host 上的删除在 `eraseEverything` 里
            // 与上传互斥地做（发件箱里这段时间的记录先清掉）。
            let viaOutbox = hostIngest != nil
            env.erase = { [weak self] from, to in
                guard let self else { return EraseReport() }
                let report = try await self.eraseFromBrowser(from: from, to: to)
                if viaOutbox { return report }
                return try await hostReadPath.eraseRange(from: from, to: to)
            }
            return ObservationBrowserModel(env: env)
        }
        guard let database = observationStore else { return nil }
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

    /// 每 10 分钟把数据库导出到记忆目录一次（没有变化的文件不重写；被外部修改过的文件不覆盖，记为冲突）。
    /// 导出失败只记日志，数据库里的内容不受影响，下一次再导。
    ///
    /// 第一轮之前先让升级流程收尾：迁移在写下标记之后、第一次导出完成之前被中断的话，那次导出要按迁移的规则补做
    ///（与导入时逐字节相同的文件直接替换），否则这里的普通导出会把它们全记成冲突。
    private func startMemoryExport(_ database: AmaiDatabase, upgrade: UpgradePaths, language: MemoryLanguage) {
        memoryExportTask = MarkdownExportJob.start(
            database: database, root: upgrade.memory,
            // 记忆语言每轮现取：在设置里改了之后，下一次导出就用新的语言。
            language: { [weak self] in await self?.memoryLanguage ?? language },
            prepare: { await UpgradeController.finishInterruptedUpgrade(paths: upgrade, language: language) }
        )
    }

    @ObservationIgnored private(set) lazy var memoryManagementEnvironment: MemoryManagementEnvironment? = {
        if let hostReadPath {
            var env = MemoryManagementEnvironment.host(
                hostReadPath, isPreview: false, reservedExportDirectories: [memoryRoot],
                openEvidence: { [weak self] destination in self?.openEvidence(destination) }
            )
            env.recordingStatus = { [weak self] in await self?.recordingStatus() }
            // 删除记忆或活动不需要清理本机助手的检索索引：删的是 Host 上的数据，本机主数据库没有变。
            env.people?.identify = isMemoryPreview ? Self.previewIdentify() : { [weak self] in await self?.identifyPeopleOnHost() }
            return env
        }
        guard let database = observationStore else { return nil }
        var env = MemoryManagementEnvironment.database(
            database, isPreview: false, markdownLanguage: memoryLanguage,
            reservedExportDirectories: [memoryRoot],
            openEvidence: { [weak self] destination in self?.openEvidence(destination) }
        )
        env.recordingStatus = { [weak self] in await self?.recordingStatus() }
        // 删除记忆或活动之后清理助手的检索索引（隔离预览没有这个索引，`scrubRecallIndex` 什么都不做）。
        env = env.cleaningUpAfterDeletion { [weak self] in try await self?.scrubRecallIndex() }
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
        let isPaused: Bool
        switch status?.state {
        case .paused, .stopped, .permissionMissing: isPaused = true
        // 还在启动时不下结论。
        case .running, .error, nil: isPaused = false
        }
        // 读路径经 Host 时，活动页显示的是 Host 的活动：记忆生成的开关与进度也取 Host 的。暂停与否是这台设备的采集状态。
        if let hostReadPath {
            guard let host = try? await hostReadPath.status() else { return nil }
            let generation = host.memoryGeneration
            return RecordingStatus(
                isPaused: isPaused, generationEnabled: generation.enabled,
                processedUntil: generation.hasProcessedUntil ? generation.processedUntil.date : nil
            )
        }
        guard let observationStore else { return nil }
        var processed: Date?
        for cursor in [MemoryGenerationRunner.incrementalCursor, MemoryGenerationRunner.fallbackIncrementalCursor] {
            if let time = try? await observationStore.cursor(cursor) { processed = max(processed ?? time, time) }
        }
        return RecordingStatus(isPaused: isPaused, generationEnabled: configuration.memoryGeneration.enabled, processedUntil: processed)
    }

    private func eraseFromBrowser(from start: Date, to end: Date) async throws -> EraseReport {
        try await eraseEverything(from: start, to: end)
    }

    /// 设置窗口"隐私"页的模型。
    @ObservationIgnored private(set) lazy var privacySettings: PrivacySettingsModel = {
        let loadRetention: @Sendable () async throws -> Int? = { [weak self] in await self?.configuration.observations.textRetentionDays }
        let saveRetention: @Sendable (Int?) async throws -> Void = { [weak self] days in try await self?.applyTextRetention(days) }
        let engine: @Sendable () async -> MemoryEngineKind? = { [weak self] in await self?.memoryEngineKind }
        let loadImages: @Sendable () async throws -> Bool = { [weak self] in await self?.configuration.observations.cloudEngineImages ?? false }
        let saveImages: @Sendable (Bool) async throws -> Void = { [weak self] allowed in try await self?.applyCloudEngineImages(allowed) }
        if let hostReadPath {
            // 画面的保留方式也从 Host 读（`PrivacySettingsEnvironment.host`）。
            let tokens = hostDataDirectory.map { HostMCPTokens(client: hostReadPath.client, hostDataDirectory: $0) }
            return PrivacySettingsModel(env: .host(
                hostReadPath, memoryEngine: { [weak self] in await self?.hostMemoryEngineKind() }, mcpTokens: tokens
            ))
        }
        guard let database = observationStore else {
            return PrivacySettingsModel(env: .unavailable(
                .unusable,
                loadTextRetentionDays: loadRetention, saveTextRetentionDays: saveRetention,
                memoryEngine: engine, loadCloudEngineImages: loadImages, saveCloudEngineImages: saveImages
            ))
        }
        var env = PrivacySettingsEnvironment.database(
            database, loadTextRetentionDays: loadRetention, saveTextRetentionDays: saveRetention,
            memoryEngine: engine, loadCloudEngineImages: loadImages, saveCloudEngineImages: saveImages
        )
        let observations = configuration.observations
        let imageRetention: PrivacySettingsEnvironment.ImageRetention =
            !observations.storesImages ? .notStored : observations.imageRetentionDays.map { .days($0) } ?? .forever
        env.imageRetention = { imageRetention }
        return PrivacySettingsModel(env: env)
    }()

    /// 记忆生成用的是本机模型还是云端模型（设置页据此说明数据会不会离开这台 Mac）。
    private var memoryEngineKind: MemoryEngineKind {
        consolidationModel.mode.isCloud ? .cloud(name: consolidationModel.mode.title) : .onDevice
    }

    /// Host 的记忆生成引擎：名称沿用本机的说法（来源的标题），不显示 Host 的主体名。
    private func hostMemoryEngineKind() async -> MemoryEngineKind? {
        guard let hostReadPath, let settings = try? await hostReadPath.settings() else { return nil }
        guard settings.memoryEngine.cloud else { return .onDevice }
        let mode: ConsolidationModelConfiguration.Mode? = switch settings.settings.memoryModel.source {
        case .apiKey: .apiKey
        case .chatgptPlan: .chatgptPlan
        case .claudeCode: .claudeCode
        default: nil
        }
        return .cloud(name: mode?.title ?? settings.memoryEngine.principalName)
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
        if let observationStore { retentionTask = RetentionJobs.startTextRetention(observationStore, retentionDays: days) }
    }

    private func applyCloudEngineImages(_ allowed: Bool) throws {
        try saveObservationConfiguration { $0.cloudEngineImages = allowed }
        // 引擎授权里带着图像开关：同步一次。
        Task { await syncMemoryGeneration() }
    }

    // MARK: - Observation store

    /// 主数据库的后台维护：启动时做一次完整性检查与本地检测的补做（`StartupMaintenance`），然后开始按保留期限清理（`RetentionJobs`）。
    private func startObservationMaintenance(_ store: AmaiDatabase, bridge: ObservationBridge?, retentionDays: Int?) {
        Task.detached(priority: .utility) {
            await StartupMaintenance.run(.standard(store: store, bridge: bridge))
        }
        retentionTask = RetentionJobs.startTextRetention(store, retentionDays: retentionDays)
        imageRetentionTask?.cancel()
        imageRetentionTask = RetentionJobs.startImageRetention(store, retentionDays: configuration.observations.imageRetentionDays)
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
        // 记忆生成：只在开启时提示。没开启不是异常（活动页会说明），不占菜单。引导期间还没有选模型，也不提示。
        if let generation = memoryGenerationState, generation.enabled, !showsOnboarding {
            switch generation.engine {
            case .localModelMissing:
                list.append(AppIssue(id: "model", message: String(localized: "本地模型还没有下载，暂时无法生成记忆"), action: .openModelSettings))
            case .cloudNotConfirmed:
                list.append(AppIssue(id: "model", message: String(localized: "记忆模型还没有确认发送范围，暂时无法生成记忆"), action: .openModelSettings))
            case .unavailable:
                list.append(AppIssue(id: "model", message: String(localized: "记忆模型现在不可用，暂时无法生成记忆"), action: .openModelSettings))
            case .ready:
                if generation.consecutiveFailures >= 3 {
                    list.append(AppIssue(id: "generation", message: String(localized: "生成记忆连续失败，稍后会自动重试"), action: .openStatus))
                }
            }
        }
        if let memoryGenerationError {
            list.append(AppIssue(id: "grant", message: memoryGenerationError, action: .openStatus))
        }
        if let hostSettingsError {
            list.append(AppIssue(id: "host-settings", message: hostSettingsError, action: .openSettings))
        }
        if let hostProcessIssue {
            list.append(AppIssue(id: "host-process", message: hostProcessIssue, action: .relaunch))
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

    /// 记忆生成的状态：是否开启、引擎是否可用、整理到哪里、最近一次运行。每 10 秒最多读一次。
    private func scanMemoryGeneration() async {
        if let hostReadPath {
            // 开关打开时记忆生成在 Host：菜单与运行状态页显示 Host 的状态（本机不运行记忆生成）。
            guard Date().timeIntervalSince(lastGenerationScan) > 10 else { return }
            lastGenerationScan = Date()
            await refreshHostSettings()
            guard let status = try? await hostReadPath.memoryGenerationStatus() else { return }
            let engine: MemoryGenerationState.Engine = switch status.readiness {
            case .localModelMissing: .localModelMissing
            case .cloudNotConfirmed: .cloudNotConfirmed
            case .unavailable: .unavailable
            // Host 没有接入记忆生成（或本次以 --memory-generation=off 启动）：不是模型的问题，不提示。
            case .ready, .notWired: .ready
            }
            memoryGenerationState = MemoryGenerationState(
                enabled: status.enabled, engine: engine, processedUntil: status.processedUntil, lastRunAt: status.lastRunAt,
                agentRuns: status.agentRuns, fallbackRuns: status.fallbackRuns, consecutiveFailures: status.consecutiveFailures
            )
            return
        }
        guard let observationStore, let memoryGeneration, Date().timeIntervalSince(lastGenerationScan) > 10 else { return }
        lastGenerationScan = Date()
        let settings = configuration.memoryGeneration
        let engine: MemoryGenerationState.Engine
        if consolidationModel.mode == .local {
            engine = modelInstalled ? .ready : .localModelMissing
        } else if let cloud = memoryGenerationCloudEngine {
            engine = settings.confirmedCloudEngine == cloud.principal ? .ready : .cloudNotConfirmed
        } else {
            // 云端来源建不出引擎（例如找不到 Claude Code）。
            engine = .unavailable
        }
        var processed: Date?
        for cursor in [MemoryGenerationRunner.incrementalCursor, MemoryGenerationRunner.fallbackIncrementalCursor] {
            if let time = try? await observationStore.cursor(cursor) { processed = max(processed ?? time, time) }
        }
        let run = await memoryGeneration.status
        memoryGenerationState = MemoryGenerationState(
            enabled: settings.enabled, engine: engine, processedUntil: processed, lastRunAt: run.lastRunAt,
            agentRuns: run.agentRuns, fallbackRuns: run.fallbackRuns, consecutiveFailures: run.consecutiveFailures
        )
    }

    private func refresh() async {
        scanMemoryUpdate()
        if let coordinator { status = await coordinator.status() }
        await scanMemoryGeneration()
        // 统计要数表，不必每 2 秒做一次。
        if let hostReadPath, Date().timeIntervalSince(lastObservationScan) > 30 {
            lastObservationScan = Date()
            observationStatistics = try? await hostReadPath.statistics()
        } else if let observationStore, Date().timeIntervalSince(lastObservationScan) > 30 {
            lastObservationScan = Date()
            observationStatistics = try? await observationStore.statistics()
        }
        // 预览模式不读取钥匙串中的账号信息。开关打开时登录状态在 Host，随设置镜像每 10 秒更新（`refreshHostSettings`）。
        if !isMemoryPreview, hostReadPath == nil { chatGPTStatus = await chatGPT.status }
    }
}

/// 菜单中显示的异常及建议操作。
struct AppIssue: Identifiable, Equatable {
    enum Action: Equatable {
        case grantScreenRecording
        case openSettings
        case openModelSettings
        case openStatus
        case revealConfig
        case relaunch

        var title: String {
            switch self {
            case .grantScreenRecording: String(localized: "打开屏幕录制设置…")
            case .openSettings: String(localized: "打开设置…")
            case .openModelSettings: String(localized: "打开模型设置…")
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

/// 记忆生成的运行状态。只有状态与时刻，不含任何内容。
struct MemoryGenerationState: Equatable {
    enum Engine: Equatable {
        case ready
        /// 来源是本地模型，但选定的模型还没有下载。
        case localModelMissing
        /// 来源是云端模型，还没有确认发送范围：确认之前不调用它，只写无模型的占位时间线。
        case cloudNotConfirmed
        /// 云端来源建不出引擎（例如找不到 Claude Code）。
        case unavailable
    }

    var enabled: Bool
    var engine: Engine
    /// 已经整理到的时刻。
    var processedUntil: Date?
    var lastRunAt: Date?
    var agentRuns: Int
    var fallbackRuns: Int
    var consecutiveFailures: Int
}
