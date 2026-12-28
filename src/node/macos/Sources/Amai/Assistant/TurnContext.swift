import AmaiAgentClient
import AmaiPerception
import AmaiSealing
// 只按需导入：AmaiCore 的 `Observation` 类型会与 @Observable 宏依赖的 Observation 模块同名冲突。
import struct AmaiCore.FocusSnapshot
import enum AmaiCore.LiveContextError
import struct AmaiCore.PrivacyContext
import struct AmaiCore.ScreenImage
import struct AmaiCore.ScreenedContext
import Foundation

/// 随一条问题交给 Agent 的内容：用户正在看什么；打开"带上屏幕"时还有当前窗口的截图。
/// 都先在这台 Mac 上经过外发闸门。只用于这一轮，Agent 不保存。
struct TurnContext {
    var attachment: AgentConversation.Attachment
    /// 屏幕被隐私规则拦下，没有读。
    var isBlocked: Bool

    /// - Parameters:
    ///   - focus: 面板打开之前已经读好的；nil 时现读。
    ///   - device: 这台 Mac 在 Amai 里的名称，Agent 要操作它时用。
    static func read(_ live: LiveContextReader, focus: FocusSnapshot?, device: String?, screenshot: Bool) async -> TurnContext {
        let context = await ScreenedContext.read(live, focus: focus)
        var out = TurnContext(attachment: .init(context: context.promptText(device: device)), isBlocked: context.blockedReason != nil)
        if screenshot {
            switch await self.screenshot(live) {
            case .success(let jpeg):
                out.attachment.images = [AgentImage(mime: "image/jpeg", data: jpeg)]
                out.attachment.context += "\n\nAttached: a screenshot of the front window, with secrets painted over."
            case .failure(let missing):
                out.attachment.context += "\n\nThe user asked to attach a screenshot, but there is none: \(missing.reason)."
            }
        }
        return out
    }

    private struct Missing: Error { var reason: String }

    /// 用户打开"带上屏幕"即授权了截图；发出之前在设备上涂黑凭据与"绝不发给云端"的内容。
    private static func screenshot(_ live: LiveContextReader) async -> Result<Data, Missing> {
        let image: ScreenImage
        do {
            image = try await live.screen(.focusedWindow, maxAge: 2, maxHeight: 1080)
        } catch LiveContextError.blocked {
            return .failure(.init(reason: "their privacy settings block it right now"))
        } catch LiveContextError.screenRecordingDenied {
            return .failure(.init(reason: "Amai has no permission to record the screen"))
        } catch {
            return .failure(.init(reason: "the window could not be captured"))
        }
        let focus = await live.focus()
        let front = PrivacyContext(appName: focus.appName, bundleId: focus.bundleId, windowTitle: focus.windowTitle)
        guard let jpeg = await EgressImageScreening.screen(jpeg: image.jpeg, recognizer: VisionTextRecognizer(), context: front) else {
            return .failure(.init(reason: "it shows something that must not leave this device"))
        }
        return .success(jpeg)
    }
}
