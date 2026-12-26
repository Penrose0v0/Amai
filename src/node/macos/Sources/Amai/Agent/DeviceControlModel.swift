import enum AmaiCore.AmaiLog
import AmaiDeviceControl
import AmaiHubClient
import AmaiPerception
import Foundation
import Observation

/// 设备操控里用户的一侧（ADR-0031）：这台 Mac 允不允许被操作、哪个 Agent 能在哪台设备上做什么，以及等待批准的操作。
///
/// 三道关都在用户手里：每台设备自己的开关（缺省关）、按 Agent × 设备 × 能力的授权（缺省没有）、逐次的批准。
@MainActor
@Observable
final class DeviceControlModel {
    struct Environment {
        var client: HubClient
        var live: LiveContextReader?
        var defaults = UserDefaults.standard
        /// 执行键盘操作之前：聊天面板要让出键盘，不是用户点了别处。
        var willYieldKeyboard: @MainActor () -> Void
    }

    private static let key = "amai.deviceControl"
    private let env: Environment
    private let log = AmaiLog.logger("device-control")

    /// 这台 Mac 上的开关。
    private(set) var isAllowedHere: Bool
    private(set) var nodeState = DeviceControlNode.State.stopped
    @ObservationIgnored private var node: DeviceControlNode?

    /// 等待批准的操作，从旧到新。
    private(set) var approvals: [HubDeviceApproval] = []
    /// 用户选过"一段时间内允许"、还没到期的。
    private(set) var leases: [HubDeviceLease] = []
    @ObservationIgnored private var watching: Task<Void, Never>?
    @ObservationIgnored private var pause: Task<Void, Never>?

    /// 授权与现在连着的设备；nil：还没有读到，或 Hub 的版本还没有设备操控。
    private(set) var control: HubDeviceControlState?
    private(set) var problem: String?

    init(env: Environment) {
        self.env = env
        isAllowedHere = env.defaults.bool(forKey: Self.key)
    }

    // MARK: 生命周期

    func start() {
        if isAllowedHere { startNode() }
        guard watching == nil else { return }
        watching = Task { [weak self] in await self?.watchApprovals() }
    }

    func stop() async {
        watching?.cancel()
        watching = nil
        await stopNode()
    }

    /// Hub 刚就绪、刚从睡眠中醒来：不等退避。
    func retryNow() {
        pause?.cancel()
        if let node { Task { await node.retryNow() } }
    }

    // MARK: 这台 Mac

    func setAllowedHere(_ allowed: Bool) {
        guard allowed != isAllowedHere else { return }
        isAllowedHere = allowed
        env.defaults.set(allowed, forKey: Self.key)
        if allowed { startNode() } else { Task { await stopNode() } }
    }

    private func startNode() {
        guard node == nil, let live = env.live else { return }
        let node = DeviceControlNode(
            transport: HubDeviceControlTransport(client: env.client),
            device: MacDevice(
                live: live, ownWindows: OwnWindows(willYieldKeyboard: env.willYieldKeyboard), screenIsSynthetic: VerifyScreen.file != nil
            )
        ) { [weak self] state in
            Task { @MainActor in self?.nodeState = state }
        }
        self.node = node
        Task { await node.start() }
    }

    private func stopNode() async {
        guard let node else { return }
        self.node = nil
        await node.stop()
    }

    // MARK: 批准

    /// 一直看着等待批准的操作：看着的时候 Hub 才会来问，断开了就按拒绝处理。
    private func watchApprovals() async {
        var failures = 0
        while !Task.isCancelled {
            do {
                for try await update in env.client.watchDeviceApprovals() {
                    failures = 0
                    approvals = update.approvals
                    leases = update.leases
                }
            } catch {
                log.info("watching approvals ended: \(String(describing: type(of: error)), privacy: .public)")
            }
            approvals = []
            leases = []
            let seconds = [1, 2, 5, 10, 30][min(failures, 4)]
            failures += 1
            let pause = Task { _ = try? await Task.sleep(for: .seconds(seconds)) }
            self.pause = pause
            await withTaskCancellationHandler { await pause.value } onCancel: { pause.cancel() }
        }
    }

    /// 抛出错误时 Hub 没有收到决定；它等不到就会拒绝。
    func decide(_ approval: HubDeviceApproval, _ decision: HubDeviceDecision) async throws {
        try await env.client.decideDeviceApproval(approval.id, decision)
        approvals.removeAll { $0.id == approval.id }
    }

    /// 收回"一段时间内允许"：之后又要逐次批准，正在执行的一并中止。
    func stop(_ lease: HubDeviceLease) async {
        await change { try await $0.setDeviceGrant(principal: lease.principal, device: lease.deviceId, lease.capability, .ask) }
    }

    // MARK: 授权

    func load() async {
        do {
            control = try await env.client.deviceControl()
        } catch let error as HubCallError where error.code == .unimplemented {
            control = nil
        } catch {
            // 连不上时保留上一次读到的。
        }
    }

    func set(_ mode: HubDeviceGrantMode?, _ capability: HubDeviceCapability, principal: String, device: String) async {
        await change { try await $0.setDeviceGrant(principal: principal, device: device, capability, mode) }
    }

    private func change(_ body: (HubClient) async throws -> Void) async {
        problem = nil
        do { try await body(env.client) } catch { problem = String(localized: "操作没有完成，请重试。") }
        await load()
    }
}
