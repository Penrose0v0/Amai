import AmaiCore
import CryptoKit
import Foundation

// 工具目录：一份定义，两种投影（refactor-plan §5.5）。
//   投影一（本模块实现）：进程内直接调用，供原生循环使用——`ToolCatalog.chatToolSpecs` 给模型，`AgentRunHost.invoke` 执行。
//   投影二（尚未实现）：内部 MCP 入口，供子进程类 Runtime 使用。为了不妨碍它：schema 是 JSON 字符串，
//   参数是 JSON 值，结果 `ToolOutput` 可序列化且形状与 MCP 的 `tools/call` 结果一致（内容块 + isError）。
// 无论哪种投影，执行都经过同一个 `AgentRunHost`，校验、预算、访问主体、结果封装与审计只有一份实现。

/// 一次工具调用的宿主上下文。由宿主构造，工具只能读取。
public struct ToolContext: Sendable {
    /// 这次运行绑定的访问主体：由执行器所用的模型决定，工具向存储层查询时必须原样传入。
    /// 它不来自工具参数，Agent 无法指定或更改。
    public let principal: AccessPrincipal
    /// 本次运行的标识；写入类工具用它关联运行记录与读取记录。
    public let runID: UUID
    /// 结果文本的长度预算（字符）。超出的部分会被宿主截断并告知模型；能分页的工具应当自己按它分页。
    public let resultCharacterBudget: Int
    /// 当前执行器能否把图像结果交给模型。为 false 时返回的图像会被宿主省略。
    public let supportsImages: Bool

    public init(principal: AccessPrincipal, runID: UUID, resultCharacterBudget: Int, supportsImages: Bool) {
        self.principal = principal
        self.runID = runID
        self.resultCharacterBudget = resultCharacterBudget
        self.supportsImages = supportsImages
    }
}

/// 写入类工具实际改动的对象，对应 `agent_run_write` 的 target_kind / target_id / operation。只含标识，不含内容。
public struct WriteTarget: Sendable, Equatable, Codable {
    public var kind: String
    public var id: String?
    public var operation: String

    public init(kind: String, id: String? = nil, operation: String) {
        self.kind = kind
        self.id = id
        self.operation = operation
    }
}

/// 工具的返回值。可序列化；形状与 MCP 的工具结果一致，便于之后投影到内部 MCP 入口。
public struct ToolOutput: Sendable, Equatable, Codable {
    public enum Part: Sendable, Equatable {
        case text(String)
        /// JPEG 图像。执行器不支持图像结果时由宿主省略并告知模型。
        case image(jpeg: Data)
    }

    public var parts: [Part]
    /// 工具已经执行，但没有完成请求（找不到对象、写入被校验拒绝等）。文本部分是给模型看的、可据以改正的说明。
    public var isError: Bool
    /// 仅写入类工具、且 `isError` 为真时：拒绝原因的类别，稳定的短代码（如 `user_edited`、`missing_evidence`）。
    /// 进入审计记录，所以只能是代码，不能含内容；不符合 `[a-z0-9_]{1,48}` 的值会被宿主替换为 `rejected`。
    public var rejectCode: String?
    /// 仅写入类工具：被改动的对象。
    public var writeTarget: WriteTarget?

    public init(parts: [Part], isError: Bool = false, rejectCode: String? = nil, writeTarget: WriteTarget? = nil) {
        self.parts = parts
        self.isError = isError
        self.rejectCode = rejectCode
        self.writeTarget = writeTarget
    }

    public static func text(_ text: String, writeTarget: WriteTarget? = nil) -> ToolOutput {
        ToolOutput(parts: [.text(text)], writeTarget: writeTarget)
    }

    /// 可读的失败说明。预期之内的失败都应当用它返回，而不是抛错：抛出的错误内容不会交给模型。
    public static func failure(_ message: String, code: String? = nil, writeTarget: WriteTarget? = nil) -> ToolOutput {
        ToolOutput(parts: [.text(message)], isError: true, rejectCode: code, writeTarget: writeTarget)
    }

    public static func image(jpeg: Data, caption: String? = nil) -> ToolOutput {
        ToolOutput(parts: (caption.map { [.text($0)] } ?? []) + [.image(jpeg: jpeg)])
    }
}

extension ToolOutput.Part: Codable {
    private enum CodingKeys: String, CodingKey { case type, text, data, mimeType }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(String.self, forKey: .type) {
        case "text":
            self = .text(try container.decode(String.self, forKey: .text))
        case "image":
            self = .image(jpeg: try container.decode(Data.self, forKey: .data))
        default:
            throw DecodingError.dataCorruptedError(forKey: .type, in: container, debugDescription: "unknown part type")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .text(let text):
            try container.encode("text", forKey: .type)
            try container.encode(text, forKey: .text)
        case .image(let jpeg):
            try container.encode("image", forKey: .type)
            try container.encode("image/jpeg", forKey: .mimeType)
            try container.encode(jpeg, forKey: .data)
        }
    }
}

/// 一个可被 Agent 调用的工具。
public struct AgentTool: Sendable {
    public enum Access: String, Sendable, Codable {
        case read
        /// 会改动存储。写入类调用全部进入审计记录（`AgentRunRecord.writes`）。
        case write
    }

    /// 处理函数。参数已通过 schema 校验。
    /// - 预期之内的失败返回 `ToolOutput.failure`；抛出的错误只会让模型看到"工具内部出错"。
    /// - 必须响应任务取消：宿主在超时或运行被取消时取消它，并且不等它返回。
    public typealias Handler = @Sendable (ToolArguments, ToolContext) async throws -> ToolOutput

    public let name: String
    public let description: String
    /// 参数的 JSON Schema（object）。支持的子集见 `ToolSchema.swift` 顶部。原样交给模型。
    public let parametersJSON: String
    public let access: Access
    let handler: Handler
    let schema: ToolSchema

    public init(
        name: String, description: String, parametersJSON: String, access: Access, handler: @escaping Handler
    ) throws(ToolDefinitionError) {
        guard Self.isValidName(name) else { throw .invalidName(name) }
        self.name = name
        self.description = description
        self.parametersJSON = parametersJSON
        self.access = access
        self.handler = handler
        self.schema = try ToolSchema(json: parametersJSON, tool: name)
    }

    /// 同一个工具，每次调用之后把参数与结果交给 `observer`。定义、校验与处理函数都不变。
    ///
    /// 观测用（`amai-bench` 的"Agent 实际读到了什么"）：运行记录按设计只留结构信息（工具名、摘要、字符数），
    /// 不含内容，评测要在隔离的合成数据上看到结果正文，只能在工具这一层旁听。应用本身不使用它。
    public typealias Observer = @Sendable (ToolArguments, ToolOutput) async -> Void

    public func observed(by observer: @escaping Observer) -> AgentTool {
        let inner = handler
        // 定义与原工具相同，已经通过校验：这里不会失败。
        return try! AgentTool(name: name, description: description, parametersJSON: parametersJSON, access: access) { arguments, context in
            let output = try await inner(arguments, context)
            await observer(arguments, output)
            return output
        }
    }

    static func isValidName(_ name: String) -> Bool {
        (1...64).contains(name.utf8.count) && name.unicodeScalars.allSatisfy { scalar in
            scalar.isASCII && (scalar.properties.isAlphabetic || ("0"..."9").contains(scalar) || scalar == "_" || scalar == "-")
        }
    }
}

/// 一次运行可用的全部工具。顺序固定（模型看到的顺序、摘要都依赖它）。
public struct ToolCatalog: Sendable {
    public let tools: [AgentTool]
    private let index: [String: Int]

    public init(_ tools: [AgentTool] = []) throws(ToolDefinitionError) {
        var index: [String: Int] = [:]
        for (position, tool) in tools.enumerated() {
            guard index.updateValue(position, forKey: tool.name) == nil else { throw .duplicateName(tool.name) }
        }
        self.tools = tools
        self.index = index
    }

    public var isEmpty: Bool { tools.isEmpty }
    public var names: [String] { tools.map(\.name) }

    public func tool(named name: String) -> AgentTool? {
        index[name].map { tools[$0] }
    }

    /// 给 `ChatModel` 的工具定义（投影一）。
    public var chatToolSpecs: [ChatToolSpec] {
        tools.map { ChatToolSpec(name: $0.name, description: $0.description, parametersJSON: $0.parametersJSON) }
    }

    /// 工具定义的摘要：名称、说明、读写标记与 schema（键排序后）的 SHA-256。
    /// 对照实验用它确认各执行器拿到的是同一套工具。
    public var digest: String {
        var hasher = SHA256()
        for tool in tools {
            for field in [tool.name, tool.access.rawValue, tool.description, tool.schema.canonicalJSON] {
                hasher.update(data: Data(field.utf8))
                hasher.update(data: Data([0]))
            }
        }
        return hasher.finalize().hexString
    }
}

extension Sequence where Element == UInt8 {
    var hexString: String { map { String(format: "%02x", $0) }.joined() }
}

enum AgentDigest {
    static func sha256(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).hexString
    }
}
