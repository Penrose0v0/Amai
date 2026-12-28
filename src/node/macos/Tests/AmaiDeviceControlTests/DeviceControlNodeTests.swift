@testable import AmaiDeviceControl
import AmaiHubClient
import AmaiProtocol
import Foundation
import os
import Testing

/// 假的 Hub：记下每次连接与交回的结果，由测试决定何时推送、何时断开。
final class FakeHub: DeviceControlTransport, @unchecked Sendable {
    typealias Stream = AsyncThrowingStream<Amai_V1_AttachResponse, any Error>
    struct State {
        var attached: [Amai_V1_AttachRequest] = []
        var streams: [Stream.Continuation] = []
        var closed = 0
        var completed: [Amai_V1_CompleteRequest] = []
        var refuses = false
    }
    private let lock = OSAllocatedUnfairLock(uncheckedState: State())
    var state: State { lock.withLockUnchecked { $0 } }
    func change(_ body: (inout State) -> Void) { lock.withLockUnchecked { body(&$0) } }

    func attach(_ request: Amai_V1_AttachRequest) -> Stream {
        Stream { continuation in
            continuation.onTermination = { [weak self] _ in self?.change { $0.closed += 1 } }
            change { state in
                state.attached.append(request)
                state.streams.append(continuation)
            }
            if state.refuses {
                continuation.finish(throwing: HubTransportError.connectionFailed("refused"))
            } else {
                continuation.yield(.with { $0.keepAlive = .init() })
            }
        }
    }

    func complete(_ request: Amai_V1_CompleteRequest) async throws { change { $0.completed.append(request) } }

    func send(_ make: (inout Amai_V1_AttachResponse) -> Void) { state.streams.last?.yield(.with(make)) }
    func operation(_ id: String, command: String = "") {
        send { $0.operation = .with { $0.id = id; $0.run = .with { $0.command = command } } }
    }
}

/// 假的设备：每个操作等到测试放行或被取消。
final class FakeDevice: DeviceOperating, @unchecked Sendable {
    struct State {
        var able: [Amai_V1_DeviceCapability] = [.open, .command]
        var started: [String] = []
        var aborted: [String] = []
        var released: Set<String> = []
    }
    private let lock = OSAllocatedUnfairLock(uncheckedState: State())
    var state: State { lock.withLockUnchecked { $0 } }
    func change(_ body: (inout State) -> Void) { lock.withLockUnchecked { body(&$0) } }

    var shell: String { "zsh" }
    func capabilities() -> [Amai_V1_DeviceCapability] { state.able }
    func perform(_ operation: Amai_V1_DeviceOperation) async -> Amai_V1_CompleteRequest.OneOf_Outcome {
        change { $0.started.append(operation.id) }
        while !state.released.contains(operation.id) {
            guard !Task.isCancelled else {
                change { $0.aborted.append(operation.id) }
                break
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return .run(.with { $0.exitCode = 0 })
    }
}

@Suite("staying attached to the hub")
struct DeviceControlNodeTests {
    let hub = FakeHub()
    let device = FakeDevice()

    private func node(_ adjust: (inout DeviceControlNode.Timing) -> Void = { _ in }) -> DeviceControlNode {
        var timing = DeviceControlNode.Timing()
        timing.check = .milliseconds(20)
        timing.silence = .seconds(30)
        timing.backoff = [.milliseconds(10), .milliseconds(20)]
        adjust(&timing)
        return DeviceControlNode(transport: hub, device: device, timing: timing)
    }

    private func eventually(_ what: String, sourceLocation: SourceLocation = #_sourceLocation, _ condition: () async -> Bool) async {
        for _ in 0..<1000 {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("never happened: \(what)", sourceLocation: sourceLocation)
    }

    @Test("operations are done once, side by side, and their results handed back")
    func operations() async throws {
        let node = node()
        #expect(await node.state == .stopped)
        await node.start()
        await node.start()
        await eventually("attached") { await node.state == .attached }
        #expect(hub.state.attached.count == 1 && hub.state.attached[0].capabilities == [.open, .command] && hub.state.attached[0].shell == "zsh")

        hub.operation("a")
        hub.operation("b")
        hub.operation("a")
        await eventually("both started") { device.state.started.count == 2 }
        device.change { $0.released = ["b"] }
        await eventually("b handed back") { hub.state.completed.map(\.operationID) == ["b"] }
        #expect(hub.state.completed[0].run.exitCode == 0)
        device.change { $0.released = ["a", "b"] }
        await eventually("a handed back") { hub.state.completed.count == 2 }
        #expect(Set(device.state.started) == ["a", "b"] && device.state.started.count == 2)
        await node.stop()
        #expect(await node.state == .stopped)
        #expect(hub.state.closed == 1)
    }

    @Test("a cancelled operation is aborted and its result dropped")
    func cancellation() async throws {
        let node = node()
        await node.start()
        await eventually("attached") { await node.state == .attached }
        hub.operation("a")
        hub.operation("b")
        await eventually("started") { device.state.started.count == 2 }
        hub.send { $0.cancelOperationID = "a" }
        hub.send { $0.cancelOperationID = "unknown" }
        await eventually("aborted") { device.state.aborted == ["a"] }
        device.change { $0.released = ["b"] }
        await eventually("b handed back") { hub.state.completed.map(\.operationID) == ["b"] }
        await node.stop()
        #expect(hub.state.completed.map(\.operationID) == ["b"])
    }

    @Test("losing the connection aborts what is running, then it attaches again")
    func reconnecting() async throws {
        let node = node()
        await node.start()
        await eventually("attached") { await node.state == .attached }
        hub.operation("a")
        await eventually("started") { device.state.started == ["a"] }
        hub.state.streams[0].finish(throwing: HubTransportError.closed)
        await eventually("attached again") { hub.state.attached.count == 2 }
        #expect(device.state.aborted == ["a"])
        hub.operation("b")
        device.change { $0.released = ["b"] }
        await eventually("works again") { hub.state.completed.map(\.operationID) == ["b"] }

        // Hub 不在：一直重试，回来就连上。
        hub.change { $0.refuses = true }
        hub.state.streams[1].finish()
        await eventually("retrying") { hub.state.attached.count >= 5 }
        #expect(await node.state == .connecting)
        hub.change { $0.refuses = false }
        await eventually("back") { await node.state == .attached }
        await node.stop()
    }

    @Test("silence counts as a lost connection")
    func silence() async throws {
        let node = node { $0.silence = .milliseconds(200) }
        await node.start()
        await eventually("attached twice") { hub.state.attached.count >= 2 }
        #expect(hub.state.closed >= 1)
        await node.stop()
    }

    @Test("a permission given or taken away is reported by attaching again, but not in the middle of an operation")
    func changedCapabilities() async throws {
        let node = node()
        await node.start()
        await eventually("attached") { await node.state == .attached }
        hub.operation("a")
        await eventually("started") { device.state.started == ["a"] }
        device.change { $0.able = [.view, .open] }
        try await Task.sleep(for: .milliseconds(100))
        #expect(hub.state.attached.count == 1)
        device.change { $0.released = ["a"] }
        await eventually("attached again") { hub.state.attached.count == 2 }
        #expect(hub.state.completed.map(\.operationID) == ["a"])
        #expect(hub.state.attached[1].capabilities == [.view, .open] && hub.state.attached[1].shell.isEmpty)
        await node.stop()
    }

    @Test("after being replaced it waits as long as it ever does, unless told to retry")
    func replaced() async throws {
        let node = node { $0.backoff = [.milliseconds(1), .seconds(60)] }
        await node.start()
        await eventually("attached") { await node.state == .attached }
        hub.state.streams[0].finish(throwing: HubCallError(procedure: "Attach", httpStatus: 200, code: .aborted, message: "replaced"))
        await eventually("waiting") { await node.state == .connecting }
        try await Task.sleep(for: .milliseconds(100))
        #expect(hub.state.attached.count == 1)
        await node.retryNow()
        await eventually("attached again") { hub.state.attached.count == 2 }
        await node.stop()
    }

    @Test("stopping waits until the operations have really ended")
    func stopping() async throws {
        let node = node()
        await node.start()
        await eventually("attached") { await node.state == .attached }
        hub.operation("a")
        await eventually("started") { device.state.started == ["a"] }
        await node.stop()
        #expect(device.state.aborted == ["a"] && hub.state.completed.isEmpty)
        // 可以再打开。
        await node.start()
        await eventually("attached again") { await node.state == .attached }
        await node.stop()
    }
}
