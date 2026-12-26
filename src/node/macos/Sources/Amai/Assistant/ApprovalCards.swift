import AmaiAgentClient
import AmaiHubClient
import struct AmaiModels.AssistantAccess
import SwiftUI

/// 等用户决定的一件事：Agent 在它那台机器上要做的，或经 Hub 对某台设备的操作（ADR-0031）。
/// 没有人回答时，两种都按拒绝处理。
struct PendingApproval: Identifiable, Equatable {
    enum Source: Equatable {
        case agent(AgentState.Question)
        case device(HubDeviceApproval)
    }

    enum Choice { case deny, once, longer }

    /// 比"允许一次"更长的那个选项。
    struct Longer: Equatable {
        var title: String
        /// 它包括什么。
        var meaning: String
    }

    var source: Source
    /// 谁、在哪台机器上、要做什么。
    var title: String
    /// 操作的全部内容，一字不改。
    var detail: String
    var note: String?
    var longer: Longer?
    /// 没法如实显示的操作只能拒绝。
    var canAllow = true
    var expires: Date

    var id: String {
        switch source {
        case .agent(let question): "agent:" + question.id
        case .device(let approval): "device:" + approval.id
        }
    }
}

extension PendingApproval {
    /// - Parameter machine: Agent 所在的机器。
    /// - Parameter other: 不是正在显示的对话时，那段对话里的问题。
    init(_ question: AgentState.Question, machine: String, other: String?) {
        let approval = question.approval
        source = .agent(question)
        title = switch approval.kind {
        case "execute": String(localized: "Agent 想在「\(machine)」上运行命令")
        case "edit": String(localized: "Agent 想在「\(machine)」上修改文件")
        case "delete": String(localized: "Agent 想在「\(machine)」上删除文件")
        case "move": String(localized: "Agent 想在「\(machine)」上移动文件")
        case "read", "search": String(localized: "Agent 想在「\(machine)」上读取它工作目录之外的内容")
        case "fetch": String(localized: "Agent 想访问网络")
        default: String(localized: "Agent 想在「\(machine)」上使用一个工具")
        }
        detail = [approval.title, approval.detail].filter { !$0.isEmpty }.joined(separator: "\n")
        note = other.map { String(localized: "来自另一段对话：\($0)") }
        longer = approval.grant.isEmpty ? nil : Longer(title: String(localized: "本次对话都允许"), meaning: Self.describe(grant: approval.grant))
        expires = approval.expires
    }

    /// Agent 用固定的几种英文说法说明"本次对话"包括什么（docs/api.md）。不认识的照原样显示。
    private static func describe(grant: String) -> String {
        func after(_ prefix: String) -> String? { grant.hasPrefix(prefix) ? String(grant.dropFirst(prefix.count)) : nil }
        if let folder = after("editing files in ") { return String(localized: "本次对话里不再询问：修改 \(folder) 中的文件") }
        if after("running exactly: ") != nil { return String(localized: "本次对话里不再询问：运行一模一样的命令") }
        if let host = after("fetching from ") { return String(localized: "本次对话里不再询问：访问 \(host)") }
        if let tool = after("using ") { return String(localized: "本次对话里不再询问：使用 \(tool)") }
        return grant
    }

    init(_ approval: HubDeviceApproval) {
        let who = Self.name(ofPrincipal: approval.principal), device = approval.deviceName.showingHiddenCharacters
        source = .device(approval)
        detail = ""
        expires = approval.expiresAt
        var lasting = ""
        switch approval.action {
        case .readContext:
            title = String(localized: "\(who) 想查看「\(device)」当前的窗口和选中的文字")
            lasting = String(localized: "查看它的窗口与屏幕")
        case .readScreen:
            title = String(localized: "\(who) 想查看「\(device)」的屏幕")
            lasting = String(localized: "查看它的窗口与屏幕")
        case .open(let application, let target):
            title = target == nil ? String(localized: "\(who) 想在「\(device)」上打开应用") : String(localized: "\(who) 想在「\(device)」上打开文件或网址")
            detail = [target, application.isEmpty ? nil : application].compactMap { $0 }.joined(separator: "\n")
            lasting = String(localized: "打开应用、文件与网址")
        case .run(let command, let directory):
            title = String(localized: "\(who) 想在「\(device)」上运行命令")
            detail = command
            note = String(localized: "所在目录：\(directory.isEmpty ? "~" : directory.showingHiddenCharacters)")
        case .click(let x, let y, let right, let count):
            title = String(localized: "\(who) 想在「\(device)」上点击")
            let kind = right ? String(localized: "右键点击") : count > 1 ? String(localized: "双击") : String(localized: "点击")
            detail = String(localized: "\(kind)截图上的位置 (\(x), \(y))")
            lasting = String(localized: "点击、滚动与键盘输入")
        case .scroll(_, _, let lines):
            title = String(localized: "\(who) 想在「\(device)」上滚动")
            detail = lines < 0 ? String(localized: "向上 \(-lines) 行") : String(localized: "向下 \(lines) 行")
            lasting = String(localized: "点击、滚动与键盘输入")
        case .type(let text):
            title = String(localized: "\(who) 想在「\(device)」上输入文字")
            detail = text
            lasting = String(localized: "点击、滚动与键盘输入")
        case .press(let keys):
            title = String(localized: "\(who) 想在「\(device)」上按键")
            detail = keys
            lasting = String(localized: "点击、滚动与键盘输入")
        case .unknown:
            title = String(localized: "\(who) 想在「\(device)」上做一件这个版本的 Amai 不认识的事")
            detail = String(localized: "无法显示它的内容，只能拒绝。更新 Amai 之后可以批准。")
            canAllow = false
        }
        detail = detail.showingHiddenCharacters
        if let lease = approval.lease, canAllow {
            let minutes = max(1, Int(lease / 60))
            longer = Longer(
                title: String(localized: "允许 \(minutes) 分钟"), meaning: String(localized: "\(minutes) 分钟内不再询问：在「\(device)」上\(lasting)")
            )
        }
    }

    static func name(ofPrincipal principal: String) -> String {
        if principal == AssistantAccess.principal.identifier { return "Amai Agent" }
        return principal.split(separator: ":").last.map { String($0).showingHiddenCharacters } ?? principal
    }
}

/// 等待批准的操作，钉在输入框上方，一次一项。
///
/// 没有默认按键：批准要用鼠标点。刚出现时按钮先不响应，免得正要点别处的一下落在上面。
struct ApprovalCards: View {
    let approvals: [PendingApproval]
    let decide: (PendingApproval, PendingApproval.Choice) -> Void

    /// 正在显示的一项：后来的不会把它换下去。
    @State private var shown: String?
    @State private var isArmed = false

    var body: some View {
        if let card = approvals.first(where: { $0.id == shown }) ?? approvals.first {
            content(card)
                .task(id: card.id) {
                    shown = card.id
                    isArmed = false
                    try? await Task.sleep(for: .milliseconds(600))
                    if !Task.isCancelled { isArmed = true }
                }
        }
    }

    private func content(_ card: PendingApproval) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
                Text(verbatim: card.title).fontWeight(.semibold).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Text(timerInterval: Date()...max(Date(), card.expires), countsDown: true)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .help(String(localized: "到时间没有回答，按拒绝处理"))
            }
            .font(.system(size: 12))
            if !card.detail.isEmpty { ApprovalDetail(text: card.detail) }
            if let note = card.note { ApprovalCaption(text: note) }
            HStack(spacing: 8) {
                Button("拒绝") { decide(card, .deny) }
                Spacer()
                if card.canAllow {
                    if let longer = card.longer { Button(longer.title) { decide(card, .longer) }.help(longer.meaning) }
                    Button("允许一次") { decide(card, .once) }.buttonStyle(.borderedProminent)
                }
            }
            .controlSize(.regular)
            .disabled(!isArmed)
            if let longer = card.longer { ApprovalCaption(text: String(localized: "「\(longer.title)」：\(longer.meaning)")) }
            if approvals.count > 1 { ApprovalCaption(text: String(localized: "还有 \(approvals.count - 1) 项等待批准")) }
        }
        .padding(12)
        .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.orange.opacity(0.45), lineWidth: 1))
        .padding(.horizontal, 14)
        .padding(.top, 8)
    }

}

private struct ApprovalCaption: View {
    let text: String

    var body: some View {
        Text(verbatim: text).font(.system(size: 10.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

/// 操作的全部内容。放不下时可以滚动，并且说明还有。
private struct ApprovalDetail: View {
    let text: String
    @State private var height: CGFloat = 0

    private static let limit: CGFloat = 150

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ScrollView {
                Text(verbatim: text)
                    .font(.system(size: 11.5, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .onGeometryChange(for: CGFloat.self, of: \.size.height) { height = $0 }
            }
            .scrollIndicators(.visible)
            .frame(height: min(height, Self.limit))
            .background(Color.black.opacity(0.3), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            if height > Self.limit { ApprovalCaption(text: String(localized: "内容较长，请滚动看完再决定。")) }
        }
    }
}

/// 用户选过"一段时间内允许"、还没到期的：看得见，随时可以停。
struct ActiveLeases: View {
    let leases: [HubDeviceLease]
    let stop: (HubDeviceLease) -> Void

    var body: some View {
        ForEach(leases, id: \.self) { lease in
            HStack(spacing: 6) {
                Image(systemName: "cursorarrow.rays").foregroundStyle(.orange)
                Text(verbatim: Self.describe(lease)).lineLimit(1).truncationMode(.middle)
                Text(timerInterval: Date()...max(Date(), lease.expiresAt), countsDown: true).monospacedDigit().foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Button("停止") { stop(lease) }.controlSize(.small)
            }
            .font(.system(size: 11))
            .padding(.horizontal, 16)
            .padding(.top, 6)
        }
    }

    static func describe(_ lease: HubDeviceLease) -> String {
        let who = PendingApproval.name(ofPrincipal: lease.principal), device = lease.deviceName.showingHiddenCharacters
        return switch lease.capability {
        case .view: String(localized: "\(who) 可以查看「\(device)」的屏幕")
        case .open: String(localized: "\(who) 可以在「\(device)」上打开应用与文件")
        case .command: String(localized: "\(who) 可以在「\(device)」上运行命令")
        case .input: String(localized: "\(who) 可以在「\(device)」上点击与输入")
        }
    }
}
