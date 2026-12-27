import enum AmaiCore.AccessScope
import enum AmaiCore.PrivacyLevel
import AmaiHubClient
import AmaiModels
import AppKit
import Foundation
import SwiftUI

/// `VerifyControl` 里助手与 Amai Agent 的部分（eval/experiments/E30-agent-assistant）：按钮由脚本来按，其余都是真的。
extension VerifyControl {
    /// 不认识的命令返回 nil。
    static func performAgent(_ command: [String: Any], _ model: AppModel) async -> Any? {
        func text(_ key: String) -> String { command[key] as? String ?? "" }
        let on = (command["on"] as? NSNumber)?.boolValue ?? false
        guard let assistant = model.assistant else { return nil }
        let agent = assistant.agent, access = assistant.access, control = assistant.control, chat = assistant.chat
        switch text("do") {
        case "agent-install":
            await agent.installLocally()
            return agent.problem ?? ""
        case "agent-pair":
            agent.beginPairing()
            agent.pairingAddress = text("address")
            agent.requestPairing()
        case "agent-code": await agent.submitPairing(code: text("code"))
        case "agent-pair-cancel": agent.cancelPairing()
        case "agent-enable":
            await agent.setEnabled(on)
            return agent.problem ?? ""
        case "agent-forget":
            await access.revokeAll()
            await agent.forget()
            return agent.problem ?? ""
        case "agent-permissions":
            await agent.change(.init(permissions: text("mode")))
            return agent.problem ?? ""
        case "agent-remote":
            await agent.change(.init(remote: text("address")))
            return agent.problem ?? ""
        case "agent-backend":
            await agent.change(.init(defaultBackend: text("name")))
            return agent.problem ?? ""
        case "agent-login": agent.setUp(text("backend"))
        case "access":
            // `scopes`：范围到等级，负数是禁止访问；没有给出的不变。
            await access.load()
            var new = access.access ?? AssistantAccess()
            for (name, level) in command["scopes"] as? [String: Int] ?? [:] {
                if let scope = AccessScope(storageValue: name) { new.set(scope, PrivacyLevel(rawValue: level)) }
            }
            await access.apply(new)
            return access.problem ?? ""
        case "panel":
            let isVisible = NSApp.windows.contains { isPanel($0) && $0.isVisible }
            if on { assistant.showChat() } else if isVisible { assistant.toggleChat() }
        case "hot-key": assistant.toggleChat()
        case "ask":
            chat.input = text("text")
            chat.send()
        case "attach-screen": chat.attachScreen = on
        case "regenerate": chat.regenerate()
        case "stop-turn": chat.stop()
        case "new-session": chat.newSession()
        case "sessions": return await chat.recentSessions().map(\.title)
        case "open-session":
            guard let session = await chat.recentSessions().first(where: { $0.title == text("title") }) else { return "not found" }
            chat.open(session)
        case "delete-sessions": return (try? await chat.deleteAllSessions()) ?? -1
        case "answer":
            guard let approval = chat.approvals.first else { return "nothing to answer" }
            chat.decide(approval, text("choice") == "once" ? .once : text("choice") == "longer" ? .longer : .deny)
        case "device-control": control.setAllowedHere(on)
        case "device-grant":
            guard let capability = HubDeviceCapability(rawValue: text("capability")) else { return "unknown capability" }
            await control.set(
                HubDeviceGrantMode(rawValue: text("mode")), capability, principal: AssistantAccess.principal.identifier, device: text("device")
            )
            return control.problem ?? ""
        case "stop-leases": for lease in control.leases { await control.stop(lease) }
        case "interface-language": model.interfaceLanguage = .init(rawValue: text("language")) ?? .system
        case "capture":
            // 只截本应用自己的窗口。
            let wanted = text("window"), output = URL(fileURLWithPath: text("to"), isDirectory: true)
            let file = output.appendingPathComponent(text("name") + ".png")
            switch wanted {
            case "panel": return await draw(ChatView(viewModel: chat).background(Color(white: 0.13)), 460, 580, dark: true, to: file)
            case "assistant-settings": return await draw(AssistantSettingsView(model: model), 620, 2600, to: file)
            case "onboarding":
                model.onboarding.step = .assistant
                return await draw(OnboardingView(model: model), 600, 560, to: file)
            case "pairing":
                agent.beginPairing()
                defer { agent.cancelPairing() }
                return await draw(AgentPairingView(agent: agent), 440, 300, to: file)
            default: break
            }
            guard let window = NSApp.windows.first(where: {
                $0.isVisible && (wanted == "sheet" ? $0.sheetParent != nil : $0.identifier?.rawValue.localizedCaseInsensitiveContains(wanted) == true)
            }) else { return "no window: " + NSApp.windows.filter(\.isVisible).map { $0.identifier?.rawValue ?? "\(type(of: $0))" }.joined(separator: ", ") }
            return await MemoryPreviewTour.captureScrolling(window, name: text("name"), output: output)
        default: return nil
        }
        return "ok"
    }

    /// 锁着屏幕时系统不给截窗口，玻璃上的文字也画不出来：把同一个视图放在不透明的窗口里画。
    private static func draw(_ content: some View, _ width: CGFloat, _ height: CGFloat, dark: Bool = false, to file: URL) async -> String {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let view = NSHostingView(rootView: content.frame(width: width, height: height).followsInterfaceLanguage())
        view.sizingOptions = []
        window.contentView = view
        window.orderBack(nil)
        defer { window.close() }
        try? await Task.sleep(for: .milliseconds(900))
        guard let image = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return "失败" }
        view.effectiveAppearance.performAsCurrentDrawingAppearance { view.cacheDisplay(in: view.bounds, to: image) }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try image.representation(using: .png, properties: [:])?.write(to: file)
        } catch { return "失败：\(error)" }
        return "ok"
    }

    private static func isPanel(_ window: NSWindow) -> Bool { String(describing: type(of: window)).contains("FloatingChatPanel") }

    static func agentStatus(_ model: AppModel) async -> [String: Any] {
        guard let assistant = model.assistant else { return [:] }
        let agent = assistant.agent, chat = assistant.chat, control = assistant.control
        await control.load()
        let granted = try? await model.hubReadPath?.access(of: AssistantAccess.principal)
        return [
            "agent": [
                "status": String(describing: agent.status), "place": agent.place, "problem": agent.problem ?? "", "working": agent.isWorking,
                "label": chat.agentLabel, "hub": agent.connection?.hub ?? "", "remote": agent.settings?.remote ?? "",
                "permissions": agent.settings?.permissions ?? "", "backend": agent.settings?.defaultBackend ?? "",
                "pairing": agent.pairing.map { String(describing: $0) } ?? "", "pairing_problem": agent.pairingProblem ?? "",
                "setup": agent.backendSetup.map { ["progress": $0.progress, "page": $0.page?.url.host() ?? ""] } ?? [:],
            ] as [String: Any],
            "access": ["link": String(describing: assistant.access.link), "problem": assistant.access.problem ?? "", "working": assistant.access.isWorking,
                       "scopes": Dictionary(uniqueKeysWithValues: (granted?.ceilings ?? [:]).map { ($0.key.storageValue, $0.value.rawValue) })] as [String: Any],
            "chat": [
                "visible": NSApp.windows.contains { isPanel($0) && $0.isVisible },
                "size": NSApp.windows.first(where: isPanel).map { "\(Int($0.frame.width))×\(Int($0.frame.height))" } ?? "", "setup": chat.setup.map { String(describing: $0) } ?? "",
                "busy": chat.isStreaming, "banner": chat.errorBanner ?? "", "focus": chat.focus?.windowTitle ?? "", "blocked": chat.isScreenBlocked,
                "messages": chat.messages.map { item in
                    [
                        "role": item.role == .user ? "user" : "assistant", "text": item.content, "activity": item.activity ?? "", "note": item.note ?? "",
                        "tools": item.tools.map { "\($0.name.isEmpty ? $0.title : $0.name) \($0.status.rawValue)" }, "denied": item.denied,
                        "sources": item.sources.map { "\($0.category.rawValue)/\($0.section)" },
                    ] as [String: Any]
                },
                "approvals": chat.approvals.map {
                    ["title": $0.title, "detail": $0.detail, "note": $0.note ?? "", "longer": $0.longer?.meaning ?? "", "can_allow": $0.canAllow] as [String: Any]
                },
                "leases": chat.leases.map { ActiveLeases.describe($0) },
            ] as [String: Any],
            "device_control": [
                "allowed": control.isAllowedHere, "node": String(describing: control.nodeState), "problem": control.problem ?? "",
                "attached": (control.control?.attached ?? [:]).mapValues { $0.map(\.rawValue).sorted() },
                "grants": (control.control?.grants ?? []).map { "\($0.principal) \($0.capability.rawValue) \($0.mode.rawValue)" },
            ] as [String: Any],
        ]
    }
}
