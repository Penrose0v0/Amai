import AmaiCore
import Foundation

/// 换下来的发件箱（ADR-0026 第 4 条）：重新配对、换到另一个 Hub 之后，原来的身份下还没送到的记录留在它自己的发件箱里，
/// 用户确认之后才并进现在的发件箱、以现在的身份上传。
public struct SetAsideOutbox: Sendable, Equatable, Identifiable {
    public let directory: URL
    /// 它原来属于的 Hub：目录名（证书指纹的前 16 位），与现在的相同时就是同一个 Hub。
    public let hub: String
    public let records: Int
    public let bytes: Int64
    public let start: Date?
    public let end: Date?

    public var id: String { directory.path }
}

/// 这台设备上各个 Hub、各个身份的发件箱的位置，以及对没有在用的那些的操作。
///
/// - 本机 Hub：`<数据根目录>/outbox`。
/// - 远程 Hub：`<数据根目录>/remote-hubs/<指纹前 16 位>/outbox/<设备标识>`。每个身份一个：序号、墓碑的确认都是按（流、设备）算的，
///   换了身份不能接着用。
///
/// 没有在用的发件箱不上传，但用户删除时间段与 Hub 的墓碑对它们同样生效，保留期限也照样过期。
public actor SetAsideOutboxes {
    public static let remoteDirectoryName = "remote-hubs"

    public static func hubKey(_ fingerprint: String) -> String { String(fingerprint.prefix(16)) }

    /// 远程 Hub 在这台设备上的目录（发件箱、外部 MCP 客户端的令牌）。
    public static func hubDirectory(root: URL, fingerprint: String) -> URL {
        root.appendingPathComponent(remoteDirectoryName, isDirectory: true).appendingPathComponent(hubKey(fingerprint), isDirectory: true)
    }

    public static func localOutbox(root: URL) -> URL { root.appendingPathComponent("outbox", isDirectory: true) }

    public static func remoteOutbox(root: URL, fingerprint: String, deviceId: String) -> URL {
        hubDirectory(root: root, fingerprint: fingerprint).appendingPathComponent("outbox", isDirectory: true)
            .appendingPathComponent(deviceId, isDirectory: true)
    }

    private let root: URL
    private let current: Outbox
    private let currentHub: String?
    private let limits: Outbox.Limits
    private var opened: [String: Outbox] = [:]
    private var recovering: Set<String> = []

    /// - Parameter fingerprint: 现在连接的远程 Hub；nil 表示在用本机 Hub，这时换下来的远程发件箱只留着，不提供恢复。
    public init(root: URL, current: Outbox, fingerprint: String?, limits: Outbox.Limits = Outbox.Limits()) {
        self.root = root
        self.current = current
        currentHub = fingerprint.map(Self.hubKey)
        self.limits = limits
    }

    // MARK: 清单

    /// 可以恢复的发件箱（现在连着远程 Hub 时）：里面还有没送到的记录。已经空了的顺带删掉。
    public func waiting() -> [SetAsideOutbox] {
        guard currentHub != nil else { return [] }
        return remoteDirectories().compactMap { directory in
            guard !recovering.contains(directory.path) else { return nil }
            do {
                let outbox = try open(directory)
                try outbox.trim()
                let (records, bytes, start, end) = try outbox.pending()
                // 空了，也没有要在同一个 Hub 上补做的删除：不再需要。
                if records == 0, try !hasErases(outbox, directory: directory) {
                    remove(directory)
                    return nil
                }
                guard records > 0 else { return nil }
                return SetAsideOutbox(directory: directory, hub: Self.hub(of: directory), records: records, bytes: bytes, start: start, end: end)
            } catch {
                AmaiLog.logger("hub-ingest.set-aside").error("a set-aside outbox cannot be read (\(String(describing: type(of: error)), privacy: .public))")
                return nil
            }
        }
    }

    private func hasErases(_ outbox: Outbox, directory: URL) throws -> Bool {
        try Self.hub(of: directory) == currentHub && !outbox.pendingHubErases().isEmpty
    }

    // MARK: 恢复与放弃

    /// 用户确认之后，把一个换下来的发件箱并进现在的发件箱。返回并进来的条数。
    ///
    /// 逐条进行，每条先写进新的、再从旧的里结束：中途被杀、被取消后剩下的仍在旧的发件箱里，再恢复一次接着做，已经并过的不重复。
    /// 现在的发件箱占用过半时等它上传，不把正在采集的内容挤掉。
    ///
    /// Hub 不让一台设备改写另一台设备的记录，恢复不绕过这一条：换身份之前已经送到（只是没收到结论）的批次重发时被拒绝，
    /// 记入死信区，内容在 Hub 上不少；批次已经以旧身份送到、补写的文字还没送到的那些面补不上，也记入死信区。
    @discardableResult
    public func recover(_ item: SetAsideOutbox, appended: @Sendable () -> Void = {}, waitForSpace: TimeInterval = 5) async throws -> Int {
        let path = item.directory.path
        guard currentHub != nil, recovering.insert(path).inserted else { return 0 }
        defer { recovering.remove(path) }
        let source = try open(item.directory)
        try carryErases(from: source, directory: item.directory)
        var moved = 0
        while true {
            try Task.checkCancellation()
            let batch = try source.nextToMove(limit: 20)
            if batch.isEmpty { break }
            let size = try current.pending()
            if size.records > limits.maxRecords / 2 || size.bytes > limits.maxBytes / 2 {
                appended()
                try await Deadline.sleep(seconds: waitForSpace)
                continue
            }
            for record in batch {
                // 图像文件丢了：去掉图像，留下文字（这条记录换了本地版本，下一轮再取）。
                if record.blobs.contains(where: { source.blobData($0.sha256) == nil }) {
                    try source.dropImages(seq: record.seq, token: record.token)
                    continue
                }
                try current.adopt(record, from: source)
                try source.conclude(seq: record.seq, token: record.token)
                moved += 1
            }
            appended()
            await Task.yield()
        }
        remove(item.directory)
        try current.forgetAdopted(from: source.streamId)
        AmaiLog.logger("hub-ingest.set-aside").notice("recovered \(moved) record(s) from a set-aside outbox")
        return moved
    }

    /// 用户选择不恢复：删掉。
    public func discard(_ item: SetAsideOutbox) throws {
        guard !recovering.contains(item.directory.path) else { return }
        try carryErases(from: try open(item.directory), directory: item.directory)
        remove(item.directory)
    }

    /// 旧身份下没来得及在 Hub 上执行的删除：同一个 Hub 时交给现在的发件箱去做，不需要用户再确认（那是用户已经要求过的）。
    /// 换了 Hub 时不带过去：要删的内容在原来的 Hub 上。
    public func carryPendingErases() {
        for directory in remoteDirectories() where Self.hub(of: directory) == currentHub {
            do { try carryErases(from: try open(directory), directory: directory) } catch {
                AmaiLog.logger("hub-ingest.set-aside").error("a pending deletion could not be carried over (\(String(describing: type(of: error)), privacy: .public))")
            }
        }
    }

    private func carryErases(from source: Outbox, directory: URL) throws {
        guard Self.hub(of: directory) == currentHub else { return }
        for erase in try source.pendingHubErases() {
            try current.erase(from: erase.start, to: erase.end)
            try source.markHubErased(erase.id)
        }
    }

    // MARK: 删除时间段

    /// 用户删除一个时间段，或 Hub 下发了墓碑：没有在用的发件箱（包括本机 Hub 的）里这段时间的记录同样清掉。
    /// 要在清理正在用的发件箱**之前**调用：恢复正在进行时，先并过去的由随后的清理处理。读不了的整个删掉。
    public func erase(from start: Date, to end: Date) throws {
        var directories = remoteDirectories()
        let local = Self.localOutbox(root: root)
        if !Self.same(local, current.directory), FileManager.default.fileExists(atPath: local.path) { directories.append(local) }
        for directory in directories { try open(directory).purgeWithoutHub(from: start, to: end) }
    }

    // MARK: 目录

    private func remoteDirectories() -> [URL] {
        let files = FileManager.default
        let hubs = root.appendingPathComponent(Self.remoteDirectoryName, isDirectory: true)
        var out: [URL] = []
        for hub in (try? files.contentsOfDirectory(atPath: hubs.path)) ?? [] where !hub.hasPrefix(".") {
            let parent = hubs.appendingPathComponent(hub, isDirectory: true).appendingPathComponent("outbox", isDirectory: true)
            for device in (try? files.contentsOfDirectory(atPath: parent.path)) ?? [] where !device.contains(".") {
                let directory = parent.appendingPathComponent(device, isDirectory: true)
                if !Self.same(directory, current.directory) { out.append(directory) }
            }
        }
        return out.sorted { $0.path < $1.path }
    }

    private static func same(_ a: URL, _ b: URL) -> Bool { a.standardizedFileURL.path == b.standardizedFileURL.path }

    private static func hub(of directory: URL) -> String {
        directory.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent
    }

    private func open(_ directory: URL) throws -> Outbox {
        if let outbox = opened[directory.path] { return outbox }
        let outbox = try Outbox(directory: directory, limits: limits)
        opened[directory.path] = outbox
        return outbox
    }

    private func remove(_ directory: URL) {
        opened[directory.path] = nil
        try? FileManager.default.removeItem(at: directory)
    }
}

extension Outbox {
    /// 下一批要并走的记录，按序号，不看重试时刻。缺口声明不并：它说的是原来那个流。
    func nextToMove(limit: Int) throws -> [Record] {
        try queue.read { db in try Self.records(db, sql: "kind != 'gap'", arguments: [], limit: limit) }
    }
}
