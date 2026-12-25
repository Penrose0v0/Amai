import AmaiHubClient
import AmaiHubIngest
import SwiftUI

/// 设置的「设备」页：这台 Mac 用的是哪一个 Hub、是否接受其他设备、已配对的设备，以及换下来的发件箱（ADR-0026、ADR-0027）。
struct DevicesSettingsView: View {
    @Bindable var model: DevicesModel
    var retryConnection: () -> Void = {}

    @State private var revoking: HubDevice?
    @State private var switching: Bool?
    @State private var discarding: SetAsideOutbox?
    @State private var editingAddress = false
    @State private var address = ""

    var body: some View {
        Form {
            if let hub = model.remote { remoteSections(hub) } else { localSections }
            if !model.devices.isEmpty || model.devicesError != nil { devicesSection }
            if !model.setAside.isEmpty || model.recoveryMessage != nil { setAsideSection }
        }
        .formStyle(.grouped)
        .task {
            while !Task.isCancelled {
                await model.loadDevices()
                await model.loadSetAside()
                try? await Task.sleep(for: .seconds(5))
            }
        }
        .sheet(isPresented: joiningPresented) { JoinHubView(model: model) }
        .confirmationDialog(
            "移除「\(revoking?.name ?? "")」？", isPresented: Binding(get: { revoking != nil }, set: { if !$0 { revoking = nil } }),
            titleVisibility: .visible, presenting: revoking
        ) { device in
            Button("移除", role: .destructive) { Task { await model.revoke(device) } }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("那台设备马上不能再上传和查看记忆，要重新配对才能恢复。它已经上传的内容保留。上面的外部 Agent 单独授权，要在「隐私」里另外撤销。")
        }
        .confirmationDialog(
            switching == true ? "重新连接到「\(model.known?.name ?? "")」？" : "改用这台 Mac 上的 Amai？",
            isPresented: Binding(get: { switching != nil }, set: { if !$0 { switching = nil } }), titleVisibility: .visible, presenting: switching
        ) { toRemote in
            Button("重新启动 Amai") { model.switchHub(toRemote: toRemote) }
            Button("取消", role: .cancel) {}
        } message: { toRemote in
            Text(toRemote
                 ? "之后的屏幕记录会上传到那台 Mac。这台 Mac 上现有的记忆留在原处，不会合并过去。"
                 : "之后的屏幕记录保存在这台 Mac 上，看到的也是这台 Mac 自己的记忆。那台 Mac 上的内容保持不变，以后可以再连接回去。")
        }
        .confirmationDialog(
            "删除还没上传的记录？", isPresented: Binding(get: { discarding != nil }, set: { if !$0 { discarding = nil } }),
            titleVisibility: .visible, presenting: discarding
        ) { item in
            Button("删除 \(item.records) 条", role: .destructive) { Task { await model.discard(item) } }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("这些屏幕记录只在这台 Mac 上，删除后无法恢复。")
        }
    }

    private var joiningPresented: Binding<Bool> {
        Binding(get: { model.joining != nil }, set: { if !$0 { model.cancelJoining() } })
    }

    // MARK: 这台 Mac 就是 Hub

    @ViewBuilder private var localSections: some View {
        Section {
            Toggle("允许其他设备连接", isOn: Binding(get: { model.networkEnabled }, set: { model.setNetwork(enabled: $0) }))
                .disabled(!model.managesHub)
            if model.networkEnabled {
                Picker("网络", selection: Binding(get: { model.networkHost }, set: { model.setNetwork(host: $0) })) {
                    Text("所有网络").tag("")
                    ForEach(hosts, id: \.self) { Text(verbatim: $0).tag($0) }
                }
                if let error = model.networkError {
                    Text(error).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                } else if model.network?.listen.isEmpty == false {
                    LabeledContent("在新设备上输入") {
                        VStack(alignment: .trailing, spacing: 2) {
                            ForEach(model.reachableAddresses, id: \.self) { Text(verbatim: $0).monospaced().textSelection(.enabled) }
                        }
                    }
                }
            }
        } header: {
            Text("这台 Mac")
        } footer: {
            Text("打开后，你的其他 Mac 可以把屏幕记录存到这台 Mac，并查看这里的记忆。每台新设备都要在这里确认一次；连接经过加密。Amai 退出或这台 Mac 睡眠时，其他设备先把记录存在自己那里，之后自动补传。")
        }
        Section {
            if let known = model.known {
                LabeledContent {
                    Button("重新连接…") { switching = true }
                } label: {
                    Text(verbatim: known.name)
                    Text(verbatim: known.address.shortText)
                }
            }
            LabeledContent("使用另一台 Mac 上的记忆") {
                Button("连接…") { model.beginJoining() }
            }
        } footer: {
            Text("连接之后，这台 Mac 的屏幕记录存到那台 Mac，看到的也是那台 Mac 上的记忆。这台 Mac 上现有的记忆留在原处，不会合并过去。")
        }
    }

    private var hosts: [String] {
        var hosts = LocalAddresses.current().filter { !$0.hasSuffix(".local") }
        if !model.networkHost.isEmpty, !hosts.contains(model.networkHost) { hosts.append(model.networkHost) }
        return hosts
    }

    // MARK: 连接着另一台 Mac 上的 Hub

    @ViewBuilder private func remoteSections(_ hub: RemoteHub) -> some View {
        Section {
            LabeledContent("状态") {
                HStack(spacing: 10) {
                    Text(connectionText).foregroundStyle(connectionIsFine ? Color.secondary : Color.orange)
                    if model.connection == .unreachable { Button("重试") { retryConnection() } }
                }
            }
            if let issue = model.connectionIssue {
                Text(issue).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if needsPairingAgain {
                LabeledContent("重新配对") { Button("开始…") { model.beginJoining() } }
            }
            LabeledContent("地址") {
                HStack(spacing: 10) {
                    if editingAddress {
                        TextField("", text: $address).labelsHidden().frame(maxWidth: 200).onSubmit(changeAddress)
                        Button("保存", action: changeAddress).disabled(model.isChangingAddress)
                        Button("取消") { editingAddress = false }
                    } else {
                        Text(verbatim: hub.address.shortText).foregroundStyle(.secondary).textSelection(.enabled)
                        Button("更改…") { address = hub.address.shortText; editingAddress = true }
                    }
                }
            }
            if let message = model.addressMessage {
                Text(message).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            LabeledContent("使用这台 Mac 自己的记忆") { Button("断开…") { switching = false } }
        } header: {
            Text("「\(hub.name)」上的 Amai")
        } footer: {
            Text("这台 Mac 的屏幕记录存到那台 Mac，记忆也在那里。连不上的时候照常记录，之后自动补传。")
        }
    }

    private func changeAddress() { Task { await model.changeAddress(address) } }

    private var needsPairingAgain: Bool { model.connection == .needsPairing || model.connection == .identityChanged }

    private var connectionIsFine: Bool {
        switch model.connection {
        case .connected, .connecting: true
        default: false
        }
    }

    private var connectionText: LocalizedStringKey {
        switch model.connection {
        case .connecting: "正在连接…"
        case .connected: "已连接"
        case .unreachable: "连不上"
        case .needsPairing, .identityChanged: "需要重新配对"
        case .incompatible: "版本不兼容"
        }
    }

    // MARK: 已配对的设备

    private var devicesSection: some View {
        Section {
            ForEach(model.devices) { device in
                LabeledContent {
                    if device.isCaller {
                        Text("这台 Mac").foregroundStyle(.secondary)
                    } else {
                        Button("移除…", role: .destructive) { revoking = device }
                    }
                } label: {
                    Text(verbatim: device.name)
                    if !device.isCaller, let seen = device.lastSeenAt {
                        Text("上次连接：\(seen.formatted(.relative(presentation: .named)))")
                    }
                }
            }
            if let error = model.devicesError {
                Text(error).foregroundStyle(.secondary)
            }
        } header: {
            Text("已配对的设备")
        }
    }

    // MARK: 换下来的发件箱

    private var setAsideSection: some View {
        Section {
            ForEach(model.setAside) { item in
                VStack(alignment: .leading, spacing: 6) {
                    Text("\(item.records) 条 · \(ByteCountFormatter.string(fromByteCount: item.bytes, countStyle: .file))")
                    Text(detail(item)).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    HStack {
                        if model.recovering == item.id {
                            ProgressView().controlSize(.small)
                            Text("正在恢复…").foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("删除…", role: .destructive) { discarding = item }
                        Button("恢复") { Task { await model.recover(item) } }
                    }
                    .disabled(model.recovering != nil)
                }
            }
            if let message = model.recoveryMessage {
                Text(message).foregroundStyle(.secondary)
            }
        } header: {
            Text("还没上传的记录")
        } footer: {
            Text("更换连接或重新配对之前留下的屏幕记录。选择恢复，会把它们上传到现在使用的 Amai；不处理就一直留在这台 Mac 上。")
        }
    }

    private func detail(_ item: SetAsideOutbox) -> String {
        let origin = model.isSameHub(item) ? String(localized: "上一次配对时留下的") : String(localized: "原来要存到另一台 Mac")
        guard let start = item.start, let end = item.end else { return origin }
        let style = Date.FormatStyle(date: .abbreviated, time: .shortened)
        return "\(start.formatted(style)) – \(end.formatted(style))\n\(origin)"
    }
}

/// 设置里保存在 Hub 上的几页，连着另一台 Mac 时在最上面说明一次：这里改的是那台 Mac 上的，页面里的"本机"也指它。
private struct RemoteHubNotice: ViewModifier {
    let hub: RemoteHub?

    func body(content: Content) -> some View {
        if let hub {
            VStack(spacing: 0) {
                Label {
                    Text("这些设置保存在「\(hub.name)」上，对连接它的所有设备生效。这一页里的「本机」「这台 Mac」指的是「\(hub.name)」。")
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "network")
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 24)
                .padding(.top, 12)
                content
            }
        } else {
            content
        }
    }
}

extension View {
    func remoteHubNotice(_ hub: RemoteHub?) -> some View { modifier(RemoteHubNotice(hub: hub)) }
}
