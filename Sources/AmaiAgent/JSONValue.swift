import Foundation

/// 工具参数与 schema 使用的 JSON 值。`Sendable`，可以跨并发域交给工具的处理函数；
/// 校验与执行用的是同一份解析结果，不会出现"校验的是一份、执行的是另一份"。
public enum JSONValue: Sendable, Equatable {
    case null
    case bool(Bool)
    /// 没有小数部分、且在 `Int` 范围内的数。
    case integer(Int)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public enum ParseError: Error, Equatable {
        case invalidJSON
    }

    /// 解析一段 JSON 文本（允许顶层是任意 JSON 值）。
    public init(parsing json: String) throws(ParseError) {
        guard let any = try? JSONSerialization.jsonObject(with: Data(json.utf8), options: [.fragmentsAllowed]),
              let value = JSONValue(foundation: any)
        else { throw .invalidJSON }
        self = value
    }

    /// 从 `JSONSerialization` 的结果转换。遇到不属于 JSON 的值（例如非有限的数）时返回 nil。
    init?(foundation any: Any) {
        switch any {
        case is NSNull:
            self = .null
        case let number as NSNumber:
            // 布尔在 Foundation 里也是 NSNumber，必须先按类型区分，否则 true 会被当成 1。
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                self = .bool(number.boolValue)
            } else if let integer = Int(exactly: number) {
                // `5.0` 也落在这里；超出 `Int` 范围的整数走下面的 `number`，不会被截成错误的值。
                self = .integer(integer)
            } else {
                let double = number.doubleValue
                guard double.isFinite else { return nil }
                self = .number(double)
            }
        case let string as String:
            self = .string(string)
        case let array as [Any]:
            var items: [JSONValue] = []
            items.reserveCapacity(array.count)
            for element in array {
                guard let item = JSONValue(foundation: element) else { return nil }
                items.append(item)
            }
            self = .array(items)
        case let dictionary as [String: Any]:
            var members: [String: JSONValue] = [:]
            members.reserveCapacity(dictionary.count)
            for (key, element) in dictionary {
                guard let member = JSONValue(foundation: element) else { return nil }
                members[key] = member
            }
            self = .object(members)
        default:
            return nil
        }
    }

    var foundation: Any {
        switch self {
        case .null: NSNull()
        case .bool(let value): value
        case .integer(let value): value
        case .number(let value): value
        case .string(let value): value
        case .array(let items): items.map(\.foundation)
        case .object(let members): members.mapValues(\.foundation)
        }
    }

    /// 键按字典序排列的紧凑 JSON 文本：同一个值总是得到同样的字节，用于摘要。
    public var canonicalJSON: String {
        let options: JSONSerialization.WritingOptions = [.sortedKeys, .fragmentsAllowed, .withoutEscapingSlashes]
        guard let data = try? JSONSerialization.data(withJSONObject: foundation, options: options) else { return "null" }
        return String(decoding: data, as: UTF8.self)
    }

    public var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    public var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    /// 整数，或没有小数部分的数（`5.0`）。
    public var intValue: Int? {
        switch self {
        case .integer(let value): value
        case .number(let value): Int(exactly: value)
        default: nil
        }
    }

    public var doubleValue: Double? {
        switch self {
        case .integer(let value): Double(value)
        case .number(let value): value
        default: nil
        }
    }

    public var arrayValue: [JSONValue]? {
        if case .array(let items) = self { return items }
        return nil
    }

    public var objectValue: [String: JSONValue]? {
        if case .object(let members) = self { return members }
        return nil
    }

    /// 按 JSON 的语义比较：`1` 与 `1.0` 相等。用于 `enum` 校验。
    func isSameJSON(as other: JSONValue) -> Bool {
        if let a = doubleValue, let b = other.doubleValue { return a == b }
        return self == other
    }
}

/// 通过了 schema 校验的工具参数（一个 JSON 对象）。
public struct ToolArguments: Sendable, Equatable {
    public let values: [String: JSONValue]

    public init(_ values: [String: JSONValue] = [:]) {
        self.values = values
    }

    public subscript(_ key: String) -> JSONValue? { values[key] }

    public func string(_ key: String) -> String? { values[key]?.stringValue }
    public func int(_ key: String) -> Int? { values[key]?.intValue }
    public func double(_ key: String) -> Double? { values[key]?.doubleValue }
    public func bool(_ key: String) -> Bool? { values[key]?.boolValue }

    /// 字符串数组；有任何一个元素不是字符串时返回 nil。
    public func strings(_ key: String) -> [String]? {
        guard let items = values[key]?.arrayValue else { return nil }
        let strings = items.compactMap(\.stringValue)
        return strings.count == items.count ? strings : nil
    }

    public var canonicalJSON: String { JSONValue.object(values).canonicalJSON }
}
