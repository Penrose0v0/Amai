import AmaiCore
import Darwin
import Foundation
import Testing
@testable import AmaiHostClient

// 回归测试：`HostClient.withTimeout` 每次调用不得留下要等到时限才释放的计时器或任务。
// 原来的实现让 `Task.sleep(时限)` 与操作赛跑，操作先完成后取消 sleep；Darwin 上被取消的 sleep 的计时器与任务存储
// 要到原定时限才释放（每次约 0.7 KB，2 万次约 11–14 MB；docs/audits/2026-12-16-memory-footprint.md §2.2）。
// 时限设成 1 小时，测试期间不会到期：如果有残留，它们在测量时一定还在。
//
// 测量放在退出测试（exit test）里：函数体在单独的子进程里运行，同一个测试进程里并行的其他测试的分配不会混进来。
// 量两样，都用增量而不是绝对值：
// - malloc 在用的字节数（`malloc_zone_statistics`）：已释放的内存不计入，直接反映还挂着的任务与 dispatch 计时器；
// - 进程的 phys_footprint：与 Benchmark 的口径相同；包含已释放、未归还的 malloc 内存，上限放得宽一些。
// 不合格时子进程以退出码 1 结束，并把两个增量写到 stderr。
@Suite("Host client timeout memory")
struct TimeoutMemoryTests {
    static func mallocInUse() -> Int {
        var stats = malloc_statistics_t()
        malloc_zone_statistics(nil, &stats)
        return Int(stats.size_in_use)
    }

    static func footprint() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? Int(info.phys_footprint) : 0
    }

    /// 测量的结论：不合格时写出增量、以退出码 1 结束（在退出测试的子进程里调用）。
    static func check(_ label: String, malloc: Int, footprint: Int, mallocLimit: Int, footprintLimit: Int) {
        let line = "\(label): malloc in use +\(malloc) bytes, phys_footprint +\(footprint) bytes\n"
        FileHandle.standardError.write(Data(line.utf8))
        if malloc >= mallocLimit || footprint >= footprintLimit { exit(1) }
    }

    @Test("20,000 calls that finish before a one-hour limit leave no timers or tasks behind")
    func noAccumulation() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardErrorContent]) {
            // 先热身：第一次调用会初始化并发运行时与 dispatch 的内部结构，不算进增量。
            for _ in 0..<200 { _ = try await HostClient.withTimeout(3600, procedure: "warmup") { 1 } }
            let mallocBefore = TimeoutMemoryTests.mallocInUse()
            let footprintBefore = TimeoutMemoryTests.footprint()
            var sum = 0
            for i in 0..<20_000 {
                sum += try await HostClient.withTimeout(3600, procedure: "p") { i & 1 }
            }
            guard sum == 10_000 else { exit(2) }
            // 泄漏时两个增量都在 11 MB 以上；修好后在 1 MB 以内（审计文档 §9）。
            TimeoutMemoryTests.check(
                "20,000 calls", malloc: TimeoutMemoryTests.mallocInUse() - mallocBefore, footprint: TimeoutMemoryTests.footprint() - footprintBefore,
                mallocLimit: 2 << 20, footprintLimit: 4 << 20
            )
        }
        print(String(decoding: result?.standardErrorContent ?? [], as: UTF8.self), terminator: "")
    }

    @Test("calls that throw or are cancelled also release their timers")
    func failuresRelease() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardErrorContent]) {
            struct Failure: Error {}
            for _ in 0..<200 { _ = try? await HostClient.withTimeout(3600, procedure: "warmup") { () async throws -> Int in throw Failure() } }
            let mallocBefore = TimeoutMemoryTests.mallocInUse()
            let footprintBefore = TimeoutMemoryTests.footprint()
            for _ in 0..<5_000 {
                _ = try? await HostClient.withTimeout(3600, procedure: "p") { () async throws -> Int in throw Failure() }
            }
            for _ in 0..<5_000 {
                let task = Task {
                    try await HostClient.withTimeout(3600, procedure: "p") { () async throws -> Int in
                        // 一个响应取消的长操作。用 `Deadline.sleep`：被测的是外层时限，不让操作自己的 `Task.sleep` 混进增量。
                        try await Deadline.sleep(seconds: 3600)
                        return 1
                    }
                }
                task.cancel()
                _ = await task.result
            }
            TimeoutMemoryTests.check(
                "10,000 failed calls", malloc: TimeoutMemoryTests.mallocInUse() - mallocBefore,
                footprint: TimeoutMemoryTests.footprint() - footprintBefore, mallocLimit: 2 << 20, footprintLimit: 4 << 20
            )
        }
        print(String(decoding: result?.standardErrorContent ?? [], as: UTF8.self), terminator: "")
    }
}
