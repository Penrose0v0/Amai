import CoreGraphics
import Foundation
import Testing

// 冻结的参照值（`Fixtures/golden/<名字>.json`）。
//
// 这些测试原来把同一份输入分别交给进程内的实现（Swift 的存储层、Bridge、进程内驱动）与 Go Host，逐项比较。
// 删除 Swift 后端之前，进程内一侧的输出被录成这里的 JSON（录制时核对过 Host 一侧与它逐项相同），之后测试只跑 Host 一侧，
// 与录下的值比较。每个值按键记录；值经 `canonical` 投影成与进程无关的 JSON：结构体按存储属性、枚举按分支与关联值、
// 字典与集合按内容排序、时间取到毫秒（UTC 的 ISO 8601）、浮点数用 Swift 的最短往返写法。
//
// 有意改变了 Host 的行为（例如改了提示词、渲染或检索）时，从 Host 一侧重录：
// `AMAI_RECORD_GOLDEN=1 swift test --build-system native --skip-build --filter <测试>`，再审阅 JSON 的差异后提交。
final class Golden: @unchecked Sendable {
    enum Mode { case compare, record }

    static let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("Fixtures/golden", isDirectory: true)

    let name: String
    let mode: Mode
    private let expected: [String: Any]
    private var recorded: [String: Any] = [:]
    private var seen: Set<String> = []
    private let lock = NSLock()

    var file: URL { Self.directory.appendingPathComponent("\(name).json") }

    init(_ name: String, mode: Mode? = nil) throws {
        self.name = name
        self.mode = mode ?? (ProcessInfo.processInfo.environment["AMAI_RECORD_GOLDEN"] == "1" ? .record : .compare)
        if self.mode == .compare {
            let data = try Data(contentsOf: Self.directory.appendingPathComponent("\(name).json"))
            expected = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        } else {
            expected = [:]
        }
    }

    /// 录制时记下 `value`；比较时与录下的值逐字比较（规范化的 JSON 文本）。
    func check(_ key: String, _ value: Any?, sourceLocation: SourceLocation = #_sourceLocation) {
        let actual = Self.canonical(value)
        lock.withLock {
            if seen.contains(key) { Issue.record("golden \(name): key \(key) checked twice", sourceLocation: sourceLocation) }
            seen.insert(key)
            switch mode {
            case .record:
                recorded[key] = actual
            case .compare:
                guard let want = expected[key] else {
                    Issue.record("golden \(name): no recorded value for \(key)", sourceLocation: sourceLocation)
                    return
                }
                let a = Self.text(actual), b = Self.text(want)
                if a != b {
                    Issue.record("golden \(name): \(key) differs\n—— recorded ——\n\(b.prefix(4000))\n—— now ——\n\(a.prefix(4000))", sourceLocation: sourceLocation)
                }
            }
        }
    }

    /// 录制时写文件；比较时核对每个录下的键都比较过（测试没有悄悄少比一项）。
    func finish(sourceLocation: SourceLocation = #_sourceLocation) throws {
        try lock.withLock {
            switch mode {
            case .record:
                try FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
                let data = try JSONSerialization.data(withJSONObject: recorded, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
                try (data + Data("\n".utf8)).write(to: file)
            case .compare:
                let missing = Set(expected.keys).subtracting(seen).sorted()
                if !missing.isEmpty { Issue.record("golden \(name): not checked: \(missing.prefix(20))", sourceLocation: sourceLocation) }
            }
        }
    }

    static func text(_ value: Any) -> String {
        guard JSONSerialization.isValidJSONObject([value]),
              let data = try? JSONSerialization.data(withJSONObject: [value], options: [.sortedKeys, .withoutEscapingSlashes])
        else { return "\(value)" }
        return String(decoding: data, as: UTF8.self)
    }

    // ISO8601DateFormatter 的格式化是线程安全的。
    nonisolated(unsafe) private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        f.timeZone = TimeZone(identifier: "UTC")
        return f
    }()

    /// 与进程无关的 JSON 投影。
    static func canonical(_ value: Any?) -> Any {
        guard let value else { return NSNull() }
        switch value {
        case let v as String: return v
        case let v as Bool: return v
        case let v as Date:
            return iso.string(from: Date(timeIntervalSince1970: (v.timeIntervalSince1970 * 1000).rounded() / 1000))
        case let v as UUID: return v.uuidString
        case let v as URL: return v.absoluteString
        case let v as Data: return "base64:" + v.base64EncodedString()
        case let v as Double: return "\(v)"
        case let v as Float: return "\(v)"
        case let v as CGFloat: return "\(Double(v))"
        case let v as any BinaryInteger: return Int64(truncatingIfNeeded: v)
        default: break
        }
        let mirror = Mirror(reflecting: value)
        switch mirror.displayStyle {
        case .optional:
            guard let child = mirror.children.first else { return NSNull() }
            return canonical(child.value)
        case .collection:
            return mirror.children.map { canonical($0.value) }
        case .set:
            return mirror.children.map { canonical($0.value) }.sorted { text($0) < text($1) }
        case .dictionary:
            // 键是字符串：JSON 对象（写文件时按键排序）。其余：键值对按键的 JSON 文本排序（字典的遍历顺序每个进程不同）。
            let pairs = mirror.children.map { pair -> (Any, Any) in
                let parts = Mirror(reflecting: pair.value).children.map(\.value)
                return (canonical(parts.first), canonical(parts.dropFirst().first))
            }
            if pairs.allSatisfy({ $0.0 is String }) {
                return Dictionary(pairs.map { ($0.0 as! String, $0.1) }, uniquingKeysWith: { a, _ in a })
            }
            return pairs.map { [$0.0, $0.1] }.sorted { text($0[0]) < text($1[0]) }
        case .enum:
            guard let child = mirror.children.first else { return "\(value)" }
            return ["case": child.label ?? "\(value)", "value": canonical(child.value)]
        case .tuple:
            var out: [String: Any] = [:]
            for (index, child) in mirror.children.enumerated() { out[child.label ?? ".\(index)"] = canonical(child.value) }
            return out
        case .struct, .class:
            var out: [String: Any] = [:]
            for (index, child) in mirror.children.enumerated() { out[child.label ?? ".\(index)"] = canonical(child.value) }
            if out.isEmpty { return "\(value)" }
            return out
        default:
            return "\(value)"
        }
    }
}
