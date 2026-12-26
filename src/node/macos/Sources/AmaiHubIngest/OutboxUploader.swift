import AmaiCore
import AmaiHubClient
import AmaiProtocol
import Foundation
import SwiftProtobuf

/// 把发件箱里的记录送到 Hub（ADR-0021；host-client-architecture §5.5）。
///
/// 每一轮：先执行待在 Hub 上做的删除 → 取出可以发的记录（按序号，有条数与字节上限）→ 图像先 `HEAD`、没有再 `PUT` →
/// `Submit` → 按每条记录的结论处理 → 按连续确认水位删除 → 处理 Hub 下发的墓碑。
///
/// | 结论 | 处理 |
/// |---|---|
/// | 已保存、重复、因墓碑丢弃 | 删除本地记录（序号与本地版本都对上） |
/// | 永久拒绝 | 移入死信区（只留元数据）并计数，不阻塞后续记录 |
/// | 稍后重试 | 保留；缺图像时先把那些图像标为未上传、马上重发，其余按 Hub 建议的等待与指数退避 |
///
/// 网络错误与 Hub 不可用按指数退避加抖动重试，不因为重试了多久而放弃（只有容量与保留期限会放弃，走发件箱的缺口声明）。
/// 采集与封装不受影响：它们只写发件箱。
///
/// 与删除的先后：`erase` 与每一轮互斥。删除开始时正在发的那一批先发完，然后发件箱里这段时间的记录换成缺口，
/// 再在 Hub 上删除；在 Hub 上删完之前（包括 Hub 不可达、删除失败）不发任何记录——每一轮先补做待执行的删除。
/// 所以被删的批次不会在删除之后补传出去，删除之前已经送到的由 Hub 的删除清掉。补做的删除必须是这台设备有权执行的
///（`HubIngestTransport.eraseScope`），否则会一直被拒绝、上传停在这里。
public actor OutboxUploader {
    public struct Options: Sendable, Equatable {
        public var maxRecordsPerRequest = 100
        public var maxBytesPerRequest = 4 << 20
        public var minBackoff: TimeInterval = 1
        public var maxBackoff: TimeInterval = 300
        /// 没有记录要发时，隔这么久发一次空的 Submit：取 Hub 下发的墓碑、确认处理到哪里。
        public var idlePoll: TimeInterval = 60
        /// Hub 拒绝这台设备上报（PERMISSION_DENIED：角色里没有 sensor）时的等待。本机 Node 缺 sensor 的身份在登录之前
        /// 由 `DeviceKeyAuthenticator` 经本地令牌补齐，Hub 暂时不可用时登录失败、走普通的退避；到这里的是重试也不会变的拒绝
        ///（Hub 是没有补角色端点的旧版本、本地令牌不可用），所以不频繁重试。记录留在发件箱里，进程重启（重新登录、重新确认角色）后续传。
        public var deniedBackoff: TimeInterval = 300

        public init() {}
    }

    public struct Statistics: Sendable, Equatable {
        public var requests = 0
        public var stored = 0
        public var duplicates = 0
        public var droppedByTombstone = 0
        public var rejected = 0
        public var retryLater = 0
        public var blobsUploaded = 0
        public var blobsAlreadyOnHub = 0
        public var blobsRejected = 0
        public var failures = 0
        public var tombstonesApplied = 0
        public var hubErases = 0
        /// 最近一次失败的类别（错误类型与 Connect 错误码，不含内容）。
        public var lastFailure: String?

        public init() {}
    }

    public enum CycleResult: Sendable, Equatable {
        /// 没有要发的。
        case idle
        /// 发了一批（或处理了墓碑），可以马上再来一轮。
        case progressed
        /// 有记录，但都在等重试时刻。
        case waiting(until: Date)
        /// 这一轮失败了，过这么久再试。
        case failed(retryAfter: TimeInterval)
    }

    public let outbox: Outbox
    let transport: any IngestTransport
    /// 清除这台设备上一个时间段的副本（原始缓冲）。Hub 下发墓碑时调用；可重复执行。
    let purgeDevice: @Sendable (Date, Date) async throws -> Void
    let options: Options
    let now: @Sendable () -> Date
    /// 测试用：每次 Submit 之前调用（可以在这里杀掉 Hub、等待别的动作）。
    var beforeSubmit: (@Sendable (Amai_V1_SubmitRequest) async -> Void)?

    private let gate = AsyncGate()
    private var loop: Task<Void, Never>?
    private var consecutiveFailures = 0
    private var nextPoll = Date.distantPast
    private var lastAckSent: Int64 = -1
    public private(set) var statistics = Statistics()

    // 唤醒：有新记录时 `notify()`；退避期间不被唤醒。
    private var waiter: (continuation: CheckedContinuation<Void, Never>, wakeable: Bool, id: Int)?
    private var waiterId = 0
    private var pendingWake = false

    public init(
        outbox: Outbox, transport: any IngestTransport, purgeDevice: @escaping @Sendable (Date, Date) async throws -> Void = { _, _ in },
        options: Options = Options(), now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.outbox = outbox
        self.transport = transport
        self.purgeDevice = purgeDevice
        self.options = options
        self.now = now
    }

    public func setBeforeSubmit(_ hook: (@Sendable (Amai_V1_SubmitRequest) async -> Void)?) {
        beforeSubmit = hook
    }

    // MARK: - 运行

    public func start() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                switch await self.runOnce() {
                case .progressed: await Task.yield()
                case .idle: await self.sleep(self.options.idlePoll, wakeable: true)
                case .waiting(let until): await self.sleep(max(0.05, until.timeIntervalSince(self.now())), wakeable: true)
                case .failed(let after): await self.sleep(after, wakeable: false)
                }
            }
        }
    }

    /// 停止。进行中的那一轮被取消：没收到结论的记录留在发件箱里，下次启动重发（Hub 按批次标识判重）。
    public func stop() {
        loop?.cancel()
        loop = nil
        if let waiter {
            self.waiter = nil
            waiter.continuation.resume()
        }
    }

    /// 有新记录：如果正闲着就马上开始一轮（退避期间不提前）。
    public nonisolated func notify() {
        Task { await self.wake(force: false) }
    }

    /// 连接刚刚恢复：退避期间也马上再试。
    public func retryNow() { wake(force: true) }

    private func wake(force: Bool) {
        if let waiter, force || waiter.wakeable {
            self.waiter = nil
            waiter.continuation.resume()
        } else if waiter == nil {
            pendingWake = true
        }
    }

    private func sleep(_ seconds: TimeInterval, wakeable: Bool) async {
        if wakeable, pendingWake {
            pendingWake = false
            return
        }
        pendingWake = false
        waiterId += 1
        let id = waiterId
        let timer = Task { [weak self] in
            try? await Deadline.sleep(seconds: max(0.001, seconds))
            await self?.timerFired(id)
        }
        await withCheckedContinuation { continuation in
            if Task.isCancelled {
                continuation.resume()
                return
            }
            waiter = (continuation, wakeable, id)
        }
        timer.cancel()
    }

    private func timerFired(_ id: Int) {
        guard let waiter, waiter.id == id else { return }
        self.waiter = nil
        waiter.continuation.resume()
    }

    // MARK: - 一轮

    /// 跑一轮（测试直接调用）。
    @discardableResult
    public func runOnce() async -> CycleResult {
        await gate.acquire()
        let result = await cycle()
        await gate.release()
        return result
    }

    /// 发到发件箱里没有可以马上发的记录为止（测试用）。返回最后一轮的结果。
    @discardableResult
    public func drain(maxRounds: Int = 1000) async -> CycleResult {
        var last = CycleResult.idle
        for _ in 0..<maxRounds {
            last = await runOnce()
            if last != .progressed { return last }
        }
        return last
    }

    private func cycle() async -> CycleResult {
        let log = AmaiLog.logger("hub-ingest.upload")
        do {
            // 1. 待在 Hub 上执行的删除先做完：做完之前不发任何记录。
            for erase in try outbox.pendingHubErases() {
                try await transport.eraseRange(from: erase.start, to: erase.end)
                try outbox.markHubErased(erase.id)
                statistics.hubErases += 1
            }

            // 2. 取记录。
            let started = now()
            let records = try outbox.next(now: started, limit: options.maxRecordsPerRequest, maxBytes: options.maxBytesPerRequest)
            let ack = try outbox.tombstoneAck()
            if records.isEmpty, ack == lastAckSent, started < nextPoll {
                if let next = try outbox.nextAttemptTime() { return .waiting(until: next) }
                return .idle
            }

            // 3. 图像：先问 Hub 有没有，没有再传。传不上去（Hub 拒收、本机文件丢失）的去掉，另记缺口。
            var sendable: [Outbox.Record] = []
            var changed = false
            for record in records {
                var usable = true
                for blob in record.blobs where !blob.uploaded {
                    guard try await ensureUploaded(blob) else {
                        try outbox.dropImages(seq: record.seq, token: record.token)
                        usable = false
                        changed = true
                        break
                    }
                }
                if usable { sendable.append(record) }
            }

            // 4. Submit。
            var request = Amai_V1_SubmitRequest()
            request.streamID = outbox.streamId
            request.acknowledgedTombstoneSeq = ack
            request.records = try sendable.map(Self.streamRecord)
            if let beforeSubmit { await beforeSubmit(request) }
            let response = try await transport.submit(request)
            statistics.requests += 1
            lastAckSent = ack
            nextPoll = now().addingTimeInterval(options.idlePoll)

            // 5. 逐条的结论。
            let tokens = Dictionary(sendable.map { ($0.seq, $0) }, uniquingKeysWith: { a, _ in a })
            var answered = Set<Int64>()
            for result in response.results {
                guard let record = tokens[result.seq] else { continue }
                answered.insert(result.seq)
                try handle(result, record: record)
            }
            for record in sendable where !answered.contains(record.seq) {
                try outbox.postpone(seq: record.seq, token: record.token, until: now().addingTimeInterval(backoff(record.attempts)), reason: "no_result")
            }
            try outbox.concludeThrough(response.contiguousAck)

            // 6. 墓碑：清掉本机这段时间的副本（原始缓冲、发件箱），再记下处理到的编号（下一次 Submit 告诉 Hub）。
            for tombstone in response.tombstones.sorted(by: { $0.seq < $1.seq }) where tombstone.seq > (try outbox.tombstoneAck()) {
                try await purgeDevice(tombstone.startTime.date, tombstone.endTime.date)
                try outbox.applyTombstone(seq: tombstone.seq, start: tombstone.startTime.date, end: tombstone.endTime.date)
                statistics.tombstonesApplied += 1
                changed = true
            }
            consecutiveFailures = 0
            return sendable.isEmpty && !changed ? .idle : .progressed
        } catch is CancellationError {
            return .failed(retryAfter: options.minBackoff)
        } catch {
            consecutiveFailures += 1
            statistics.failures += 1
            let category: String
            var wait = backoff(consecutiveFailures - 1)
            if let call = error as? HubCallError {
                category = "HubCallError.\(call.code.name)"
                if call.code == .permissionDenied { wait = max(wait, options.deniedBackoff) }
            } else if case .rejected(let call)? = error as? HubAuthError {
                // 登录被拒（例如设备被吊销）：记录留在发件箱里，照常退避。
                category = "HubAuthError.\(call.code.name)"
            } else {
                category = String(describing: type(of: error))
            }
            statistics.lastFailure = category
            log.error("upload to the hub failed (\(category, privacy: .public)); retrying in \(Int(wait))s")
            return .failed(retryAfter: wait)
        }
    }

    private func handle(_ result: Amai_V1_RecordResult, record: Outbox.Record) throws {
        switch result.disposition {
        case .stored:
            statistics.stored += 1
            try outbox.conclude(seq: record.seq, token: record.token)
        case .duplicate:
            statistics.duplicates += 1
            try outbox.conclude(seq: record.seq, token: record.token)
        case .droppedTombstone:
            statistics.droppedByTombstone += 1
            try outbox.conclude(seq: record.seq, token: record.token)
        case .rejected:
            statistics.rejected += 1
            AmaiLog.logger("hub-ingest.upload").error("the hub rejected a \(record.kind.rawValue, privacy: .public) record (\(result.reason, privacy: .public)); moved to the dead letters")
            try outbox.deadLetter(seq: record.seq, token: record.token, reason: result.reason.isEmpty ? "rejected" : result.reason)
        case .retryLater:
            statistics.retryLater += 1
            if !result.missingBlobs.isEmpty {
                // Hub 没有这些图像（被别的引用用掉、Hub 清过暂存）：标为未上传，马上重发；反复缺图时也退避。
                try outbox.markBlobs(result.missingBlobs, uploaded: false)
                let wait = record.attempts < 3 ? 0 : backoff(record.attempts)
                try outbox.postpone(seq: record.seq, token: record.token, until: now().addingTimeInterval(wait), reason: result.reason)
            } else {
                // 包括规则版本比 Hub 新（host_upgrade_required，Hub 建议一小时后再试）：记录保留，等 Hub 升级（ADR-0021、§11.1 第 3 条）。
                let wait = max(TimeInterval(result.retryAfterSeconds), backoff(record.attempts))
                try outbox.postpone(seq: record.seq, token: record.token, until: now().addingTimeInterval(wait), reason: result.reason)
            }
        default:
            try outbox.postpone(seq: record.seq, token: record.token, until: now().addingTimeInterval(backoff(record.attempts)), reason: "unknown_disposition")
        }
    }

    /// 返回 false：这张图像发不出去（Hub 拒收、本机文件丢失或损坏）。
    private func ensureUploaded(_ blob: Outbox.BlobInfo) async throws -> Bool {
        if try await transport.blobExists(sha256: blob.sha256, contentType: blob.contentType) {
            statistics.blobsAlreadyOnHub += 1
            try outbox.markBlobs([blob.sha256], uploaded: true)
            return true
        }
        guard let data = outbox.blobData(blob.sha256) else {
            AmaiLog.logger("hub-ingest.upload").error("an outbox image file is missing or damaged; sending the record without it")
            return false
        }
        switch try await transport.uploadBlob(sha256: blob.sha256, contentType: blob.contentType, data: data) {
        case .stored:
            statistics.blobsUploaded += 1
            try outbox.markBlobs([blob.sha256], uploaded: true)
            return true
        case .rejected(let category):
            statistics.blobsRejected += 1
            AmaiLog.logger("hub-ingest.upload").error("the hub refused an image (\(category, privacy: .public)); sending the record without it")
            return false
        }
    }

    /// 指数退避加抖动：minBackoff · 2^n，上限 maxBackoff，乘以 [0.5, 1)。
    private func backoff(_ attempts: Int) -> TimeInterval {
        let base = min(options.maxBackoff, options.minBackoff * pow(2, Double(min(max(attempts, 0), 20))))
        return base * Double.random(in: 0.5..<1)
    }

    static func streamRecord(_ record: Outbox.Record) throws -> Amai_V1_StreamRecord {
        var out = Amai_V1_StreamRecord()
        out.seq = record.seq
        switch record.kind {
        case .batch: out.batch = try Amai_V1_SealedBatch(serializedBytes: record.body)
        case .recognition: out.recognition = try Amai_V1_RecognitionCompletion(serializedBytes: record.body)
        case .gap: out.gap = try Amai_V1_GapNotice(serializedBytes: record.body)
        }
        return out
    }

    // MARK: - 删除

    /// 用户删除一个时间段（经 Hub 时的这一侧）：与上传互斥。先清发件箱（这段时间的记录换成缺口、记下待执行的删除），
    /// 再调用 `onHub` 在 Hub 上删除并返回它的结果。`onHub` 失败时删除留在待执行里，之后每一轮先补做，补做完之前不发记录。
    public func erase<Result: Sendable>(from start: Date, to end: Date, onHub: @Sendable () async throws -> Result) async throws -> Result {
        await gate.acquire()
        do {
            let id = try outbox.erase(from: start, to: end)
            let result = try await onHub()
            try outbox.markHubErased(id)
            statistics.hubErases += 1
            await gate.release()
            return result
        } catch {
            await gate.release()
            throw error
        }
    }
}

/// 先来先得的异步互斥。
actor AsyncGate {
    private var held = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if !held {
            held = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        if waiters.isEmpty {
            held = false
        } else {
            waiters.removeFirst().resume()
        }
    }
}
