import Foundation

enum AgentJSON {
    static func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        do {
            return try decoder.decode(type, from: data)
        } catch {
            // 只有类型与位置，没有内容。
            throw AgentError.malformed("\(T.self): \(String(describing: Swift.type(of: error)))")
        }
    }

    static func encode(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return try encoder.encode(value)
    }

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        // RFC 3339，秒的小数位数不定（Go）：这里用不到，去掉。
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            let whole = text.replacing(/\.\d+/, with: "")
            guard let date = try? Date(whole, strategy: .iso8601) else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "not a time"))
            }
            return date
        }
        return decoder
    }()
}

/// 服务端经常驻连接发来的一条消息。
enum AgentStreamMessage: Decodable {
    case hello(AgentHello)
    case event(AgentEvent)

    private enum CodingKeys: String, CodingKey { case type, machine, running }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if try container.decode(String.self, forKey: .type) == "hello" {
            self = .hello(AgentHello(
                machine: try container.decodeIfPresent(String.self, forKey: .machine) ?? "",
                running: try container.decodeIfPresent([String: [AgentEvent]].self, forKey: .running) ?? [:]
            ))
        } else {
            self = .event(try AgentEvent(from: decoder))
        }
    }
}

extension AgentEvent: Decodable {
    private enum CodingKeys: String, CodingKey { case type, session, text, tool, approval, message, error }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        session = try c.decodeIfPresent(String.self, forKey: .session) ?? ""
        kind = switch try c.decode(String.self, forKey: .type) {
        case "started": .started(prompt: text)
        case "text": .text(text)
        case "tool", "tool_update": .tool(try c.decode(AgentToolChange.self, forKey: .tool))
        case "approval": .approval(try c.decode(AgentApproval.self, forKey: .approval))
        case "denied": .denied(text)
        case "compaction": .compaction
        case "notice": .notice(text)
        case "done": .done(try c.decodeIfPresent(AgentMessage.self, forKey: .message), try c.decodeIfPresent(AgentProblem.self, forKey: .error))
        case "rejected": .rejected(try c.decode(AgentProblem.self, forKey: .error))
        default: .other
        }
    }
}

extension AgentToolChange: Decodable {
    private enum CodingKeys: String, CodingKey { case id, name, title, kind, status, input }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        kind = try c.decodeIfPresent(String.self, forKey: .kind)
        status = try c.decodeIfPresent(String.self, forKey: .status)
        // 参数的形状由工具决定；不是对象时没有可显示的名称，忽略。
        input = (try? c.decodeIfPresent([String: JSONText].self, forKey: .input))?.mapValues(\.text)
    }
}

extension AgentApproval: Decodable {
    private enum CodingKeys: String, CodingKey { case id, title, detail, kind, grant, expires, answer }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        detail = try c.decodeIfPresent(String.self, forKey: .detail) ?? ""
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? ""
        grant = try c.decodeIfPresent(String.self, forKey: .grant) ?? ""
        expires = try c.decode(Date.self, forKey: .expires)
        answer = try c.decodeIfPresent(String.self, forKey: .answer) ?? ""
    }
}

extension AgentRequest: Encodable {
    private enum CodingKeys: String, CodingKey { case session, prompt, retry, context, images, cancel, approval, answer }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .prompt(let session, let text, let retry, let context, let images):
            try c.encode(session, forKey: .session)
            try c.encode(text, forKey: .prompt)
            if retry { try c.encode(true, forKey: .retry) }
            if !context.isEmpty { try c.encode(context, forKey: .context) }
            if !images.isEmpty { try c.encode(images, forKey: .images) }
        case .cancel(let session):
            try c.encode(session, forKey: .session)
            try c.encode(true, forKey: .cancel)
        case .answer(let approval, let answer):
            try c.encode(approval, forKey: .approval)
            try c.encode(answer, forKey: .answer)
        }
    }
}

/// 任意 JSON 值写成一行文字：字符串原样，其余是紧凑的 JSON。
private struct JSONText: Decodable {
    let text: String

    init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let value = try? c.decode(String.self) {
            text = value
        } else if let value = try? c.decode(Bool.self) {
            text = value ? "true" : "false"
        } else if let value = try? c.decode(Int.self) {
            text = String(value)
        } else if let value = try? c.decode(Double.self) {
            text = String(value)
        } else if let value = try? c.decode([JSONText].self) {
            text = "[" + value.map(\.text).joined(separator: ", ") + "]"
        } else if let value = try? c.decode([String: JSONText].self) {
            text = "{" + value.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value.text)" }.joined(separator: ", ") + "}"
        } else {
            text = "null"
        }
    }
}
