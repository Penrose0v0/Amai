import AmaiCore
import AmaiHostClient
import AmaiSealing
import Foundation

/// 阶段 5 经 Host 的采集入库（开关 `hostReadPath` 打开时）：封装 → 发件箱 → 上传器 → `IngestService`。本机主数据库不写感知数据。
///
/// - `batches`：交给感知层的批次接收方（`CaptureBatchSink`）。
/// - `recognitions`：事后识别的接收方（`RecognitionCompletionSink`，等待中的任务在发件箱里）。
/// - `uploader`：把发件箱送到 Host；删除时间段经它的 `erase` 与上传互斥。
public final class HostIngestPipeline: Sendable {
    public let outbox: Outbox
    public let uploader: OutboxUploader
    public let batches: OutboxBatchIngest
    public let recognitions: OutboxRecognitionSink
    /// 这条路径上的封装：批次、事后识别用同一套规则。
    public var sealer: Sealer { batches.sealer }

    public init(
        directory: URL, transport: any IngestTransport, sealer: Sealer = Sealer(), limits: Outbox.Limits = Outbox.Limits(),
        batchOptions: OutboxBatchIngest.Options = OutboxBatchIngest.Options(), uploadOptions: OutboxUploader.Options = OutboxUploader.Options(),
        storesImages: (@Sendable () -> Bool)? = nil, purgeDevice: @escaping @Sendable (Date, Date) async throws -> Void
    ) throws {
        let outbox = try Outbox(directory: directory, limits: limits)
        let uploader = OutboxUploader(outbox: outbox, transport: transport, purgeDevice: purgeDevice, options: uploadOptions)
        self.outbox = outbox
        self.uploader = uploader
        let fixed = batchOptions.storesImages
        let policy = storesImages ?? { fixed }
        batches = OutboxBatchIngest(outbox: outbox, sealer: sealer, options: batchOptions, storesImages: policy, appended: { uploader.notify() })
        recognitions = OutboxRecognitionSink(outbox: outbox, storesImages: policy, appended: { uploader.notify() })
    }

    /// - Parameter storesImages: 每批现问的"保存画面"开关（以 Host 的 `stores_images` 为准，见 `AppModel`）。
    public convenience init(
        directory: URL, client: HostClient, storesImages: @escaping @Sendable () -> Bool,
        purgeDevice: @escaping @Sendable (Date, Date) async throws -> Void
    ) throws {
        try self.init(directory: directory, transport: HostIngestTransport(client: client), storesImages: storesImages, purgeDevice: purgeDevice)
    }

    public func start() async {
        await uploader.start()
    }

    /// 停止：丢掉还没脱敏的画面、写完已封装的文字，再停上传（没收到结论的记录留在发件箱里，下次启动重发）。
    public func stop() async {
        await batches.stop()
        await uploader.stop()
    }
}
