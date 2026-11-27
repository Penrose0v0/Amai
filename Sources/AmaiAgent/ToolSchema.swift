import Foundation

// 工具参数的 JSON Schema 校验。只实现工具定义用得到的子集；**不认识的关键字在定义工具时报错**，
// 而不是在运行时被悄悄忽略——这样"给模型看的 schema"与"宿主实际执行的约束"不会不一致。
//
// 支持范围：
//   通用    type（单个或数组；object / array / string / integer / number / boolean / null）、enum
//   object  properties、required、additionalProperties（只接受布尔值）
//   string  minLength、maxLength（按 Unicode 码位计）
//   数值    minimum、maximum、exclusiveMinimum、exclusiveMaximum（数值形式）
//   array   items（单个 schema）、minItems、maxItems
//   注解    description、title、default、examples（不参与校验）
//
// 与标准 JSON Schema 的差异：
//   - 根必须是 `"type": "object"`。
//   - 没有写 `additionalProperties` 时按 false 处理：未知字段会被拒绝并告诉模型有哪些字段可用。
//     只有显式写 `"additionalProperties": true` 才放行（放行的字段不做任何校验）。
//   - 不做类型转换：`"5"` 不会被当成整数 5。模型会收到说明并自行改正。
//   - 不支持 $ref、oneOf / anyOf / allOf / not、pattern、format、const、patternProperties、uniqueItems 等。

/// 工具定义不合格。在构造 `AgentTool` / `ToolCatalog` 时抛出，属于编程错误，不会在运行中出现。
public enum ToolDefinitionError: Error, Equatable, CustomStringConvertible {
    /// 名称必须是 1–64 个字母、数字、下划线或连字符（各 Provider 的共同约束）。
    case invalidName(String)
    case duplicateName(String)
    case schemaIsNotJSON(tool: String)
    /// 根 schema 必须是 `"type": "object"`。
    case schemaRootIsNotObject(tool: String)
    case unsupportedKeyword(tool: String, path: String, keyword: String)
    case invalidKeywordValue(tool: String, path: String, keyword: String)

    public var description: String {
        switch self {
        case .invalidName(let name): "工具名不合法：\(name)"
        case .duplicateName(let name): "工具名重复：\(name)"
        case .schemaIsNotJSON(let tool): "工具 \(tool) 的参数 schema 不是合法的 JSON"
        case .schemaRootIsNotObject(let tool): "工具 \(tool) 的参数 schema 的根必须是 type: object"
        case .unsupportedKeyword(let tool, let path, let keyword):
            "工具 \(tool) 的参数 schema 在 \(path) 使用了不支持的关键字 \(keyword)"
        case .invalidKeywordValue(let tool, let path, let keyword):
            "工具 \(tool) 的参数 schema 在 \(path) 的 \(keyword) 取值不合法"
        }
    }
}

enum JSONType: String, Sendable, CaseIterable {
    case object, array, string, integer, number, boolean, null

    func accepts(_ value: JSONValue) -> Bool {
        switch (self, value) {
        case (.object, .object), (.array, .array), (.string, .string), (.boolean, .bool), (.null, .null): true
        case (.integer, .integer), (.number, .integer), (.number, .number): true
        // JSON Schema：没有小数部分的数也是 integer。
        case (.integer, .number(let double)): Int(exactly: double) != nil
        default: false
        }
    }

    static func name(of value: JSONValue) -> String {
        switch value {
        case .null: "null"
        case .bool: "boolean"
        case .integer: "integer"
        case .number: "number"
        case .string: "string"
        case .array: "array"
        case .object: "object"
        }
    }
}

/// 编译后的 schema。只读、可在并发域之间共享。
struct ToolSchema: Sendable {
    final class Node: Sendable {
        let types: [JSONType]?
        let enumeration: [JSONValue]?
        let properties: [String: Node]
        let required: [String]
        let allowsUnknownFields: Bool
        let items: Node?
        let minimum: Double?
        let maximum: Double?
        let exclusiveMinimum: Double?
        let exclusiveMaximum: Double?
        let minLength: Int?
        let maxLength: Int?
        let minItems: Int?
        let maxItems: Int?

        init(_ schema: [String: JSONValue], tool: String, path: String) throws(ToolDefinitionError) {
            func invalid(_ keyword: String) -> ToolDefinitionError {
                .invalidKeywordValue(tool: tool, path: path, keyword: keyword)
            }
            for keyword in schema.keys.sorted() where !Self.supportedKeywords.contains(keyword) {
                throw .unsupportedKeyword(tool: tool, path: path, keyword: keyword)
            }

            switch schema["type"] {
            case nil:
                types = nil
            case .string(let name):
                guard let type = JSONType(rawValue: name) else { throw invalid("type") }
                types = [type]
            case .array(let names):
                var parsed: [JSONType] = []
                for name in names {
                    guard let raw = name.stringValue, let type = JSONType(rawValue: raw) else { throw invalid("type") }
                    parsed.append(type)
                }
                guard !parsed.isEmpty else { throw invalid("type") }
                types = parsed
            default:
                throw invalid("type")
            }

            switch schema["enum"] {
            case nil: enumeration = nil
            case .array(let values) where !values.isEmpty: enumeration = values
            default: throw invalid("enum")
            }

            var properties: [String: Node] = [:]
            switch schema["properties"] {
            case nil: break
            case .object(let members):
                for name in members.keys.sorted() {
                    guard case .object(let child) = members[name] else { throw invalid("properties") }
                    properties[name] = try Node(child, tool: tool, path: path == "#" ? name : "\(path).\(name)")
                }
            default: throw invalid("properties")
            }
            self.properties = properties

            switch schema["required"] {
            case nil: required = []
            case .array(let names):
                var parsed: [String] = []
                for name in names {
                    // 必填字段必须在 properties 里声明，否则它永远通不过"未知字段"检查。
                    guard let raw = name.stringValue, properties[raw] != nil else { throw invalid("required") }
                    parsed.append(raw)
                }
                required = parsed
            default: throw invalid("required")
            }

            switch schema["additionalProperties"] {
            case nil: allowsUnknownFields = false
            case .bool(let allowed): allowsUnknownFields = allowed
            default: throw invalid("additionalProperties")
            }

            switch schema["items"] {
            case nil: items = nil
            case .object(let child): items = try Node(child, tool: tool, path: "\(path)[]")
            default: throw invalid("items")
            }

            func number(_ keyword: String) throws(ToolDefinitionError) -> Double? {
                guard let value = schema[keyword] else { return nil }
                guard let double = value.doubleValue else { throw invalid(keyword) }
                return double
            }
            func count(_ keyword: String) throws(ToolDefinitionError) -> Int? {
                guard let value = schema[keyword] else { return nil }
                guard let int = value.intValue, int >= 0 else { throw invalid(keyword) }
                return int
            }
            minimum = try number("minimum")
            maximum = try number("maximum")
            exclusiveMinimum = try number("exclusiveMinimum")
            exclusiveMaximum = try number("exclusiveMaximum")
            minLength = try count("minLength")
            maxLength = try count("maxLength")
            minItems = try count("minItems")
            maxItems = try count("maxItems")
        }

        static let supportedKeywords: Set<String> = [
            "type", "enum", "properties", "required", "additionalProperties", "items",
            "minimum", "maximum", "exclusiveMinimum", "exclusiveMaximum",
            "minLength", "maxLength", "minItems", "maxItems",
            "description", "title", "default", "examples",
        ]
    }

    let root: Node
    /// 键排序后的 schema 文本，用于工具目录的摘要。
    let canonicalJSON: String

    init(json: String, tool: String) throws(ToolDefinitionError) {
        guard let value = try? JSONValue(parsing: json) else { throw .schemaIsNotJSON(tool: tool) }
        guard case .object(let members) = value, members["type"] == .string("object") else {
            throw .schemaRootIsNotObject(tool: tool)
        }
        root = try Node(members, tool: tool, path: "#")
        canonicalJSON = value.canonicalJSON
    }

    /// 校验之前对一类常见的模型错误放宽：顶层字段声明为"短字符串的数组"（元素有不超过 `coercibleItemLength` 的 maxLength），
    /// 模型却给了一个字符串。本机模型经常这样做（把 `["b:1","b:2"]` 写成 `"b:1, b:2"` 或 `"[\"b:1\"]"`）。
    /// 字符串是 JSON 数组时按数组解析；否则按逗号、分号、换行与空白切开。只放宽这一种情况，其余照常严格校验。
    func coerced(_ arguments: [String: JSONValue]) -> [String: JSONValue] {
        var result = arguments
        for (name, value) in arguments {
            guard case .string(let text) = value, let node = root.properties[name],
                  node.types == [.array], let item = node.items, item.types == [.string],
                  let limit = item.maxLength, limit <= Self.coercibleItemLength
            else { continue }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("["), let parsed = try? JSONValue(parsing: trimmed), case .array = parsed {
                result[name] = parsed
                continue
            }
            // 先把"前缀 + 冒号 + 空格"粘回去（`b: 123`），再切：否则会切成 `b:` 和 `123` 两段。
            let joined = trimmed.replacingOccurrences(of: #"([A-Za-z])\s*[:：]\s+"#, with: "$1:", options: .regularExpression)
            let parts = joined.split(whereSeparator: { ",，、;；\n\t ".contains($0) }).map { JSONValue.string(String($0)) }
            result[name] = .array(parts)
        }
        return result
    }

    static let coercibleItemLength = 80

    /// 一次校验最多报告的问题数：够模型改正即可，不让一份很糟的参数占满上下文。
    static let maxReportedProblems = 8

    /// 校验参数。返回可读的问题列表；为空表示合格。
    /// 问题描述只引用 schema 里的字段名与取值（由 Amai 定义，可信），不回显模型给出的值。
    func validate(_ arguments: [String: JSONValue]) -> [String] {
        var problems: [String] = []
        Self.check(.object(arguments), against: root, path: "", into: &problems)
        if problems.count > Self.maxReportedProblems {
            problems = Array(problems.prefix(Self.maxReportedProblems)) + ["（还有其他问题，先改正以上各项）"]
        }
        return problems
    }

    private static func check(_ value: JSONValue, against node: Node, path: String, into problems: inout [String]) {
        guard problems.count <= maxReportedProblems else { return }
        let subject = path.isEmpty ? "参数" : "字段 \(path)"

        if let types = node.types, !types.contains(where: { $0.accepts(value) }) {
            let expected = types.map(\.rawValue).joined(separator: " 或 ")
            problems.append("\(subject) 应为 \(expected)，收到的是 \(JSONType.name(of: value))")
            return
        }
        if let allowed = node.enumeration, !allowed.contains(where: { $0.isSameJSON(as: value) }) {
            let listed = allowed.prefix(20).map(\.canonicalJSON).joined(separator: "、")
            problems.append("\(subject) 的取值必须是以下之一：\(listed)")
            return
        }

        switch value {
        case .string(let string):
            let length = string.unicodeScalars.count
            if let max = node.maxLength, length > max {
                problems.append("\(subject) 过长：最多 \(max) 个字符，收到 \(length) 个")
            }
            if let min = node.minLength, length < min {
                problems.append("\(subject) 过短：至少 \(min) 个字符")
            }
        case .integer, .number:
            guard let number = value.doubleValue else { return }
            if let min = node.minimum, number < min { problems.append("\(subject) 不能小于 \(format(min))") }
            if let max = node.maximum, number > max { problems.append("\(subject) 不能大于 \(format(max))") }
            if let min = node.exclusiveMinimum, number <= min { problems.append("\(subject) 必须大于 \(format(min))") }
            if let max = node.exclusiveMaximum, number >= max { problems.append("\(subject) 必须小于 \(format(max))") }
        case .array(let items):
            if let max = node.maxItems, items.count > max {
                problems.append("\(subject) 的元素过多：最多 \(max) 个，收到 \(items.count) 个")
            }
            if let min = node.minItems, items.count < min {
                problems.append("\(subject) 的元素过少：至少 \(min) 个")
            }
            if let itemNode = node.items {
                for (index, item) in items.enumerated() {
                    check(item, against: itemNode, path: "\(path)[\(index)]", into: &problems)
                }
            }
        case .object(let members):
            for name in node.required where members[name] == nil {
                problems.append("缺少必填字段 \(path.isEmpty ? name : "\(path).\(name)")")
            }
            if !node.allowsUnknownFields {
                let unknown = members.keys.filter { node.properties[$0] == nil }.sorted()
                if !unknown.isEmpty {
                    let shown = unknown.prefix(5).map(displayName).joined(separator: "、")
                    let available = node.properties.keys.sorted().joined(separator: "、")
                    let location = path.isEmpty ? "" : "（位于 \(path)）"
                    problems.append("不认识的字段\(location)：\(shown)。可用的字段：\(available.isEmpty ? "（无）" : available)")
                }
            }
            for name in members.keys.sorted() {
                guard let child = node.properties[name], let member = members[name] else { continue }
                check(member, against: child, path: path.isEmpty ? name : "\(path).\(name)", into: &problems)
            }
        case .null, .bool:
            break
        }
    }

    private static func format(_ number: Double) -> String {
        if let int = Int(exactly: number) { return String(int) }
        return String(number)
    }

    /// 模型给出的字段名只有在形如普通标识符时才回显；其余情况（很长、含空白或标点）可能是被注入的文字，不放进宿主消息。
    static func displayName(_ name: String) -> String {
        let safe = !name.isEmpty && name.utf8.count <= 64 && name.unicodeScalars.allSatisfy { scalar in
            scalar.isASCII && (scalar.properties.isAlphabetic || ("0"..."9").contains(scalar) || scalar == "_" || scalar == "-" || scalar == ".")
        }
        return safe ? name : "（名称不是合法的标识符，已省略）"
    }
}
