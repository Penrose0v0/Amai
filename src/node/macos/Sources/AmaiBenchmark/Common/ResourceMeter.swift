import Darwin
import Foundation

/// 一个阶段的资源消耗。各阶段在同一个进程里**顺序**运行，所以按阶段切开的进程级读数可以归到那一层；
/// 进程外的消耗（Claude Code 的子进程、云端模型）不在其中，单独说明。
///
/// 这些字段量的是**评测进程自己**（感知在这个进程里）。被测系统在另一个进程里，
/// 它那一侧的读数在 `hub` 里，两个进程合起来的内存在 `combined…` 里。
/// 评价另一个进程里的 Node 时，入库阶段的这些字段量的是那个进程（没有 GPU 与子进程的读数）；其余阶段不变。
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
    /// 被测系统所在进程（Hub）的读数；被测系统与评测在同一个进程里时为 nil。
    public var hub: HubResources? = nil

    /// 结果文件里这一项的键仍是 `host`（改名之前的运行结果与基线照常可比）。
    enum CodingKeys: String, CodingKey {
        case stage, wallSeconds, cpuSeconds, childCpuSeconds, energyJoules, gpuSeconds, averageFootprintMB, peakFootprintMB, contentSeconds
        case hub = "host"
    }
}

/// 被测系统所在进程（可以不止一个）在一个阶段里的消耗。
public struct HubResources: Codable, Sendable, Equatable {
    /// 各 Hub 进程的用户态 + 内核态 CPU 时间之和（评测从外面读 `proc_pid_rusage`）。
    public var cpuSeconds: Double
    /// Hub 自己报告的、这一阶段内结束的子进程的 CPU 时间（评测进程读不到别的进程的子进程）；不上报时为 nil。
    public var childCpuSeconds: Double?
    public var energyJoules: Double?
    /// 各 Hub 进程 phys_footprint 之和的平均与峰值。
    public var averageFootprintMB: Double
    public var peakFootprintMB: Double
    /// 同一采样时刻评测进程与各 Hub 进程 phys_footprint 之和的平均与峰值。两边的峰值不同时出现，不能把两个峰值相加。
    public var combinedAverageFootprintMB: Double
    public var combinedPeakFootprintMB: Double
}

/// 阶段起止时从被测系统取到的东西：它所在的进程，以及它自己报告的累计读数。
struct HubProbe: Sendable {
    var pids: [Int32]
    var reading: SUTResourceReading?

    /// 被测系统在别的进程里时取一次；在本进程里（没有 Hub 进程）时为 nil，评测不做任何额外的读取。
    static func take(_ sut: any SystemUnderTest, pids: [Int32]) async -> HubProbe? {
        guard !pids.isEmpty else { return nil }
        return HubProbe(pids: pids, reading: await sut.resourceReading())
    }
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

    /// 另一个进程的累计读数。
    struct ProcessReading {
        var cpuNanos: UInt64
        var energyNanojoules: UInt64
        var footprint: UInt64
    }

    private let stage: String
    private let begin: Snapshot
    private let node: Int32?
    private let hub: HubProbe?
    private let hubBegin: [ProcessReading?]
    private let lock = NSLock()
    private var samples: [UInt64] = []
    /// 与 `samples` 同一时刻的各 Hub 进程 phys_footprint 之和。
    private var hubSamples: [UInt64] = []
    private var sampler: Task<Void, Never>?

    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    /// - Parameter hub: 被测系统所在的进程（`HubProbe.take`）；被测系统在本进程里时为 nil。
    /// - Parameter node: 感知所在的进程；在本进程里时为 nil。
    init(_ stage: String, hub: HubProbe? = nil, node: Int32? = nil) {
        self.stage = stage
        self.hub = hub
        self.node = node
        begin = Self.snapshot(of: node)
        hubBegin = (hub?.pids ?? []).map(Self.reading(of:))
        record()
        sampler = Task.detached { [weak self] in
            while !Task.isCancelled {
                self?.record()
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    private func record() {
        let now = node.map { Self.reading(of: $0)?.footprint ?? 0 } ?? Self.footprint()
        if let hub {
            let other = hub.pids.reduce(UInt64(0)) { $0 + (Self.reading(of: $1)?.footprint ?? 0) }
            lock.withLock { samples.append(now); hubSamples.append(other) }
        } else {
            lock.withLock { samples.append(now) }
        }
    }

    static func footprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : 0
    }

    /// 另一个进程的 CPU 时间、能耗与 phys_footprint（`proc_pid_rusage`；同一个用户的进程可以读）。读不到时为 nil。
    static func reading(of pid: Int32) -> ProcessReading? {
        var usage = rusage_info_v6()
        let ok = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V6, $0) }
        } == 0
        guard ok else { return nil }
        return ProcessReading(
            cpuNanos: (usage.ri_user_time + usage.ri_system_time) * UInt64(timebase.numer) / UInt64(timebase.denom),
            energyNanojoules: usage.ri_energy_nj, footprint: usage.ri_phys_footprint
        )
    }

    private static func snapshot(of node: Int32?) -> Snapshot {
        if let node {
            let reading = reading(of: node)
            return Snapshot(
                wall: DispatchTime.now().uptimeNanoseconds, cpuNanos: reading?.cpuNanos ?? 0, energyNanojoules: reading?.energyNanojoules ?? 0,
                gpuNanos: 0, childCpu: 0
            )
        }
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

    /// - Parameter hub: 阶段结束时再取的一次（`HubProbe.take`），用来算 Hub 自己报告的子进程 CPU 的差。
    func stop(contentSeconds: Double? = nil, hub end: HubProbe? = nil) -> StageResources {
        sampler?.cancel()
        record()
        let endSnapshot = Self.snapshot(of: node)
        let hubEnd = (hub?.pids ?? []).map(Self.reading(of:))
        let (all, others) = lock.withLock { (samples, hubSamples) }
        let mb = all.map { Double($0) / 1_048_576 }
        let energy = endSnapshot.energyNanojoules >= begin.energyNanojoules ? Double(endSnapshot.energyNanojoules - begin.energyNanojoules) / 1e9 : nil
        let gpu = Double(endSnapshot.gpuNanos &- begin.gpuNanos) / 1e9
        var out = StageResources(
            stage: stage, wallSeconds: Double(endSnapshot.wall - begin.wall) / 1e9, cpuSeconds: Double(endSnapshot.cpuNanos &- begin.cpuNanos) / 1e9,
            childCpuSeconds: max(0, endSnapshot.childCpu - begin.childCpu),
            // 读数为 0：这台机器的内核没有给出能耗记账（或这一段确实没有消耗），不当作测到了 0。
            energyJoules: energy.flatMap { $0 > 0 ? $0 : nil },
            gpuSeconds: gpu > 0 ? gpu : nil,
            averageFootprintMB: mb.isEmpty ? 0 : mb.reduce(0, +) / Double(mb.count), peakFootprintMB: mb.max() ?? 0,
            contentSeconds: contentSeconds
        )
        if let hub {
            // 起止都读得到的进程才计入（阶段中途退出的进程读不到结束时的累计值）。
            var cpu = 0.0, joules = 0.0
            for (a, b) in zip(hubBegin, hubEnd) {
                guard let a, let b else { continue }
                cpu += Double(b.cpuNanos &- a.cpuNanos) / 1e9
                if b.energyNanojoules >= a.energyNanojoules { joules += Double(b.energyNanojoules - a.energyNanojoules) / 1e9 }
            }
            let otherMB = others.map { Double($0) / 1_048_576 }
            let combined = zip(mb, otherMB).map { $0 + $1 }
            let child: Double? = if let a = hub.reading, let b = end?.reading { max(0, b.childCpuSeconds - a.childCpuSeconds) } else { nil }
            out.hub = HubResources(
                cpuSeconds: cpu, childCpuSeconds: child, energyJoules: joules > 0 ? joules : nil,
                averageFootprintMB: otherMB.isEmpty ? 0 : otherMB.reduce(0, +) / Double(otherMB.count), peakFootprintMB: otherMB.max() ?? 0,
                combinedAverageFootprintMB: combined.isEmpty ? 0 : combined.reduce(0, +) / Double(combined.count), combinedPeakFootprintMB: combined.max() ?? 0
            )
        }
        return out
    }
}
