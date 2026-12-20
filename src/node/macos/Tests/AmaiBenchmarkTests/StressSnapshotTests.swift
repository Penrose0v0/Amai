import Foundation
import Testing
@testable import AmaiBenchmark

// 压力场景由程序按参数生成；结果里压力数据集的 `sha256` 是参数文件的摘要，不覆盖生成出来的内容。
// 这里的快照把内容补上：`eval/benchmark/datasets/stress/snapshots/<名字>.json` 是 8 份参数的每一档生成结果的完整内容
//（36 个场景），在生成器还是各实验函数里的闭包时录下。测试断言生成器现在的输出与快照逐值相等。
//
// 有意改动生成器或参数之后重新生成：`AMAI_BENCH_RECORD_STRESS=1 swift test --build-system native --filter StressSnapshot`
//（随后要重录基线：压力曲线与 14 条压力测量的含义变了）。

private let snapshotRepository = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

/// 一份参数文件的每一档各生成一个场景。
struct StressSnapshot: Codable {
    struct Level: Codable {
        var level: Double
        var scenario: Scenario
    }

    var id: String
    /// 生成这份快照时参数文件的摘要（结果里压力数据集的 `sha256` 取的就是它）。
    var parametersSha256: String
    var levels: [Level]

    static func encode(_ snapshot: StressSnapshot) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(snapshot) + Data("\n".utf8)
    }
}

@Suite("Stress scenario snapshots")
struct StressSnapshotTests {
    static let names = ["ax-imbalance", "background", "crowding", "crowding-backlog", "low-info-dwell", "similar-text", "switching", "transient"]
    static let stress = snapshotRepository.appendingPathComponent("eval/benchmark/datasets/stress", isDirectory: true)

    static func generate(_ name: String) throws -> StressSnapshot {
        let parameters = stress.appendingPathComponent("\(name).json")
        let spec = try JSONDecoder().decode(StressSpec.self, from: Data(contentsOf: parameters))
        return StressSnapshot(id: spec.id, parametersSha256: TextMetrics.sha256(file: parameters), levels: try spec.levels.map { level in
            StressSnapshot.Level(level: level, scenario: try #require(StressSuite.scenario(name, spec: spec, level: level)))
        })
    }

    @Test("every generator reproduces its snapshot value for value", arguments: names)
    func snapshot(_ name: String) throws {
        let generated = try Self.generate(name)
        let file = Self.stress.appendingPathComponent("snapshots/\(name).json")
        if ProcessInfo.processInfo.environment["AMAI_BENCH_RECORD_STRESS"] == "1" {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try StressSnapshot.encode(generated).write(to: file)
            return
        }
        let stored = try Data(contentsOf: file)
        let snapshot = try JSONDecoder().decode(StressSnapshot.self, from: stored)
        // 参数文件没有变：快照与结果里记的摘要说的是同一份参数。
        #expect(snapshot.id == name && snapshot.parametersSha256 == generated.parametersSha256)
        #expect(snapshot.levels.map(\.level) == generated.levels.map(\.level))
        // 逐档：读回的场景与当场生成的场景内容相同（按键排序重新编码后的摘要），并且合格。
        for (old, new) in zip(snapshot.levels, generated.levels) {
            #expect(old.scenario.digest == new.scenario.digest, "\(name) 在 \(new.level) 这一档的生成结果与快照不同")
            try old.scenario.validate()
        }
        // 整个文件逐字节相同：没有哪个字段在编码时被略去或改了写法。
        #expect(try StressSnapshot.encode(generated) == stored, "\(name) 的快照文件与生成器的输出不是同一份字节")
    }

    @Test("the snapshots cover exactly the eight parameter files and their thirty-six levels")
    func coverage() throws {
        let parameters = try FileManager.default.contentsOfDirectory(at: Self.stress, includingPropertiesForKeys: nil).filter { $0.pathExtension == "json" }
        #expect(Set(parameters.map { $0.deletingPathExtension().lastPathComponent }) == Set(Self.names))
        let snapshots = try FileManager.default.contentsOfDirectory(at: Self.stress.appendingPathComponent("snapshots"), includingPropertiesForKeys: nil).filter { $0.pathExtension == "json" }
        #expect(Set(snapshots.map { $0.deletingPathExtension().lastPathComponent }) == Set(Self.names))
        #expect(try Self.names.map { try Self.generate($0).levels.count }.reduce(0, +) == 36)
    }
}
