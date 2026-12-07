import Foundation

/// 三层数据（感知数据、活动记录、长期记忆）共用的隐私等级（ADR-0015）。与长期记忆的分区相互独立。
///
/// 两件事分开看：
/// - **L4**（`cloudProhibited`）回答"能不能发给云端模型"。由本地规则在入库时检测（凭据相关的内容等），用户也可以手动设。
///   L4 的内容只有用户本人可读：不进任何模型，也不给任何 Agent。
/// - **L0–L3** 回答"哪些下游 Agent 可以读"。这是语义判断，由负责理解数据的模型在生成活动记录与长期记忆时给出，
///   并回写到具体的内容块；用户可以手动调整。
///
/// 没有等级（nil）表示还没有做 L0–L3 的分类。这样的内容**不向下游 Agent 开放**，但 Amai 自己的记忆生成引擎可以处理它
///（它已经通过了本地的 L4 检查）——分类正是由引擎完成的。
public enum PrivacyLevel: Int, Codable, Sendable, Comparable, CaseIterable {
    case shareable = 0
    case personal = 1
    case sensitive = 2
    case restricted = 3
    /// L4：绝不发送给云端模型。
    case cloudProhibited = 4

    public static func < (a: PrivacyLevel, b: PrivacyLevel) -> Bool { a.rawValue < b.rawValue }

    /// 可以授予下游 Agent（MCP 客户端、内置助手）的最高等级：L3 与 L4 不对任何下游 Agent 开放。
    public static let maxDelegated: PrivacyLevel = .sensitive
    /// 下游 Agent 的默认上限。读取 L2 需要用户的额外授权。
    public static let defaultExternalCeiling: PrivacyLevel = .personal
    /// Amai 自己的记忆生成引擎（本机或云端）能读到的最高等级：L4 之外的全部。
    public static let maxEngineReadable: PrivacyLevel = .restricted
    /// 语义分类（由模型或用户给出）的取值范围：L0–L3。L4 只来自本地检测与用户手动设定。
    public static let semanticLevels: ClosedRange<Int> = 0...3
}

/// 等级的由来。用户设定的等级不被自动传播覆盖。
public enum PrivacyBasis: Sendable, Equatable {
    case user
    /// 自动分类；带分类器版本，升级后可以重新分类。
    case auto(version: String)
    /// 从来源继承（派生数据）。
    case inherited
    /// 明确的规则（例如迁移时按分区给初值）。
    case rule(String)

    public var storageValue: String {
        switch self {
        case .user: "user"
        case .auto(let version): "auto:\(version)"
        case .inherited: "inherited"
        case .rule(let name): "rule:\(name)"
        }
    }

    public init?(storageValue: String) {
        if storageValue == "user" { self = .user; return }
        if storageValue == "inherited" { self = .inherited; return }
        if storageValue.hasPrefix("auto:") { self = .auto(version: String(storageValue.dropFirst(5))); return }
        if storageValue.hasPrefix("rule:") { self = .rule(String(storageValue.dropFirst(5))); return }
        return nil
    }
}

/// 读取数据的主体。存储层的每个读取接口都要求传入它，没有默认值：访问权限由后端执行，不依赖调用方自觉（ADR-0015）。
///
/// | 主体 | 能读到 |
/// |---|---|
/// | `owner` | 全部 |
/// | `onDevice`、`cloudEngine`（Amai 自己的引擎） | L4 之外的全部，包括尚未分类的内容 |
/// | `external`（下游 Agent）、`assistant`（内置助手） | 已分类、且等级不超过授权上限的内容（上限最高 L2） |
public enum AccessPrincipal: Sendable, Equatable, Hashable {
    /// 用户本人（应用界面、用户自己运行的命令行）。可读全部数据。
    case owner
    /// Amai 自己在本机运行的模型与任务（本机的记忆生成引擎）。内容不离开设备。
    case onDevice(String)
    /// 用户选定的云端模型，作为 Amai 自己的记忆生成引擎。用户的选择即授权（存储层要求有对应的授权记录）。
    /// 读不到 L4；图像需要单独授权。
    case cloudEngine(String)
    /// 下游 Agent：MCP 客户端等不属于 Amai 自身的使用方。必须按范围授权；读不到未分类、L3、L4 的内容。
    case external(String)
    /// Amai 的内置助手。与下游 Agent 用同一套访问控制（2026-12-07 用户决定）：按范围授权、只读得到已分类且不超过上限的内容，
    /// 上限最高 L2，L2 需要确认。不论助手用本机还是云端模型，都是这一个主体；它不是记忆生成引擎，不继承引擎的权限。
    case assistant

    /// 授权表里的主键。
    public var identifier: String {
        switch self {
        case .owner: "owner"
        case .onDevice(let name): "device:\(name)"
        case .cloudEngine(let name): "engine:\(name)"
        case .external(let name): "external:\(name)"
        case .assistant: "assistant"
        }
    }

    /// 外部的下游 Agent（MCP 客户端等，`external:…`）。
    public var isExternal: Bool {
        if case .external = self { return true }
        return false
    }

    /// 按下游规则访问的主体：外部 Agent 与内置助手。它们必须按范围授权，只读得到已分类、不超过上限（最高 L2）的内容。
    public var isDownstream: Bool {
        switch self {
        case .external, .assistant: true
        case .owner, .onDevice, .cloudEngine: false
        }
    }

    /// 内容可能离开本机。助手可能用云端模型，按会离开处理。
    public var sendsDataOffDevice: Bool {
        switch self {
        case .owner, .onDevice: false
        case .cloudEngine, .external, .assistant: true
        }
    }
}

/// 授权的范围：每个主体在每个范围各有一个等级上限。
public enum AccessScope: Sendable, Equatable, Hashable {
    case observation
    case activity
    /// 长期记忆的一个分区（分区名，如 `work`）。
    case memory(String)
    /// 云端引擎的整体授权（用户选择云端模型作为记忆生成引擎）。不分层：引擎需要读三层数据才能工作。
    case engine

    public var storageValue: String {
        switch self {
        case .engine: "engine"
        case .observation: "observation"
        case .activity: "activity"
        case .memory(let category): "memory:\(category)"
        }
    }

    /// 从授权表里的写法还原；认不出来（包括 `memory:` 后面为空）时为 nil。
    public init?(storageValue: String) {
        switch storageValue {
        case "engine": self = .engine
        case "observation": self = .observation
        case "activity": self = .activity
        default:
            guard storageValue.hasPrefix("memory:"), storageValue.count > 7 else { return nil }
            self = .memory(String(storageValue.dropFirst(7)))
        }
    }
}

// MARK: - 分类

/// 一次分级的结果：等级与它的由来。`level` 为 nil 表示没有等级（未分类）。
public struct PrivacyVerdict: Sendable, Equatable {
    public let level: PrivacyLevel?
    public let basis: PrivacyBasis

    public init(level: PrivacyLevel?, basis: PrivacyBasis) {
        self.level = level
        self.basis = basis
    }
}

/// 一段内容所处的上下文。
public struct PrivacyContext: Sendable, Equatable {
    public let appName: String?
    public let bundleId: String?
    public let windowTitle: String?
    /// 这段内容是否确实属于这个应用。窗口级的面为 true；整块显示器的面为 false——
    /// 那上面的文字可能来自并排的其他窗口、另一块屏幕上的应用、通知横幅，`bundleId` 只是当时的前台应用。
    public let contentBelongsToApp: Bool

    public init(appName: String? = nil, bundleId: String? = nil, windowTitle: String? = nil, contentBelongsToApp: Bool = true) {
        self.appName = appName
        self.bundleId = bundleId
        self.windowTitle = windowTitle
        self.contentBelongsToApp = contentBelongsToApp
    }
}

/// 本地的 L4 检测：这段内容是不是"绝不能发给云端模型"的。在内容入库之前同步完成，不调用任何模型。
///
/// 这是合理的本地保护，不是零漏检的保证：规则认不出来的敏感内容不会被标成 L4。
/// 它不做 L0–L3 的语义分类——那是理解数据的模型的工作。
public protocol CloudProhibitionDetecting: Sendable {
    /// 规则集的版本，写进每个内容块的 `cloud_check`；规则变化时改版本号，旧内容据此重新检查。
    var version: String { get }
    func isCloudProhibited(text: String, in context: PrivacyContext) -> Bool
}

extension PrivacyBasis {
    /// 本地 L4 检测给出的等级的由来。
    public static func cloudCheck(version: String) -> PrivacyBasis { .auto(version: "l4-\(version)") }
    /// 模型在生成活动与记忆时给出的 L0–L3 分类的由来。
    public static func model(_ identifier: String) -> PrivacyBasis { .auto(version: "llm:\(identifier)") }

    /// 这个等级是否来自本地的 L4 检测（重新检查时只改写这一类，不动模型与用户给的等级）。
    public var isCloudCheck: Bool {
        if case .auto(let version) = self { return version.hasPrefix("l4-") }
        return false
    }

    /// 这个等级是否由模型给出。模型只能做首次分类与升级，不能降级（2026-11-27 确认）：降级由用户操作。
    public var isModel: Bool {
        if case .auto(let version) = self { return version.hasPrefix("llm:") }
        return false
    }
}
