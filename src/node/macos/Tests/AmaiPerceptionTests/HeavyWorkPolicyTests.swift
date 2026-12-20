import Foundation
import Testing
@testable import AmaiPerception

/// "能否做重活"的判断（原来是 `AppModel` 里的闭包）：验证覆盖 → 交互式推理 → 电源档位，顺序与原来相同。
@Suite struct HeavyWorkPolicyTests {
    @Test("power profile and interactive use decide, the verification override wins", arguments: PowerProfile.allCases)
    func decision(profile: PowerProfile) {
        let plugged = [PowerProfile.performance, .balanced].contains(profile)
        #expect(HeavyWorkPolicy(interactiveRecentlyActive: { false }, powerProfile: { profile }).allows() == plugged)
        #expect(!HeavyWorkPolicy(interactiveRecentlyActive: { true }, powerProfile: { profile }).allows())
        #expect(HeavyWorkPolicy(alwaysAllow: true, interactiveRecentlyActive: { true }, powerProfile: { profile }).allows())
    }

    @Test("inputs are read at every call, so the predicate follows the device's state")
    func liveInputs() {
        final class State: @unchecked Sendable {
            let lock = NSLock()
            var profile = PowerProfile.balanced
            var interactive = false
            var reads = 0
        }
        let state = State()
        let predicate = HeavyWorkPolicy(
            interactiveRecentlyActive: { state.lock.withLock { state.interactive } },
            powerProfile: { state.lock.withLock { state.reads += 1; return state.profile } }
        ).predicate
        #expect(predicate())
        state.lock.withLock { state.profile = .saver }
        #expect(!predicate())
        state.lock.withLock { state.profile = .performance; state.interactive = true }
        #expect(!predicate())
        // 交互式推理在用时不再看电源档位（与原来的短路顺序相同）。
        #expect(state.lock.withLock { state.reads } == 2)
    }
}
