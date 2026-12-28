import Foundation

// 与 amai-agent 的接口（它的 docs/api.md）对应的值类型。接口只增不改：不认识的字段忽略，取值按字符串保留。

public struct AgentSession: Sendable, Equatable, Identifiable, Decodable {
    public var id: String
    public var title: String
    public var backend: String
    public var model: String?
    /// 从哪里开始的：`api`（这样的客户端）、`chat`（终端）、`job:…`（定时任务）等。
    public var origin: String
    public var updatedAt: Date
}

public struct AgentMessage: Sendable, Equatable, Decodable {
    public var seq: Int
    /// `user` 或 `assistant`。
    public var role: String
    public var text: String
    /// `pending`、`complete`、`interrupted`、`failed`。
    public var status: String
    /// 这个回答查过的个人记忆的位置。
    public var sources: [AgentMemorySource]?
    public var createdAt: Date
}

/// 个人记忆里的一处：分类（活动是 `daily`）、小节、日期（YYYY-MM-DD）。
public struct AgentMemorySource: Sendable, Equatable, Hashable, Decodable {
    public var category: String
    public var section: String?
    public var date: String?
}

public struct AgentImage: Sendable, Equatable, Encodable {
    public var mime: String
    public var data: Data

    public init(mime: String, data: Data) {
        self.mime = mime
        self.data = data
    }
}

/// 一次工具调用。更新只带变化的字段，按 `id` 合并。
public struct AgentTool: Sendable, Equatable, Identifiable {
    public enum Status: String, Sendable {
        case pending, running = "in_progress", completed, failed
    }

    public var id: String
    /// 后端的叫法，例如 `Bash`、`mcp__amai__search_memory`；有的后端不给。
    public var name = ""
    public var title = ""
    /// ACP 的类别：`read`、`edit`、`execute`、`fetch` 等。
    public var kind = ""
    public var status = Status.pending
    /// MCP 工具的参数（它们的标题里没有）。值写成文字。
    public var input: [String: String] = [:]
}

/// 一次询问：某个操作可不可以执行。
public struct AgentApproval: Sendable, Equatable, Identifiable {
    public var id: String
    public var title: String
    /// 关于这个操作的全部已知信息，多行。隐藏的字符已由 Agent 转义。
    public var detail: String
    public var kind: String
    /// "本会话都允许"会包括什么；空：只能逐次批准。
    public var grant: String
    public var expires: Date
    /// 决定之后：`once`、`session`、`deny`、`expired`。
    public var answer: String
}

public enum AgentAnswer: String, Sendable, Encodable {
    case once, session, deny
}

public struct AgentEvent: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        /// 一轮开始。别的客户端发起的也会收到。
        case started(prompt: String)
        case text(String)
        /// 工具调用开始，或有了变化。
        case tool(AgentToolChange)
        /// 询问；决定之后再来一次，带着 `answer`。
        case approval(AgentApproval)
        /// 没有询问就被拒绝的操作。
        case denied(String)
        case compaction
        case notice(String)
        /// 一轮结束。中断时回答与错误都有。
        case done(AgentMessage?, AgentProblem?)
        /// 这个客户端的请求没有执行。
        case rejected(AgentProblem)
        /// 以后新增的事件。
        case other
    }

    public var session: String
    public var kind: Kind

    public init(session: String, kind: Kind) {
        self.session = session
        self.kind = kind
    }
}

/// 工具调用里给出了的字段；nil 表示没有变化。
public struct AgentToolChange: Sendable, Equatable {
    public var id: String
    public var name: String?
    public var title: String?
    public var kind: String?
    public var status: String?
    public var input: [String: String]?
}

/// 连上之后的第一条消息。
public struct AgentHello: Sendable, Equatable {
    public var machine: String
    /// 正在执行的各轮（按会话）从开始到现在的事件，文字已合并。
    public var running: [String: [AgentEvent]]
}

public struct AgentSettings: Sendable, Equatable, Decodable {
    public struct Backend: Sendable, Equatable, Identifiable, Decodable {
        public var name: String
        public var installed: Bool
        /// `own` 有自己的登录；`shared` 用那台机器上 Claude Code 的登录；`none` 没有；`unknown` 用到时才知道。
        public var login: String
        public var model: String?
        public var id: String { name }
    }

    public struct Amai: Sendable, Equatable, Decodable {
        public var enabled: Bool
        public var url: String?
        public var command: [String]?
    }

    public var version: String
    public var machine: String
    public var platform: String
    public var defaultBackend: String
    public var permissions: String
    public var backends: [Backend]
    /// 给其他设备的地址；空：没有打开。
    public var remote: String
    public var fingerprint: String
    public var amai: Amai
}

/// 要改的设置；nil 的不动。改完 Agent 以新设置重新开始，连接断开片刻。
public struct AgentSettingsChange: Sendable, Equatable, Encodable {
    /// Agent 怎样连 Amai：同机给命令，其他机器给地址、证书指纹与令牌。
    public struct Amai: Sendable, Equatable, Encodable {
        public var enabled: Bool
        public var command: [String]?
        public var url: String?
        public var fingerprint: String?
        public var token: String?

        public init(enabled: Bool, command: [String]? = nil, url: String? = nil, fingerprint: String? = nil, token: String? = nil) {
            self.enabled = enabled
            self.command = command
            self.url = url
            self.fingerprint = fingerprint
            self.token = token
        }
    }

    public var defaultBackend: String?
    public var permissions: String?
    /// 按后端；空字符串表示它自己的缺省模型。
    public var models: [String: String]?
    public var remote: String?
    public var amai: Amai?

    public init(defaultBackend: String? = nil, permissions: String? = nil, models: [String: String]? = nil, remote: String? = nil, amai: Amai? = nil) {
        self.defaultBackend = defaultBackend
        self.permissions = permissions
        self.models = models
        self.remote = remote
        self.amai = amai
    }
}

/// Agent 现在能不能连上 Amai。
public struct AgentAmaiState: Sendable, Equatable, Decodable {
    public var enabled: Bool
    public var tools: [String]
    public var error: String?
}

/// 客户端经常驻连接发出的请求。
public enum AgentRequest: Sendable, Equatable {
    /// 开始一轮。`retry` 替换最后一问一答；`context` 是用户正在看什么，只用于这一轮。
    case prompt(session: String, text: String, retry: Bool = false, context: String = "", images: [AgentImage] = [])
    case cancel(session: String)
    case answer(approval: String, AgentAnswer)
}
