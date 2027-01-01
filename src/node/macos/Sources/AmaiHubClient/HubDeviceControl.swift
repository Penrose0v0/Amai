import AmaiCore
import AmaiProtocol
import Foundation

// 设备操控里用户的一侧（ADR-0031）：哪个 Agent 能在哪台设备上做什么，以及等待批准的操作。执行在 AmaiDeviceControl。

/// 一项可以单独授权的能力。
public enum HubDeviceCapability: String, Sendable, CaseIterable, Codable {
    /// 查看：实时上下文与截图。
    case view
    /// 打开应用、文件与网址。
    case open
    /// 运行命令。只能每次询问。
    case command
    /// 点击、滚动与键盘输入。以查看为前提。
    case input
}

public enum HubDeviceGrantMode: String, Sendable, Codable {
    /// 每次先问用户。
    case ask
    /// 直接执行。
    case allow
    /// 由 Agent 按它在自己那台机器上的权限决定（ADR-0033）。
    case agent
}

public struct HubDeviceGrant: Sendable, Equatable {
    /// external:<名称>。
    public var principal: String
    public var deviceId: String
    public var capability: HubDeviceCapability
    public var mode: HubDeviceGrantMode

    public init(principal: String, deviceId: String, capability: HubDeviceCapability, mode: HubDeviceGrantMode) {
        self.principal = principal
        self.deviceId = deviceId
        self.capability = capability
        self.mode = mode
    }
}

public struct HubDeviceControlState: Sendable, Equatable {
    /// 现在连着、可以操控的设备，以及它现在做得到的事。
    public var attached: [String: Set<HubDeviceCapability>]
    public var grants: [HubDeviceGrant]

    public init(attached: [String: Set<HubDeviceCapability>] = [:], grants: [HubDeviceGrant] = []) {
        self.attached = attached
        self.grants = grants
    }

    public func mode(principal: String, device: String, _ capability: HubDeviceCapability) -> HubDeviceGrantMode? {
        grants.first { $0.principal == principal && $0.deviceId == device && $0.capability == capability }?.mode
    }
}

/// 要用户批准的操作的内容，一字不改。
public enum HubDeviceAction: Sendable, Equatable {
    case readContext
    case readScreen
    /// `target` 是路径或网址；只打开应用时为 nil。`application` 为空表示用默认的应用。
    case open(application: String, target: String?)
    /// `directory` 为空表示主目录。
    case run(command: String, directory: String)
    case click(x: Int, y: Int, right: Bool, count: Int)
    case scroll(x: Int, y: Int, lines: Int)
    case type(String)
    case press(String)
    /// 更新的 Hub 发来的、这个版本不认识的操作：没法如实显示，只能拒绝。
    case unknown
}

extension String {
    /// 用户照着它决定批不批准，不能有看不见的内容：控制字符、改变书写方向的、不显示的都写成 `\u{…}`。换行与制表符保留。
    public var showingHiddenCharacters: String {
        unicodeScalars.reduce(into: "") { out, scalar in
            if scalar.isHidden { out += "\\u{\(String(scalar.value, radix: 16))}" } else { out.unicodeScalars.append(scalar) }
        }
    }
}

extension Unicode.Scalar {
    fileprivate var isHidden: Bool {
        switch properties.generalCategory {
        case .control: self != "\n" && self != "\t"
        case .format, .lineSeparator, .paragraphSeparator, .privateUse, .unassigned: true
        // 变体选择符、填充符。U+FE0F 只是让表情符号显示成彩色，很常见。
        default: properties.isDefaultIgnorableCodePoint && self != "\u{fe0f}"
        }
    }
}

public struct HubDeviceApproval: Sendable, Equatable, Identifiable {
    public var id: String
    public var principal: String
    public var deviceId: String
    public var deviceName: String
    public var action: HubDeviceAction
    public var expiresAt: Date
    /// 可以选"一段时间内允许"时，是这段时间的长度；nil 表示只能逐次批准。
    public var lease: TimeInterval?

    public init(
        id: String, principal: String, deviceId: String, deviceName: String, action: HubDeviceAction, expiresAt: Date, lease: TimeInterval? = nil
    ) {
        self.id = id
        self.principal = principal
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.action = action
        self.expiresAt = expiresAt
        self.lease = lease
    }
}

/// 用户选过"一段时间内允许"、还没到期的一项。
public struct HubDeviceLease: Sendable, Hashable {
    public var principal: String
    public var deviceId: String
    public var deviceName: String
    public var capability: HubDeviceCapability
    public var expiresAt: Date

    public init(principal: String, deviceId: String, deviceName: String, capability: HubDeviceCapability, expiresAt: Date) {
        self.principal = principal
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.capability = capability
        self.expiresAt = expiresAt
    }
}

/// 某一时刻的全部：总是完整的列表。
public struct HubDeviceApprovals: Sendable, Equatable {
    /// 从旧到新。
    public var approvals: [HubDeviceApproval]
    public var leases: [HubDeviceLease]

    public init(approvals: [HubDeviceApproval] = [], leases: [HubDeviceLease] = []) {
        self.approvals = approvals
        self.leases = leases
    }
}

public enum HubDeviceDecision: Sendable, Equatable {
    case deny
    case allowOnce
    case allowForAWhile
}

extension HubClient {
    private static let deviceControl = "amai.v1.DeviceControlService/"

    public func deviceControl() async throws -> HubDeviceControlState {
        let reply: Amai_V1_GetDeviceControlResponse = try await unary(
            Self.deviceControl + "GetDeviceControl", Amai_V1_GetDeviceControlRequest(), timeout: 10
        )
        return HubDeviceControlState(
            attached: Dictionary(
                reply.attached.map { ($0.deviceID, Set($0.capabilities.compactMap(HubDeviceCapability.init))) }, uniquingKeysWith: { $1 }
            ),
            grants: reply.grants.compactMap { grant in
                guard let capability = HubDeviceCapability(grant.capability), let mode = HubDeviceGrantMode(grant.mode) else { return nil }
                return HubDeviceGrant(principal: grant.principal, deviceId: grant.deviceID, capability: capability, mode: mode)
            }
        )
    }

    /// 授予、修改或撤销（`mode` 为 nil）一项能力，立即生效。
    public func setDeviceGrant(principal: String, device: String, _ capability: HubDeviceCapability, _ mode: HubDeviceGrantMode?) async throws {
        var request = Amai_V1_SetDeviceGrantRequest()
        request.grant.principal = principal
        request.grant.deviceID = device
        request.grant.capability = capability.message
        request.grant.mode = switch mode {
        case .ask: .ask
        case .allow: .allow
        case .agent: .agent
        case nil: .unspecified
        }
        let _: Amai_V1_SetDeviceGrantResponse = try await unary(Self.deviceControl + "SetDeviceGrant", request)
    }

    /// 等待批准的操作。流一直开着：连上时先来一份，之后每有变化来一份；没有变化时至少每 20 秒重来一份，
    /// 超过 `silence` 秒没有消息就是连接已经不在了，抛出超时。
    /// 它开着，Hub 才会去问用户；断开了，等待中的一律按拒绝处理。
    public func watchDeviceApprovals(silence: TimeInterval = 60) -> AsyncThrowingStream<HubDeviceApprovals, any Error> {
        let procedure = Self.deviceControl + "WatchApprovals"
        let replies: AsyncThrowingStream<Amai_V1_WatchApprovalsResponse, any Error> = serverStream(procedure, Amai_V1_WatchApprovalsRequest())
        return AsyncThrowingStream { continuation in
            let task = Task {
                func watchdog() -> OneShotTimer {
                    OneShotTimer(after: silence) { continuation.finish(throwing: HubTransportError.timedOut(procedure: procedure, seconds: silence)) }
                }
                var timer = watchdog()
                defer { timer.cancel() }
                do {
                    for try await reply in replies {
                        timer.cancel()
                        timer = watchdog()
                        continuation.yield(HubDeviceApprovals(reply))
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// 已经有了结果（别的设备先答了、超时、Agent 不再等）也算办完：不报错。
    public func decideDeviceApproval(_ id: String, _ decision: HubDeviceDecision) async throws {
        var request = Amai_V1_DecideApprovalRequest()
        request.approvalID = id
        request.decision = switch decision {
        case .deny: .deny
        case .allowOnce: .allowOnce
        case .allowForAWhile: .allowForAWhile
        }
        do {
            let _: Amai_V1_DecideApprovalResponse = try await unary(Self.deviceControl + "DecideApproval", request, timeout: 10)
        } catch let error as HubCallError where error.code == .notFound {
            return
        }
    }
}

// MARK: 契约的转换

extension HubDeviceCapability {
    init?(_ message: Amai_V1_DeviceCapability) {
        switch message {
        case .view: self = .view
        case .open: self = .open
        case .command: self = .command
        case .input: self = .input
        case .unspecified, .UNRECOGNIZED: return nil
        }
    }

    var message: Amai_V1_DeviceCapability {
        switch self {
        case .view: .view
        case .open: .open
        case .command: .command
        case .input: .input
        }
    }
}

extension HubDeviceGrantMode {
    init?(_ message: Amai_V1_DeviceGrantMode) {
        switch message {
        case .ask: self = .ask
        case .allow: self = .allow
        case .agent: self = .agent
        case .unspecified, .UNRECOGNIZED: return nil
        }
    }
}

extension HubDeviceApprovals {
    init(_ message: Amai_V1_WatchApprovalsResponse) {
        self.init(
            approvals: message.approvals.map {
                HubDeviceApproval(
                    id: $0.id, principal: $0.principal, deviceId: $0.deviceID, deviceName: $0.deviceName, action: HubDeviceAction($0.operation),
                    expiresAt: $0.expireTime.date, lease: $0.leaseSeconds > 0 ? TimeInterval($0.leaseSeconds) : nil
                )
            },
            leases: message.leases.compactMap { lease in
                HubDeviceCapability(lease.capability).map {
                    HubDeviceLease(
                        principal: lease.principal, deviceId: lease.deviceID, deviceName: lease.deviceName, capability: $0, expiresAt: lease.expireTime.date
                    )
                }
            }
        )
    }
}

extension HubDeviceAction {
    init(_ operation: Amai_V1_DeviceOperation) {
        // 契约以后加的字段，旧版本会保留在 unknownFields 里：有它们就说明显示不全，不能让用户批准看不到的内容。
        guard operation.unknownFields.data.isEmpty else {
            self = .unknown
            return
        }
        switch operation.action {
        case .readContext: self = .readContext
        case .readScreen: self = .readScreen
        case .open(let action) where action.unknownFields.data.isEmpty:
            switch action.target {
            case .path(let path): self = .open(application: action.application, target: path)
            case .url(let url): self = .open(application: action.application, target: url)
            case nil: self = .open(application: action.application, target: nil)
            }
        case .run(let action) where action.unknownFields.data.isEmpty:
            self = .run(command: action.command, directory: action.workingDirectory)
        case .input(let action) where action.unknownFields.data.isEmpty:
            switch action.input {
            case .click(let click): self = .click(x: Int(click.x), y: Int(click.y), right: click.button == .right, count: max(1, Int(click.count)))
            case .scroll(let scroll): self = .scroll(x: Int(scroll.x), y: Int(scroll.y), lines: Int(scroll.deltaY))
            case .type(let type): self = .type(type.text)
            case .key(let key): self = .press(key.keys)
            case nil: self = .unknown
            }
        default: self = .unknown
        }
    }
}
