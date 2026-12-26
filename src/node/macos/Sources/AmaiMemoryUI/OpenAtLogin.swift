import Observation
import ServiceManagement
import SwiftUI

/// 「登录时自动打开」。缺省关闭，只在用户打开时登记；登记由 macOS 保存（系统设置的「登录项」里看得到，也能在那里关掉），
/// 这里不另存一份：每次显示都重新读，以系统里的为准。
@MainActor
@Observable
public final class OpenAtLogin {
    public enum State: Sendable, Equatable {
        case off, on
        /// 登记了，但用户（或管理者）在系统设置里不允许：要到那里打开。
        case needsApproval
    }

    /// macOS 的登录项。测试里换成假的。
    public struct Service: Sendable {
        var state: @MainActor @Sendable () -> State
        var register: @MainActor @Sendable () throws -> Void
        var unregister: @MainActor @Sendable () async throws -> Void
        var openSystemSettings: @MainActor @Sendable () -> Void

        public init(
            state: @escaping @MainActor @Sendable () -> State, register: @escaping @MainActor @Sendable () throws -> Void,
            unregister: @escaping @MainActor @Sendable () async throws -> Void, openSystemSettings: @escaping @MainActor @Sendable () -> Void
        ) {
            self.state = state
            self.register = register
            self.unregister = unregister
            self.openSystemSettings = openSystemSettings
        }

        /// 这个应用自己（SMAppService.mainApp，按包标识符登记）。
        public static let mainApp = Service(
            state: {
                switch SMAppService.mainApp.status {
                case .enabled: .on
                case .requiresApproval: .needsApproval
                default: .off
                }
            },
            register: { try SMAppService.mainApp.register() },
            unregister: { try await SMAppService.mainApp.unregister() },
            openSystemSettings: { SMAppService.openSystemSettingsLoginItems() }
        )
    }

    public private(set) var state: State
    /// 上一次改动没有成功时系统给出的原因。
    public private(set) var error: String?
    private let service: Service

    public init(service: Service = .mainApp) {
        self.service = service
        state = service.state()
    }

    /// 用户可能刚在系统设置里改过。
    public func refresh() {
        state = service.state()
    }

    public func set(_ on: Bool) async {
        error = nil
        do {
            if on { try service.register() } else { try await service.unregister() }
        } catch {
            self.error = error.localizedDescription
        }
        refresh()
        // 登记之后还要用户允许时 `register` 也会报错；那种情况由 `needsApproval` 说明，不当成失败。
        if on, state != .off { error = nil }
        if !on, state == .off { error = nil }
    }

    public func openSystemSettings() {
        service.openSystemSettings()
    }
}

/// 设置 → 通用里的一节。
public struct OpenAtLoginSection: View {
    let model: OpenAtLogin
    let isDisabled: Bool

    public init(model: OpenAtLogin, isDisabled: Bool = false) {
        self.model = model
        self.isDisabled = isDisabled
    }

    public var body: some View {
        Section {
            Toggle("登录时自动打开 Amai", isOn: Binding(get: { model.state != .off }, set: { on in Task { await model.set(on) } }))
                .disabled(isDisabled)
            if model.state == .needsApproval {
                LabeledContent {
                    Button("打开系统设置") { model.openSystemSettings() }
                } label: {
                    Text("macOS 还没有允许：请在系统设置的「登录项」里打开 Amai。")
                }
            }
            if let error = model.error {
                Text("没有改成功：\(error)").foregroundStyle(.secondary)
            }
        } header: {
            Text("启动")
        } footer: {
            Text("登录这台 Mac 之后在菜单栏里打开，并恢复上次的记录状态：之前在记录就继续记录，之前暂停着就保持暂停。")
        }
        .onAppear { model.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in model.refresh() }
    }
}
