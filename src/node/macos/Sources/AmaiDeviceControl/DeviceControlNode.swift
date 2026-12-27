import AmaiCore
import AmaiHubClient
import AmaiProtocol
import Foundation

/// 在这台设备上执行操作的一方。`MacDevice` 是正式的实现，测试用假的。
public protocol DeviceOperating: Sendable {
    /// 现在做得到的事；缺少系统权限的不列出。次序固定。
    func capabilities() -> [Amai_V1_DeviceCapability]
    /// 运行命令所用的 shell。
    var shell: String { get }
    /// 执行一个操作，总要给出结果。所在的 Task 被取消时尽快中止，返回值随后丢弃。
    func perform(_ operation: Amai_V1_DeviceOperation) async -> Amai_V1_CompleteRequest.OneOf_Outcome
}

/// 与 Hub 之间的两个调用（`DeviceControlService` 的设备一侧）。
public protocol DeviceControlTransport: Sendable {
    func attach(_ request: Amai_V1_AttachRequest) -> AsyncThrowingStream<Amai_V1_AttachResponse, any Error>
    func complete(_ request: Amai_V1_CompleteRequest) async throws
}

public struct HubDeviceControlTransport: DeviceControlTransport {
    let client: HubClient

    public init(client: HubClient) {
        self.client = client
    }

    public func attach(_ request: Amai_V1_AttachRequest) -> AsyncThrowingStream<Amai_V1_AttachResponse, any Error> {
        client.serverStream("amai.v1.DeviceControlService/Attach", request)
    }

    public func complete(_ request: Amai_V1_CompleteRequest) async throws {
        let _: Amai_V1_CompleteResponse = try await client.unary("amai.v1.DeviceControlService/Complete", request)
    }
}

/// 设备操控的设备一侧（ADR-0031）：连上 Hub，一直等着；收到操作就执行，把结果交回去。
///
/// - 只在用户打开了这台设备上的开关之后才 `start()`，这是三道关里的第一道；
/// - 连接断开时中止还在执行的操作，结果不再交回（Hub 已经告诉 Agent "不知道有没有完成"）；
/// - 不重做任何操作：同一个标识只执行一次。
public actor DeviceControlNode {
    public enum State: Sendable, Equatable {
        case stopped
        /// 正在连接，或在等着重试。
        case connecting
        case attached
    }

    public struct Timing: Sendable {
        /// 这么久没有收到任何消息，就当连接已经断了（契约：至少每 20 秒有一条）。
        public var silence: Duration = .seconds(60)
        /// 多久看一次：连接还有没有消息、能力有没有变化。
        public var check: Duration = .seconds(10)
        /// 连续失败时每次等多久再连。
        public var backoff: [Duration] = [.seconds(1), .seconds(2), .seconds(5), .seconds(10), .seconds(30)]

        public init() {}
    }

    /// 一次连接是怎么结束的。
    private enum Ending: Sendable {
        /// 能力变了，要用新的重新连。
        case outdated
        /// 这台设备的另一个连接顶替了它。
        case replaced
        case lost
    }

    private let transport: any DeviceControlTransport
    private let device: any DeviceOperating
    private let timing: Timing
    private let onChange: @Sendable (State) -> Void
    private let log = AmaiLog.logger("device-control")

    private var loop: Task<Void, Never>?
    private var pause: Task<Void, Never>?
    private var running: [String: Task<Void, Never>] = [:]
    /// 系统睡眠期间也在走的时钟：醒来之后立即发现连接早就断了。
    private var lastHeard = ContinuousClock.now
    private var heard = false
    public private(set) var state: State = .stopped

    public init(
        transport: any DeviceControlTransport, device: any DeviceOperating, timing: Timing = Timing(),
        onChange: @escaping @Sendable (State) -> Void = { _ in }
    ) {
        self.transport = transport
        self.device = device
        self.timing = timing
        self.onChange = onChange
    }

    public func start() {
        guard loop == nil else { return }
        loop = Task { await self.run() }
    }

    /// 断开，并等还在执行的操作中止（命令的进程已经结束）之后返回。
    public func stop() async {
        guard let loop else { return }
        loop.cancel()
        pause?.cancel()
        await loop.value
        self.loop = nil
    }

    /// 不等退避，现在就重试（Hub 刚就绪、刚从睡眠中醒来）。已经连着时什么也不做。
    public func retryNow() {
        pause?.cancel()
    }

    private func run() async {
        var failures = 0
        while !Task.isCancelled {
            set(.connecting)
            heard = false
            let ending = await attachOnce()
            await abortRunning()
            guard !Task.isCancelled else { break }
            if heard { failures = 0 }
            switch ending {
            case .outdated: continue
            case .replaced: failures = timing.backoff.count - 1
            case .lost: break
            }
            set(.connecting)
            await wait(timing.backoff[min(failures, timing.backoff.count - 1)])
            failures += 1
        }
        set(.stopped)
    }

    private func set(_ new: State) {
        guard state != new else { return }
        state = new
        log.info("device control: \(String(describing: new), privacy: .public)")
        onChange(new)
    }

    private func wait(_ duration: Duration) async {
        let pause = Task { _ = try? await Deadline.sleep(for: duration) }
        self.pause = pause
        await withTaskCancellationHandler { await pause.value } onCancel: { pause.cancel() }
        self.pause = nil
    }

    // MARK: 一次连接

    private func attachOnce() async -> Ending {
        let able = device.capabilities()
        var request = Amai_V1_AttachRequest()
        request.capabilities = able
        request.shell = able.contains(.command) ? device.shell : ""
        let stream = transport.attach(request)
        lastHeard = .now
        return await withTaskGroup(of: Ending.self) { group in
            group.addTask { await self.listen(to: stream) }
            group.addTask { await self.watch(attachedWith: able) }
            let ending = await group.next() ?? .lost
            group.cancelAll()
            return ending
        }
    }

    private func listen(to stream: AsyncThrowingStream<Amai_V1_AttachResponse, any Error>) async -> Ending {
        do {
            for try await message in stream { receive(message) }
        } catch let error as HubCallError where error.code == .aborted {
            return .replaced
        } catch {
            log.info("device control connection ended: \(String(describing: type(of: error)), privacy: .public)")
        }
        return .lost
    }

    /// 连接是不是还活着、能力是不是还和连上时一样。被取消时返回。
    private func watch(attachedWith able: [Amai_V1_DeviceCapability]) async -> Ending {
        while (try? await Deadline.sleep(for: timing.check)) != nil {
            if ContinuousClock.now - lastHeard > timing.silence { return .lost }
            // 正在执行操作时不换连接：换连接会中止它们。
            if running.isEmpty, device.capabilities() != able { return .outdated }
        }
        return .lost
    }

    private func receive(_ message: Amai_V1_AttachResponse) {
        lastHeard = .now
        heard = true
        set(.attached)
        switch message.event {
        case .operation(let operation): begin(operation)
        case .cancelOperationID(let id): running[id]?.cancel()
        case .keepAlive, nil: break
        }
    }

    // MARK: 操作

    private func begin(_ operation: Amai_V1_DeviceOperation) {
        let id = operation.id
        guard running[id] == nil else { return }
        log.info("device operation \(Self.kind(operation), privacy: .public) started")
        running[id] = Task {
            let outcome = await self.device.perform(operation)
            if !Task.isCancelled {
                var request = Amai_V1_CompleteRequest()
                request.operationID = id
                request.outcome = outcome
                do {
                    try await self.transport.complete(request)
                } catch {
                    // Hub 已经不等它了（取消、超时），或连接断了：结果丢弃，不重做也不重交。
                    self.log.info("device operation result not delivered: \(String(describing: type(of: error)), privacy: .public)")
                }
            }
            self.running[id] = nil
        }
    }

    private func abortRunning() async {
        let tasks = Array(running.values)
        tasks.forEach { $0.cancel() }
        for task in tasks { await task.value }
    }

    /// 操作的种类。日志里只有它，没有命令、路径与文字。
    static func kind(_ operation: Amai_V1_DeviceOperation) -> String {
        switch operation.action {
        case .readContext: "read_context"
        case .readScreen: "read_screen"
        case .open: "open"
        case .run: "run"
        case .input: "input"
        case nil: "unknown"
        }
    }
}
