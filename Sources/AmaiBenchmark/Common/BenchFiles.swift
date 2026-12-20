import Darwin
import Foundation

/// 结果文件的编码：结果与明细都是排好键的 JSON，日期按 ISO 8601。
public enum BenchmarkFiles {
    public static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        e.dateEncodingStrategy = .iso8601
        return e
    }

    public static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    public static func lines<T: Encodable>(_ values: [T]) throws -> String {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        e.dateEncodingStrategy = .iso8601
        return try values.map { String(decoding: try e.encode($0), as: UTF8.self) }.joined(separator: "\n") + "\n"
    }
}

/// 写进结果的运行环境：代码版本与机器。
enum BenchEnvironment {
    static func gitState() -> (commit: String?, dirty: Bool?) {
        func git(_ args: [String]) -> String? {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.arguments = args
            let out = Pipe()
            p.standardOutput = out
            p.standardError = Pipe()
            guard (try? p.run()) != nil else { return nil }
            p.waitUntilExit()
            guard p.terminationStatus == 0 else { return nil }
            return String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let commit = git(["rev-parse", "--short=12", "HEAD"])
        let status = git(["status", "--porcelain", "--untracked-files=no"])
        return (commit, status.map { !$0.isEmpty })
    }

    static func machine() -> String {
        func sysctl(_ name: String) -> String? {
            var size = 0
            guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
            var buffer = [CChar](repeating: 0, count: size)
            guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
            return String(cString: buffer)
        }
        let memory = ProcessInfo.processInfo.physicalMemory / 1_073_741_824
        let os = ProcessInfo.processInfo.operatingSystemVersion
        return "\(sysctl("machdep.cpu.brand_string") ?? sysctl("hw.model") ?? "Mac") · \(memory) GB · macOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
    }
}

/// 一次 Agent 运行的结构记录（只有数量）。
public struct AgentRunStat: Codable, Sendable {
    public var label: String
    public var mode: String
    public var status: String
    public var failure: String?
    public var steps: Int
    public var toolCalls: Int
    public var invalidToolCalls: Int
    public var inputTokens: Int
    public var cachedInputTokens: Int
    public var outputTokens: Int
    public var seconds: Double
    public var writesAccepted: Int
    public var writesRejected: Int
    public var rejectReasons: [String: Int]
    public var error: String?
    /// 这是同一段的第几次尝试（从 1 起）。评测在一段没有正常结束时重试一次；旧版评测不填。
    public var attempt: Int? = nil
    /// 被测系统在这次运行内部重试过模型调用时，连同被丢弃的那几次在内的实际消耗；没有（或不上报）时为 nil。
    public var allAttempts: SUTTokenUsage? = nil
}

/// 一次工具调用的记录：工具名、参数、返回的正文。只在 Benchmark 的隔离数据上使用。
public struct ToolCallRecord: Codable, Sendable {
    public var run: Int
    public var tool: String
    public var arguments: [String: String]
    public var text: String
    public var isError: Bool
}
