import AmaiHubClient
import AppKit
import SwiftUI

/// 在新设备上：输入地址 → 等另一台 Mac 确认 → 输入它显示的验证码（ADR-0027）。设置与引导共用。
struct JoinHubView: View {
    @Bindable var model: DevicesModel
    @State private var code = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("连接到另一台 Mac 上的 Amai").font(.title3.weight(.semibold))
            content
            if let error = model.joiningError {
                Text(error).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            buttons
        }
        .padding(22)
        .frame(width: 440, height: 300)
    }

    @ViewBuilder private var content: some View {
        switch model.joining {
        case .address, .requesting, nil:
            Text("在那台 Mac 上打开 Amai 的设置，在「设备」里打开「允许其他设备连接」，然后在这里输入它显示的地址。")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextField("地址", text: $model.joiningAddress, prompt: Text(verbatim: "192.168.1.5"))
                .textFieldStyle(.roundedBorder)
                .disabled(model.joining != .address)
                .onSubmit { model.requestJoining() }
            if model.joining == .requesting { working("正在连接…") }
        case .waiting(let hub):
            Text("请在「\(hub)」上允许这台 Mac 连接。允许之后，那边会显示一个验证码。")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            working("正在等待确认…")
        case .code(let hub), .checking(let hub):
            Text("输入「\(hub)」上显示的验证码。").foregroundStyle(.secondary)
            TextField("验证码", text: $code, prompt: Text(verbatim: "XXXX-XXXX"))
                .textFieldStyle(.roundedBorder)
                .font(.title2.monospaced())
                .disabled(model.joining?.isBusy == true)
                .onSubmit(submit)
            if model.joining?.isBusy == true { working("正在核对…") }
        case .done(let hub):
            Label("已与「\(hub)」配对", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            Text("Amai 要重新启动一次。之后这台 Mac 的屏幕记录会存到那台 Mac，这台 Mac 上现有的记忆留在原处。")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func working(_ text: LocalizedStringKey) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(text).foregroundStyle(.secondary)
        }
    }

    private var buttons: some View {
        HStack {
            Spacer()
            if case .done? = model.joining {
                Button("重新启动 Amai") { model.finishJoining() }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            } else {
                Button("取消", role: .cancel) { model.cancelJoining() }.keyboardShortcut(.cancelAction)
                if case .code? = model.joining {
                    Button("配对", action: submit)
                        .buttonStyle(.borderedProminent)
                        .disabled(code.filter { $0.isLetter || $0.isNumber }.count != 8)
                } else {
                    Button("下一步") { model.requestJoining() }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.joining != .address || model.joiningAddress.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }

    private func submit() {
        let typed = code
        Task {
            await model.submitCode(typed)
            if model.joiningError != nil { code = "" }
        }
    }
}

/// 在已配对的 Mac 上：有新设备请求连接时弹出的确认窗口。
struct PairingApprovalView: View {
    let model: DevicesModel

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "laptopcomputer.and.arrow.down").font(.system(size: 34)).foregroundStyle(.tint)
            switch model.approval {
            case .asking(let request):
                Text("「\(request.deviceName)」想要连接到 Amai").font(.headline).multilineTextAlignment(.center)
                Text("允许之后，它可以查看、修改和删除你的全部记忆与屏幕记录，也可以修改设置、移除其他设备。名称是对方自己填的：只有你正在另一台 Mac 上操作时才允许。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                HStack {
                    // 不设回车为默认按钮：窗口可能在用户打字时弹出来。
                    Button("不允许") { Task { await model.deny() } }
                    Spacer()
                    Button("允许") { Task { await model.approve() } }
                }
            case .code(let request, let code):
                Text("在「\(request.deviceName)」上输入验证码").font(.headline).multilineTextAlignment(.center)
                Text(verbatim: code).font(.system(size: 34, weight: .semibold, design: .monospaced)).textSelection(.enabled)
                Text("不要把验证码告诉别人。\(request.expiresAt.formatted(date: .omitted, time: .shortened)) 之前有效。")
                    .font(.callout).foregroundStyle(.secondary)
                Spacer(minLength: 0)
            case .finished(let request):
                Text("「\(request.deviceName)」已连接").font(.headline).multilineTextAlignment(.center)
                Text("可以在设置的「设备」里查看或移除它。").font(.callout).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button("好") { model.dismissApproval() }
            case .failed(let request, let message):
                Text("「\(request.deviceName)」没有连接").font(.headline).multilineTextAlignment(.center)
                Text(message).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button("好") { model.dismissApproval() }
            case nil:
                EmptyView()
            }
        }
        .padding(22)
        .frame(width: 380, height: 270)
    }
}

/// 确认窗口：浮在其他窗口上面，不抢键盘焦点。
@MainActor
final class PairingApprovalController: NSObject, NSWindowDelegate {
    private let model: DevicesModel
    private var panel: NSPanel?

    init(model: DevicesModel) {
        self.model = model
        super.init()
        model.onApprovalChange = { [weak self] shown in shown ? self?.show() : self?.hide() }
    }

    private func show() {
        guard panel == nil else { return }
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 380, height: 270), styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: false
        )
        panel.identifier = NSUserInterfaceItemIdentifier("pairing-approval")
        panel.title = "Amai"
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentViewController = NSHostingController(rootView: PairingApprovalView(model: model).followsInterfaceLanguage())
        panel.delegate = self
        panel.center()
        panel.orderFrontRegardless()
        self.panel = panel
    }

    private func hide() {
        panel?.delegate = nil
        panel?.close()
        panel = nil
    }

    func windowWillClose(_ notification: Notification) { model.dismissApproval() }
}
