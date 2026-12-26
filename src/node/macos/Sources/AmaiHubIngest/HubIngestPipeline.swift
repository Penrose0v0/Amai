import AmaiCore
import AmaiHubClient
import AmaiSealing
import Foundation

/// 经 Hub 的采集入库：封装 → 发件箱 → 上传器 → `IngestService`。设备上没有主数据库。
///
/// - `batches`：交给感知层的批次接收方（`CaptureBatchSink`）。
/// - `recognitions`：事后识别的接收方（`RecognitionCompletionSink`，等待中的任务在发件箱里）。
/// - `uploader`：把发件箱送到 Hub；删除时间段经它的 `erase` 与上传互斥。
public final class HubIngestPipeline: Sendable {
    public let outbox: Outbox
    public let uploader: OutboxUploader
    public let batches: OutboxBatchIngest
    public let recognitions: OutboxRecognitionSink
    /// 没有在用的发件箱（换过身份、换过 Hub）。
    public let setAside: SetAsideOutboxes?
    /// 这条路径上的封装：批次、事后识别用同一套规则。
    public var sealer: Sealer { batches.sealer }

    public init(
        directory: URL, transport: any IngestTransport, sealer: Sealer = Sealer(), limits: Outbox.Limits = Outbox.Limits(),
        batchOptions: OutboxBatchIngest.Options = OutboxBatchIngest.Options(), uploadOptions: OutboxUploader.Options = OutboxUploader.Options(),
        storesImages: (@Sendable () -> Bool)? = nil, setAside: (@Sendable (Outbox) -> SetAsideOutboxes)? = nil,
        purgeDevice: @escaping @Sendable (Date, Date) async throws -> Void
    ) throws {
        let outbox = try Outbox(directory: directory, limits: limits)
        let others = setAside?(outbox)
        let uploader = OutboxUploader(outbox: outbox, transport: transport, purgeDevice: { start, end in
            try await purgeDevice(start, end)
            try await others?.erase(from: start, to: end)
        }, options: uploadOptions)
        self.outbox = outbox
        self.setAside = others
        self.uploader = uploader
        let fixed = batchOptions.storesImages
        let policy = storesImages ?? { fixed }
        batches = OutboxBatchIngest(outbox: outbox, sealer: sealer, options: batchOptions, storesImages: policy, appended: { uploader.notify() })
        recognitions = OutboxRecognitionSink(outbox: outbox, storesImages: policy, appended: { uploader.notify() })
    }

    /// - Parameters:
    ///   - root: 这台设备的数据根目录：发件箱都在它下面（`SetAsideOutboxes`）。
    ///   - remote: 远程 Hub 的证书指纹与这台设备在它上面的标识；nil 表示本机的 Hub。
    ///   - storesImages: 每批现问的"保存画面"开关（以 Hub 的 `stores_images` 为准，见 `AppModel`）。
    public convenience init(
        root: URL, remote: (fingerprint: String, deviceId: String)?, client: HubClient, storesImages: @escaping @Sendable () -> Bool,
        purgeDevice: @escaping @Sendable (Date, Date) async throws -> Void
    ) throws {
        let directory = remote.map { SetAsideOutboxes.remoteOutbox(root: root, fingerprint: $0.fingerprint, deviceId: $0.deviceId) }
            ?? SetAsideOutboxes.localOutbox(root: root)
        let fingerprint = remote?.fingerprint
        try self.init(
            directory: directory, transport: HubIngestTransport(client: client), storesImages: storesImages,
            setAside: { SetAsideOutboxes(root: root, current: $0, fingerprint: fingerprint) }, purgeDevice: purgeDevice
        )
    }

    public func start() async {
        await setAside?.carryPendingErases()
        await uploader.start()
    }

    /// 用户在这台设备上删除一个时间段：先清没有在用的发件箱，再与上传互斥地清正在用的、由 `onHub` 在 Hub 上删除。
    public func erase<Result: Sendable>(from start: Date, to end: Date, onHub: @Sendable () async throws -> Result) async throws -> Result {
        await batches.forget()
        try await setAside?.erase(from: start, to: end)
        return try await uploader.erase(from: start, to: end, onHub: onHub)
    }

    /// 用户确认之后恢复一个换下来的发件箱。
    @discardableResult
    public func recover(_ item: SetAsideOutbox) async throws -> Int {
        guard let setAside else { return 0 }
        let uploader = uploader
        return try await setAside.recover(item, appended: { uploader.notify() })
    }

    /// 停止：丢掉还没脱敏的画面、写完已封装的文字，再停上传（没收到结论的记录留在发件箱里，下次启动重发）。
    public func stop() async {
        await batches.stop()
        await uploader.stop()
    }
}
