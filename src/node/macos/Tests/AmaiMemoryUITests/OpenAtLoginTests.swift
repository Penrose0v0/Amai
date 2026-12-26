import SwiftUI
import Testing
@testable import AmaiMemoryUI

@Suite("Open at login")
@MainActor
struct OpenAtLoginTests {
    /// 假的登录项：不登记任何东西。
    @MainActor
    private final class Fake {
        var state = OpenAtLogin.State.off
        var afterRegister = OpenAtLogin.State.on
        var failure: (any Error)?
        var calls: [String] = []

        var service: OpenAtLogin.Service {
            .init(
                state: { self.state },
                register: {
                    self.calls.append("register")
                    if self.failure == nil || self.afterRegister == .needsApproval { self.state = self.afterRegister }
                    if let failure = self.failure { throw failure }
                },
                unregister: {
                    self.calls.append("unregister")
                    if let failure = self.failure { throw failure }
                    self.state = .off
                },
                openSystemSettings: { self.calls.append("settings") }
            )
        }
    }

    private struct Refused: LocalizedError { var errorDescription: String? { "refused" } }

    @Test("off by default and registered only when the user turns it on; the system's state is the truth")
    func toggling() async {
        let fake = Fake()
        let model = OpenAtLogin(service: fake.service)
        #expect(model.state == .off && fake.calls.isEmpty)
        await model.set(true)
        #expect(model.state == .on && model.error == nil)
        // 用户在系统设置里关掉了。
        fake.state = .off
        model.refresh()
        #expect(model.state == .off)
        await model.set(true)
        await model.set(false)
        #expect(model.state == .off && model.error == nil)
        #expect(fake.calls == ["register", "register", "unregister"])
    }

    @Test("a refusal is reported and leaves the switch as it was; waiting for approval is not a failure")
    func failures() async {
        let fake = Fake()
        fake.failure = Refused()
        let model = OpenAtLogin(service: fake.service)
        await model.set(true)
        #expect(model.state == .off && model.error == "refused")
        fake.afterRegister = .needsApproval
        await model.set(true)
        #expect(model.state == .needsApproval && model.error == nil)
        // 关不掉：仍然是打开的，并说明原因。
        await model.set(false)
        #expect(model.state == .needsApproval && model.error == "refused")
    }

    @Test("the settings section says what it does and where to allow it")
    func section() async {
        let fake = Fake()
        fake.state = .needsApproval
        let model = OpenAtLogin(service: fake.service)
        let texts = ObservationUIRender.texts(of: Form { OpenAtLoginSection(model: model) }.formStyle(.grouped), size: CGSize(width: 600, height: 400))
        #expect(texts.shows("登录时自动打开 Amai"))
        #expect(texts.shows("恢复上次的记录状态"))
        #expect(texts.shows("登录项") && texts.shows("打开系统设置"))
        #expect(fake.calls.isEmpty)
    }
}
