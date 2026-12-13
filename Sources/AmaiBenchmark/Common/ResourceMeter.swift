import Darwin
import Foundation

/// 一个阶段的资源消耗。各阶段在同一个进程里**顺序**运行，所以按阶段切开的进程级读数可以归到那一层；
/// 进程外的消耗（Claude Code 的子进程、云端模型）不在其中，单独说明。
public struct StageResources: Codable, Sendable, Equatable {
    public var stage: String
    public var wallSeconds: Double
    /// 本进程的用户态 + 内核态 CPU 时间。
    public var cpuSeconds: Double
    /// 这一阶段内结束的子进程的 CPU 时间（Claude Code CLI 等）。
    public var childCpuSeconds: Double
    /// 内核按进程记账的能耗（`ri_energy_nj`，CPU 侧的估算；不含 GPU / ANE / 屏幕）。
    public var energyJoules: Double?
    /// 内核记的 GPU 时间（`task_power_info_v2.gpu_energy.task_gpu_utilisation`）。为 0 时无法区分"没用 GPU"与"内核不上报"。
    public var gpuSeconds: Double?
    public var averageFootprintMB: Double
    public var peakFootprintMB: Double
    /// 这一阶段处理的内容时长（场景里的秒数），用来换算"每小时活动"的消耗。
    public var contentSeconds: Double?
}

/// 进程级资源读数的起止差。
final class ResourceMeter: @unchecked Sendable {
    private struct Snapshot {
        var wall: UInt64
        var cpuNanos: UInt64
        var energyNanojoules: UInt64
        var gpuNanos: UInt64
        var childCpu: Double
    }

    private let stage: String
    private let begin: Snapshot
    private let lock = NSLock()
    private var samples: [UInt64] = []
    private var sampler: Task<Void, Never>?

    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    init(_ stage: String) {
        self.stage = stage
        begin = Self.snapshot()
        record()
        sampler = Task.detached { [weak self] in
            while !Task.isCancelled {
                self?.record()
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    private func record() {
        let now = Self.footprint()
        lock.withLock { samples.append(now) }
    }

    static func footprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : 0
    }

    private static func snapshot() -> Snapshot {
        var usage = rusage_info_v6()
        let ok = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V6, $0) }
        } == 0
        var power = task_power_info_v2()
        var count = mach_msg_type_number_t(MemoryLayout<task_power_info_v2>.size / MemoryLayout<natural_t>.size)
        let powerOK = withUnsafeMutablePointer(to: &power) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_POWER_INFO_V2), $0, &count) }
        } == KERN_SUCCESS
        var children = rusage()
        getrusage(RUSAGE_CHILDREN, &children)
        func seconds(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
        let ticks = ok ? usage.ri_user_time + usage.ri_system_time : 0
        return Snapshot(
            wall: DispatchTime.now().uptimeNanoseconds,
            cpuNanos: ticks * UInt64(timebase.numer) / UInt64(timebase.denom),
            energyNanojoules: ok ? usage.ri_energy_nj : 0,
            gpuNanos: powerOK ? power.gpu_energy.task_gpu_utilisation : 0,
            childCpu: seconds(children.ru_utime) + seconds(children.ru_stime)
        )
    }

    func stop(contentSeconds: Double? = nil) -> StageResources {
        sampler?.cancel()
        record()
        let end = Self.snapshot()
        let all = lock.withLock { samples }
        let mb = all.map { Double($0) / 1_048_576 }
        let energy = end.energyNanojoules >= begin.energyNanojoules ? Double(end.energyNanojoules - begin.energyNanojoules) / 1e9 : nil
        let gpu = Double(end.gpuNanos &- begin.gpuNanos) / 1e9
        return StageResources(
            stage: stage, wallSeconds: Double(end.wall - begin.wall) / 1e9, cpuSeconds: Double(end.cpuNanos &- begin.cpuNanos) / 1e9,
            childCpuSeconds: max(0, end.childCpu - begin.childCpu),
            // 读数为 0：这台机器的内核没有给出能耗记账（或这一段确实没有消耗），不当作测到了 0。
            energyJoules: energy.flatMap { $0 > 0 ? $0 : nil },
            gpuSeconds: gpu > 0 ? gpu : nil,
            averageFootprintMB: mb.isEmpty ? 0 : mb.reduce(0, +) / Double(mb.count), peakFootprintMB: mb.max() ?? 0,
            contentSeconds: contentSeconds
        )
    }
}
