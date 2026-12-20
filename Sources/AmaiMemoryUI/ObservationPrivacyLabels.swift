import AmaiCore
import AmaiModels
import SwiftUI

/// 隐私等级、等级由来与错误在界面上的写法。感知数据窗口与隐私设置页共用同一套文案，等级的名称与说明只在这里出现。
///
/// 等级按 0–4 的整数处理（L0 Low / L1 Moderate / L2 High / L3 Very high / L4 Protected，分类标准 p6），nil 是未分类。
/// 界面从不假设 `PrivacyLevel` 有哪些取值：可选的等级取自 `PrivacyLevel.allCases`，名称与说明按整数查这里的表。
/// 存储层给 `PrivacyLevel` 加上取值 4 之后，L4 会自动出现在所有调整等级的菜单里，这里不需要改。
enum PrivacyLabels {
    /// 外部 Agent 与助手的等级上限最高到 L2；L3、L4 与未分类的内容不对它们开放。
    static let agentCeiling = 2
    /// 外部 Agent 的默认上限。高于它（即 L2）需要用户单独确认。
    static let agentDefaultCeiling = 1
    /// 绝不发送给云端模型的等级。
    static let onDeviceOnly = 4
    /// 界面认识的全部等级。
    static let knownLevels = 0...4

    /// 等级的名称；nil 是"未分类"。
    static func name(rawValue: Int?) -> String {
        switch rawValue {
        case 0: String(localized: "L0 低")
        case 1: String(localized: "L1 中")
        case 2: String(localized: "L2 高")
        case 3: String(localized: "L3 极高")
        case 4: String(localized: "L4 受保护")
        case nil: String(localized: "未分类")
        // 界面还不认识的等级：照实显示编号，不猜它的含义。
        case let other?: "L\(other)"
        }
    }

    static func name(_ level: PrivacyLevel?) -> String { name(rawValue: level?.rawValue) }

    /// 这个等级的内容会开放给谁。
    /// 所有等级共同的一点写在 `engineNote`：Amai 自己的记忆生成会处理除 L4 以外的全部内容。
    static func audience(rawValue: Int?) -> String {
        switch rawValue {
        case 0: String(localized: "低敏感：泄露后几乎不会造成伤害，例如偏好、常用工具、自己工作的主题和进度，以及不涉及具体某个人的一般内容。助手和外部 Agent 获得授权后可以读取。")
        case 1: String(localized: "中敏感：可能造成有限、可以挽回的伤害，例如姓名、联系方式、所属机构、带时间地点的日程、普通的身体状态。助手和外部 Agent 获得授权后可以读取，这是默认的上限。")
        case 2: String(localized: "高敏感：可能造成严重伤害，例如医疗信息、具体的财务数字、住址、求职与机密信息。助手和外部 Agent 需要你另外确认之后才能读取。")
        case 3: String(localized: "极高敏感：可能造成严重且难以挽回的伤害，例如心理健康、性取向、法律与刑事事务。不会开放给助手或任何外部 Agent，也不能授权。")
        case 4: String(localized: "绝不发送给云端模型，也不会开放给助手或任何外部 Agent，只在这台 Mac 上处理。")
        case nil: String(localized: "内容刚保存时都是未分类的，等级由 Amai 的记忆模型标上。在那之前不会开放给助手和外部 Agent。")
        default: String(localized: "不会开放给助手或任何外部 Agent。")
        }
    }

    static func audience(_ level: PrivacyLevel?) -> String { audience(rawValue: level?.rawValue) }

    /// 记忆生成引擎与等级的关系，各处说明共用。
    static var engineNote: String {
        String(localized: "Amai 自己的记忆生成（本机模型，或你选定的云端模型）会处理除 L4 以外的全部内容，包括未分类的内容。")
    }

    /// 未分类不是异常：这句话用来说明它意味着什么。
    static var unclassifiedNote: String {
        String(localized: "未分类是内容刚保存时的正常状态：它不会开放给助手和外部 Agent（MCP 客户端等），Amai 自己的记忆生成会处理它，并在整理时标上等级。")
    }

    static func color(rawValue: Int?) -> Color {
        switch rawValue {
        case 0: .green
        case 1: .blue
        case 2: .orange
        case 3: .red
        case 4: .purple
        default: .gray
        }
    }

    /// 等级的由来：用户设定、由模型分类（`auto:llm:<模型>`）、本地规则（`auto:rules-…`）分开显示。
    /// 未分类而且没有可说的由来时返回 nil——那是内容刚入库时的常态，不需要标注。
    static func basis(_ basis: PrivacyBasis?, level: PrivacyLevel?) -> String? {
        switch basis {
        case .user:
            return String(localized: "用户设定")
        case .auto(let version):
            if version.hasPrefix("llm:") {
                return level == nil ? String(localized: "模型未能判断") : String(localized: "由模型分类")
            }
            guard level != nil else { return nil }
            return version.hasPrefix("rules") ? String(localized: "本地规则") : String(localized: "自动分类")
        case .rule:
            return String(localized: "预设规则")
        case .inherited:
            return String(localized: "继承自来源")
        case nil:
            return nil
        }
    }

    /// 给出这个等级的模型（`auto:llm:<模型>` 里的模型名），用作由来的补充说明。
    static func classifyingModel(_ basis: PrivacyBasis?) -> String? {
        guard case .auto(let version) = basis, version.hasPrefix("llm:") else { return nil }
        let model = version.dropFirst(4)
        return model.isEmpty ? nil : String(model)
    }

    /// 用户可以设定的等级，从低到高：存储层支持的全部等级。
    static var assignable: [PrivacyLevel] { PrivacyLevel.allCases }

    /// 可以授予外部 Agent 与助手的等级上限。
    static var grantable: [PrivacyLevel] { PrivacyLevel.allCases.filter { $0.rawValue <= agentCeiling } }
}

/// 主数据库不可用的两种情况：界面要分开呈现，都不能表现成"没有数据"。
public enum ObservationStoreUnavailable: Error, Equatable, Sendable {
    /// 配置里关闭了感知数据的保存，App 没有打开数据库。
    case disabled
    /// 数据库打不开。原文件原样保留。
    case unusable
}

/// 呈现给用户的错误。不带底层错误的描述：那里面可能有查询语句与内容。
public enum ObservationUIError: Error, Equatable, Sendable {
    case storeDisabled
    case storeUnusable
    case accessDenied
    /// 其余错误；只保留错误类型的名字，便于反馈问题。
    case failed(String)

    public init(_ error: any Error) {
        switch error {
        case let known as ObservationUIError: self = known
        case ObservationStoreUnavailable.disabled: self = .storeDisabled
        case ObservationStoreUnavailable.unusable, StoreError.unusable: self = .storeUnusable
        case StoreError.accessDenied: self = .accessDenied
        default: self = .failed(String(describing: type(of: error)))
        }
    }

    public var message: String {
        switch self {
        case .storeDisabled:
            String(localized: "屏幕记录的保存已在配置文件中关闭。")
        case .storeUnusable:
            String(localized: "屏幕记录的数据文件无法打开。原文件已原样保留，没有被删除或重建。")
        case .accessDenied:
            String(localized: "没有读取这些数据的授权。")
        case .failed(let kind):
            String(localized: "操作没有完成（\(kind)）。")
        }
    }
}

// MARK: - 小组件

/// 等级标签：颜色加文字，不只靠颜色区分。未分类用中性的灰色，不做成警示。
struct PrivacyLevelBadge: View {
    let rawValue: Int?

    init(level: PrivacyLevel?) {
        rawValue = level?.rawValue
    }

    init(rawValue: Int?) {
        self.rawValue = rawValue
    }

    var body: some View {
        Text(PrivacyLabels.name(rawValue: rawValue))
            .font(.caption.weight(.medium))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .foregroundStyle(PrivacyLabels.color(rawValue: rawValue))
            .background(PrivacyLabels.color(rawValue: rawValue).opacity(0.14), in: Capsule())
    }
}

/// 调整等级的菜单：显示当前等级，选一个新的等级立即生效。
struct PrivacyLevelMenu: View {
    let level: PrivacyLevel?
    let disabled: Bool
    let onSelect: (PrivacyLevel) -> Void

    var body: some View {
        Menu {
            ForEach(PrivacyLabels.assignable, id: \.self) { candidate in
                Button {
                    onSelect(candidate)
                } label: {
                    if candidate == level {
                        Label(PrivacyLabels.name(candidate), systemImage: "checkmark")
                    } else {
                        Text(PrivacyLabels.name(candidate))
                    }
                }
            }
        } label: {
            PrivacyLevelBadge(level: level)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .disabled(disabled)
        .help(PrivacyLabels.audience(level))
    }
}

/// 各个等级与"未分类"各自意味着什么。
struct PrivacyLevelLegend: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("隐私等级").font(.headline)
            ForEach(Array(PrivacyLabels.knownLevels), id: \.self) { rawValue in
                row(rawValue)
            }
            row(nil)
            Divider()
            Text(PrivacyLabels.engineNote)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            Text("等级只决定内容最多可以开放给谁；助手和外部 Agent 只读得到你授权的范围里、不超过上限的内容。")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(width: 400, alignment: .leading)
    }

    private func row(_ rawValue: Int?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            PrivacyLevelBadge(rawValue: rawValue)
            Text(PrivacyLabels.audience(rawValue: rawValue))
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
