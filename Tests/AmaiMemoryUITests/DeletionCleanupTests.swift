import AmaiCore
import AmaiModels
import Foundation
import Synchronization
import Testing
@testable import AmaiMemoryUI

/// 删除记忆或活动之后，App 接上的清理步骤（助手的检索索引）在同一个操作里运行（缺陷 Q4）。
/// 清理失败要报出来，但主数据库的删除已经生效，不回滚。
@Suite("Cleanup after deleting a memory or an activity")
struct DeletionCleanupTests {
    struct CleanupFailed: Error {}

    final class Probe: Sendable {
        private let state = Mutex((calls: 0, fails: false))
        var calls: Int { state.withLock { $0.calls } }
        func failFromNowOn() { state.withLock { $0.fails = true } }
        func run() throws {
            try state.withLock {
                $0.calls += 1
                if $0.fails { throw CleanupFailed() }
            }
        }
    }

    @Test func deletionsRunTheCleanupAndOtherEditsDoNot() async throws {
        let scene = try await MemoryUIScene.make()
        let probe = Probe()
        let env = scene.environment().cleaningUpAfterDeletion { try probe.run() }

        // 撤下、删除笔记不是会让索引里的内容消失的操作。
        #expect(try await env.retireMemory(scene.m3))
        #expect(try await env.deleteNote(scene.note))
        #expect(probe.calls == 0)

        #expect(try await env.deleteMemory(scene.m2))
        #expect(probe.calls == 1)
        #expect(try await scene.memory(scene.m2) == nil)

        #expect(try await env.deleteActivity(scene.a2))
        #expect(probe.calls == 2)
        #expect(try await scene.database.activity(id: scene.a2, as: .owner) == nil)

        // 已经不存在的也清一遍：上一次删除之后清理失败的话，再删一次能补上。
        #expect(try await env.deleteMemory(scene.m2) == false)
        #expect(probe.calls == 3)
    }

    @Test func aFailedCleanupIsReportedButTheDeletionStands() async throws {
        let scene = try await MemoryUIScene.make()
        let probe = Probe()
        probe.failFromNowOn()
        let env = scene.environment().cleaningUpAfterDeletion { try probe.run() }

        await #expect(throws: CleanupFailed.self) { _ = try await env.deleteMemory(scene.m2) }
        #expect(try await scene.memory(scene.m2) == nil)
        await #expect(throws: CleanupFailed.self) { _ = try await env.deleteActivity(scene.a2) }
        #expect(try await scene.database.activity(id: scene.a2, as: .owner) == nil)
        #expect(probe.calls == 2)
    }
}
