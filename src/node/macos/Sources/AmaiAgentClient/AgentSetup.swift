import Foundation

/// 在 Agent 那台机器上安装一个执行层并登录（docs/api.md「安装与登录」）。`steps` 正常结束就是完成；
/// 丢弃它就断开，那边随之停止。
public struct AgentSetup: Sendable {
    /// 请用户打开的登录页。
    public struct Page: Sendable, Equatable {
        public var url: URL
        /// 要输入到网页里的码。
        public var code: String
        /// 网页会给出一个码，要送回来（`submit`）。
        public var asksForCode: Bool
        /// 网页已经在 Agent 那台机器上打开。
        public var isOpen: Bool
    }

    public enum Step: Sendable, Equatable {
        case progress(String)
        case open(Page)
    }

    public let steps: AsyncThrowingStream<Step, any Error>
    private let socket: AgentSocket

    public init(client: AgentClient, backend: String, login: Bool) throws {
        let socket = try AgentSocket(endpoint: client.endpoint, path: "/v1/backends/\(backend)/setup" + (login ? "?login=1" : ""))
        self.socket = socket
        steps = AsyncThrowingStream { output in
            let task = Task {
                do {
                    try await socket.open()
                    while let message = try await socket.receive(Message.self) {
                        switch message.type {
                        case "progress": output.yield(.progress(message.text ?? ""))
                        case "open":
                            // 只打开网页，不打开别的（文件、应用）。
                            guard let url = message.url.flatMap(URL.init), url.scheme == "https" else { throw AgentError.malformed("login page") }
                            output.yield(.open(Page(url: url, code: message.code ?? "", asksForCode: message.paste ?? false, isOpen: message.here ?? false)))
                        case "error": throw AgentError.refused(message.error ?? AgentProblem(code: "failed", message: ""))
                        case "done": return output.finish()
                        default: break
                        }
                    }
                    throw AgentError.unreachable("closed")
                } catch {
                    output.finish(throwing: error)
                }
            }
            output.onTermination = { _ in
                task.cancel()
                socket.close()
            }
        }
    }

    public func submit(code: String) async throws {
        try await socket.send(["code": code])
    }

    private struct Message: Decodable {
        var type: String
        var text: String?
        var url: String?
        var code: String?
        var here: Bool?
        var paste: Bool?
        var error: AgentProblem?
    }
}
