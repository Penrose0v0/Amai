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
import AmaiModels
import AmaiHubClient
import AmaiHubIngest
import AmaiHubReadPath
import AmaiHubSupervisor
import AmaiMemoryUI
import AmaiPerception
import AmaiPreviewStore
import AmaiSealing
import AmaiUpgrade
import AppKit
import Foundation
import Observation

/// 菜单栏与检查器的状态源。只调用各层的公开接口。
///
/// App 是 Node（docs/project-structure-plan.md）：这台 Mac 上的感知、凭据脱敏与 L4 判定、发件箱与界面。主数据库、记忆生成、
/// 检索、助手、隐私分类与访问控制都在 Hub（`amai-hub`，一体形态下由 App 以子进程启动并监管，`HubSupervisor`）；
/// App 不打开主数据库。Hub 接管 v0.3 的数据（`adoption run`）；v0.2.x 留下、还没迁移的数据由 Hub 拒绝接管，
/// 界面说明要先装 v0.3.x 完成迁移（`HubSupervisor.Failure.legacyData`）。
@MainActor
@Observable
final class AppModel {
    private(set) var status: PerceptionStatus?
    private(set) var startupError: String?
    private(set) var configWarning: String?
    /// 主数据库里感知数据的数量与大小（运行状态窗口显示；来自 Hub）。
    private(set) var observationStatistics: StoreStatistics?
    private var lastObservationScan = Date.distantPast
    /// 记忆目录（Markdown 导出）中最近一次文件修改的时间。
    private(set) var lastMemoryUpdate: Date?
    private var lastMemoryScan = Date.distantPast
    /// 记忆生成的运行状态（菜单、运行状态页与问题提示用）。只有状态与时刻。
    private(set) var memoryGenerationState: MemoryGenerationState?
    private var lastGenerationScan = Date.distantPast
    /// 当前的记忆模型（Hub 设置的镜像）。nil：还没有选，或者还没连上 Hub。修改通过 `applyConsolidationModel` 进行。
    /// （类型名与配置键 `consolidationModel` 来自旧架构的"记忆整理"，为兼容保留。）
    var consolidationModel: ConsolidationModelConfiguration? { hubModelSettings?.memoryModel }
    /// Hub 上的记忆模型、记忆生成、助手与向量服务设置在这台设备上的镜像（启动后、每 10 秒、每次修改之后更新）。
    private(set) var hubModelSettings: HubModelSettings? {
        didSet { if let stores = hubModelSettings?.storesImages { hubImagePolicy.update(stores) } }
    }
    /// 助手现在的访问授权：Hub 授权表的镜像，与 `hubModelSettings` 一起更新（ADR-0026：以 Hub 为准，别的设备上的 App 也可以改）。
    private(set) var assistantAccess: AssistantAccess?
    /// "保存画面"的开关（以 Hub 为准；Hub 不可达时沿用最近一次已知的值，从未连上过时不保存）。
    @ObservationIgnored let hubImagePolicy: HubImagePolicy
    /// Hub 上已保存的 API Key 的掩码。
    private(set) var hubAPIKeys: [CloudProvider: String] = [:]
    /// Hub 上已保存的向量服务 Key 的掩码。
    private(set) var embeddingKeyMasked: String?
    /// 最近一次没能写到 Hub 的设置（菜单的问题提示）。
    private(set) var hubSettingsError: String?
    /// 这台 Mac 的钥匙串：v0.3 在这里保存 API Key 与 ChatGPT 的登录，接管之后一次性交给 Hub（`importKeychainSecretsIntoHub`）。
    let keychain = KeychainStore(servicePrefix: AppModel.keychainServicePrefix)
    private(set) var chatGPTStatus: ChatGPTAccountStatus?
    private var configuration: AppConfiguration
    /// 设置界面只读展示用（截图间隔、原始数据保留、排除的应用）。这些项在配置文件中修改，重启后生效。
    var perceptionConfiguration: PerceptionConfiguration { configuration.perception }
    /// 递增时打开设置窗口（开发预览的截图流程、助手面板里的"打开设置"）。
    var settingsRequests = 0
    /// 递增时打开主窗口（助手回答里的记忆来源被点击）。
    var mainWindowRequests = 0
    /// 内置助手（对话面板、全局快捷键）。预览模式与初始化失败时为 nil。
    private(set) var assistant: AssistantController?
    /// 当前的助手配置。修改通过 `applyAssistant` 进行。
    /// 助手模型、云端确认、用户输入的检测开关与访问授权以 Hub 为准（Hub 设置的镜像；连不上 Hub 时按"没有选模型"），
    /// 快捷键在这台设备的配置里。
    var assistantConfiguration: AssistantConfiguration {
        var merged = configuration.assistant
        let hub = hubModelSettings?.assistant
        merged.agent = hub?.model.map { AssistantModelChoice(source: $0) }
        merged.cloudAcknowledged = hub?.cloudAcknowledged ?? false
        merged.screenUserInput = hub?.screenUserInput ?? AssistantConfiguration.default.screenUserInput
        if let assistantAccess { merged.memoryAccess = assistantAccess }
        return merged
    }
    /// 新版本提示与 Homebrew 升级。
    let updates = UpdateController()
    let memoryRoot: URL

    private let paths: AmaiPaths?
    /// v0.3 升级时留下的备份与旧数据的位置（设置的「高级」里列出、由用户删除）。
    private let upgradePaths: UpgradePaths?
    private let coordinator: PerceptionCoordinator?
    /// 原始缓冲的读取：事后识别在用。
    private let reader: (any PerceptionReading)?
    /// 事后识别：省电或识别积压时推迟的窗口文字，等允许做重活时从原始缓冲补上。
    private let deferredRecognizer: DeferredRecognizer?
    /// 采集经封装 → 发件箱 → `IngestService` 交给 Hub；等待事后识别的任务也在发件箱里。
    private let hubIngest: HubIngestPipeline?

    /// 经协议读写 Hub（主窗口、隐私设置、助手面板、模型与记忆生成的设置和状态）。预览模式与初始化失败时为 nil。
    let hubReadPath: HubReadPath?
    /// Hub 的数据目录：`amai-mcp` 在它下面的 `mcp-tokens` 里找外部 MCP 客户端的令牌。
    private let hubDataDirectory: URL?

    /// 一体形态（`hubLaunch` 为 managed，缺省）：App 启动并监管包里的 amai-hub（`HubSupervisor`，子进程；
    /// docs/host-client-architecture.md §8.8）。Hub 原地接管并持有 `store/`。外部启动的 Hub（`external`）、预览模式时为 nil。
    @ObservationIgnored private(set) var hubSupervisor: HubSupervisor?
    /// Hub 进程的状态（菜单里的问题提示）。
    private(set) var hubProcessPhase: HubSupervisor.Phase = .idle
    /// Hub 每次就绪之后要做一遍的同步（凭据导入、设置镜像、助手授权），失败带退避重试到成功
    ///（docs/host-client-architecture.md §8.8）。一体形态下随监管器的就绪信号；外部启动的 Hub 在启动时开始。
    @ObservationIgnored private var hubReadySync: HubReadySync?
    /// 设备、配对与到远程 Hub 的连接（设置的「设备」页、配对确认窗口）。
    let devices: DevicesModel
    let openAtLogin = OpenAtLogin()
    /// Hub 在另一台机器上时：监视连接，连上了才同步、补传。
    @ObservationIgnored private var connectionMonitor: HubConnectionMonitor?
    @ObservationIgnored private var pairingApproval: PairingApprovalController?
    /// 正在用的远程 Hub；nil 表示 Hub 就在这台 Mac 上。
    var remoteHub: RemoteHub? { devices.remote }
    private var pollTask: Task<Void, Never>?

    /// 开发用的隔离预览模式（`--memory-preview <目录>`）：只打开主窗口浏览合成数据。
    let isMemoryPreview: Bool
    /// 隔离预览的数据：只在内存里，每次启动重新生成，修改不保留（`PreviewFixture`）。预览模式之外为 nil。
    let previewFixture: PreviewFixture?
    /// 隔离预览正在准备合成数据；准备好之前主窗口只显示进度。
    private(set) var isPreparingPreview = false

    /// 初始化时提前结束的情况（不是错误）。
    private enum Startup: Error { case preview }

    /// 隔离预览：生成合成数据（`PreviewSeed`）交给 `previewFixture`。每次启动都重新生成，上次在预览里做的修改不保留。
    private func preparePreview(_ fixture: PreviewFixture) async {
        defer { isPreparingPreview = false }
        let language = Locale.preferredLanguages.first.flatMap(MemoryLanguage.init(languageTag:)) ?? .default
        // `--preview-scale empty|large`：空状态与数据很多时的排版。
        let args = CommandLine.arguments
        let scale = args.firstIndex(of: "--preview-scale").flatMap { $0 + 1 < args.count ? PreviewSeed.Scale(rawValue: args[$0 + 1]) : nil }
        do {
            // 要画几十张示意图：不在主线程上做。
            let data = try await Task.detached(priority: .userInitiated) {
                try PreviewSeed.make(language: PreviewSeed.Language(rawValue: language.rawValue) ?? .zhHans, scale: scale ?? .normal)
            }.value
            await fixture.replace(with: data)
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
        var deferredRecognizer: DeferredRecognizer?
        var hubIngest: HubIngestPipeline?
        // 能否做重活（省电档时不做）。初始化失败或预览时为 nil。
        var heavyWork: (@Sendable () -> Bool)?
        var configWarning: String?
        var startupError: String?
        var config = AppConfiguration.default
        var upgradePaths: UpgradePaths?
        let preview = Self.memoryPreviewDirectory()
        // Hub 的位置与身份。预览模式不连接、不启动任何进程。不连接：第一次调用时才连。
        let hubSetting = preview == nil ? HubReadPathSetting.load() : nil
        let hubReadPath = hubSetting?.makeReadPath()
        let remoteHub = hubSetting?.remote
        let hubImagePolicy = HubImagePolicy(hub: remoteHub.map { RemoteHub.key($0.address.fingerprint) })
        let managedHub = hubSetting?.connection.launch == .managed
        do {
            if let preview {
                // 隔离预览：不读真实配置，不创建采集、不连接 Hub、不调用任何模型。
                let resolved = AmaiPaths(root: preview.appendingPathComponent("support", isDirectory: true))
                try resolved.ensureDirectories()
                paths = resolved
                config.memory = MemoryConfiguration(root: preview.appendingPathComponent("memory", isDirectory: true).path)
                // 不打开任何数据库：主窗口读内存里的合成数据（`previewFixture`，稍后生成）。
                throw Startup.preview
            }
            let resolved = try AmaiPaths.standard()
            try resolved.ensureDirectories()
            // 不在启动时重写配置文件：App 只改写自己的几项（`ConfigStore.save`），其余的段归 Hub。
            let loaded = ConfigStore.load(from: resolved.config, rewrite: false)
            config = loaded.configuration
            configWarning = loaded.error
            paths = resolved
            upgradePaths = UpgradePaths(paths: resolved, memory: config.memory.rootURL)
            guard let hubReadPath else { throw CocoaError(.fileReadUnknown) }

            let perception = try PerceptionCoordinator(paths: resolved, configuration: config.perception)
            coordinator = perception
            let spoolReader = SpoolReader(spool: perception.spool)
            reader = spoolReader
            // 能否做重活：电源档位（`HeavyWorkPolicy`）。助手与模型调用都在 Hub，这里不再有本机推理要让路。发布前的隔离验证总是允许。
            let heavyWorkAllowed = HeavyWorkPolicy(
                alwaysAllow: VerifyRun.allowsHeavyWork,
                interactiveRecentlyActive: { false },
                powerProfile: { [perception] in perception.currentPowerProfile }
            ).predicate
            heavyWork = heavyWorkAllowed

            // 采集 → 封装 → 发件箱（只存已封装的内容，`<数据目录>/outbox`）→ 经 IngestService 交给 Hub。
            // Hub 下发墓碑时清掉这台设备上那段时间的原始缓冲。
            let pipeline = try HubIngestPipeline(
                root: resolved.root, remote: remoteHub.map { ($0.address.fingerprint, $0.deviceId) }, client: hubReadPath.client,
                storesImages: { [hubImagePolicy] in hubImagePolicy.storesImages },
                purgeDevice: { [perception] start, end in _ = try await perception.erase(from: start, to: end) }
            )
            hubIngest = pipeline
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
                    // 补写进发件箱，封装规则与这些感知数据采集时相同。
                    sink: pipeline.recognitions,
                    sealer: pipeline.sealer,
                    shouldRun: heavyWorkAllowed,
                    isExcluded: { (context: PrivacyContext) in
                        windowPolicy.decision(
                            isOwnerKnown: true, bundleId: context.bundleId, appName: context.appName, title: context.windowTitle
                        ) != .allowed
                    },
                    // 补做识别后用同一张裁出的画面永久脱敏后交出；保存与否由发件箱按 Hub 的 `stores_images` 现定（`HubImagePolicy`）。
                    storesImages: true
                ),
                options: deferredOptions
            )
        } catch Startup.preview {
            AmaiLog.logger("app").info("memory preview mode")
        } catch {
            startupError = String(localized: "初始化失败：\(String(describing: error))")
            AmaiLog.logger("app").error("startup failed: \(String(describing: error), privacy: .public)")
        }
        self.paths = paths
        self.upgradePaths = upgradePaths
        self.coordinator = coordinator
        self.reader = reader
        self.deferredRecognizer = deferredRecognizer
        self.hubIngest = hubIngest
        self.configuration = config
        self.memoryRoot = config.memory.rootURL
        self.configWarning = configWarning
        self.startupError = startupError
        self.isMemoryPreview = preview != nil
        self.previewFixture = preview == nil ? nil : PreviewFixture()
        self.hubReadPath = hubReadPath
        self.hubImagePolicy = hubImagePolicy
        self.hubDataDirectory = hubSetting?.dataDirectory
        self.devices = DevicesModel(env: .init(
            client: hubReadPath?.client, remote: remoteHub, managesHub: managedHub && startupError == nil, ingest: hubIngest
        ))
        self.isPreparingPreview = preview != nil
        // 引导只在服务就绪时出现。
        self.showsOnboarding = preview == nil
            ? startupError == nil && Self.needsOnboarding()
            : CommandLine.arguments.contains("--onboarding-tour")

        if remoteHub != nil { onboarding.steps.removeAll { $0 == .memoryModel || $0 == .assistant } }

        if let deferredRecognizer {
            Task { await deferredRecognizer.start() }
        }
        if let previewFixture {
            Task { await self.preparePreview(previewFixture) }
        }
        // 先恢复异常退出残留的分段，再恢复采集，避免新分段被误当成残留处理。
        // 批次的下游是发件箱；画面总是随批次交来（只在内存里），保存与否由发件箱按 Hub 的 `stores_images` 每批现定。
        if let coordinator, let hubIngest {
            let shouldRecognize = heavyWork ?? { true }
            Task {
                await coordinator.recoverInterruptedSegments()
                await hubIngest.start()
                await coordinator.setBatchSink(hubIngest.batches, shouldRecognize: shouldRecognize, attachesImages: true)
                self.restoreCaptureState()
            }
        }
        if preview == nil, startupError == nil, let hubReadPath {
            // 助手面板经 Hub 的 AssistantService：屏幕在这台设备上读、经过外发闸门再交出。
            let assistant = AssistantController(
                configuration: config.assistant,
                environment: AssistantController.Environment(
                    live: coordinator?.live,
                    openSource: { [weak self] source in self?.openMemorySource(source) },
                    openSettings: { [weak self] in self?.requestSettings(tab: .assistant) },
                    hub: HubAssistantSession(client: hubReadPath.client, device: .init(
                        live: coordinator?.live, screenshot: Self.hubScreenshot(live: coordinator?.live)
                    )),
                    hubAssistant: { [weak self] in self?.hubModelSettings?.assistant }
                )
            )
            self.assistant = assistant
            // 引导完成之前不注册快捷键。
            if !showsOnboarding { assistant.registerHotKeys() }
            if let coordinator {
                Task { await coordinator.startInteractiveTracking() }
            }
            // 这些调用要等 Hub 就绪（一体形态下 Hub 由下面的监管器启动，此刻还没起来）：交给 `HubReadySync`，
            // 每次就绪之后做一遍、失败退避重试，不阻塞启动与采集。
            let sync = HubReadySync(
                steps: [
                    .init(name: Self.hubSecretsStep) { [weak self] in try await self?.importKeychainSecretsIntoHub() },
                    .init(name: Self.hubSettingsStep) { [weak self] in try await self?.loadHubSettingsMirror() },
                    .init(name: Self.hubGrantsStep) { [weak self] in try await self?.initializeAssistantGrants() },
                    .init(name: Self.hubMCPTokensStep) { [weak self] in try await self?.ensureMCPTokens() },
                    .init(name: Self.hubNetworkStep) { [weak self] in try await self?.devices.applyNetwork() },
                ],
                report: { step, attempt, error, retryIn in
                    AmaiLog.logger("app").error(
                        "hub sync \(step, privacy: .public) failed (\(String(describing: type(of: error)), privacy: .public), attempt \(attempt)); retrying in \(Int(retryIn.rounded(.up)))s"
                    )
                }
            )
            hubReadySync = sync
            if remoteHub != nil {
                startConnectionMonitor(client: hubReadPath.client)
            } else if !managedHub {
                // 外部启动的 Hub 没有就绪信号：现在开始，连不上就重试。
                Task { await sync.hubReady() }
            }
            startDevices(sync: sync)
        }
        startPolling()
        if managedHub, startupError == nil, let paths, let layout = hubSetting?.connection.managedLayout {
            startHubSupervisor(layout: layout, paths: paths, memory: config.memory.rootURL)
        }
        // 预览模式不联网检查更新；`--preview-update <版本>` 只用来在预览中查看"有新版本"时的菜单栏与菜单。
        if preview == nil {
            updates.start()
        } else if let i = CommandLine.arguments.firstIndex(of: "--preview-update"), i + 1 < CommandLine.arguments.count {
            updates.showAvailableForPreview(CommandLine.arguments[i + 1])
        }

        // 发布前的隔离验证（只在变体包里生效）。
        VerifyRun.runIfRequested(model: self)
        VerifyControl.startIfRequested(model: self)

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

    /// 退出、重新启动与升级前共用的收尾：停止事后识别与采集，发件箱收尾，最后停 Hub。
    private func stopServices() async {
        // 进行中的事后识别被取消、不写入；那条记录仍在等待，下次启动后补上。
        await deferredRecognizer?.stop()
        await coordinator?.stop()
        // 排着的文字写进发件箱，上传停下（没收到结论的记录留在发件箱里，下次启动续传）。
        await hubIngest?.stop()
        devices.stopPolling()
        await connectionMonitor?.stop()
        // 最后停 Hub（SIGTERM，等它优雅关闭）：一体形态下退出 App 即停止全部后台处理。
        await hubReadySync?.stop()
        await hubSupervisor?.stop()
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
            process.arguments = ["-c", "sleep 1; /usr/bin/open \(VerifyRun.relaunchOptions) \"$0\"", bundlePath]
            try? process.run()
            NSApplication.shared.terminate(nil)
        }
    }

    // MARK: - 设备与远程 Hub（ADR-0026、ADR-0027）

    private func startDevices(sync: HubReadySync) {
        devices.relaunch = { [weak self] in self?.relaunch() }
        devices.networkPreferenceChanged = { Task { await sync.rerun(Self.hubNetworkStep) } }
        pairingApproval = PairingApprovalController(model: devices)
        devices.startPolling()
    }

    private func startConnectionMonitor(client: HubClient) {
        let monitor = HubConnectionMonitor(
            client: client, clientVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
        ) { [weak self] phase in
            Task { @MainActor in self?.remotePhaseChanged(phase) }
        }
        connectionMonitor = monitor
        // 睡眠期间连接断了、网络可能也换了：唤醒后马上重看，不等下一次重试。
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: nil) { _ in
            Task { await monitor.checkNow() }
        }
        Task { await monitor.start() }
    }

    private func remotePhaseChanged(_ phase: HubConnectionPhase) {
        devices.connection = phase
        guard let hubReadySync else { return }
        if case .connected = phase {
            // 与本机的 Hub 就绪时相同：读设置镜像与授权、补令牌；攒着的记录不等退避，马上补传。
            lastGenerationScan = .distantPast
            Task { await hubReadySync.hubReady() }
            if let hubIngest { Task { await hubIngest.uploader.retryNow() } }
        } else {
            Task { await hubReadySync.hubGone() }
        }
    }

    /// 重试到远程 Hub 的连接（设置的「设备」页）。
    func retryConnection() {
        if let connectionMonitor { Task { await connectionMonitor.checkNow() } }
    }

    // MARK: - Hub 进程（一体形态）

    private func startHubSupervisor(layout: ManagedHubLayout, paths: AmaiPaths, memory: URL) {
        var configuration = HubSupervisor.Configuration(
            layout: layout, executables: .bundled(), swiftRoot: paths.root, memoryDirectory: memory,
            clientVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
        )
        // 发布前验证用的变体包（com.amai.app.verify 等）：Hub 的凭据存在它自己的数据目录里，不进系统钥匙串。
        // 开发变体（AmaiInstance.dev）用钥匙串，但前缀是自己的（com.amai.host.dev），子进程也知道自己属于哪个实例。
        let instance = AmaiInstance.current
        configuration.secretsInFile = Self.keychainServicePrefix != "com.amai.app" && instance.isOfficial
        if !instance.isOfficial {
            configuration.hubKeyringPrefix = instance.hubKeyringPrefix
            configuration.environment[AmaiInstance.environmentKey] = instance.variant.rawValue
        }
        let supervisor = HubSupervisor(configuration: configuration) { [weak self] phase in
            Task { @MainActor in self?.hubProcessPhaseChanged(phase) }
        }
        hubSupervisor = supervisor
        // App 被系统终止、来不及走 quit() 的收尾时：至少把 SIGTERM 发出去（Hub 自己会优雅关闭）。
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { _ in
            supervisor.terminateNow()
        }
        Task { await supervisor.start() }
    }

    private func hubProcessPhaseChanged(_ phase: HubSupervisor.Phase) {
        hubProcessPhase = phase
        switch phase {
        case .running(let handshake):
            AmaiLog.logger("app").notice("amai-hub \(handshake.hostVersion, privacy: .public) is ready (protocol \(handshake.protocolVersion))")
            // 每次就绪（含崩溃重启之后）：导入凭据、读设置镜像、同步助手授权，各自失败重试到成功。
            if let hubReadySync { Task { await hubReadySync.hubReady() } }
        case .failed(let failure):
            AmaiLog.logger("app").error("amai-hub is not running: \(String(describing: failure), privacy: .public)")
            // 用户选择的采集状态（captureIntent）不变：迁移、升级之后照常恢复。
            if phase.stopsCapture, let coordinator { Task { await coordinator.disable(); await refresh() } }
            if let hubReadySync { Task { await hubReadySync.hubGone() } }
        case .restarting(let attempt, let delay, let reason):
            AmaiLog.logger("app").error("amai-hub exited (\(reason, privacy: .public)); restart \(attempt) in \(delay)s")
            if let hubReadySync { Task { await hubReadySync.hubGone() } }
        case .stopped:
            if let hubReadySync { Task { await hubReadySync.hubGone() } }
        default:
            break
        }
    }

    /// 接管之后把这台 Mac 钥匙串里的凭据（API Key、ChatGPT 的登录）交给 Hub（docs/host-client-architecture.md §8.4 第 4 步）。
    ///
    /// App 读自己的钥匙串（不需要授权），经本机 socket 上 owner 的管理端点 `POST /v1/admin/secrets/import` 交给 Hub；
    /// 不让 Hub 去读 App 的钥匙串条目（访问控制属于 Amai.app 的签名，会弹授权框）。Hub 只填空、不覆盖自己已有的一项。
    /// 每次接管只做一次：标记记下接管日志的提交时刻（回滚后再次接管会重新做一次）；之后 Hub 上删除的 Key 不会被重新导入。
    /// 本机钥匙串里的条目不删除（回滚之后 App 照常使用）。日志里只有数量。
    /// 连不上、Hub 暂时不可用时抛出（`HubReadySync` 退避重试）；没有要做的（没有接管、已经导入过）算成功。
    private func importKeychainSecretsIntoHub() async throws {
        guard let hubReadPath, let layout = hubSupervisor?.configuration.layout else { return }
        let journal = layout.dataDirectory.appendingPathComponent("host-adoption.json")
        guard let data = try? Data(contentsOf: journal),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["state"] as? String == "committed"
        else { return }
        let adoption = (object["committed_at"] as? String) ?? (object["started_at"] as? String) ?? "committed"
        let markerKey = "amai.hostSecretsImportedFor"
        guard UserDefaults.standard.string(forKey: markerKey) != adoption else { return }
        let names = KeychainStore.itemNames
        let items: [[String: String]] = names.compactMap { name in
            guard let value = keychain.data(name).flatMap({ String(data: $0, encoding: .utf8) }), !value.isEmpty else { return nil }
            return ["name": name, "value": value]
        }
        if !items.isEmpty {
            let body = try JSONSerialization.data(withJSONObject: ["items": items])
            let response = try await hubReadPath.client.http(
                method: "POST", path: "/v1/admin/secrets/import", contentType: "application/json", body: body
            )
            guard response.status == 200 else {
                // Hub 明确拒绝（4xx）时重试也不会变：记日志，等下一次就绪再试；暂时不可用（5xx、429）时抛出、退避重试。
                if (400..<500).contains(response.status), response.status != 408, response.status != 429 {
                    AmaiLog.logger("app").error("secret import into the hub failed: HTTP \(response.status)")
                    return
                }
                throw HubCallError.decode(procedure: "POST /v1/admin/secrets/import", status: response.status, body: response.body)
            }
            let imported = ((try? JSONSerialization.jsonObject(with: response.body) as? [String: Any])?["imported"] as? [String])?.count ?? 0
            AmaiLog.logger("app").notice("imported \(imported) of \(items.count) keychain item(s) into the hub")
        }
        UserDefaults.standard.set(adoption, forKey: markerKey)
    }

    /// 菜单里的 Hub 进程问题。沿用"连不上 Amai Hub"，后面说明原因。
    var hubProcessIssue: String? {
        // 两句之间要不要空格由各语言的译文决定（英文要）。
        func unreachable(_ reason: String) -> String { String(localized: "连不上 Amai Hub。\(reason)") }
        switch hubProcessPhase {
        case .idle, .starting, .running, .stopped:
            return nil
        case .adopting:
            return String(localized: "正在把现有的记录交给 Amai Hub，完成之前暂时看不到记忆。")
        case .upgradingDatabase(let percent):
            return String(localized: "正在升级数据库（\(percent)%），完成之前暂时看不到记忆。现在退出的话，下次要从头再来。")
        case .restarting(let attempt, _, _):
            return unreachable(String(localized: "正在重新启动（第 \(attempt) 次）。"))
        case .failed(let failure):
            switch failure {
            case .missingExecutable:
                return unreachable(String(localized: "安装不完整，请重新安装 Amai。"))
            case .adoption:
                return unreachable(String(localized: "接管现有数据没有完成，数据保持原样。"))
            case .databaseInUse:
                return unreachable(String(localized: "主数据库正被其他程序使用（另一个 Amai 或外部 MCP 客户端），退出它们后重新启动 Amai。"))
            case .legacyData:
                return Self.legacyDataMessage
            case .incompatible(let handshake):
                return unreachable(String(localized: "Hub 的版本（\(handshake.hostVersion)）与这个 App 不兼容。"))
            case .databaseUpgrade:
                return unreachable(String(localized: "升级数据库没有完成，数据保持原样。重新启动 Amai 会再试一次。"))
            case .diskSpace:
                return unreachable(String(localized: "磁盘空间不够升级数据库，数据保持原样。腾出空间后重新启动 Amai。"))
            case .rejected:
                return unreachable(String(localized: "Hub 拒绝启动。"))
            }
        }
    }

    /// v0.2.x 的旧数据还没迁移（Hub 拒绝接管，什么都没有改动）。这个版本不再包含 v0.2 的迁移。
    static let legacyDataMessage = String(localized: "这台 Mac 上有 Amai v0.2 的记忆还没有迁移。这个版本不再包含迁移工具：请先安装 Amai v0.3，打开它完成迁移，然后再升级到这个版本。你的数据没有任何改动。")

    /// Hub 因为没迁移的 v0.2 数据拒绝启动：菜单显示说明与下载页面的入口，不记录。
    var needsLegacyMigration: Bool {
        if case .failed(.legacyData) = hubProcessPhase { return true }
        return false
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

    /// 引导中新授予的屏幕录制权限要重启才生效。界面语言与辅助功能权限即时生效。
    var onboardingNeedsRelaunch: Bool {
        guard !isMemoryPreview else { return false }
        return onboarding.screenRecordingGranted && !screenRecordingGrantedAtLaunch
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
        ConsolidationModelFactory.label(consolidationModel)
    }

    /// 保存记忆模型（写 Hub 的设置；Hub 保存之后同步云端引擎的授权）。返回错误说明（成功为 nil）。
    /// - Parameters:
    ///   - generation: 同时改写"是否生成记忆"（引导在用户选好模型时传 true）；nil 表示不动。
    ///   - confirmCloudEngine: 用户在同一步里确认了发送范围的云端引擎的主体名。
    func applyConsolidationModel(
        _ new: ConsolidationModelConfiguration, generation: Bool? = nil, confirmCloudEngine: String? = nil
    ) async -> String? {
        guard !isMemoryPreview else { return String(localized: "预览模式不能修改设置") }
        guard let hubReadPath else { return String(localized: "连不上 Amai Hub。") }
        do {
            hubModelSettings = try await hubReadPath.setMemoryModel(new, generation: generation, confirmCloudEngine: confirmCloudEngine)
        } catch {
            return String(localized: "保存配置失败：\(String(describing: error))")
        }
        AmaiLog.logger("app").info("memory model switched to \(new.mode.rawValue, privacy: .public)")
        lastGenerationScan = .distantPast
        return nil
    }

    /// 给定的配置作为记忆生成引擎时的主体名与服务名（还没保存的选择也能问：引导里先说明发送范围再保存）。
    /// 不会发出 Hub 所在机器的模型（本机的模型服务）为 nil。主体名由 Hub 算（与 Hub 保存、授权用的是同一个）。
    func cloudEngine(for config: ConsolidationModelConfiguration) async -> (principal: String, service: String)? {
        guard let hubReadPath, config.mode != .local else { return nil }
        let engine: HubMemoryEngine
        if let current = hubModelSettings, current.memoryModel == config {
            engine = current.engine
        } else {
            guard let described = try? await hubReadPath.describeMemoryEngine(config) else { return nil }
            engine = described
        }
        return engine.cloud ? (engine.principalName, config.serviceName) : nil
    }

    // MARK: - Memory generation

    /// Hub 上记忆生成的开关与确认过发送范围的云端引擎。连不上 Hub 时按"没有开启"。
    struct MemoryGenerationSettings: Equatable {
        var enabled = false
        var confirmedCloudEngine: String?
    }

    var memoryGenerationConfiguration: MemoryGenerationSettings {
        guard let hub = hubModelSettings else { return MemoryGenerationSettings() }
        return MemoryGenerationSettings(enabled: hub.memoryGenerationEnabled, confirmedCloudEngine: hub.confirmedCloudEngine)
    }

    /// 当前的记忆模型作为记忆生成引擎时会把内容发出 Hub 所在的机器：它的主体名（确认用）与服务名（说明用）。否则为 nil。
    var memoryGenerationCloudEngine: (principal: String, service: String)? {
        guard let hub = hubModelSettings, hub.engine.cloud, let model = hub.memoryModel else { return nil }
        return (hub.engine.principalName, model.serviceName)
    }

    /// 保存记忆生成的开关（与确认）。授权的同步与运行的启停由 Hub 做。`confirmCloudEngine` 是用户刚确认发送范围的云端引擎的主体名。
    func applyMemoryGeneration(enabled: Bool, confirmCloudEngine: String? = nil) async -> String? {
        guard !isMemoryPreview else { return String(localized: "预览模式不能修改设置") }
        guard let hubReadPath else { return String(localized: "连不上 Amai Hub。") }
        do {
            hubModelSettings = try await hubReadPath.setMemoryGeneration(enabled: enabled, confirmCloudEngine: confirmCloudEngine)
        } catch {
            return String(localized: "保存配置失败：\(String(describing: error))")
        }
        lastGenerationScan = .distantPast
        return nil
    }

    /// 用户在社交页发起：让 Hub 的记忆生成模型把已有的记忆关联到人物（ADR-0016）。成功返回 nil，否则返回给用户看的说明。
    func identifyPeople() async -> String? {
        guard let hubReadPath else { return String(localized: "识别人物没有成功。") }
        do {
            switch try await hubReadPath.identifyPeople() {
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

    // MARK: - Assistant

    /// 保存助手设置：助手模型、云端确认、用户输入的检测开关与访问授权写到 Hub（界面先显示新的设置，写入失败时恢复原来的
    /// 并在菜单里提示）；快捷键保存在这台设备的配置文件里。返回错误说明（成功为 nil）。
    func applyAssistant(_ new: AssistantConfiguration) -> String? {
        guard let paths, !isMemoryPreview else { return String(localized: "预览模式不能修改设置") }
        guard let hubReadPath, let current = hubModelSettings, let currentAccess = assistantAccess else {
            return String(localized: "连不上 Amai Hub。")
        }
        var updated = configuration
        updated.assistant.chatHotKey = new.chatHotKey
        if updated != configuration {
            do {
                try ConfigStore.save(updated, to: paths.config)
            } catch {
                return String(localized: "保存配置失败：\(String(describing: error))")
            }
            configuration = updated
        }
        let section = HubAssistantSettings(
            model: new.agent?.source, cloudAcknowledged: new.cloudAcknowledged, screenUserInput: new.screenUserInput
        )
        let old = current.assistant
        if section.model != old.model || section.cloudAcknowledged != old.cloudAcknowledged || section.screenUserInput != old.screenUserInput {
            hubModelSettings?.assistant = section
            Task {
                do {
                    self.hubModelSettings = try await hubReadPath.setAssistant(section)
                    self.hubSettingsError = nil
                } catch {
                    self.hubModelSettings = current
                    self.hubSettingsError = String(localized: "保存配置失败：\(String(describing: error))")
                }
            }
        }
        // 只在用户改动时写：别的设备上的 App 也管理同一份授权，不能用这台设备上记着的值盖掉它。
        if new.memoryAccess != currentAccess {
            assistantAccess = new.memoryAccess
            Task {
                do {
                    try await hubReadPath.syncAssistantGrants(new.memoryAccess)
                    self.hubSettingsError = nil
                } catch {
                    self.assistantAccess = currentAccess
                    self.hubSettingsError = String(localized: "保存配置失败：\(String(describing: error))")
                }
            }
        }
        assistant?.apply(assistantConfiguration)
        return nil
    }

    /// Hub 上从来没有设定过助手授权时（新安装、从旧版接管），给出这台设备配置里的初始值；然后读回 Hub 上的授权。
    /// 设定过之后以 Hub 为准，这里不再写。连着别的机器上的 Hub 时只读：初始值由那台机器上的 App 给。失败时抛出，由 `HubReadySync` 重试。
    private func initializeAssistantGrants() async throws {
        guard let hubReadPath, !isMemoryPreview else { return }
        if remoteHub == nil { try await hubReadPath.initializeAssistantGrants(configuration.assistant.memoryAccess) }
        assistantAccess = try await hubReadPath.assistantAccess()
    }

    /// 有授权的 MCP 客户端都有令牌（`HubMCPTokens.ensureTokens`）：从 v0.3.x 接管过来的授权没有令牌。失败时由 `HubReadySync` 重试。
    private func ensureMCPTokens() async throws {
        guard let hubReadPath, !isMemoryPreview, let hubDataDirectory else { return }
        let tokens = HubMCPTokens(client: hubReadPath.client, hubDataDirectory: hubDataDirectory, deviceId: remoteHub?.deviceId)
        try await tokens.ensureTokens(forGrants: hubReadPath.grants())
    }

    static let hubSecretsStep = "keychain-import"
    static let hubMCPTokensStep = "mcp-tokens"
    static let hubSettingsStep = "settings-mirror"
    static let hubGrantsStep = "assistant-grants"
    static let hubNetworkStep = "network-access"

    /// 经 Hub 的助手要"带上屏幕"时：在这台设备上截图，并与进程内的助手一样在交出之前检查（识别文字、涂黑凭据与 L4 的行，
    /// 前台是密码管理器时整张不发，`EgressImageScreening`）。不能发时只给一句说明，由 Hub 按固定的文字告诉模型。
    nonisolated static func hubScreenshot(live: LiveContextReader?) -> @Sendable (ScreenScope) async -> HubAssistantSession.Screenshot {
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

    /// 记忆语言（之后新写入或修改的记忆内容使用的语言）。以 Hub 的设置为准；连不上 Hub 时显示这台设备配置里的。
    var memoryLanguage: MemoryLanguage {
        hubModelSettings.flatMap { MemoryLanguage(rawValue: $0.memoryLanguage) } ?? configuration.memory.language
    }

    /// 切换记忆语言：写到 Hub，对之后生成的活动记录与记忆、以及下一次 Markdown 导出生效；已写入的内容不变。
    /// 界面先显示新的选择，写入失败时恢复原来的并在菜单里提示。
    func setMemoryLanguage(_ language: MemoryLanguage) -> String? {
        guard !isMemoryPreview else { return String(localized: "预览模式不能修改设置") }
        guard let hubReadPath, let current = hubModelSettings else { return String(localized: "连不上 Amai Hub。") }
        guard language != memoryLanguage else { return nil }
        hubModelSettings?.memoryLanguage = language.rawValue
        Task {
            do {
                self.hubModelSettings = try await hubReadPath.setMemoryLanguage(language.rawValue)
                self.hubSettingsError = nil
            } catch {
                self.hubModelSettings = current
                self.hubSettingsError = String(localized: "保存配置失败：\(String(describing: error))")
            }
        }
        return nil
    }

    // MARK: - Connection test

    /// 在 Hub 所在的机器上、用 Hub 的凭据测试记忆模型（还没保存的 Key 随请求带过去，Hub 不保存它）。
    func testConnection(_ config: ConsolidationModelConfiguration, apiKey: String?) async -> String {
        guard let hubReadPath else { return String(localized: "连接失败：\(String(localized: "连不上 Amai Hub。"))") }
        do {
            switch try await hubReadPath.testConnection(config, apiKey: apiKey.flatMap { $0.isEmpty ? nil : $0 }) {
            case .success(let response):
                return String(localized: "连接成功：\(response.model)，用量 \(response.inputTokens) / \(response.outputTokens) token")
            case .failure(let error):
                return String(localized: "连接失败：\(error.description)")
            }
        } catch {
            return String(localized: "连接失败：\(error.localizedDescription)")
        }
    }

    // MARK: - ChatGPT subscription (SIWC)

    // ChatGPT 订阅在 Hub 上登录（令牌只在 Hub 的凭据存储里）。Hub 在它所在机器的 127.0.0.1 上监听授权回调：
    // 只在这台 Mac 就是 Hub 所在的机器时可用。

    func refreshChatGPTStatus() async {
        guard let hubReadPath else { return }
        if let status = try? await hubReadPath.chatGPTAccount() { chatGPTStatus = status }
    }

    /// 浏览器登录。成功返回 nil，失败返回原因。
    func signInChatGPT() async -> String? {
        guard let hubReadPath else { return String(localized: "连不上 Amai Hub。") }
        defer { Task { await refreshChatGPTStatus() } }
        do {
            chatGPTStatus = try await hubReadPath.signInChatGPT { url in
                await MainActor.run { _ = NSWorkspace.shared.open(url) }
            }
            return nil
        } catch let error as CloudError {
            return error.description
        } catch {
            return String(localized: "登录失败：\(error.localizedDescription)")
        }
    }

    /// 退出登录。撤销未确认时返回提示。
    func signOutChatGPT() async -> String? {
        guard let hubReadPath else { return String(localized: "连不上 Amai Hub。") }
        let revoked = (try? await hubReadPath.signOutChatGPT()) ?? false
        await refreshChatGPTStatus()
        if let model = consolidationModel, model.mode == .chatgptPlan { _ = await applyConsolidationModel(model) }
        return revoked ? nil : String(localized: "未能确认撤销授权，请到 ChatGPT 设置中断开 Amai。本地令牌已清除。")
    }

    func chatGPTModels() async -> Result<[ChatGPTModel], CloudError> {
        guard let hubReadPath else { return .failure(.network(String(localized: "连不上 Amai Hub。"))) }
        do {
            return .success(try await hubReadPath.chatGPTModels())
        } catch let error as CloudError {
            return .failure(error)
        } catch {
            return .failure(.network(error.localizedDescription))
        }
    }

    func markChatGPTWelcomed() async {
        try? await hubReadPath?.markChatGPTWelcomed()
        await refreshChatGPTStatus()
    }

    func openChatGPTUsage() {
        NSWorkspace.shared.open(chatGPTUsageURL)
    }

    let chatGPTUsageURL = ModelServiceOptions.chatGPTUsageURL

    // MARK: - Claude subscription (Claude Code CLI)

    /// 记忆生成在 Hub 上调用 Claude Code：在 Hub 所在的机器上查找与检测。
    func claudeCodeStatus(configuredPath: String) async -> Result<ClaudeCodeStatus, CloudError> {
        guard let hubReadPath else { return .failure(.local(String(localized: "连不上 Amai Hub。"))) }
        do {
            return try await hubReadPath.detectClaudeCode(configuredPath: configuredPath)
        } catch {
            return .failure(.local(error.localizedDescription))
        }
    }

    // MARK: - API Key

    /// 已保存的 API Key 的掩码，按 Provider：Hub 凭据存储里的（只有掩码，明文不回到这台设备）。预览模式不读。
    func storedAPIKeys() async -> [CloudProvider: String] {
        guard !isMemoryPreview, let hubReadPath else { return [:] }
        if let keys = try? await hubReadPath.apiKeys() { hubAPIKeys = keys }
        return hubAPIKeys
    }

    /// 是否已保存某个 Provider 的 API Key（助手设置页的说明）：最近一次读到的 Hub 的状态。
    func hasAPIKey(for provider: CloudProvider) -> Bool {
        hubAPIKeys[provider] != nil
    }

    /// 保存 API Key：经契约存进 Hub 的凭据存储，不留在这台设备上。
    func saveAPIKey(_ key: String, for provider: CloudProvider) async throws {
        guard let hubReadPath else { throw CocoaError(.fileWriteNoPermission) }
        hubAPIKeys[provider] = try await hubReadPath.setAPIKey(key, for: provider)
    }

    func deleteAPIKey(for provider: CloudProvider) async {
        try? await hubReadPath?.deleteAPIKey(for: provider)
        hubAPIKeys[provider] = nil
    }

    // MARK: - Embedding service

    /// Hub 的向量服务设置。nil：还没连上 Hub。
    var embeddingSettings: HubEmbeddingSettings? { hubModelSettings?.embedding }

    /// 保存向量服务。地址为空表示不用向量（检索只用关键词），同时删掉保存的 Key。`apiKey` 为 nil 时不动已保存的 Key。
    /// `confirmRemote`：用户刚确认了这个远程地址（被检索的内容与问题会发给它）。返回错误说明（成功为 nil）。
    func applyEmbedding(baseURL: String, model: String, apiKey: String?, confirmRemote: Bool) async -> String? {
        guard !isMemoryPreview else { return String(localized: "预览模式不能修改设置") }
        guard let hubReadPath else { return String(localized: "连不上 Amai Hub。") }
        do {
            if baseURL.isEmpty {
                try await hubReadPath.deleteEmbeddingKey()
                embeddingKeyMasked = nil
            } else if let apiKey {
                embeddingKeyMasked = try await hubReadPath.setEmbeddingKey(apiKey)
            }
            hubModelSettings = try await hubReadPath.setEmbedding(baseURL: baseURL, model: model, confirmRemote: confirmRemote)
        } catch {
            return String(localized: "保存配置失败：\(String(describing: error))")
        }
        return nil
    }

    // MARK: - Hub settings mirror

    /// 重读 Hub 的设置镜像、凭据的掩码与 ChatGPT 的登录状态。读不到时保留上一次的镜像。
    func refreshHubSettings() async {
        try? await loadHubSettingsMirror()
    }

    /// 同上；设置本身读不到时抛出（Hub 就绪之后的同步据此重试；之后每 10 秒的轮询照常刷新）。
    private func loadHubSettingsMirror() async throws {
        guard let hubReadPath else { return }
        var failure: (any Error)?
        do { hubModelSettings = try await hubReadPath.modelSettings() } catch { failure = error }
        if let access = try? await hubReadPath.assistantAccess() { assistantAccess = access }
        if let secrets = try? await hubReadPath.secrets() {
            hubAPIKeys = secrets.providers
            embeddingKeyMasked = secrets.embedding
        }
        if let account = try? await hubReadPath.chatGPTAccount() { chatGPTStatus = account }
        if let failure { throw failure }
    }

    /// 删除一个时间段在所有存储里的数据：这台设备原始缓冲里的视频分段、发件箱里还没交出的记录，以及 Hub 上的感知数据
    /// 与只以它们为证据的活动记录与记忆（docs/memory.md §7）。返回 Hub 的删除结果。
    ///
    /// 先删这台设备上的（失败时抛出，Hub 上的不动）；再与上传互斥地清掉发件箱里这段时间的记录（换成缺口，不会再补传）、
    /// 在 Hub 上删除。Hub 不可达时删除留在发件箱里待执行，补做完之前不发任何记录。
    /// 升级前的备份与旧数据（`UpgradeRemnants`）是另外保留的副本，不在这里删除，由用户在设置的「高级」里处理。
    @discardableResult
    func eraseEverything(from start: Date, to end: Date) async throws -> EraseReport {
        guard let hubReadPath else { throw CocoaError(.fileWriteNoPermission) }
        if let coordinator { _ = try await coordinator.erase(from: start, to: end) }
        guard let hubIngest else { return try await hubReadPath.eraseRange(from: start, to: end) }
        return try await hubIngest.erase(from: start, to: end) {
            try await hubReadPath.eraseRange(from: start, to: end)
        }
    }

    // MARK: - Data left over from before the upgrade

    /// v0.3 升级时留下的旧数据与备份（`UpgradeRemnants`）。数目录大小放到后台做。
    func upgradeRemnants() async -> [UpgradeRemnants.Item] {
        guard let upgradePaths, !isMemoryPreview else { return [] }
        return await Task.detached(priority: .utility) { UpgradeRemnants.scan(upgradePaths) }.value
    }

    /// 用户确认后删除。返回没能删掉的项目。
    func removeUpgradeRemnants(_ items: [UpgradeRemnants.Item]) async -> [UpgradeRemnants.Item] {
        guard let upgradePaths, !isMemoryPreview else { return items }
        let failed = await Task.detached(priority: .utility) { UpgradeRemnants.remove(items, from: upgradePaths) }.value
        AmaiLog.logger("app").notice("removed \(items.count - failed.count) pre-upgrade item(s), \(failed.count) failed")
        return failed
    }

    // MARK: - Observation browser & privacy settings

    /// 主窗口"屏幕记录"页的模型。连不上 Hub（启动失败）时为 nil。
    @ObservationIgnored private(set) lazy var observationBrowser: ObservationBrowserModel? = {
        if let hubReadPath {
            var env = ObservationBrowserEnvironment.hub(hubReadPath)
            // 删除从这台设备开始（原始缓冲、发件箱），再到 Hub；界面显示 Hub 的删除结果。
            env.erase = { [weak self] from, to in
                guard let self else { return EraseReport() }
                return try await self.eraseEverything(from: from, to: to)
            }
            return ObservationBrowserModel(env: env)
        }
        // 隔离预览：内存里的合成数据。
        guard let previewFixture else { return nil }
        return ObservationBrowserModel(env: previewFixture.observationBrowserEnvironment())
    }()

    @ObservationIgnored private(set) lazy var memoryManagementEnvironment: MemoryManagementEnvironment? = {
        if let hubReadPath {
            var env = MemoryManagementEnvironment.hub(
                hubReadPath, isPreview: false, reservedExportDirectories: [memoryRoot],
                openEvidence: { [weak self] destination in self?.openEvidence(destination) }
            )
            env.recordingStatus = { [weak self] in await self?.recordingStatus() }
            env.people?.identify = { [weak self] in await self?.identifyPeople() }
            return env
        }
        // 隔离预览：内存里的合成数据，"识别人物"是一个不调用模型的替身。
        guard let previewFixture else { return nil }
        var env = previewFixture.memoryManagementEnvironment(
            reservedExportDirectories: [memoryRoot], openEvidence: { [weak self] destination in self?.openEvidence(destination) }
        )
        env.recordingStatus = { [weak self] in await self?.recordingStatus() }
        env.people?.identify = Self.previewIdentify()
        return env
    }()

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
        // 活动页显示的是 Hub 的活动：记忆生成的开关与进度取 Hub 的。暂停与否是这台设备的采集状态。
        guard let hubReadPath, let hub = try? await hubReadPath.status() else { return nil }
        let generation = hub.memoryGeneration
        return RecordingStatus(
            isPaused: isPaused, generationEnabled: generation.enabled,
            processedUntil: generation.hasProcessedUntil ? generation.processedUntil.date : nil
        )
    }

    /// 设置窗口"隐私"页的模型。保留期限、画面的保存方式与 MCP 令牌都在 Hub。
    @ObservationIgnored private(set) lazy var privacySettings: PrivacySettingsModel = {
        if let hubReadPath {
            let tokens = hubDataDirectory.map { HubMCPTokens(client: hubReadPath.client, hubDataDirectory: $0, deviceId: remoteHub?.deviceId) }
            return PrivacySettingsModel(env: .hub(
                hubReadPath, memoryEngine: { [weak self] in await self?.hubMemoryEngineKind() }, mcpTokens: tokens
            ))
        }
        // 隔离预览：内存里的合成数据；保留期限等显示缺省配置，不能修改。
        let observations = configuration.observations
        let noSave: @Sendable (Int?) async throws -> Void = { _ in throw CocoaError(.fileWriteNoPermission) }
        let noSaveImages: @Sendable (Bool) async throws -> Void = { _ in throw CocoaError(.fileWriteNoPermission) }
        let retention = observations.textRetentionDays, images = observations.cloudEngineImages
        guard let previewFixture else {
            return PrivacySettingsModel(env: .unavailable(
                .unusable, loadTextRetentionDays: { retention }, saveTextRetentionDays: noSave,
                memoryEngine: { nil }, loadCloudEngineImages: { images }, saveCloudEngineImages: noSaveImages
            ))
        }
        var env = previewFixture.privacySettingsEnvironment(
            loadTextRetentionDays: { retention }, saveTextRetentionDays: noSave,
            memoryEngine: { .cloud(name: ConsolidationModelConfiguration.Mode.apiKey.title) },
            loadCloudEngineImages: { images }, saveCloudEngineImages: noSaveImages
        )
        let imageRetention: PrivacySettingsEnvironment.ImageRetention =
            !observations.storesImages ? .notStored : observations.imageRetentionDays.map { .days($0) } ?? .forever
        env.imageRetention = { imageRetention }
        return PrivacySettingsModel(env: env)
    }()

    /// Hub 的记忆生成引擎：名称用来源的标题，不显示 Hub 的主体名。
    private func hubMemoryEngineKind() async -> MemoryEngineKind? {
        guard let hubReadPath, let settings = try? await hubReadPath.settings() else { return nil }
        guard settings.memoryEngine.cloud else { return .onDevice }
        let config = HubModelSettings.configuration(settings.settings.memoryModel)
        return .cloud(name: config?.serviceName ?? settings.memoryEngine.principalName)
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
        if needsLegacyMigration {
            list.append(AppIssue(id: "legacy-data", message: Self.legacyDataMessage, action: .openDownloads))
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
            case .notConfigured:
                list.append(AppIssue(id: "model", message: String(localized: "还没有选择记忆模型，暂时无法生成记忆"), action: .openModelSettings))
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
        if let hubSettingsError {
            list.append(AppIssue(id: "host-settings", message: hubSettingsError, action: .openSettings))
        }
        if let issue = devices.connectionIssue {
            list.append(AppIssue(id: "remote-hub", message: issue, action: .openDevices))
        }
        if let hubProcessIssue {
            // 升级数据库中途重新启动只会从头再来：不给这个按钮。
            let upgrading = if case .upgradingDatabase = hubProcessPhase { true } else { false }
            list.append(AppIssue(id: "host-process", message: hubProcessIssue, action: upgrading ? nil : .relaunch))
        }
        return list
    }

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

    /// 记忆生成的状态（在 Hub）：是否开启、引擎是否可用、整理到哪里、最近一次运行。每 10 秒最多读一次，顺带刷新设置镜像。
    private func scanMemoryGeneration() async {
        guard let hubReadPath, Date().timeIntervalSince(lastGenerationScan) > 10 else { return }
        lastGenerationScan = Date()
        await refreshHubSettings()
        guard let status = try? await hubReadPath.memoryGenerationStatus() else { return }
        let engine: MemoryGenerationState.Engine = switch status.readiness {
        case .notConfigured: .notConfigured
        case .cloudNotConfirmed: .cloudNotConfirmed
        case .unavailable: .unavailable
        // Hub 没有接入记忆生成（或本次以 --memory-generation=off 启动）：不是模型的问题，不提示。
        case .ready, .notWired: .ready
        }
        memoryGenerationState = MemoryGenerationState(
            enabled: status.enabled, engine: engine, processedUntil: status.processedUntil, lastRunAt: status.lastRunAt,
            agentRuns: status.agentRuns, fallbackRuns: status.fallbackRuns, consecutiveFailures: status.consecutiveFailures
        )
    }

    private func refresh() async {
        scanMemoryUpdate()
        if let coordinator { status = await coordinator.status() }
        await scanMemoryGeneration()
        // 统计要数表，不必每 2 秒做一次。
        if Date().timeIntervalSince(lastObservationScan) > 30 {
            lastObservationScan = Date()
            if let hubReadPath {
                observationStatistics = try? await hubReadPath.statistics()
            } else if let previewFixture {
                observationStatistics = await previewFixture.statistics()
            }
        }
    }
}

/// 菜单中显示的异常及建议操作。
struct AppIssue: Identifiable, Equatable {
    enum Action: Equatable {
        case grantScreenRecording
        case openSettings
        case openModelSettings
        case openStatus
        case openDevices
        case revealConfig
        case relaunch
        /// 打开发布页面（下载 v0.3.x 完成旧数据的迁移）。
        case openDownloads

        var title: String {
            switch self {
            case .grantScreenRecording: String(localized: "打开屏幕录制设置…")
            case .openSettings: String(localized: "打开设置…")
            case .openModelSettings: String(localized: "打开模型设置…")
            case .openStatus: String(localized: "查看运行状态…")
            case .openDevices: String(localized: "打开设备设置…")
            case .revealConfig: String(localized: "显示配置文件")
            case .relaunch: String(localized: "重新启动 Amai")
            case .openDownloads: String(localized: "打开下载页面…")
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
        /// 还没有选记忆模型。
        case notConfigured
        /// 记忆模型会把内容发出 Hub 所在的机器，还没有确认发送范围：确认之前不调用它，只写无模型的占位时间线。
        case cloudNotConfirmed
        /// 建不出引擎（例如找不到 Claude Code、没有 API Key）。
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
