import Foundation

/// Host 每次就绪之后要做一遍的同步（docs/host-client-architecture.md §8.8）：设置镜像、助手授权、接管后的凭据导入等。
///
/// 这些步骤都是幂等的。监管器报告 Host 就绪（`hostReady()`，含崩溃重启之后）时每一步各自从头开始，失败按指数退避重试，
/// 直到成功、Host 再次离开（`hostGone()`）或停止；步骤之间互不等待，一步一直失败不耽误其他步骤。不在主线程上等待，
/// 不阻塞界面与采集。外部启动的 Host 没有就绪信号：App 启动时调用一次 `hostReady()`，失败同样重试到成功。
///
/// `rerun(_:)` 在设置改动之后重做一步（例如保存助手设置之后同步授权）：Host 不在时不做，等下一次就绪。
public actor HostReadySync {
    public struct Step: Sendable {
        public let name: String
        public let run: @Sendable () async throws -> Void

        public init(name: String, run: @escaping @Sendable () async throws -> Void) {
            self.name = name
            self.run = run
        }
    }

    public struct Options: Sendable {
        public var initialBackoff: TimeInterval = 1
        public var maxBackoff: TimeInterval = 60

        public init() {}
    }

    /// 一步失败：步骤名、第几次失败、错误、多久之后重试。调用方记日志（只记错误类型）。
    public typealias FailureReport = @Sendable (_ step: String, _ attempt: Int, _ error: any Error, _ retryIn: TimeInterval) -> Void

    private let steps: [Step]
    private let options: Options
    private let report: FailureReport

    private var ready = false
    private var running: [String: (id: Int, task: Task<Void, Never>)] = [:]
    private var nextId = 0
    /// 每一步成功完成的次数（诊断与测试）。
    public private(set) var completions: [String: Int] = [:]

    public init(steps: [Step], options: Options = Options(), report: @escaping FailureReport = HostReadySync.ignore) {
        self.steps = steps
        self.options = options
        self.report = report
    }

    /// 默认的失败报告：不做任何事。
    public static func ignore(_ step: String, _ attempt: Int, _ error: any Error, _ retryIn: TimeInterval) {}

    /// Host 就绪：全部步骤从头做一遍（进行中的先取消）。
    public func hostReady() {
        ready = true
        for step in steps { start(step) }
    }

    /// Host 不在了（重启中、失败、停止）：取消进行中的步骤与重试，等下一次就绪。
    public func hostGone() {
        ready = false
        cancelAll()
    }

    /// 重做一步（设置改动之后）。Host 不在时什么都不做：下一次就绪时会做。
    public func rerun(_ name: String) {
        guard ready, let step = steps.first(where: { $0.name == name }) else { return }
        start(step)
    }

    public func stop() {
        ready = false
        cancelAll()
    }

    /// 等进行中的步骤都结束（测试用）。
    public func waitUntilIdle() async {
        // 每个任务结束时自己从 running 里移除（被替换、取消的已经移除）。
        while let entry = running.values.first {
            await entry.task.value
        }
    }

    private func cancelAll() {
        for entry in running.values { entry.task.cancel() }
        running.removeAll()
    }

    private func start(_ step: Step) {
        running[step.name]?.task.cancel()
        nextId += 1
        let id = nextId
        let options = options, report = report
        let task = Task {
            let succeeded = await Self.runUntilSuccess(step, options: options, report: report)
            self.finished(step.name, id: id, succeeded: succeeded)
        }
        running[step.name] = (id, task)
    }

    /// 做一步，失败按退避重试；成功返回 true，被取消返回 false。
    private static func runUntilSuccess(_ step: Step, options: Options, report: FailureReport) async -> Bool {
        var attempt = 0
        while !Task.isCancelled {
            let failure = await attemptOnce(step)
            guard let failure else { return !Task.isCancelled }
            if Task.isCancelled || failure is CancellationError { return false }
            attempt += 1
            let delay = min(options.maxBackoff, options.initialBackoff * pow(2, Double(min(attempt - 1, 20))))
            report(step.name, attempt, failure, delay)
            guard await pause(delay) else { return false }
        }
        return false
    }

    private static func attemptOnce(_ step: Step) async -> (any Error)? {
        do {
            try await step.run()
            return nil
        } catch {
            return error
        }
    }

    /// 等待；被取消时返回 false。直接调用 `Task.sleep`，不经存起来的闭包：当前工具链（Swift 6.4）下，经 actor 里存着的
    /// 异步闭包等待、等待被取消时，进程会在 `swift_task_dealloc` 里崩溃（"freed pointer was not the last allocation"，
    /// 2026-12-17 实测；与 `NativeLoopExecutor.sleep` 记录的是同一类问题）。
    private static func pause(_ seconds: TimeInterval) async -> Bool {
        do {
            try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1e9))
            return true
        } catch {
            return false
        }
    }

    private func finished(_ name: String, id: Int, succeeded: Bool) {
        if succeeded { completions[name, default: 0] += 1 }
        if running[name]?.id == id { running.removeValue(forKey: name) }
    }
}
