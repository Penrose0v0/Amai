import enum AmaiCore.AccessScope
import struct AmaiCore.CaptureBatch
import struct AmaiCore.CapturedDisplay
import struct AmaiCore.CapturedSurface
import struct AmaiCore.CaptureTrigger
import enum AmaiCore.MemoryLanguage
import struct AmaiCore.OCRBox
import struct AmaiCore.OCRLine
import struct AmaiCore.OCRResult
import enum AmaiCore.PrivacyLevel
import struct AmaiCore.WindowSurface
import AmaiHubClient
import AmaiHubIngest
import AmaiModels
import enum AmaiPerception.ScreenRecordingPermission
import Foundation

/// 双机功能验收时从外面操作隔离实例（eval/experiments/E24-remote-app）：两台 Mac 上的 App 都是真的，界面背后的模型也是同一份，
/// 只是按钮由脚本来按。**只在 `com.amai.app.verify…` 变体包里、并且它的偏好 `verifyControl` 给出目录时生效。**
///
/// 目录里：脚本写 `command.json`（`{"id": …, "do": …, 参数}`），这里做完写 `reply.json`；`status.json` 每半秒更新。
/// 屏幕内容用合成的批次代替：隔离实例没有屏幕录制授权，也不应当把真实的屏幕传到另一台机器上。
@MainActor
enum VerifyControl {
    static func startIfRequested(model: AppModel) {
        guard Bundle.main.bundleIdentifier?.hasPrefix("com.amai.app.verify") == true,
              let path = UserDefaults.standard.string(forKey: "verifyControl"), !path.isEmpty
        else { return }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        Task { await serve(model, directory) }
        Task {
            while !Task.isCancelled {
                write(await status(model), to: directory.appendingPathComponent("status.json"))
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    private static func serve(_ model: AppModel, _ directory: URL) async {
        let file = directory.appendingPathComponent("command.json")
        while !Task.isCancelled {
            if let data = try? Data(contentsOf: file), let command = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                try? FileManager.default.removeItem(at: file)
                var reply: [String: Any] = ["id": command["id"] ?? ""]
                do { reply["result"] = try await perform(command, model) } catch { reply["error"] = String(describing: error) }
                write(reply, to: directory.appendingPathComponent("reply.json"))
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    private struct Unknown: Error {}

    private static func perform(_ command: [String: Any], _ model: AppModel) async throws -> Any {
        func text(_ key: String) -> String { command[key] as? String ?? "" }
        func number(_ key: String) -> Double { (command[key] as? NSNumber)?.doubleValue ?? 0 }
        let devices = model.devices
        guard let hub = model.hubReadPath else { throw Unknown() }
        switch text("do") {
        case "network": devices.setNetwork(enabled: number("on") > 0, host: text("host"))
        case "join":
            devices.beginJoining()
            devices.joiningAddress = text("address")
            devices.requestJoining()
        case "code": await devices.submitCode(text("code"))
        case "cancel": devices.cancelJoining()
        case "finish": devices.finishJoining()
        case "approve": await devices.approve()
        case "deny": await devices.deny()
        case "dismiss": devices.dismissApproval()
        case "revoke":
            guard let device = devices.devices.first(where: { $0.id == text("device") }) else { throw Unknown() }
            await devices.revoke(device)
        case "switch": devices.switchHub(toRemote: number("remote") > 0)
        case "address": await devices.changeAddress(text("address"))
        case "retry": model.retryConnection()
        case "login-item":
            await model.openAtLogin.set(number("on") > 0)
            return ["state": "\(model.openAtLogin.state)", "error": model.openAtLogin.error ?? ""]
        case "recover":
            guard let item = devices.setAside.first else { throw Unknown() }
            await devices.recover(item)
            return devices.recoveryMessage ?? ""
        case "sample":
            guard let sink = devices.ingest?.batches else { throw Unknown() }
            for n in Int(number("from"))...Int(number("to")) { try await sink.receive(sample(tag: text("tag"), n, base: number("base"))) }
        case "erase":
            let report = try await model.eraseEverything(
                from: Date(timeIntervalSince1970: number("from")), to: Date(timeIntervalSince1970: number("to"))
            )
            return String(describing: report)
        case "search":
            var query = ObservationQuery()
            query.keywords = text("text")
            query.limit = 200
            return try await hub.searchObservations(query).map { ["id": $0.id, "title": $0.windowTitle ?? "", "count": $0.count] as [String: Any] }
        case "privacy":
            try await hub.setObservationPrivacy(id: text("observation"), level: PrivacyLevel(rawValue: Int(number("level"))) ?? .personal)
        case "assistant":
            var configuration = model.assistantConfiguration
            configuration.memoryAccess.set(.memory(text("topic")), PrivacyLevel(rawValue: Int(number("level"))))
            return model.applyAssistant(configuration) ?? ""
        case "language": return model.setMemoryLanguage(MemoryLanguage(rawValue: text("language")) ?? .default) ?? ""
        case "grant":
            let privacy = model.privacySettings
            await privacy.load()
            // 屏幕记录，加上全部记忆类别：没有判断过类别的内容，只给类别全部开放的 Agent。
            for scope in [AccessScope.observation] + MemoryCategory.allCases.filter({ $0 != .daily }).map({ .memory($0.rawValue) }) {
                privacy.beginAdd()
                privacy.updateDraft { $0.name = text("client"); $0.scope = scope; $0.maxLevel = .personal }
                await privacy.saveDraft()
                if let error = privacy.draftError { return ["error": error, "notice": ""] }
            }
            return ["error": "", "notice": privacy.listNotice ?? ""]
        case "ungrant":
            let privacy = model.privacySettings
            await privacy.load()
            for grant in privacy.grants where grant.principal == "external:mcp:\(text("client"))" { await privacy.revoke(grant) }
            return privacy.listError ?? ""
        case "settings": model.requestSettings(tab: SettingsTab(rawValue: text("tab")) ?? .general)
        // 真实采集（eval/experiments/E26-remote-capture）：排除规则由脚本事先写进隔离实例的配置，只剩显示合成内容的窗口。
        case "permission": model.requestScreenRecording()
        case "record":
            // 暂停会跨重启保留，这时要「继续」而不是「开始」，与菜单一致。
            if number("on") == 0 { model.pause() } else if model.status?.state == .paused { model.resume() } else { model.start() }
        case "quit": model.quit()
        default: throw Unknown()
        }
        return "ok"
    }

    private static func status(_ model: AppModel) async -> [String: Any] {
        let devices = model.devices
        await devices.loadDevices()
        await devices.loadSetAside()
        var out: [String: Any] = [
            "pid": ProcessInfo.processInfo.processIdentifier, "hub": VerifyRun.describe(model.hubProcessPhase),
            "remote": model.remoteHub.map { ["name": $0.name, "address": $0.address.text, "device": $0.deviceId, "phase": VerifyRun.describe(devices.connection)] } ?? [:],
            "listen": devices.network?.listen ?? "", "network_error": devices.networkError ?? "", "addresses": devices.reachableAddresses,
            "devices": devices.devices.map { ["id": $0.id, "name": $0.name, "caller": $0.isCaller, "roles": $0.roles] as [String: Any] },
            "joining": devices.joining.map { String(describing: $0) } ?? "", "joining_error": devices.joiningError ?? "",
            "address_message": devices.addressMessage ?? "", "issues": model.issues.map(\.id), "onboarding": model.showsOnboarding,
            "language": model.hubModelSettings?.memoryLanguage ?? "", "settings_error": model.hubSettingsError ?? "",
            "assistant": model.assistantAccess.map { access in
                Dictionary(uniqueKeysWithValues: access.ceilings.map { ($0.key.storageValue, $0.value.rawValue) })
            } ?? [:],
            "set_aside": devices.setAside.map { ["records": $0.records, "same_hub": devices.isSameHub($0)] as [String: Any] },
            "main_window": model.mainWindow != nil, "screen_recording": ScreenRecordingPermission.isGranted(),
            "capture": model.status.map { ["state": $0.state.rawValue, "blocked": $0.systemBlocked, "interval": $0.effectiveInterval] as [String: Any] } ?? [:],
        ]
        switch devices.approval {
        case .asking(let r): out["approval"] = ["state": "asking", "name": r.deviceName]
        case .code(let r, let code): out["approval"] = ["state": "code", "name": r.deviceName, "code": code]
        case .finished(let r): out["approval"] = ["state": "finished", "name": r.deviceName]
        case .failed(let r, let message): out["approval"] = ["state": "failed", "name": r.deviceName, "message": message]
        case nil: break
        }
        if let ingest = devices.ingest, let counts = try? ingest.outbox.counts() {
            let s = await ingest.uploader.statistics
            out["outbox"] = [
                "records": counts.records, "dead": counts.deadLetters, "erases": counts.pendingHubErases, "stored": s.stored,
                "duplicates": s.duplicates, "failures": s.failures, "last_failure": s.lastFailure ?? "",
            ] as [String: Any]
        }
        return out
    }

    /// 一批合成的窗口文字：标题与内容只由代号与序号决定，全部虚构。
    private static func sample(tag: String, _ n: Int, base: Double) -> CaptureBatch {
        let time = Date(timeIntervalSince1970: base + Double(n))
        let frame = CGRect(x: 100, y: 100, width: 400, height: 300)
        let surface = CapturedSurface(
            id: CaptureBatch.makeId(at: time), scope: .window, displayId: 1, windowId: 7, appName: "Notes", bundleId: "com.apple.Notes",
            windowTitle: "Verify \(tag) \(n)", isFocused: true,
            text: .fresh(OCRResult(lines: [OCRLine(text: "walrus\(tag) page \(n)", confidence: 0.9, box: OCRBox(x: 0.1, y: 0.1, width: 0.6, height: 0.05))])),
            rawRef: nil,
            window: WindowSurface(
                pid: 42, frame: frame, layer: 0, zOrder: 0, visibleRegion: [frame], visibleFraction: 1, imageState: .changed, imageCoverage: frame
            ),
            accessibility: .skipped("budget"), image: nil
        )
        return CaptureBatch(
            id: CaptureBatch.makeId(at: time), wallTime: time, monoTime: UInt64(n) * 1_000_000_000, trigger: CaptureTrigger(.click), idleSeconds: 1,
            surfaces: [surface],
            displays: [CapturedDisplay(displayId: 1, bounds: CGRect(x: 0, y: 0, width: 1280, height: 800), pixelWidth: 2560, pixelHeight: 1600)],
            keyIdleSeconds: 1
        )
    }

    private static func write(_ object: [String: Any], to file: URL) {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return }
        try? data.write(to: file, options: .atomic)
    }
}
